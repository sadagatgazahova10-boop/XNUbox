import AVFoundation
import Foundation
import UIKit

public struct BackgroundLease: Identifiable, Hashable, Sendable {
    public enum Kind: String, Sendable {
        case server
        case daemon
        case bot
        case task
    }

    public let id: UUID
    public let label: String
    public let kind: Kind
    public let acquiredAt: Date
    public var lastActivityAt: Date

    public init(id: UUID = UUID(), label: String, kind: Kind = .server, now: Date = Date()) {
        self.id = id
        self.label = label
        self.kind = kind
        self.acquiredAt = now
        self.lastActivityAt = now
    }
}

public enum IdleTimeoutOption: Equatable, Hashable, Sendable {
    case minutes15
    case minutes30
    case minutes60
    case unlimited

    public var seconds: TimeInterval? {
        switch self {
        case .minutes15: return 15 * 60
        case .minutes30: return 30 * 60
        case .minutes60: return 60 * 60
        case .unlimited: return nil
        }
    }

    public var displayTitle: String {
        switch self {
        case .minutes15: return "15 мин"
        case .minutes30: return "30 мин"
        case .minutes60: return "60 мин"
        case .unlimited: return "Без лимита"
        }
    }
}

/// Главный координатор многоуровневой фоновой работы XNUBox.
@MainActor
public final class BackgroundDaemonManager: ObservableObject {
    public static let shared = BackgroundDaemonManager()

    @Published public private(set) var isDaemonModeEnabled: Bool = false
    @Published public private(set) var isAudioLoopActive: Bool = false
    @Published public private(set) var activeLeases: [BackgroundLease] = []
    @Published public private(set) var lastStopReason: String?

    @Published public var idleTimeout: IdleTimeoutOption = .minutes30
    @Published public var minimumBatteryThreshold: Float = 0.20 // 15–20% по умолчанию
    @Published public var pauseOnHeadsetConflict: Bool = true
    @Published public var sampleRate: SilentAudioKeepAlive.SampleRate = .hz8000 {
        didSet {
            try? silentAudio.updateSampleRate(sampleRate)
        }
    }

    public let silentAudio: SilentAudioKeepAlive
    public let continuedTasks: ContinuedTaskRunner
    public let pipController: PiPTerminalController
    public let fallbackLocation: FallbackLocationKeepAlive
    public let downloads: BackgroundPackageDownloader
    public let killGuard: KillProtectionGuard

    private nonisolated(unsafe) var watchdogTimer: Timer?
    private nonisolated(unsafe) var notificationTokens: [NSObjectProtocol] = []

    public init(
        silentAudio: SilentAudioKeepAlive? = nil,
        continuedTasks: ContinuedTaskRunner? = nil,
        pipController: PiPTerminalController? = nil,
        fallbackLocation: FallbackLocationKeepAlive? = nil,
        downloads: BackgroundPackageDownloader? = nil,
        killGuard: KillProtectionGuard? = nil
    ) {
        self.silentAudio = silentAudio ?? SilentAudioKeepAlive()
        self.continuedTasks = continuedTasks ?? ContinuedTaskRunner()
        self.pipController = pipController ?? PiPTerminalController()
        self.fallbackLocation = fallbackLocation ?? FallbackLocationKeepAlive()
        self.downloads = downloads ?? BackgroundPackageDownloader()
        self.killGuard = killGuard ?? KillProtectionGuard()

        UIDevice.current.isBatteryMonitoringEnabled = true
        registerSystemObservers()
    }

    deinit {
        watchdogTimer?.invalidate()
        let nc = NotificationCenter.default
        for token in notificationTokens {
            nc.removeObserver(token)
        }
    }

    // MARK: - Header Badge (`DAEMON · 1 srv · 42m`)

    public var headerBadgeText: String {
        let count = activeLeases.count
        if isAudioLoopActive {
            if let remaining = remainingIdleMinutes {
                return "DAEMON · \(count) srv · \(remaining)m"
            }
            return "DAEMON · \(count) srv · ∞"
        }
        if fallbackLocation.isEnabled {
            return "GPS · \(count) srv"
        }
        return "IDLE · \(count) srv"
    }

