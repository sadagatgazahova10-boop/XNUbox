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
    public let tool: String // "java" or "javac"
    public let profile: JavaRuntimeProfile
    public let javaHome: URL
    public let maxHeapMB: Int
    public let classpath: String
    public let arguments: [String]
    public let commandLinePreview: String
    public let requiresTier2Worker: Bool
    public let jdkInstalled: Bool
}

/// Модуль управления Java/JVM под iOS (по профилям OpenJDK HotSpot JIT / Zero Interpreter / WKWebView fallback).
@MainActor
public final class JavaRuntimeManager: ObservableObject {
    @Published public private(set) var installedJDKVersion: String?
    @Published public private(set) var activeProfile: JavaRuntimeProfile = .openJDKZeroInterpreter
    @Published public var classpathEntries: [String] = ["."]
    @Published public var preferredHeapRatio: Double = 0.35
    @Published public var jdkDownloadURL: String = "https://github.com/PojavLauncherTeam/android-openjdk-build-multiarch/releases" // TODO: Заменить на проверенный URL ARM64 iOS OpenJDK бандла (например, профиль Amethyst-iOS).

    private let paths: RuntimePaths
    private let jitManager: EmbeddedJITManager

    public var javaHomeURL: URL {
        paths.cacheJDK.appendingPathComponent("current", isDirectory: true)
    }

    public var isJDKInstalled: Bool {
        let javaBin = javaHomeURL.appendingPathComponent("bin/java").path
        let libjvm = javaHomeURL.appendingPathComponent("lib/server/libjvm.dylib").path
        let fm = FileManager.default
        return fm.fileExists(atPath: javaBin) || fm.fileExists(atPath: libjvm)
    }

    public init(paths: RuntimePaths? = nil, jitManager: EmbeddedJITManager? = nil) {
        self.paths = paths ?? RuntimePaths()
        self.jitManager = jitManager ?? EmbeddedJITManager(paths: self.paths)
        refreshProfileAndJDK()
    }

    public func refreshProfileAndJDK() {
        jitManager.refreshStatus()
        if jitManager.codeSigningStatus.isDebugged {
            activeProfile = .openJDKHotSpotJIT
        } else {
            // Безопасный fallback без JIT: не провоцирует SIGBUS / EXC_BAD_ACCESS.
            activeProfile = .openJDKZeroInterpreter
        }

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

    /// Авторасчёт `-Xmx` с учётом `os_proc_available_memory()` и физического ОЗУ (например, 12 ГБ iPhone),
    /// чтобы JVM не улетала в Jetsam.
    public func recommendedMaxHeapMB() -> Int {
        let availableBytes = xnubox_available_memory_bytes()
        let physicalBytes = ProcessInfo.processInfo.physicalMemory

        let budgetBytes: UInt64
        if availableBytes > 0 {
            budgetBytes = UInt64(Double(availableBytes) * min(max(preferredHeapRatio, 0.15), 0.55))
        } else {
            // Консервативная оценка, если `os_proc_available_memory` недоступен.
            budgetBytes = min(physicalBytes / 4, 2 * 1024 * 1024 * 1024)
        }

        let mb = Int(budgetBytes / (1024 * 1024))
        return max(128, min(mb, 4096))
    }

    public func availableMemoryMB() -> Int {
        let bytes = xnubox_available_memory_bytes()
        return Int(bytes / (1024 * 1024))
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
            if !cp.isEmpty && !userArgs.contains("-cp") && !userArgs.contains("-classpath") {
                fullArgs.append(contentsOf: ["-cp", cp])
            }
        }
        fullArgs.append(contentsOf: userArgs)

        let preview = ([tool] + fullArgs).joined(separator: " ")
        return JavaInvocationSpec(
            tool: tool,
            profile: activeProfile,
            javaHome: javaHomeURL,
            maxHeapMB: heapMB,
            classpath: cp,
            arguments: fullArgs,
            commandLinePreview: preview,
            requiresTier2Worker: true,
            jdkInstalled: isJDKInstalled
        )
    }

    public func formatStatusReport() -> String {
        refreshProfileAndJDK()
        let memMB = availableMemoryMB()
        let memText = memMB > 0 ? "\(memMB) МБ свободно (Jetsam)" : "н/д"
        let jdkText = installedJDKVersion.map { "OpenJDK \($0)" } ?? "не установлен (ожидается в cache/jdk/current)"
        return """
        Java profile: \(activeProfile.rawValue)
        Flags: \(activeProfile.flagSummary)
        JDK: \(jdkText)
        Memory: \(memText) | auto -Xmx\(recommendedMaxHeapMB())m
        Classpath: \(classpathEntries.joined(separator: ":"))
        Execution tier: Tier 2 (NSExtension Subprocess Pool)
        """
    }
}
