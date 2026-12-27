import CXNUBoxShim
import Foundation
import Network
import WebKit

/// Результат реального вызова Darwin `csops(pid, CS_OPS_STATUS, ...)`.
public struct CodeSigningStatus: Equatable, Sendable {
    public let rawFlags: UInt32
    public let errnoCode: Int32

    public var isValid: Bool { (rawFlags & XNU_CS_VALID) != 0 }
    public var isAdHoc: Bool { (rawFlags & XNU_CS_ADHOC) != 0 }
    public var isHard: Bool { (rawFlags & XNU_CS_HARD) != 0 }
    public var isKill: Bool { (rawFlags & XNU_CS_KILL) != 0 }
    public var isRestricted: Bool { (rawFlags & XNU_CS_RESTRICT) != 0 }
    public var isEnforced: Bool { (rawFlags & XNU_CS_ENFORCEMENT) != 0 }
    public var requiresLibraryValidation: Bool { (rawFlags & XNU_CS_REQUIRE_LV) != 0 }
    public var isPlatformBinary: Bool { (rawFlags & XNU_CS_PLATFORM_BINARY) != 0 }
    public var isDebugged: Bool { (rawFlags & XNU_CS_DEBUGGED) != 0 }

    public var hexDescription: String {
        String(format: "0x%08X", rawFlags)
    }

    public static func queryCurrentProcess() -> CodeSigningStatus {
        var flags: UInt32 = 0
        let err = xnubox_csops_status(0, &flags)
        return CodeSigningStatus(rawFlags: flags, errnoCode: err)
    }
}

public enum JITExecutionMode: String, Sendable {
    case attachedNative = "Native JIT (CS_DEBUGGED)"
    case wkWebViewJSWasm = "WKWebView JIT (JS/Wasm)"
    case jitLessNative = "JIT-less (Mach-O Signed Dylib)"
}

/// Профиль loopback-туннеля для встроенного attach.
/// На iOS 26/27 (с TXM) и после удаления LocalDevVPN из App Store по умолчанию описан sing-box MT Loopback.
public struct LoopbackProfile: Codable, Equatable, Sendable {
    public var name: String
    public var host: String
    public var port: UInt16
    /// TODO: Заполнить реальным идентификатором установленного loopback VPN-расширения (не хардкодить приватные/непроверенные ID).
    public var tunnelExtensionBundleID: String
    /// TODO: Проверить точное имя RSD / debugserver-сервиса для вашей версии iOS 26/27 и sing-box MT Loopback.
    public var rsdServiceName: String
    public var useTXMCompatibleAttach: Bool

    public static let singBoxMTLoopback = LoopbackProfile(
        name: "sing-box MT Loopback",
        host: "127.0.0.1",
        port: 49151,
        tunnelExtensionBundleID: "TODO.configure.loopback.vpn.bundleID",
        rsdServiceName: "TODO.verify.debugserver.rsd.service",
        useTXMCompatibleAttach: true
    )

    public init(
        name: String,
        host: String,
        port: UInt16,
        tunnelExtensionBundleID: String,
        rsdServiceName: String,
        useTXMCompatibleAttach: Bool
    ) {
        self.name = name
        self.host = host
        self.port = port
        self.tunnelExtensionBundleID = tunnelExtensionBundleID
        self.rsdServiceName = rsdServiceName
        self.useTXMCompatibleAttach = useTXMCompatibleAttach
    }
}

/// Распарсенные метаданные файла `.mobiledevicepairing` (без утечки приватных ключей в UI/логи).
public struct PairingFileMetadata: Equatable, Sendable {
    public let hostID: String?
    public let systemBUID: String?
    public let hasDeviceCertificate: Bool
    public let hasHostCertificate: Bool
    public let hasHostPrivateKey: Bool
    public let hasEscrowBag: Bool
    public let fileURL: URL

    public var isMinimallyValid: Bool {
        hasDeviceCertificate && hasHostCertificate && hasHostPrivateKey && (hostID?.isEmpty == false)
    }

