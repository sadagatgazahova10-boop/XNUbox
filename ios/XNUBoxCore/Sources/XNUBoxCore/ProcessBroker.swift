import CXNUBoxShim
import Darwin
import Foundation

public enum ProcessTier: String, Sendable {
    case tier1Pthread = "Tier 1 · pthread"
    case tier2Extension = "Tier 2 · NSExtension"
    case webKitJIT = "WebKit · JS/Wasm"
}

public enum ProcessState: String, Sendable {
    case running = "running"
    case exited = "exited"
    case killed = "killed"
    case crashed = "crashed"
    case failed = "failed"
}

public struct ProcessRecord: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let pid: Int32
    public let commandLine: String
    public let tier: ProcessTier
    public let startedAt: Date
    public var state: ProcessState
    public var exitCode: Int32?
    public var lastOutput: String
}

public struct SubprocessWorkerRequest: Codable, Sendable {
    public let pid: Int32
    public let command: String
    public let args: [String]
    public let cwd: String
    public let env: [String: String]
    public let rows: UInt16
    public let cols: UInt16
    public let maxHeapMB: Int?
    public let javaProfile: String?
}

public struct SubprocessWorkerResponse: Codable, Sendable {
    public let stdout: String
    public let stderr: String
    public let exitCode: Int32
    public let terminationSignal: Int32
    public let note: String?
}

public protocol SubprocessWorkerClient: Sendable {
    var transportDescription: String { get }
    func execute(_ request: SubprocessWorkerRequest) async -> SubprocessWorkerResponse
    func sendSignal(pid: Int32, signum: Int32)
    func resize(pid: Int32, rows: UInt16, cols: UInt16)
    func shutdownSockets()
}

/// Двусторонний транспорт к `XNUBoxWorker.appex` поверх App Group + `AF_UNIX` `SOCK_STREAM`
/// с бинарным фреймингом `XNBX`, `SO_NOSIGPIPE`, обработкой `SIGWINCH`/`SIGKILL` и защитой от `0xdead10cc`.
public final class UnixSocketWorkerClient: SubprocessWorkerClient, @unchecked Sendable {
    public let transportDescription: String
    private let channel = UnixSocketChannel(label: "io.xnubox.host.worker-ipc")
    private let socketURL: URL
    private let usingAppGroup: Bool
    private let lock = NSLock()
    private var listening = false

    public init(appGroupIdentifier: String? = nil) {
        let resolved = UnixSocketChannel.resolveSocketURL(appGroupIdentifier: appGroupIdentifier)
        self.socketURL = resolved.url
        self.usingAppGroup = resolved.usingAppGroup
        self.transportDescription = resolved.usingAppGroup
            ? "AF_UNIX (App Group: \(resolved.url.lastPathComponent))"
            : "AF_UNIX (tmp fallback — App Group не подключён)"
    }

    public func ensureListening() throws {
        lock.lock()
        let already = listening
        lock.unlock()
        guard !already else { return }
        try channel.startListening(at: socketURL.path)
        lock.lock()
        listening = true
        lock.unlock()
    }

