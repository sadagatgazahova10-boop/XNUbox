import CryptoKit
import CXNUBoxShim
import Foundation

public enum JavaRuntimeProfile: String, CaseIterable, Sendable {
    case openJDKHotSpotJIT = "OpenJDK ARM64 (HotSpot JIT)"
    case openJDKZeroInterpreter = "OpenJDK ARM64 (Zero Interpreter — без JIT)"
    case wasmJSBridge = "Wasm/JS Fallback (WKWebView)"

    public var usesNativeJIT: Bool {
        self == .openJDKHotSpotJIT
    }

    public var flagSummary: String {
        switch self {
        case .openJDKHotSpotJIT:
            return "-server -XX:+UnlockExperimentalVMOptions"
        case .openJDKZeroInterpreter:
            return "-Xint -XX:-UseCompiler"
        case .wasmJSBridge:
            return "WKWebView WebAssembly sandbox"
        }
    }
}

public struct JavaInvocationSpec: Equatable, Sendable {
    public let tool: String
    public let profile: JavaRuntimeProfile
    public let javaHome: URL
    public let maxHeapMB: Int
    public let classpath: String
    public let arguments: [String]
    public let commandLinePreview: String
    public let requiresTier2Worker: Bool
    public let jdkInstalled: Bool
}

public enum JavaDownloadState: Equatable, Sendable {
    case idle
    case downloading(progress: Double)
    case verifyingSHA256
    case extracting
    case completed(version: String)
    case failed(String)
}

/// Управление OpenJDK ARM64 iOS:
/// - Настоящий фоновый загрузчик (`URLSessionConfiguration.background`) с `resumeData`, прогрессом и SHA-256 проверкой
/// - Распаковка локального/скачанного JDK архива (`.tar.gz`, `.tar.xz`, `.tar.zst`, `.zip`) через `ArchiveCodec` + `TarExtractor`
/// - Авторасчёт `-Xmx` с жёстким потолком от `os_proc_available_memory()` (Jetsam-safe)
/// - HotSpot JIT включается СТРОГО при подтверждённом `CS_DEBUGGED`, иначе — безопасный Zero Interpreter
@MainActor
public final class JavaRuntimeManager: NSObject, ObservableObject, URLSessionDownloadDelegate {
    @Published public private(set) var installedJDKVersion: String?
    @Published public private(set) var activeProfile: JavaRuntimeProfile = .openJDKZeroInterpreter
    @Published public private(set) var downloadState: JavaDownloadState = .idle
    @Published public var classpathEntries: [String] = ["."]
    @Published public var preferredHeapRatio: Double = 0.35
    @Published public var jdkMirrorURL: String = ""
    @Published public var expectedJDKSHA256: String = ""

    public var onProgressText: ((String) -> Void)?