    public static func parse(from url: URL) throws -> PairingFileMetadata {
        let data = try Data(contentsOf: url)
        let raw = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let dict = raw as? [String: Any] else {
            throw JITManagerError.invalidPairingFile("Файл не является корректным XML/binary plist.")
        }
        return PairingFileMetadata(
            hostID: dict["HostID"] as? String,
            systemBUID: dict["SystemBUID"] as? String,
            hasDeviceCertificate: dict["DeviceCertificate"] is Data,
            hasHostCertificate: dict["HostCertificate"] is Data,
            hasHostPrivateKey: dict["HostPrivateKey"] is Data,
            hasEscrowBag: dict["EscrowBag"] is Data,
            fileURL: url
        )
    }
}

public enum JITManagerError: LocalizedError, Equatable {
    case invalidPairingFile(String)
    case missingPairingFile
    case loopbackUnreachable(host: String, port: UInt16, detail: String)
    case attachProviderNotImplemented(String)
    case csDebuggedNotGranted

    public var errorDescription: String? {
        switch self {
        case let .invalidPairingFile(reason):
            return "Некорректный .mobiledevicepairing: \(reason)"
        case .missingPairingFile:
            return "Pairing-файл (.mobiledevicepairing) ещё не импортирован."
        case let .loopbackUnreachable(host, port, detail):
            return "Loopback \(host):\(port) недоступен: \(detail)"
        case let .attachProviderNotImplemented(reason):
            return reason
        case .csDebuggedNotGranted:
            return "Ядро не выдало CS_DEBUGGED — вызов MAP_JIT безопасно заблокирован."
        }
    }
}

public struct JITProbeResult: Equatable, Sendable {
    public let succeeded: Bool
    public let code: Int32
    public let errnoCode: Int32
    public let hasWriteProtectSymbol: Bool
    public let summary: String
}

/// Адаптер для настоящего встроенного debug-протокола (lockdownd / RSD / debugserver поверх loopback).
/// Никогда не подделывает CS_DEBUGGED.
public protocol JITAttachProvider: Sendable {
    var providerName: String { get }
    func attemptAttach(profile: LoopbackProfile, pairing: PairingFileMetadata?) async throws -> CodeSigningStatus
}

/// Стандартный честный провайдер: проверяет pairing-файл, реальную доступность TCP loopback
/// и состояние csops(); НЕ утверждает, что iOS позволяет выдать CS_DEBUGGED без внешнего debugserver/RSD.
public struct BuiltInLoopbackJITProvider: JITAttachProvider {
    public let providerName = "sing-box MT Loopback Probe"

    public init() {}

    public func attemptAttach(profile: LoopbackProfile, pairing: PairingFileMetadata?) async throws -> CodeSigningStatus {
        let current = CodeSigningStatus.queryCurrentProcess()
        if current.isDebugged {
            return current
        }
        guard let pairing, pairing.isMinimallyValid else {
            throw JITManagerError.missingPairingFile
        }

        let reachable = await Self.probeTCP(host: profile.host, port: profile.port, timeoutSeconds: 1.5)
        guard reachable.ok else {
            throw JITManagerError.loopbackUnreachable(
                host: profile.host,
                port: profile.port,
                detail: reachable.detail
            )
        }

        // TODO: Подключить реализацию RSD/debugserver handshake (в стиле StikDebug/LinuxRunner)
        // поверх подтверждённого loopback-сокета и sing-box MT Loopback для iOS 26/27 TXM.
        // До подключения реального handshake возвращаем честную ошибку, не имитируя CS_DEBUGGED.
        throw JITManagerError.attachProviderNotImplemented(
            "Loopback \(profile.host):\(profile.port) доступен, но RSD/debugserver handshake ещё не подключён (см. TODO в JITAttachProvider). Внешний StikDebug или подключение провайдера требуется для CS_DEBUGGED."
        )
    }