    public func execute(_ request: SubprocessWorkerRequest) async -> SubprocessWorkerResponse {
        do {
            try ensureListening()
        } catch {
            return SubprocessWorkerResponse(
                stdout: "",
                stderr: "Не удалось поднять AF_UNIX IPC сервер: \(error.localizedDescription)",
                exitCode: -1,
                terminationSignal: 0,
                note: "Проверьте App Group entitlement (group.<bundleID>)."
            )
        }

        guard channel.isConnected else {
            let groupNote = usingAppGroup
                ? "App Group сокет слушает: \(socketURL.path)"
                : "ВНИМАНИЕ: App Group entitlement не обнаружен при переподписи — сокет в tmp (\(socketURL.path))."
            let javaHint = request.javaProfile.map { " | JVM: \($0)" } ?? ""
            let heapHint = request.maxHeapMB.map { " | -Xmx\($0)m" } ?? ""
            return SubprocessWorkerResponse(
                stdout: "",
                stderr: "[Tier 2 IPC #\(request.pid)] Канал готов к «\(request.command) \(request.args.joined(separator: " "))»\(javaHint)\(heapHint).\nПир XNUBoxWorker.appex сейчас не подключён к сокету (хост XNUBox полностью изолирован от крашей/OOM).",
                exitCode: 127,
                terminationSignal: 0,
                note: groupNote
            )
        }

        return await withCheckedContinuation { continuation in
            let state = PendingWorkerCall()
            channel.onFrame = { frame in
                switch frame.type {
                case .stdoutData:
                    if let payload = try? frame.decodeJSON(WorkerDataPayload.self), payload.pid == request.pid {
                        state.appendStdout(String(decoding: payload.data, as: UTF8.self))
                    }
                case .stderrData:
                    if let payload = try? frame.decodeJSON(WorkerDataPayload.self), payload.pid == request.pid {
                        state.appendStderr(String(decoding: payload.data, as: UTF8.self))
                    }
                case .exit:
                    if let payload = try? frame.decodeJSON(WorkerExitPayload.self), payload.pid == request.pid, state.finish() {
                        continuation.resume(returning: SubprocessWorkerResponse(
                            stdout: state.stdout,
                            stderr: state.stderr,
                            exitCode: payload.exitCode,
                            terminationSignal: payload.terminationSignal,
                            note: nil
                        ))
                    }
                case .heartbeat, .spawn, .stdinData, .resize, .signal:
                    break
                }
            }
            channel.onDisconnect = { err in
                if state.finish() {
                    continuation.resume(returning: SubprocessWorkerResponse(
                        stdout: state.stdout,
                        stderr: state.stderr + "\n[\(err.localizedDescription)]",
                        exitCode: -1,
                        terminationSignal: SIGSEGV,
                        note: "Сокет закрыт при сбое/OOM воркера — хост XNUBox выжил и очистил FD."
                    ))
                }
            }

            let spawn = WorkerSpawnPayload(
                pid: request.pid,
                command: request.command,
                args: request.args,
                env: request.env,
                cwd: request.cwd,
                rows: request.rows,
                cols: request.cols,
                maxHeapMB: request.maxHeapMB,
                javaProfile: request.javaProfile
            )
            do {
                try channel.sendJSON(.spawn, spawn)
            } catch {
                if state.finish() {
                    continuation.resume(returning: SubprocessWorkerResponse(
                        stdout: "",
                        stderr: "Ошибка отправки spawn-фрейма: \(error.localizedDescription)",
                        exitCode: -1,
                        terminationSignal: 0,
                        note: nil
                    ))
                }
            }
        }
    }

    public func sendSignal(pid: Int32, signum: Int32) {
        try? channel.sendJSON(.signal, WorkerSignalPayload(pid: pid, signum: signum))
    }

    public func resize(pid: Int32, rows: UInt16, cols: UInt16) {
        try? channel.sendJSON(.resize, WorkerResizePayload(pid: pid, rows: rows, cols: cols))
    }

    public func shutdownSockets() {
        channel.closeAll()
        lock.lock()
        listening = false
        lock.unlock()
    }
}

private final class PendingWorkerCall: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var outBuf = ""
    private var errBuf = ""

    var stdout: String {
        lock.lock(); defer { lock.unlock() }; return outBuf
    }
    var stderr: String {
        lock.lock(); defer { lock.unlock() }; return errBuf
    }
    func appendStdout(_ s: String) {
        lock.lock(); outBuf += s; lock.unlock()
    }
    func appendStderr(_ s: String) {
        lock.lock(); errBuf += s; lock.unlock()
    }
    func finish() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

/// Исполнитель пропатченных `MH_DYLIB` через `dlopen()` со спуфингом `environ`.
public enum DyldExecutor {
    private static let envLock = NSLock()

