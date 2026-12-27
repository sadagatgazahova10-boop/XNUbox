import Darwin
import Foundation
import SQLite3
import UIKit

public struct TerminalTabSnapshot: Codable, Equatable, Sendable {
    public let tabID: String
    public let cwd: String
    public let env: [String: String]
    public let history: [String]
    public let savedAt: Date

    public init(tabID: String, cwd: String, env: [String: String], history: [String], savedAt: Date = Date()) {
        self.tabID = tabID
        self.cwd = cwd
        self.env = env
        self.history = history
        self.savedAt = savedAt
    }
}

/// Уровень 6: Защита от тихих убийств iOS — `0xdead10cc` (удержание файловых/SQLite WAL-локов в фоне)
/// и `Jetsam` (нехватка ОЗУ: Metal glyph atlas, scrollback на диск, пауза некритичных воркеров, снапшот вкладок).
@MainActor
public final class KillProtectionGuard: ObservableObject {
    public var onPurgeMetalGlyphAtlas: (() -> Void)?
    public var onOffloadOldScrollbackToDisk: ((_ aggressive: Bool) -> Void)?
    public var onPauseNonCriticalWorkers: ((_ all: Bool) -> Void)?
    public var onCollectTabsForSnapshot: (() -> [TerminalTabSnapshot])?

    private var trackedFlockDescriptors: Set<Int32> = []
    private var trackedFcntlDescriptors: Set<Int32> = []
    private var trackedSQLiteConnections: [String: OpaquePointer] = [:]
    private var sqliteCloseHooks: [String: () -> Void] = [:]

    private nonisolated(unsafe) var memoryPressureSource: DispatchSourceMemoryPressure?
    private nonisolated(unsafe) var memoryWarningToken: NSObjectProtocol?
    private let snapshotURL: URL

    public init(snapshotURL: URL? = nil) {
        let cachesBase = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.snapshotURL = snapshotURL
            ?? cachesBase.appendingPathComponent("xnubox-tabs-snapshot.json")
        installJetsamMonitors()
    }

    deinit {
        memoryPressureSource?.cancel()
        if let token = memoryWarningToken {
            NotificationCenter.default.removeObserver(token)
        }
    }

    // MARK: - 0xdead10cc File & SQLite WAL Lock Tracking

    public func registerFlockDescriptor(_ fd: Int32) {
        trackedFlockDescriptors.insert(fd)
    }

    public func unregisterFlockDescriptor(_ fd: Int32) {
        trackedFlockDescriptors.remove(fd)
    }

    public func registerFcntlLockDescriptor(_ fd: Int32) {
        trackedFcntlDescriptors.insert(fd)
    }

    public func unregisterFcntlLockDescriptor(_ fd: Int32) {
        trackedFcntlDescriptors.remove(fd)
    }

    /// Регистрирует SQLite-соединение (в том числе на общей БД в App Group),
    /// чтобы перед уходом в сон сбросить WAL и безопасно закрыть соединение.
    public func registerSQLiteConnection(
        id: String,
        db: OpaquePointer,
        onReopenOrClose: @escaping () -> Void
    ) {
        trackedSQLiteConnections[id] = db
        sqliteCloseHooks[id] = onReopenOrClose
    }

    public func unregisterSQLiteConnection(id: String) {
        trackedSQLiteConnections.removeValue(forKey: id)
        sqliteCloseHooks.removeValue(forKey: id)
    }

    /// Вызывается по `didEnterBackgroundNotification` при отсутствии активного keep-alive.
    /// Снимает `flock`, `fcntl` (`F_UNLCK`) и закрывает SQLite/WAL соединения, предотвращая `0xdead10cc`.
    public func releaseAllSharedFileLocksForBackgroundSuspension() {
        for fd in trackedFlockDescriptors {
            _ = bsdFlock(fd, LOCK_UN)
        }
        trackedFlockDescriptors.removeAll()

        for fd in trackedFcntlDescriptors {
            var unlock = Darwin.flock()
            unlock.l_start = 0
            unlock.l_len = 0
            unlock.l_pid = 0
            unlock.l_type = Int16(F_UNLCK)
            unlock.l_whence = Int16(SEEK_SET)
            _ = Darwin.fcntl(fd, F_SETLK, &unlock)
        }
        trackedFcntlDescriptors.removeAll()

        for (id, db) in trackedSQLiteConnections {
            sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
            sqlite3_close_v2(db)
            sqliteCloseHooks[id]?()
        }
        trackedSQLiteConnections.removeAll()
        sqliteCloseHooks.removeAll()
    }

    // MARK: - Jetsam (Memory Warning & DispatchSource Memory Pressure)

    private func installJetsamMonitors() {
        memoryWarningToken = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleMemoryPressure(isCritical: false, source: "didReceiveMemoryWarningNotification")
            }
        }

        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .main
        )
        memoryPressureSource = source
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let activeSource = self.memoryPressureSource else { return }
                let isCritical = activeSource.data.contains(.critical)
                self.handleMemoryPressure(
                    isCritical: isCritical,
                    source: isCritical ? "DispatchSource.memoryPressure.critical" : "DispatchSource.memoryPressure.warning"
                )
            }
        }
        source.resume()
    }

    public func handleMemoryPressure(isCritical: Bool, source: String) {
        saveTabSnapshotNow(reason: source)
        onPurgeMetalGlyphAtlas?()
        onOffloadOldScrollbackToDisk?(isCritical)
        onPauseNonCriticalWorkers?(isCritical)
    }

    // MARK: - Tab Snapshot Persistence (`cwd`, `env`, `history`)

    public func saveTabSnapshotNow(reason: String) {
        let tabs = onCollectTabsForSnapshot?() ?? []
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(tabs) else { return }
        try? data.write(to: snapshotURL, options: [.atomic])
    }

    public func loadSavedTabSnapshots() -> [TerminalTabSnapshot] {
        guard let data = try? Data(contentsOf: snapshotURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([TerminalTabSnapshot].self, from: data)) ?? []
    }
}

@_silgen_name("flock")
private func bsdFlock(_ fd: Int32, _ operation: Int32) -> Int32