    private static func probeTCP(host: String, port: UInt16, timeoutSeconds: Double) async -> (ok: Bool, detail: String) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            return (false, "некорректный порт")
        }
        let endpointHost = NWEndpoint.Host(host)
        let connection = NWConnection(host: endpointHost, port: nwPort, using: .tcp)

        return await withCheckedContinuation { continuation in
            let gate = OnceGate()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if gate.claim() {
                        connection.cancel()
                        continuation.resume(returning: (true, "TCP ready"))
                    }
                case let .failed(err):
                    if gate.claim() {
                        connection.cancel()
                        continuation.resume(returning: (false, err.localizedDescription))
                    }
                case .cancelled:
                    if gate.claim() {
                        continuation.resume(returning: (false, "соединение отменено"))
                    }
                default:
                    break
                }
            }
            connection.start(queue: DispatchQueue(label: "io.xnubox.loopback-probe"))

            DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds) {
                if gate.claim() {
                    connection.cancel()
                    continuation.resume(returning: (false, "таймаут подключения — убедитесь, что sing-box MT Loopback активен"))
                }
            }
        }
    }
}

private final class OnceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

/// Скрытый WKWebView-рантайм для JS/Wasm (заимствует JIT у процесса WebKit при отсутствии CS_DEBUGGED).
@MainActor
public final class WKWebViewJSToolchain: NSObject, ObservableObject {
    @Published public private(set) var isReady: Bool = false
    @Published public private(set) var lastResult: String?

    private var webView: WKWebView?

    public override init() {
        super.init()
    }

    public func ensureReady() {
        guard webView == nil else { return }
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        let view = WKWebView(frame: .zero, configuration: config)
        self.webView = view
        self.isReady = true
    }

    public func evaluateJavaScript(_ script: String) async throws -> String {
        ensureReady()
        guard let webView else {
            return ""
        }
        let value = try await webView.evaluateJavaScript(script)
        let text = value.map { String(describing: $0) } ?? "undefined"
        lastResult = text
        return text
    }

    public func runWasmSmokeTest() async -> String {
        // Минимальный WebAssembly-модуль (add(a, b) -> i32) для проверки JIT/Wasm в WebKit.
        let js = """
        (async () => {
          const bytes = new Uint8Array([
            0x00,0x61,0x73,0x6d,0x01,0x00,0x00,0x00,
            0x01,0x07,0x01,0x60,0x02,0x7f,0x7f,0x01,0x7f,
            0x03,0x02,0x01,0x00,
            0x07,0x07,0x01,0x03,0x61,0x64,0x64,0x00,0x00,
            0x0a,0x09,0x01,0x07,0x00,0x20,0x00,0x20,0x01,0x6a,0x0b
          ]);
          const { instance } = await WebAssembly.instantiate(bytes);
          return 'Wasm OK: add(19, 23) = ' + instance.exports.add(19, 23);
        })()
        """
        do {
            let result = try await evaluateJavaScript(js)
            return result
        } catch {
            return "WKWebView Wasm error: \(error.localizedDescription)"
        }
    }
}

/// Главный менеджер встроенного JIT (архитектура LinuxRunner / StikDebug, честная проверка через csops).
@MainActor
public final class EmbeddedJITManager: ObservableObject {
    @Published public private(set) var codeSigningStatus: CodeSigningStatus
    @Published public private(set) var pairingMetadata: PairingFileMetadata?
    @Published public private(set) var lastProbeResult: JITProbeResult?
    @Published public private(set) var lastAttachError: String?
    @Published public private(set) var isAttaching: Bool = false
    @Published public var loopbackProfile: LoopbackProfile

    public let webKitRuntime: WKWebViewJSToolchain
    private let paths: RuntimePaths
    private var attachProvider: any JITAttachProvider

    public var activeMode: JITExecutionMode {
        if codeSigningStatus.isDebugged {
            return .attachedNative
        }
        return .jitLessNative
    }

    public init(
        paths: RuntimePaths? = nil,
        attachProvider: (any JITAttachProvider)? = nil,
        loopbackProfile: LoopbackProfile = .singBoxMTLoopback,
        webKitRuntime: WKWebViewJSToolchain? = nil
    ) {
        self.paths = paths ?? RuntimePaths()
        self.attachProvider = attachProvider ?? BuiltInLoopbackJITProvider()
        self.loopbackProfile = loopbackProfile
        self.webKitRuntime = webKitRuntime ?? WKWebViewJSToolchain()
        self.codeSigningStatus = CodeSigningStatus.queryCurrentProcess()
        loadExistingPairingIfPresent()
    }