    public var remainingIdleMinutes: Int? {
        guard let limit = idleTimeout.seconds else { return nil }
        guard let lastTouch = activeLeases.map(\.lastActivityAt).max() else { return 0 }
        let remainingSec = max(0, limit - Date().timeIntervalSince(lastTouch))
        return Int(ceil(remainingSec / 60.0))
    }

    public var hasAnyActiveKeepAlive: Bool {
        isAudioLoopActive || pipController.isActive || fallbackLocation.isEnabled || continuedTasks.hasActiveIOS26Task
    }

    // MARK: - Daemon Mode & Leases

    public func setDaemonMode(_ enabled: Bool) {
        if !enabled {
            isDaemonModeEnabled = false
            deactivateAudioCleanly(reason: "Daemon Mode выключен пользователем")
            return
        }

        if isBatteryBelowThreshold() {
            isDaemonModeEnabled = false
            lastStopReason = "Заряд ниже порога \(Int(minimumBatteryThreshold * 100))%"
            return
        }

        isDaemonModeEnabled = true
        if activeLeases.isEmpty {
            _ = acquireLease(label: "daemon", kind: .daemon)
        } else {
            refreshAllLeaseTimestamps()
            startSilentAudioIfEligible()
        }
    }

    @discardableResult
    public func acquireLease(label: String, kind: BackgroundLease.Kind = .server) -> BackgroundLease {
        if let idx = activeLeases.firstIndex(where: { $0.label == label }) {
            activeLeases[idx].lastActivityAt = Date()
            return activeLeases[idx]
        }

        let lease = BackgroundLease(label: label, kind: kind)
        activeLeases.append(lease)
        if isDaemonModeEnabled {
            startSilentAudioIfEligible()
        }
        return lease
    }

    public func touchLease(label: String) {
        guard let idx = activeLeases.firstIndex(where: { $0.label == label }) else { return }
        activeLeases[idx].lastActivityAt = Date()
    }

    public func releaseLease(id: UUID) {
        activeLeases.removeAll { $0.id == id }
        evaluateAutoStop()
    }

    public func releaseLease(label: String) {
        activeLeases.removeAll { $0.label == label }
        evaluateAutoStop()
    }

    public func evaluateAutoStop(now: Date = Date(), batteryLevelOverride: Float? = nil) {
        guard isAudioLoopActive else { return }

        if isBatteryBelowThreshold(override: batteryLevelOverride) {
            isDaemonModeEnabled = false
            deactivateAudioCleanly(reason: "Батарея ниже \(Int(minimumBatteryThreshold * 100))%")
            return
        }

        if activeLeases.isEmpty {
            deactivateAudioCleanly(reason: "Последний BackgroundLease завершён")
            return
        }

        if let limit = idleTimeout.seconds,
           let lastActivity = activeLeases.map(\.lastActivityAt).max(),
           now.timeIntervalSince(lastActivity) >= limit {
            deactivateAudioCleanly(reason: "Истёк таймер бездействия (\(idleTimeout.displayTitle))")
        }
    }

    // MARK: - CLI (`daemon on | off | status | lease add/drop`)

    public func handleCLICommand(_ args: [String]) -> String {
        let sub = args.first?.lowercased() ?? "status"
        switch sub {
        case "on":
            setDaemonMode(true)
            return isAudioLoopActive
                ? "Daemon Mode ON [\(headerBadgeText)] (.playback + .mixWithOthers, \(sampleRate.label))"
                : "Не удалось запустить Daemon Mode: \(lastStopReason ?? "ошибка аудиосессии")"
        case "off":
            setDaemonMode(false)
            return "Daemon Mode OFF (аудиосессия остановлена с .notifyOthersOnDeactivation)"
        case "lease":
            guard args.count >= 3 else {
                return "Использование: daemon lease add <label> | daemon lease drop <label>"
            }
            let action = args[1].lowercased()
            let label = args[2]
            if action == "add" {
                _ = acquireLease(label: label, kind: .server)
                return "BackgroundLease выдан: \(label) [\(headerBadgeText)]"
            }
            if action == "drop" || action == "rm" {
                releaseLease(label: label)
                return "BackgroundLease снят: \(label) [\(headerBadgeText)]"
            }
            return "Неизвестное действие lease: \(action)"
        default:
            let leasesText = activeLeases.isEmpty ? "нет" : activeLeases.map(\.label).joined(separator: ", ")
            let batteryPct = currentBatteryPercentString()
            return """
            status: \(headerBadgeText)
            audio: \(isAudioLoopActive ? "running (\(sampleRate.label), .mixWithOthers)" : "inactive")
            leases (\(activeLeases.count)): \(leasesText)
            timeout: \(idleTimeout.displayTitle) | battery: \(batteryPct) (floor \(Int(minimumBatteryThreshold * 100))%)
            pip: \(pipController.isActive ? "on" : "off") | fallback-gps: \(fallbackLocation.isEnabled ? "on (3km)" : "off")
            """
        }
    }

