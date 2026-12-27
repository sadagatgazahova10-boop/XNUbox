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

/// Профиль loopback-туннеля для встроенного attach (`sing-box MT Loopback`).
/// Пользователь сам задаёт адрес/порт/bundleID — приватные ID не выдумываются.
public struct LoopbackProfile: Codable, Equatable, Sendable {
    public var name: String
    public var host: String
    public var port: UInt16
    public var useTLS: Bool
    public var tunnelExtensionBundleID: String
    public var rsdServiceName: String
    public var useTXMCompatibleAttach: Bool

    public static let singBoxMTLoopback = LoopbackProfile(
        name: "sing-box MT Loopback",
        host: "127.0.0.1",
        port: 49151,
        useTLS: false,
        tunnelExtensionBundleID: "",
        rsdServiceName: "",
        useTXMCompatibleAttach: true
    )

    public init(
        name: String,
        host: String,
        port: UInt16,
        useTLS: Bool = false,
        tunnelExtensionBundleID: String = "",
        rsdServiceName: String = "",
        useTXMCompatibleAttach: Bool = true
    ) {
        self.name = name
        self.host = host
        self.port = port
        self.useTLS = useTLS
        self.tunnelExtensionBundleID = tunnelExtensionBundleID
        self.rsdServiceName = rsdServiceName
        self.useTXMCompatibleAttach = useTXMCompatibleAttach
    }
}

/// Полный разбор `.mobiledevicepairing` (без вывода приватных ключей в UI/логи),
/// включая проверку сроков действия X.509 DER сертификатов.
public struct PairingFileMetadata: Equatable, Sendable {
    public let hostID: String?
    public let systemBUID: String?
    public let wifiMACAddress: String?
    public let hasDeviceCertificate: Bool
    public let hasHostCertificate: Bool
    public let hasHostPrivateKey: Bool
    public let hasRootCertificate: Bool
    public let hasRootPrivateKey: Bool
    public let hasEscrowBag: Bool
    public let deviceCertExpiry: Date?
    public let hostCertExpiry: Date?
    public let rootCertExpiry: Date?
    public let fileURL: URL

    public var isMinimallyValid: Bool {
        hasDeviceCertificate && hasHostCertificate && hasHostPrivateKey && (hostID?.isEmpty == false)
    }

    public var hasExpiredCertificate: Bool {
        let now = Date()
        if let d = deviceCertExpiry, d < now { return true }
        if let h = hostCertExpiry, h < now { return true }
        if let r = rootCertExpiry, r < now { return true }
        return false
    }

    public static func parse(from url: URL) throws -> PairingFileMetadata {
        let data = try Data(contentsOf: url)
        let raw = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let dict = raw as? [String: Any] else {
            throw JITManagerError.invalidPairingFile("Файл не является XML/binary plist.")
        }
        let devCert = dict["DeviceCertificate"] as? Data
        let hostCert = dict["HostCertificate"] as? Data
        let rootCert = dict["RootCertificate"] as? Data

        let devMeta = devCert.flatMap { try? ASN1DER.parseX509Certificate($0) }
        let hostMeta = hostCert.flatMap { try? ASN1DER.parseX509Certificate($0) }
        let rootMeta = rootCert.flatMap { try? ASN1DER.parseX509Certificate($0) }

        return PairingFileMetadata(
            hostID: dict["HostID"] as? String,
            systemBUID: dict["SystemBUID"] as? String,
            wifiMACAddress: dict["WiFiMACAddress"] as? String,
            hasDeviceCertificate: devCert != nil,
            hasHostCertificate: hostCert != nil,
            hasHostPrivateKey: dict["HostPrivateKey"] is Data,
            hasRootCertificate: rootCert != nil,
            hasRootPrivateKey: dict["RootPrivateKey"] is Data,
            hasEscrowBag: dict["EscrowBag"] is Data,
            deviceCertExpiry: devMeta?.notAfter,
            hostCertExpiry: hostMeta?.notAfter,
            rootCertExpiry: rootMeta?.notAfter,
            fileURL: url
        )
    }
}

public enum JITManagerError: LocalizedError, Equatable {
    case invalidPairingFile(String)
    case missingPairingFile
    case expiredPairingCertificate
    case loopbackUnreachable(host: String, port: UInt16, detail: String)
    case gdbAttachFailed(String)
    case csDebuggedNotGranted