    public func installAttachProvider(_ provider: any JITAttachProvider) {
        self.attachProvider = provider
    }

    public func refreshStatus() {
        codeSigningStatus = CodeSigningStatus.queryCurrentProcess()
    }

    public func importPairingFile(from sourceURL: URL) throws {
        try paths.ensureDirectories()
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }
        let parsed = try PairingFileMetadata.parse(from: sourceURL)
        guard parsed.isMinimallyValid else {
            throw JITManagerError.invalidPairingFile("Отсутствуют обязательные ключи (DeviceCertificate / HostCertificate / HostPrivateKey / HostID).")
        }

        let destination = paths.defaultPairingFileURL
        let data = try Data(contentsOf: sourceURL)
        try data.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        pairingMetadata = try PairingFileMetadata.parse(from: destination)
        lastAttachError = nil
    }

    public func removePairingFile() {
        try? FileManager.default.removeItem(at: paths.defaultPairingFileURL)
        pairingMetadata = nil
    }

    public func attemptBuiltInAttach() async {
        isAttaching = true
        lastAttachError = nil
        defer { isAttaching = false }

        do {
            let status = try await attachProvider.attemptAttach(profile: loopbackProfile, pairing: pairingMetadata)
            codeSigningStatus = status
            if status.isDebugged {
                _ = runMAPJITProbe()
            }
        } catch {
            lastAttachError = error.localizedDescription
            codeSigningStatus = CodeSigningStatus.queryCurrentProcess()
        }
    }

    @discardableResult
    public func runMAPJITProbe() -> JITProbeResult {
        refreshStatus()
        var errCode: Int32 = 0
        var hasWP: Int32 = 0
        let code = xnubox_jit_probe_page(&errCode, &hasWP)
        let summary: String
        switch code {
        case 0:
            summary = "MAP_JIT + icache invalidate OK (MOV W0,#42; RET вернул 42)."
        case 1:
            summary = "Отклонено: CS_DEBUGGED не установлен (\(codeSigningStatus.hexDescription)). Используется JIT-less / WKWebView fallback."
        case 2:
            summary = "mmap(MAP_JIT) завершился ошибкой errno=\(errCode)."
        case 3:
            summary = "Проба MAP_JIT доступна только на arm64."
        default:
            summary = "Неизвестный код пробы: \(code)."
        }
        let result = JITProbeResult(
            succeeded: code == 0,
            code: code,
            errnoCode: errCode,
            hasWriteProtectSymbol: hasWP != 0,
            summary: summary
        )
        lastProbeResult = result
        return result
    }

    public func handleCLICommand(_ args: [String]) async -> String {
        let sub = args.first?.lowercased() ?? "status"
        switch sub {
        case "attach":
            await attemptBuiltInAttach()
            if codeSigningStatus.isDebugged {
                return "Native JIT активен (\(codeSigningStatus.hexDescription))."
            }
            return lastAttachError ?? "CS_DEBUGGED не получен."
        case "probe":
            let r = runMAPJITProbe()
            return "\(r.summary) (pthread_jit_write_protect_np: \(r.hasWriteProtectSymbol ? "found" : "missing"))"
        case "wasm":
            return await webKitRuntime.runWasmSmokeTest()
        default:
            refreshStatus()
            let pairingText = pairingMetadata?.isMinimallyValid == true ? "imported" : "missing"
            return """
            jit mode: \(activeMode.rawValue)
            csops flags: \(codeSigningStatus.hexDescription) | CS_DEBUGGED: \(codeSigningStatus.isDebugged ? "YES" : "NO")
            pairing: \(pairingText)
            loopback: \(loopbackProfile.name) (\(loopbackProfile.host):\(loopbackProfile.port))
            tunnel ID: \(loopbackProfile.tunnelExtensionBundleID)
            rsd service: \(loopbackProfile.rsdServiceName)
            """
        }
    }

    private func loadExistingPairingIfPresent() {
        let url = paths.defaultPairingFileURL
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        pairingMetadata = try? PairingFileMetadata.parse(from: url)
    }
}
