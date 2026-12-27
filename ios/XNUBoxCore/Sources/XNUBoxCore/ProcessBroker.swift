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
    public let maxHeapMB: Int?
    public let javaProfile: String?
}

public struct SubprocessWorkerResponse: Codable, Sendable {
    public let stdout: String
    public let stderr: String
    public let exitCode: Int32
    public let note: String?
}

/// Абстракция транспорта до `XNUBoxWorker` (`NSExtension` Subprocess Pool).
/// На iOS публичный host-side запуск зависит от конфигурации `ExtensionKit` / entitlements.
public protocol SubprocessWorkerClient: Sendable {
    var transportDescription: String { get }
    func execute(_ request: SubprocessWorkerRequest) async -> SubprocessWorkerResponse
}

public struct DefaultWorkerPoolClient: SubprocessWorkerClient {
    public let transportDescription = "XNUBoxWorker App Extension (io.xnubox.terminal.worker)"

    public init() {}

    public func execute(_ request: SubprocessWorkerRequest) async -> SubprocessWorkerResponse {
        // TODO: Подключить ExtensionKit / App Group XPC канал до XNUBoxWorker.appex
        // (требует согласованного App Group entitlement при переподписи IPA).
        let profileNote = request.javaProfile.map { " | Java: \($0)" } ?? ""
        let heapNote = request.maxHeapMB.map { " | -Xmx\($0)m" } ?? ""
        return SubprocessWorkerResponse(
            stdout: "",
            stderr: "[Tier 2 Worker #\(request.pid)] Изолированный воркер готов принять «\(request.command) \(request.args.joined(separator: " "))»\(profileNote)\(heapNote).\nIPC-канал к XNUBoxWorker.appex и бинарник «\(request.command)» ещё не подключены (см. TODO в DefaultWorkerPoolClient).",
            exitCode: 127,
            note: "Host process XNUBox защищён от OOM/крашей."
        )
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

/// Гибридный планировщик `fork`/`vfork`/`execve`/`posix_spawn`:
/// - Tier 1: легковесные команды внутри `pthread` (`sigsetjmp`/`siglongjmp`, виртуальный PID/cwd).
/// - Tier 2: тяжёлые или опасные по OOM/крашам (`python`, `java`, `javac`, `git`, `clang`, `ffmpeg`, `ssh`, `iso`, `&`) -> `NSExtension Subprocess Pool`.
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
        self.workerClient = workerClient ?? DefaultWorkerPoolClient()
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
        let record = ProcessRecord(
            id: UUID(),
            pid: pid,
            commandLine: commandLine,
            tier: .tier1Pthread,
            startedAt: Date(),
            state: .running,
            exitCode: nil,
            lastOutput: ""
        )
        processes.insert(record, at: 0)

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
        maxHeapMB: Int? = nil,
        javaProfile: String? = nil
    ) async -> (pid: Int32, response: SubprocessWorkerResponse) {
        let pid = allocatePID()
        let cmdLine = ([command] + args).joined(separator: " ")
        let record = ProcessRecord(
            id: UUID(),
            pid: pid,
            commandLine: cmdLine,
            tier: .tier2Extension,
            startedAt: Date(),
            state: .running,
            exitCode: nil,
            lastOutput: "Запуск в \(workerClient.transportDescription)…"
        )
        processes.insert(record, at: 0)

        let request = SubprocessWorkerRequest(
            pid: pid,
            command: command,
            args: args,
            cwd: cwd,
            env: env,
            maxHeapMB: maxHeapMB,
            javaProfile: javaProfile
        )
        let client = workerClient
        let response = await client.execute(request)

        let combined = [response.stdout, response.stderr].filter { !$0.isEmpty }.joined(separator: "\n")
        updateProcess(
            pid: pid,
            state: response.exitCode == 0 ? .exited : .failed,
            exitCode: response.exitCode,
            output: combined
        )
        return (pid, response)
    }

    public func kill(pid: Int32) {
        activeTasks[pid]?.cancel()
        activeTasks.removeValue(forKey: pid)
        if let idx = processes.firstIndex(where: { $0.pid == pid }) {
            processes[idx].state = .killed
            processes[idx].exitCode = -9
            processes[idx].lastOutput += "\n[SIGKILL отправлен хостом]"
        }
    }

    public func pauseNonCriticalWorkers(all: Bool) {
        for idx in processes.indices where processes[idx].state == .running {
            if all || processes[idx].tier == .tier1Pthread {
                processes[idx].state = .killed
                processes[idx].exitCode = -15
                processes[idx].lastOutput += "\n[Остановлено Jetsam guard]"
            }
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
        lock.lock()
        defer { lock.unlock() }
        return text
    }
    func set(_ newValue: String) {
        lock.lock()
        text = newValue
        lock.unlock()
    }
}