    public static func loadAndInvoke(
        dylibURL: URL,
        symbol: String = "main",
        envOverrides: [String: String] = [:]
    ) -> Result<Int32, Error> {
        envLock.lock()
        var previous: [String: String?] = [:]
        for (k, v) in envOverrides {
            if let existing = getenv(k) {
                previous[k] = String(cString: existing)
            } else {
                previous[k] = nil
            }
            setenv(k, v, 1)
        }
        defer {
            for (k, oldVal) in previous {
                if let oldVal {
                    setenv(k, oldVal, 1)
                } else {
                    unsetenv(k)
                }
            }
            envLock.unlock()
        }

        guard let handle = dlopen(dylibURL.path, RTLD_NOW | RTLD_LOCAL) else {
            let msg = dlerror().map { String(cString: $0) } ?? "unknown dlopen error"
            return .failure(NSError(domain: "io.xnubox.dyld", code: 1, userInfo: [NSLocalizedDescriptionKey: msg]))
        }
        defer { dlclose(handle) }

        guard let sym = dlsym(handle, symbol) else {
            return .failure(NSError(domain: "io.xnubox.dyld", code: 2, userInfo: [NSLocalizedDescriptionKey: "Символ «\(symbol)» не найден в \(dylibURL.lastPathComponent)"]))
        }

        typealias EntryFn = @convention(c) (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32
        let entry = unsafeBitCast(sym, to: EntryFn.self)
        let rc = entry(0, nil)
        return .success(rc)
    }
}

private final class Tier1CallbackBox: @unchecked Sendable {
    let closure: () -> Int32
    init(_ closure: @escaping () -> Int32) {
        self.closure = closure
    }
}

private func tier1Trampoline(_ ctx: UnsafeMutableRawPointer?) -> Int32 {
    guard let ctx else { return 0 }
    let box = Unmanaged<Tier1CallbackBox>.fromOpaque(ctx).takeUnretainedValue()
    return box.closure()
}

@MainActor
public final class ProcessBroker: ObservableObject {
    public static let tier2Commands: Set<String> = [
        "python", "python3", "java", "javac", "git", "clang", "gcc", "cc",
        "ffmpeg", "ssh", "mosh", "iso", "node", "rustc", "cargo"
    ]

    @Published public private(set) var processes: [ProcessRecord] = []
    private var nextVirtualPID: Int32 = 1001
    private var activeTasks: [Int32: Task<Void, Never>] = [:]
    private let workerClient: any SubprocessWorkerClient

    public init(workerClient: (any SubprocessWorkerClient)? = nil) {
        self.workerClient = workerClient ?? UnixSocketWorkerClient()
    }

    public func classifyTier(command: String, args: [String], backgrounded: Bool) -> ProcessTier {
        if backgrounded { return .tier2Extension }
        let base = URL(fileURLWithPath: command).lastPathComponent.lowercased()
        if Self.tier2Commands.contains(base) {
            return .tier2Extension
        }
        return .tier1Pthread
    }

    public func runTier1(
        commandLine: String,
        cwd: String,
        operation: @escaping @Sendable () -> (output: String, exitCode: Int32)
    ) async -> (pid: Int32, output: String, exitCode: Int32) {
        let pid = allocatePID()
        processes.insert(ProcessRecord(
            id: UUID(),
            pid: pid,
            commandLine: commandLine,
            tier: .tier1Pthread,
            startedAt: Date(),
            state: .running,
            exitCode: nil,
            lastOutput: ""
        ), at: 0)

        let outcome = await Task.detached(priority: .userInitiated) { () -> (String, Int32) in
            let outputBox = Tier1OutputBox()
            let cbBox = Tier1CallbackBox {
                let res = operation()
                outputBox.set(res.output)
                return res.exitCode
            }
            let retained = Unmanaged.passRetained(cbBox)
            defer { retained.release() }

            var result = xnubox_tier1_result(exit_code: 0, exited_via_shim: 0, caught_signal: 0)
            cwd.withCString { cwdPtr in
                var req = xnubox_tier1_request(
                    virtual_pid: pid,
                    cwd: cwdPtr,
                    entry: tier1Trampoline,
                    context: retained.toOpaque()
                )
                _ = xnubox_tier1_run(&req, &result)
            }
            return (outputBox.value, result.exit_code)
        }.value

        updateProcess(pid: pid, state: outcome.1 == 0 ? .exited : .failed, exitCode: outcome.1, output: outcome.0)
        return (pid, outcome.0, outcome.1)
    }