    private let paths: RuntimePaths
    private let jitManager: EmbeddedJITManager
    private var activeResumeData: Data?
    private var activeDownloadTask: URLSessionDownloadTask?
    private lazy var backgroundSession: URLSession = {
        let bundleID = Bundle.main.bundleIdentifier ?? "io.xnubox.terminal"
        let cfg = URLSessionConfiguration.background(withIdentifier: "\(bundleID).jdk-download")
        cfg.isDiscretionary = false
        cfg.sessionSendsLaunchEvents = true
        cfg.waitsForConnectivity = true
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()

    public var javaHomeURL: URL {
        paths.cacheJDK.appendingPathComponent("current", isDirectory: true)
    }

    public var isJDKInstalled: Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: javaHomeURL.appendingPathComponent("bin/java").path)
            || fm.fileExists(atPath: javaHomeURL.appendingPathComponent("lib/server/libjvm.dylib").path)
    }

    public init(paths: RuntimePaths? = nil, jitManager: EmbeddedJITManager? = nil) {
        let resolvedPaths = paths ?? RuntimePaths()
        self.paths = resolvedPaths
        self.jitManager = jitManager ?? EmbeddedJITManager(paths: resolvedPaths)
        super.init()
        refreshProfileAndJDK()
    }

    public func refreshProfileAndJDK() {
        jitManager.refreshStatus()
        activeProfile = jitManager.codeSigningStatus.isDebugged
            ? .openJDKHotSpotJIT
            : .openJDKZeroInterpreter

        let releaseFile = javaHomeURL.appendingPathComponent("release")
        if let text = try? String(contentsOf: releaseFile, encoding: .utf8),
           let line = text.split(separator: "\n").first(where: { $0.hasPrefix("JAVA_VERSION=") }) {
            installedJDKVersion = line
                .replacingOccurrences(of: "JAVA_VERSION=", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        } else {
            installedJDKVersion = nil
        }
    }

    public func recommendedMaxHeapMB() -> Int {
        let availableBytes = xnubox_available_memory_bytes()
        let physicalBytes = ProcessInfo.processInfo.physicalMemory
        let budgetBytes: UInt64
        if availableBytes > 0 {
            budgetBytes = UInt64(Double(availableBytes) * min(max(preferredHeapRatio, 0.15), 0.55))
        } else {
            budgetBytes = min(physicalBytes / 4, 2 * 1024 * 1024 * 1024)
        }
        return max(128, min(Int(budgetBytes / (1024 * 1024)), 4096))
    }

    public func availableMemoryMB() -> Int {
        Int(xnubox_available_memory_bytes() / (1024 * 1024))
    }

    public func startJDKDownload() {
        let trimmed = jdkMirrorURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.scheme == "https" || url.scheme == "http" else {
            downloadState = .failed("Укажите корректный URL зеркала OpenJDK ARM64 (.tar.gz / .tar.xz / .zip).")
            return
        }
        downloadState = .downloading(progress: 0)
        if let resume = activeResumeData {
            activeResumeData = nil
            let task = backgroundSession.downloadTask(withResumeData: resume)
            activeDownloadTask = task
            task.resume()
        } else {
            let task = backgroundSession.downloadTask(with: url)
            activeDownloadTask = task
            task.resume()
        }
    }

    public func pauseJDKDownload() {
        activeDownloadTask?.cancel(byProducingResumeData: { [weak self] data in
            Task { @MainActor [weak self] in
                self?.activeResumeData = data
            }
        })
    }

    public func importLocalJDKArchive(from url: URL) throws {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        try verifyAndExtractJDK(data: data, filename: url.lastPathComponent)
    }

    public func verifyAndExtractJDK(data: Data, filename: String) throws {
        try paths.ensureDirectories()
        let expected = expectedJDKSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !expected.isEmpty {
            downloadState = .verifyingSHA256
            let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard actual == expected else {
                let msg = "SHA-256 JDK не совпал (ожидался \(expected.prefix(12))…, получен \(actual.prefix(12))…)."
                downloadState = .failed(msg)
                throw DebArchiveError.sha256Mismatch(expected: expected, actual: actual)
            }
        }

        downloadState = .extracting
        let staging = paths.cacheJDK.appendingPathComponent("staging", isDirectory: true)
        let fm = FileManager.default
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)

        let format = ArchiveCodec.detectFormat(filename: filename, data: data)
        if format == .zip {
            _ = try ArchiveCodec.extractZip(data, to: staging)
        } else {
            let tarData = try ArchiveCodec.decompress(data, format: format)
            _ = try TarExtractor.extract(tarData, to: staging)
        }

        // Если архив содержит вложенную корневую папку (например, jdk-17.0.x/), поднимаем её в cache/jdk/current.
        let topItems = (try? fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)) ?? []
        let sourceRoot: URL
        if topItems.count == 1,
           let single = topItems.first,
           (try? single.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            sourceRoot = single
        } else {
            sourceRoot = staging
        }

        try? fm.removeItem(at: javaHomeURL)
        try fm.moveItem(at: sourceRoot, to: javaHomeURL)
        try? fm.removeItem(at: staging)

        refreshProfileAndJDK()
        downloadState = .completed(version: installedJDKVersion ?? "ARM64")
        XNUBoxLogger.shared.info("JDK installed: \(installedJDKVersion ?? "ARM64")", category: "Java")
    }

    // MARK: - URLSessionDownloadDelegate

    nonisolated public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let progress = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        let pct = Int((progress * 100).rounded())
        Task { @MainActor [weak self] in
            self?.downloadState = .downloading(progress: progress)
            self?.onProgressText?("JDK download: \(pct)%")
        }
    }

    nonisolated public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let httpStatus = (downloadTask.response as? HTTPURLResponse)?.statusCode
        if let httpStatus, !(200...299).contains(httpStatus) {
            let msg = "HTTP \(httpStatus) — архив JDK не найден по указанному URL."
            XNUBoxLogger.logError(msg, category: "Java")
            Task { @MainActor [weak self] in
                self?.downloadState = .failed(msg)
            }
            return
        }
        let filename = downloadTask.originalRequest?.url?.lastPathComponent ?? "jdk.tar.gz"
        let data = try? Data(contentsOf: location)
        Task { @MainActor [weak self] in
            guard let self, let data, !data.isEmpty else {
                let msg = "Не удалось прочитать загруженный архив JDK."
                XNUBoxLogger.shared.error(msg, category: "Java")
                self?.downloadState = .failed(msg)
                return
            }
            do {
                try self.verifyAndExtractJDK(data: data, filename: filename)
            } catch {
                XNUBoxLogger.shared.error("JDK extract failed: \(error.localizedDescription)", category: "Java")
                self.downloadState = .failed(error.localizedDescription)
            }
        }
    }

    nonisolated public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let nsErr = error as NSError
        let resume = nsErr.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        let msg = error.localizedDescription
        XNUBoxLogger.logError("JDK download error: \(msg)", category: "Java")
        Task { @MainActor [weak self] in
            if let resume { self?.activeResumeData = resume }
            self?.downloadState = .failed(msg)
        }
    }

    public func buildInvocation(tool: String, userArgs: [String]) -> JavaInvocationSpec {
        refreshProfileAndJDK()
        let heapMB = recommendedMaxHeapMB()
        let cp = classpathEntries.joined(separator: ":")

        var fullArgs: [String] = []
        if tool == "java" {
            fullArgs.append("-Xmx\(heapMB)m")
            if activeProfile == .openJDKZeroInterpreter {
                fullArgs.append("-Xint")
                fullArgs.append("-XX:-UseCompiler")
            }
            if !cp.isEmpty && !userArgs.contains("-cp") && !userArgs.contains("-classpath") && !userArgs.contains("-jar") {
                fullArgs.append(contentsOf: ["-cp", cp])
            }
        }
        fullArgs.append(contentsOf: userArgs)

        return JavaInvocationSpec(
            tool: tool,
            profile: activeProfile,
            javaHome: javaHomeURL,
            maxHeapMB: heapMB,
            classpath: cp,
            arguments: fullArgs,
            commandLinePreview: ([tool] + fullArgs).joined(separator: " "),
            requiresTier2Worker: true,
            jdkInstalled: isJDKInstalled
        )
    }

    public func formatStatusReport() -> String {
        refreshProfileAndJDK()
        let memMB = availableMemoryMB()
        let memText = memMB > 0 ? "\(memMB) МБ свободно (Jetsam)" : "н/д"
        let jdkText = installedJDKVersion.map { "OpenJDK \($0)" } ?? "не установлен (задайте URL или импортируйте .tar.gz/.zip)"
        return """
        Java profile: \(activeProfile.rawValue)
        Flags: \(activeProfile.flagSummary)
        JDK: \(jdkText)
        Memory: \(memText) | auto -Xmx\(recommendedMaxHeapMB())m
        Classpath: \(classpathEntries.joined(separator: ":"))
        Execution tier: Tier 2 (AF_UNIX / XNUBoxWorker)
        """
    }
}