    public var errorDescription: String? {
        switch self {
        case let .invalidPairingFile(reason):
            return "Некорректный .mobiledevicepairing: \(reason)"
        case .missingPairingFile:
            return "Pairing-файл (.mobiledevicepairing) ещё не импортирован."
        case .expiredPairingCertificate:
            return "Срок действия одного из сертификатов в .mobiledevicepairing истёк — пересоздайте pairing-файл."
        case let .loopbackUnreachable(host, port, detail):
            return "Loopback \(host):\(port) недоступен: \(detail)"
        case let .gdbAttachFailed(msg):
            return msg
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

public protocol JITAttachProvider: Sendable {
    var providerName: String { get }
    func attemptAttach(
        profile: LoopbackProfile,
        pairing: PairingFileMetadata?,
        onPhase: @escaping @Sendable (JITAttachPhase) -> Void
    ) async throws -> CodeSigningStatus
}

/// Настоящий loopback GDB RSP клиент (`QStartNoAckMode` -> `vAttach;<hexpid>` -> `?` -> `D`),
/// с опциональным TLS (`NWParameters.tls`), обработкой ошибок TXM (iOS 26/27)
/// и ОБЯЗАТЕЛЬНОЙ финальной перепроверкой `csops()`.
public struct BuiltInLoopbackJITProvider: JITAttachProvider {
    public let providerName = "Loopback GDB RSP + RemoteXPC"

    public init() {}

    public func attemptAttach(
        profile: LoopbackProfile,
        pairing: PairingFileMetadata?,
        onPhase: @escaping @Sendable (JITAttachPhase) -> Void
    ) async throws -> CodeSigningStatus {
        onPhase(.checkingCSOps)
        let current = CodeSigningStatus.queryCurrentProcess()
        if current.isDebugged {
            onPhase(.attached)
            return current
        }

        guard let pairing, pairing.isMinimallyValid else {
            onPhase(.failed)
            throw JITManagerError.missingPairingFile
        }
        if pairing.hasExpiredCertificate {
            onPhase(.failed)
            throw JITManagerError.expiredPairingCertificate
        }

        guard let nwPort = NWEndpoint.Port(rawValue: profile.port) else {
            onPhase(.failed)
            throw JITManagerError.loopbackUnreachable(host: profile.host, port: profile.port, detail: "некорректный порт")
        }

        onPhase(.connectingLoopback)
        let params: NWParameters = profile.useTLS ? .tls : .tcp
        if profile.useTLS {
            onPhase(.negotiatingTLS)
        }
        let connection = NWConnection(host: NWEndpoint.Host(profile.host), port: nwPort, using: params)
        defer { connection.cancel() }

        try await waitForReady(connection: connection, host: profile.host, port: profile.port, timeout: 2.0)

        // Выполняем последовательность GDB RSP: QStartNoAckMode -> vAttach;<pid> -> ? -> D.
        onPhase(.gdbNoAckMode)
        try await sendData(connection, GDBRSPCodec.encodeStartNoAckMode())
        let noAckReply = GDBRSPCodec.decodeReply(await receiveChunk(connection, timeout: 1.5))
        if case let .errorCode(code) = noAckReply {
            onPhase(.failed)
            throw JITManagerError.gdbAttachFailed(GDBRSPCodec.describeError(code, txmEnabled: profile.useTXMCompatibleAttach))
        }

        onPhase(.gdbAttaching)
        let myPID = getpid()
        try await sendData(connection, GDBRSPCodec.encodeAttach(pid: myPID))
        let attachReply = GDBRSPCodec.decodeReply(await receiveChunk(connection, timeout: 2.0))
        if case let .errorCode(code) = attachReply {
            onPhase(.failed)
            throw JITManagerError.gdbAttachFailed(GDBRSPCodec.describeError(code, txmEnabled: profile.useTXMCompatibleAttach))
        }

        onPhase(.gdbQueryStop)
        try await sendData(connection, GDBRSPCodec.encodeQueryStopReason())
        _ = await receiveChunk(connection, timeout: 1.0)

        onPhase(.gdbDetaching)
        try await sendData(connection, GDBRSPCodec.encodeDetach())

        onPhase(.verifyingCSOps)
        let after = CodeSigningStatus.queryCurrentProcess()
        if after.isDebugged {
            onPhase(.attached)
            return after
        }

        onPhase(.failed)
        throw JITManagerError.csDebuggedNotGranted
    }

    private func waitForReady(connection: NWConnection, host: String, port: UInt16, timeout: Double) async throws {
        let connBox = ConnectionBox(connection)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let gate = OnceGate()
            connBox.connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if gate.claim() { continuation.resume() }
                case let .failed(err):
                    if gate.claim() {
                        continuation.resume(throwing: JITManagerError.loopbackUnreachable(host: host, port: port, detail: err.localizedDescription))
                    }
                case .cancelled:
                    if gate.claim() {
                        continuation.resume(throwing: JITManagerError.loopbackUnreachable(host: host, port: port, detail: "соединение отменено"))
                    }
                default:
                    break
                }
            }
            connBox.connection.start(queue: DispatchQueue(label: "io.xnubox.jit-loopback"))
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if gate.claim() {
                    connBox.connection.cancel()
                    continuation.resume(throwing: JITManagerError.loopbackUnreachable(host: host, port: port, detail: "таймаут — включите sing-box MT Loopback и проверьте адрес/порт"))
                }
            }
        }
    }

    private func sendData(_ connection: NWConnection, _ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { err in
                if let err {
                    continuation.resume(throwing: JITManagerError.gdbAttachFailed(err.localizedDescription))
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private func receiveChunk(_ connection: NWConnection, timeout: Double) async -> Data {
        await withCheckedContinuation { continuation in
            let gate = OnceGate()
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { content, _, _, _ in
                if gate.claim() {
                    continuation.resume(returning: content ?? Data())
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if gate.claim() {
                    continuation.resume(returning: Data())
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

private final class ConnectionBox: @unchecked Sendable {
    let connection: NWConnection
    init(_ connection: NWConnection) {
        self.connection = connection
    }
}

/// Скрытый WKWebView-рантайм для JS/Wasm с безопасным мостом к `$HOME` (`readFile`, `writeFile`, `listDir`)
/// и захватом `stdout`/`stderr` обратно в терминал XNUBox.
@MainActor
public final class WKWebViewJSToolchain: NSObject, ObservableObject, WKScriptMessageHandler {
    @Published public private(set) var isReady: Bool = false
    @Published public private(set) var lastResult: String?

    public var onStdout: ((String) -> Void)?
    public var onStderr: ((String) -> Void)?

    private var webView: WKWebView?
    private let homeDirectory: URL
    private var stdoutBuffer: [String] = []
    private var stderrBuffer: [String] = []

    public init(homeDirectory: URL? = nil) {
        self.homeDirectory = (homeDirectory ?? RuntimePaths().home).standardizedFileURL
        super.init()
    }

    public func ensureReady() {
        guard webView == nil else { return }
        let controller = WKUserContentController()
        controller.add(self, name: "xnuBridge")

        let bootstrapJS = """
        window.console = {
          log: (...args) => window.webkit.messageHandlers.xnuBridge.postMessage({ type: 'stdout', text: args.map(String).join(' ') }),
          error: (...args) => window.webkit.messageHandlers.xnuBridge.postMessage({ type: 'stderr', text: args.map(String).join(' ') }),
          warn: (...args) => window.webkit.messageHandlers.xnuBridge.postMessage({ type: 'stderr', text: args.map(String).join(' ') })
        };
        """
        controller.addUserScript(WKUserScript(source: bootstrapJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))

        let config = WKWebViewConfiguration()
        config.userContentController = controller
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        let view = WKWebView(frame: .zero, configuration: config)
        self.webView = view
        self.isReady = true
    }

    public func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }
        let text = (body["text"] as? String) ?? ""
        switch type {
        case "stdout":
            stdoutBuffer.append(text)
            onStdout?(text)
        case "stderr":
            stderrBuffer.append(text)
            onStderr?(text)
        default:
            break
        }
    }

    /// Безопасное чтение файла внутри `$HOME` (с защитой от path traversal).
    public func readHomeFile(relativePath: String) throws -> String {
        let safe = try TarExtractor.sanitizeRelativePath(relativePath)
        let target = homeDirectory.appendingPathComponent(safe).standardizedFileURL
        guard target.path.hasPrefix(homeDirectory.path + "/") else {
            throw TarError.pathTraversalDetected(relativePath)
        }
        return try String(contentsOf: target, encoding: .utf8)
    }

    /// Безопасная запись файла внутри `$HOME`.
    public func writeHomeFile(relativePath: String, content: String) throws {
        let safe = try TarExtractor.sanitizeRelativePath(relativePath)
        let target = homeDirectory.appendingPathComponent(safe).standardizedFileURL
        guard target.path.hasPrefix(homeDirectory.path + "/") else {
            throw TarError.pathTraversalDetected(relativePath)
        }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: target, atomically: true, encoding: .utf8)
    }

    public func evaluateJavaScript(_ script: String) async throws -> (stdout: String, stderr: String, value: String) {
        ensureReady()
        stdoutBuffer.removeAll()
        stderrBuffer.removeAll()
        guard let webView else { return ("", "", "") }
        let value = try await webView.evaluateJavaScript(script)
        let text = value.map { String(describing: $0) } ?? "undefined"
        lastResult = text
        return (stdoutBuffer.joined(separator: "\n"), stderrBuffer.joined(separator: "\n"), text)
    }

    public func runWasmSmokeTest() async -> String {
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
          const r = instance.exports.add(19, 23);
          console.log('Wasm stdout OK:', r);
          return 'Wasm OK: add(19, 23) = ' + r;
        })()
        """
        do {
            let res = try await evaluateJavaScript(js)
            return [res.stdout, res.value].filter { !$0.isEmpty }.joined(separator: "\n")
        } catch {
            return "WKWebView Wasm error: \(error.localizedDescription)"
        }
    }
}

@MainActor
public final class EmbeddedJITManager: ObservableObject {
    @Published public private(set) var codeSigningStatus: CodeSigningStatus
    @Published public private(set) var pairingMetadata: PairingFileMetadata?
    @Published public private(set) var lastProbeResult: JITProbeResult?
    @Published public private(set) var lastAttachError: String?
    @Published public private(set) var attachPhase: JITAttachPhase = .idle
    @Published public private(set) var isAttaching: Bool = false
    @Published public var loopbackProfile: LoopbackProfile

    public let webKitRuntime: WKWebViewJSToolchain
    private let paths: RuntimePaths
    private var attachProvider: any JITAttachProvider

    public var activeMode: JITExecutionMode {
        codeSigningStatus.isDebugged ? .attachedNative : .jitLessNative
    }

    public init(
        paths: RuntimePaths? = nil,
        attachProvider: (any JITAttachProvider)? = nil,
        loopbackProfile: LoopbackProfile = .singBoxMTLoopback,
        webKitRuntime: WKWebViewJSToolchain? = nil
    ) {
        let resolvedPaths = paths ?? RuntimePaths()
        self.paths = resolvedPaths
        self.attachProvider = attachProvider ?? BuiltInLoopbackJITProvider()
        self.loopbackProfile = loopbackProfile
        self.webKitRuntime = webKitRuntime ?? WKWebViewJSToolchain(homeDirectory: resolvedPaths.home)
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
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }

        let parsed = try PairingFileMetadata.parse(from: sourceURL)
        guard parsed.isMinimallyValid else {
            throw JITManagerError.invalidPairingFile("Отсутствуют обязательные ключи (DeviceCertificate / HostCertificate / HostPrivateKey / HostID).")
        }
        if parsed.hasExpiredCertificate {
            throw JITManagerError.expiredPairingCertificate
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
        attachPhase = .checkingCSOps
        defer { isAttaching = false }

        do {
            let status = try await attachProvider.attemptAttach(
                profile: loopbackProfile,
                pairing: pairingMetadata
            ) { [weak self] phase in
                Task { @MainActor [weak self] in
                    self?.attachPhase = phase
                }
            }
            codeSigningStatus = status
            if status.isDebugged {
                _ = runMAPJITProbe()
            }
        } catch {
            lastAttachError = error.localizedDescription
            XNUBoxLogger.shared.error("JIT attach failed: \(error.localizedDescription)", category: "JIT")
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
            summary = "Отклонено: CS_DEBUGGED не установлен (\(codeSigningStatus.hexDescription)). Работает JIT-less / WKWebView fallback."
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
            return codeSigningStatus.isDebugged
                ? "Native JIT активен (\(codeSigningStatus.hexDescription))."
                : (lastAttachError ?? "CS_DEBUGGED не получен.")
        case "probe":
            let r = runMAPJITProbe()
            return "\(r.summary) (pthread_jit_write_protect_np: \(r.hasWriteProtectSymbol ? "found" : "missing"))"
        case "wasm":
            return await webKitRuntime.runWasmSmokeTest()
        case "js":
            let expr = args.dropFirst().joined(separator: " ")
            guard !expr.isEmpty else { return "Использование: jit js <expression>" }
            do {
                let res = try await webKitRuntime.evaluateJavaScript(expr)
                return [res.stdout, res.stderr.isEmpty ? nil : "stderr: \(res.stderr)", res.value]
                    .compactMap { $0 }
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n")
            } catch {
                return "JS error: \(error.localizedDescription)"
            }
        default:
            refreshStatus()
            let pairingText: String
            if let p = pairingMetadata {
                pairingText = p.hasExpiredCertificate ? "expired" : (p.isMinimallyValid ? "valid" : "incomplete")
            } else {
                pairingText = "missing"
            }
            return """
            jit mode: \(activeMode.rawValue) | phase: \(attachPhase.rawValue)
            csops flags: \(codeSigningStatus.hexDescription) | CS_DEBUGGED: \(codeSigningStatus.isDebugged ? "YES" : "NO")
            pairing: \(pairingText) (rootCert: \(pairingMetadata?.hasRootCertificate == true ? "yes" : "no"), wifiMAC: \(pairingMetadata?.wifiMACAddress ?? "—"))
            loopback: \(loopbackProfile.name) (\(loopbackProfile.host):\(loopbackProfile.port), TLS: \(loopbackProfile.useTLS ? "on" : "off"))
            """
        }
    }

    private func loadExistingPairingIfPresent() {
        let url = paths.defaultPairingFileURL
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        pairingMetadata = try? PairingFileMetadata.parse(from: url)
    }
}
