import BackgroundTasks
import Foundation
import UIKit

public enum ContinuedTaskError: LocalizedError, Equatable {
    case missingBundleIdentifier
    case invalidPrefix(expectedPrefix: String, actual: String)
    case notPermittedInInfoPlist(String)

    public var errorDescription: String? {
        switch self {
        case .missingBundleIdentifier:
            return "Bundle.main.bundleIdentifier не определён."
        case let .invalidPrefix(expected, actual):
            return "BGTaskScheduler отклонит «\(actual)»: identifier обязан начинаться с «\(expected)»."
        case let .notPermittedInInfoPlist(id):
            return "BGTaskScheduler: «\(id)» отсутствует в BGTaskSchedulerPermittedIdentifiers (часто после смены Bundle ID при sideload)."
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

    public static func isPermittedInInfoPlist(_ identifier: String) -> Bool {
        let list = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
        return list.contains(identifier)
    }

    /// Регистрирует обработчик `BGContinuedProcessingTask` только если identifier разрешён в Info.plist.
    public func registerHandler(
        identifier: String,
        work: @escaping @Sendable (_ onProgress: @escaping @Sendable (Double) -> Void, _ isCancelled: @escaping @Sendable () -> Bool) async -> Bool
    ) throws {
        let validated = try Self.validatedIdentifier(for: identifier)
        guard Self.isPermittedInInfoPlist(validated) else {
            throw ContinuedTaskError.notPermittedInInfoPlist(validated)
        }

        #if compiler(>=6.2)
        if #available(iOS 26, *) {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: validated, using: nil) { [weak self] task in
                guard let continuedTask = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }

                continuedTask.progress.totalUnitCount = 100
                let box = ContinuedTaskBox(task: continuedTask)
                let cancelledFlag = ManagedAtomicFlag()

                continuedTask.expirationHandler = {
                    cancelledFlag.setTrue()
                }

                Task { @MainActor [weak self] in
                    self?.activeTaskIdentifiers.insert(validated)
                }

                Task { [weak self] in
                    let success = await work(
                        { fraction in
                            box.setFraction(fraction)
                        },
                        {
                            cancelledFlag.value
                        }
                    )
                    await MainActor.run {
                        _ = self?.activeTaskIdentifiers.remove(validated)
                    }
                    box.complete(success: success && !cancelledFlag.value)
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
        if #available(iOS 26, *), Self.isPermittedInInfoPlist(validated) {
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

        let idBox = BackgroundTaskIDBox()
        let rawID = UIApplication.shared.beginBackgroundTask(withName: validated) {
            idBox.endIfActive()
        }
        idBox.set(rawID)

        let tip = "На iOS < 26 используется beginBackgroundTask (~30 сек). Включите PiP Live Terminal или Daemon Mode для долгого выполнения «\(title)»."
        lastFallbackRecommendation = tip
        onSuggestPiPOrDaemon(tip)

        Task {
            await onLegacyWork()
            await MainActor.run {
                idBox.endIfActive()
            }
        }
    }
}

#if compiler(>=6.2)
@available(iOS 26, *)
private final class ContinuedTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private let task: BGContinuedProcessingTask
    private var completed = false

    init(task: BGContinuedProcessingTask) {
        self.task = task
    }

    func setFraction(_ fraction: Double) {
        let clamped = max(0.0, min(1.0, fraction))
        lock.lock()
        guard !completed else {
            lock.unlock()
            return
        }
        task.progress.completedUnitCount = Int64((clamped * 100.0).rounded())
        lock.unlock()
    }

    func complete(success: Bool) {
        lock.lock()
        guard !completed else {
            lock.unlock()
            return
        }
        completed = true
        let taskToComplete = task
        lock.unlock()
        taskToComplete.setTaskCompleted(success: success)
    }
}
#endif

private final class BackgroundTaskIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var taskID: UIBackgroundTaskIdentifier = .invalid

    func set(_ id: UIBackgroundTaskIdentifier) {
        lock.lock()
        taskID = id
        lock.unlock()
    }

    func endIfActive() {
        lock.lock()
        let id = taskID
        taskID = .invalid
        lock.unlock()

        guard id != .invalid else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                UIApplication.shared.endBackgroundTask(id)
            }
        } else {
            Task { @MainActor in
                UIApplication.shared.endBackgroundTask(id)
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