    public func runTier2(
        command: String,
        args: [String],
        cwd: String,
        env: [String: String],
        rows: UInt16 = 40,
        cols: UInt16 = 120,
        maxHeapMB: Int? = nil,
        javaProfile: String? = nil
    ) async -> (pid: Int32, response: SubprocessWorkerResponse) {
        let pid = allocatePID()
        let cmdLine = ([command] + args).joined(separator: " ")
        processes.insert(ProcessRecord(
            id: UUID(),
            pid: pid,
            commandLine: cmdLine,
            tier: .tier2Extension,
            startedAt: Date(),
            state: .running,
            exitCode: nil,
            lastOutput: "Запуск через \(workerClient.transportDescription)…"
        ), at: 0)

        let request = SubprocessWorkerRequest(
            pid: pid,
            command: command,
            args: args,
            cwd: cwd,
            env: env,
            rows: rows,
            cols: cols,
            maxHeapMB: maxHeapMB,
            javaProfile: javaProfile
        )
        let client = workerClient
        let response = await client.execute(request)

        let combined = [response.stdout, response.stderr].filter { !$0.isEmpty }.joined(separator: "\n")
        let finalState: ProcessState
        if response.terminationSignal != 0 {
            finalState = .crashed
        } else {
            finalState = response.exitCode == 0 ? .exited : .failed
        }
        updateProcess(pid: pid, state: finalState, exitCode: response.exitCode, output: combined)
        return (pid, response)
    }

    public func kill(pid: Int32) {
        workerClient.sendSignal(pid: pid, signum: SIGKILL)
        activeTasks[pid]?.cancel()
        activeTasks.removeValue(forKey: pid)
        if let idx = processes.firstIndex(where: { $0.pid == pid }) {
            processes[idx].state = .killed
            processes[idx].exitCode = -9
            processes[idx].lastOutput += "\n[SIGKILL отправлен по AF_UNIX IPC]"
        }
    }

    public func resizeTTY(pid: Int32, rows: UInt16, cols: UInt16) {
        workerClient.resize(pid: pid, rows: rows, cols: cols)
    }

    public func shutdownIPCForBackgroundSuspension() {
        workerClient.shutdownSockets()
    }

    public func pauseNonCriticalWorkers(all: Bool) {
        for idx in processes.indices where processes[idx].state == .running {
            if all || processes[idx].tier == .tier1Pthread {
                workerClient.sendSignal(pid: processes[idx].pid, signum: SIGTERM)
                processes[idx].state = .killed
                processes[idx].exitCode = -15
                processes[idx].lastOutput += "\n[Остановлено Jetsam guard]"
            }
        }
        if all {
            workerClient.shutdownSockets()
        }
    }

    public var runningProcesses: [ProcessRecord] {
        processes.filter { $0.state == .running }
    }

    private func allocatePID() -> Int32 {
        defer { nextVirtualPID += 1 }
        return nextVirtualPID
    }

    private func updateProcess(pid: Int32, state: ProcessState, exitCode: Int32, output: String) {
        guard let idx = processes.firstIndex(where: { $0.pid == pid }) else { return }
        if processes[idx].state == .killed { return }
        processes[idx].state = state
        processes[idx].exitCode = exitCode
        processes[idx].lastOutput = String(output.prefix(4000))
    }
}

private final class Tier1OutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""
    var value: String {
        lock.lock(); defer { lock.unlock() }; return text
    }
    func set(_ newValue: String) {
        lock.lock(); text = newValue; lock.unlock()
    }
}
