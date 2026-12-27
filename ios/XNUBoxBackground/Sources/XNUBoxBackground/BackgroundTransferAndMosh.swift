import Foundation

/// Уровень 5а: Фоновые загрузки крупных пакетов (`pkg`) и CLI через `URLSessionConfiguration.background`.
/// Передаёт загрузку системному демону `nsurlsessiond` — файлы докачиваются, даже если XNUBox уснул.
public final class BackgroundPackageDownloader: NSObject, ObservableObject, @unchecked Sendable {
    public struct DownloadItem: Identifiable, Sendable {
        public let id: Int
        public let packageName: String
        public var progress: Double
        public var destinationURL: URL?
        public var isCompleted: Bool
    }

    @MainActor @Published public private(set) var items: [DownloadItem] = []

    private lazy var session: URLSession = {
        let bundleID = Bundle.main.bundleIdentifier ?? "io.xnubox.terminal"
        let config = URLSessionConfiguration.background(withIdentifier: "\(bundleID).bg-downloads.pkg")
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.waitsForConnectivity = true
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    private let destinationDirectory: URL
    @MainActor public var backgroundEventsCompletionHandler: (() -> Void)?

    @MainActor
    private func consumeBackgroundEventsCompletionHandler() {
        let handler = backgroundEventsCompletionHandler
        backgroundEventsCompletionHandler = nil
        handler?()
    }

    public init(destinationDirectory: URL? = nil) {
        let cachesBase = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.destinationDirectory = destinationDirectory
            ?? cachesBase.appendingPathComponent("pkg-downloads", isDirectory: true)
        super.init()
        try? FileManager.default.createDirectory(
            at: self.destinationDirectory,
            withIntermediateDirectories: true
        )
    }

    @discardableResult
    public func enqueueDownload(from url: URL, packageName: String) -> URLSessionDownloadTask {
        let task = session.downloadTask(with: url)
        task.taskDescription = packageName
        task.resume()

        let taskID = task.taskIdentifier
        Task { @MainActor in
            self.items.append(
                DownloadItem(
                    id: taskID,
                    packageName: packageName,
                    progress: 0,
                    destinationURL: nil,
                    isCompleted: false
                )
            )
        }
        return task
    }
}

extension BackgroundPackageDownloader: URLSessionDownloadDelegate {
    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        let id = downloadTask.taskIdentifier
        Task { @MainActor in
            if let idx = self.items.firstIndex(where: { $0.id == id }) {
                self.items[idx].progress = fraction
            }
        }
    }

    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let name = downloadTask.taskDescription ?? location.lastPathComponent
        let target = destinationDirectory.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: target)
        try? FileManager.default.moveItem(at: location, to: target)

        let id = downloadTask.taskIdentifier
        Task { @MainActor in
            if let idx = self.items.firstIndex(where: { $0.id == id }) {
                self.items[idx].progress = 1.0
                self.items[idx].destinationURL = target
                self.items[idx].isCompleted = true
            }
        }
    }

    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor [weak self] in
            self?.consumeBackgroundEventsCompletionHandler()
        }
    }
}

/// Уровень 5б: Помощник удалённых подключений — по умолчанию предлагает `mosh` (UDP)
/// вместо классического TCP `ssh`, чтобы сессия переживала сон iOS и переключение Wi-Fi ↔ LTE.
public enum RemoteShellHelper {
    public struct LaunchPlan: Equatable, Sendable {
        public let command: String
        public let usesMosh: Bool
        public let recommendationNote: String?
    }

    public static func buildCommand(
        host: String,
        preferMosh: Bool = true,
        sshPort: Int? = nil
    ) -> LaunchPlan {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if preferMosh {
            let sshArg = sshPort.map { " --ssh=\"ssh -p \($0)\"" } ?? ""
            return LaunchPlan(
                command: "mosh\(sshArg) \(cleanHost)",
                usesMosh: true,
                recommendationNote: nil
            )
        }

        let portArg = sshPort.map { " -p \($0)" } ?? ""
        return LaunchPlan(
            command: "ssh\(portArg) \(cleanHost)",
            usesMosh: false,
            recommendationNote: "Для устойчивости к уходу iOS в сон и смене Wi-Fi ↔ LTE рекомендуется `mosh \(cleanHost)` (UDP)."
        )
    }
}