    // MARK: - Private Audio & System Observers

    private func startSilentAudioIfEligible() {
        guard !isBatteryBelowThreshold() else {
            isDaemonModeEnabled = false
            deactivateAudioCleanly(reason: "Заряд ниже порога \(Int(minimumBatteryThreshold * 100))%")
            return
        }
        if pauseOnHeadsetConflict && SilentAudioKeepAlive.hasSensitiveHeadsetRoute() {
            deactivateAudioCleanly(reason: "Конфликт с гарнитурой/слуховым аппаратом")
            return
        }

        do {
            try silentAudio.start()
            isAudioLoopActive = true
            lastStopReason = nil
            startWatchdog()
        } catch {
            isAudioLoopActive = false
            lastStopReason = "Ошибка AVAudioSession: \(error.localizedDescription)"
        }
    }

    private func deactivateAudioCleanly(reason: String) {
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        silentAudio.stop(notifyOthers: true)
        isAudioLoopActive = false
        lastStopReason = reason
    }

    private func startWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.evaluateAutoStop()
            }
        }
    }

    private func refreshAllLeaseTimestamps() {
        let now = Date()
        for idx in activeLeases.indices {
            activeLeases[idx].lastActivityAt = now
        }
    }

    private func isBatteryBelowThreshold(override: Float? = nil) -> Bool {
        let level = override ?? UIDevice.current.batteryLevel
        guard level >= 0 else { return false } // -1.0 на симуляторе
        return level < minimumBatteryThreshold
    }

    private func currentBatteryPercentString() -> String {
        let level = UIDevice.current.batteryLevel
        return level < 0 ? "n/a" : "\(Int(level * 100))%"
    }

    private func registerSystemObservers() {
        let nc = NotificationCenter.default

        notificationTokens.append(
            nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                Task { @MainActor [weak self] in
                    self?.handleAudioInterruption(rawType: rawType)
                }
            }
        )

        notificationTokens.append(
            nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
                let rawReason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                Task { @MainActor [weak self] in
                    self?.handleRouteChange(rawReason: rawReason)
                }
            }
        )

        notificationTokens.append(
            nc.addObserver(forName: UIDevice.batteryLevelDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.evaluateAutoStop()
                }
            }
        )

        notificationTokens.append(
            nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleDidEnterBackground()
                }
            }
        )
    }

    private func handleAudioInterruption(rawType: UInt?) {
        guard let rawType,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }

        switch type {
        case .began:
            silentAudio.pause()
            isAudioLoopActive = false
        case .ended:
            if isDaemonModeEnabled && !activeLeases.isEmpty {
                startSilentAudioIfEligible()
            }
        @unknown default:
            break
        }
    }

    private func handleRouteChange(rawReason: UInt?) {
        guard let rawReason,
              let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason) else { return }

        if reason == .oldDeviceUnavailable {
            // Безопасная обработка отключения AirPods / Bluetooth без падения.
            if isDaemonModeEnabled && !activeLeases.isEmpty && !isAudioLoopActive {
                startSilentAudioIfEligible()
            }
            return
        }

        if pauseOnHeadsetConflict && SilentAudioKeepAlive.hasSensitiveHeadsetRoute() && isAudioLoopActive {
            deactivateAudioCleanly(reason: "Пауза при конфликте с Bluetooth-гарнитурой / слуховым аппаратом")
        }
    }

    private func handleDidEnterBackground() {
        // Всегда сохраняем снапшот вкладок (cwd, env, history) перед сном.
        killGuard.saveTabSnapshotNow(reason: "didEnterBackgroundNotification")

        // Защита от 0xdead10cc: без активного keep-alive принудительно отпускаем flock/fcntl и SQLite WAL-локи.
        if !hasAnyActiveKeepAlive {
            killGuard.releaseAllSharedFileLocksForBackgroundSuspension()
        }
    }
}
