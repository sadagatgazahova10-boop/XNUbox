import Foundation

/// Потокобезопасное файловое хранилище `Documents/xnubox.log` для синхронной записи
/// из любого потока (включая `NSSetUncaughtExceptionHandler` и `URLSession` делегаты).
private final class XNUBoxLogFileStore: @unchecked Sendable {
    static let shared = XNUBoxLogFileStore(fileURL: RuntimePaths.defaultLogFileURL)

    private let lock = NSLock()
    private let fileURL: URL
    private let maxLogBytes: Int = 256 * 1024
    private var crashHandlerInstalled = false

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    var path: String {
        fileURL.path
    }

    func installCrashHandlerIfNeeded() -> Bool {
        lock.lock()
        let already = crashHandlerInstalled
        crashHandlerInstalled = true
        lock.unlock()
        guard !already else { return false }

        NSSetUncaughtExceptionHandler { exception in
            let name = exception.name.rawValue
            let reason = exception.reason ?? "no reason"
            let stack = exception.callStackSymbols.prefix(12).joined(separator: "\n  ")
            _ = XNUBoxLogFileStore.shared.writeSync(
                level: "CRASH",
                category: "NSException",
                message: "\(name): \(reason)\n  \(stack)"
            )
        }
        return true
    }

    @discardableResult
    func writeSync(level: String, category: String, message: String) -> String {
        let timestamp = Self.isoTimestamp()
        let line = "[\(timestamp)] [\(level)] [\(category)] \(message)\n"

        lock.lock()
        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        if let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
           let size = attrs[.size] as? Int,
           size > maxLogBytes,
           let existing = try? Data(contentsOf: fileURL) {
            let tail = Data(existing.suffix(maxLogBytes / 2))
            try? tail.write(to: fileURL, options: [.atomic])
        }
        if let data = line.data(using: .utf8) {
            if fm.fileExists(atPath: fileURL.path),
               let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: fileURL, options: [.atomic])
            }
        }
        lock.unlock()

        return line.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func readFullLog() -> String {
        lock.lock()
        defer { lock.unlock() }
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8), !text.isEmpty else {
            return "(log empty)"
        }
        return text
    }

    func clear() {
        lock.lock()
        try? "".write(to: fileURL, atomically: true, encoding: .utf8)
        lock.unlock()
    }

    private static func isoTimestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withTime, .withColonSeparatorInTime]
        return formatter.string(from: Date())
    }
}

/// Наблюдаемый логгер XNUBox для SwiftUI (`@MainActor`) с потокобезопасной записью в `Documents/xnubox.log`.
@MainActor
public final class XNUBoxLogger: ObservableObject {
    public static let shared = XNUBoxLogger()

    @Published public private(set) var lastErrorSummary: String?
    @Published public private(set) var recentEntries: [String] = []

    private let store: XNUBoxLogFileStore

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.store = XNUBoxLogFileStore(fileURL: fileURL)
        } else {
            self.store = XNUBoxLogFileStore.shared
        }
        loadInitialTail()
    }

    public var logFilePath: String {
        store.path
    }

    public func installCrashHandler() {
        if store.installCrashHandlerIfNeeded() {
            info("Logger initialized (\(URL(fileURLWithPath: store.path).lastPathComponent))", category: "System")
        }
    }

    // MARK: - Nonisolated Static API (safe from any thread / delegate / actor)

    nonisolated public static func logInfo(_ message: String, category: String = "Core") {
        let entry = XNUBoxLogFileStore.shared.writeSync(level: "INFO", category: category, message: message)
        Task { @MainActor in
            XNUBoxLogger.shared.appendEntry(entry, errorSummary: nil)
        }
    }

    nonisolated public static func logWarn(_ message: String, category: String = "Core") {
        let entry = XNUBoxLogFileStore.shared.writeSync(level: "WARN", category: category, message: message)
        Task { @MainActor in
            XNUBoxLogger.shared.appendEntry(entry, errorSummary: nil)
        }
    }

    nonisolated public static func logError(_ message: String, category: String = "Core") {
        let entry = XNUBoxLogFileStore.shared.writeSync(level: "ERROR", category: category, message: message)
        let compact = "[\(category)] \(message.replacingOccurrences(of: "\n", with: " "))"
        let summary = String(compact.prefix(180))
        Task { @MainActor in
            XNUBoxLogger.shared.appendEntry(entry, errorSummary: summary)
        }
    }

    // MARK: - MainActor Instance API

    public func info(_ message: String, category: String = "Core") {
        let entry = store.writeSync(level: "INFO", category: category, message: message)
        appendEntry(entry, errorSummary: nil)
    }

    public func warn(_ message: String, category: String = "Core") {
        let entry = store.writeSync(level: "WARN", category: category, message: message)
        appendEntry(entry, errorSummary: nil)
    }

    public func error(_ message: String, category: String = "Core") {
        let entry = store.writeSync(level: "ERROR", category: category, message: message)
        let compact = "[\(category)] \(message.replacingOccurrences(of: "\n", with: " "))"
        appendEntry(entry, errorSummary: String(compact.prefix(180)))
    }

    public func clearLastError() {
        lastErrorSummary = nil
    }

    public func readFullLog() -> String {
        store.readFullLog()
    }

    public func clearLog() {
        store.clear()
        recentEntries = []
        lastErrorSummary = nil
    }

    private func appendEntry(_ entry: String, errorSummary: String?) {
        recentEntries.append(entry)
        if recentEntries.count > 120 {
            recentEntries.removeFirst(recentEntries.count - 120)
        }
        if let errorSummary {
            lastErrorSummary = errorSummary
        }
    }

    private func loadInitialTail() {
        let text = store.readFullLog()
        guard text != "(log empty)" else { return }
        let lines = text.split(separator: "\n").map(String.init)
        recentEntries = Array(lines.suffix(120))
        if let lastErr = lines.last(where: { $0.contains("[ERROR]") || $0.contains("[CRASH]") }) {
            lastErrorSummary = String(lastErr.prefix(180))
        }
    }
}
