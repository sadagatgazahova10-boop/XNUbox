import BackgroundTasks
import Foundation
import UIKit

public enum ContinuedTaskError: LocalizedError, Equatable {
    case missingBundleIdentifier
    case invalidPrefix(expectedPrefix: String, actual: String)

    public var errorDescription: String? {
        switch self {
        case .missingBundleIdentifier:
            return "Bundle.main.bundleIdentifier не определён."
        case let .invalidPrefix(expected, actual):
            return "BGTaskScheduler отклонит «\(actual)»: identifier обязан начинаться с «\(expected)»."
        }
    }
}

/// Уровень 2: Долгие пользовательские задачи на iOS 26+ (`BGContinuedProcessingTaskRequest`)
/// с Live Activity прогрессом, системной кнопкой отмены и откатом на `beginBackgroundTask` на iOS < 26.
@MainActor
public final class ContinuedTaskRunner: ObservableObject {
    @Published public private(set) var activeTaskIdentifiers: Set<String> = []
    @Published public private(set) var lastFallbackRecommendation: String?

    public var hasActiveIOS26Task: Bool {
        !activeTaskIdentifiers.isEmpty
    }

    public init() {}

    /// Строгая проверка префикса `<Bundle.main.bundleIdentifier>.continued.*`.
    public static func validatedIdentifier(
        for suffixOrIdentifier: String,
        bundleID: String? = Bundle.main.bundleIdentifier
    ) throws -> String {
        guard let bundleID, !bundleID.isEmpty else {
            throw ContinuedTaskError.missingBundleIdentifier
        }
        let requiredPrefix = "\(bundleID).continued."
        let candidate = suffixOrIdentifier.contains(".")
            ? suffixOrIdentifier
            : "\(requiredPrefix)\(suffixOrIdentifier)"

        guard candidate.hasPrefix(requiredPrefix), candidate.count > requiredPrefix.count else {
            throw ContinuedTaskError.invalidPrefix(expectedPrefix: requiredPrefix, actual: candidate)
        }
        return candidate
    }

    /// Регистрирует обработчик `BGContinuedProcessingTask` при старте приложения (`didFinishLaunching`).
    public func registerHandler(
        identifier: String,
        work: @escaping @Sendable (_ progress: Progress, _ isCancelled: @escaping @Sendable () -> Bool) async -> Bool
    ) throws {
        let validated = try Self.validatedIdentifier(for: identifier)

        #if compiler(>=6.2)
        if #available(iOS 26, *) {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: validated, using: nil) { task in
                guard let continuedTask = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }

                let cancelledFlag = ManagedAtomicFlag()
                continuedTask.expirationHandler = {
                    cancelledFlag.setTrue()
                }

                Task { @MainActor in
                    self.activeTaskIdentifiers.insert(validated)
                }

                Task {
                    let success = await work(continuedTask.progress) {
                        cancelledFlag.value
                    }
                    await MainActor.run {
                        self.activeTaskIdentifiers.remove(validated)
                    }
                    continuedTask.setTaskCompleted(success: success && !cancelledFlag.value)
                }
            }
        }
        #else
        _ = (validated, work)
        #endif
    }

    /// Запускает тяжёлую задачу (`ffmpeg`, сборка, распаковка).
    /// На iOS 26+ отправляет `BGContinuedProcessingTaskRequest` (с Live Activity и отменой от системы).
    /// На iOS < 26 откатывается на `UIApplication.beginBackgroundTask` и вызывает `onSuggestPiPOrDaemon`.
    public func launchHeavyTask(
        identifier: String,
        title: String,
        subtitle: String,
        onLegacyWork: @escaping @Sendable () async -> Void,
        onSuggestPiPOrDaemon: @escaping @MainActor (_ message: String) -> Void
    ) throws {
        let validated = try Self.validatedIdentifier(for: identifier)

        #if compiler(>=6.2)
        if #available(iOS 26, *) {
            let request = BGContinuedProcessingTaskRequest(
                identifier: validated,
                title: title,
                subtitle: subtitle
            )
            request.strategy = .fail
            try BGTaskScheduler.shared.submit(request)
            lastFallbackRecommendation = nil
            return
        }
        #endif

        var bgTaskID: UIBackgroundTaskIdentifier = .invalid
        bgTaskID = UIApplication.shared.beginBackgroundTask(withName: validated) {
            UIApplication.shared.endBackgroundTask(bgTaskID)
            bgTaskID = .invalid
        }

        let tip = "На iOS < 26 используется beginBackgroundTask (~30 сек). Включите PiP Live Terminal или Daemon Mode для долгого выполнения «\(title)»."
        lastFallbackRecommendation = tip
        onSuggestPiPOrDaemon(tip)

        Task {
            await onLegacyWork()
            await MainActor.run {
                if bgTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTaskID)
                    bgTaskID = .invalid
                }
            }
        }
    }
}

private final class ManagedAtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }

    func setTrue() {
        lock.lock()
        flag = true
        lock.unlock()
    }
}
