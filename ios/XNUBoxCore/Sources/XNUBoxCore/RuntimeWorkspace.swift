import Foundation
import XNUBoxBackground

public enum WorkbenchSection: String, CaseIterable, Identifiable, Sendable {
    case terminal = "Terminal"
    case packages = "Packages"
    case system = "System"

    public var id: String { rawValue }
}

/// Корневой координатор всего XNUBox: объединяет встроенный JIT, JVM, Mach-O/SigningVault,
/// ProcessBroker, `pkg`, Live Preview, логирование и `BackgroundDaemonManager`.
@MainActor
public final class RuntimeWorkspace: ObservableObject {
    public static let shared = RuntimeWorkspace()

    public let paths: RuntimePaths
    public let logger: XNUBoxLogger
    public let daemon: BackgroundDaemonManager
    public let jit: EmbeddedJITManager
    public let java: JavaRuntimeManager
    public let signingVault: SigningVault
    public let packages: PackageManager
    public let broker: ProcessBroker

    @Published public var activeSection: WorkbenchSection = .terminal
    @Published public var displayMode: TerminalDisplayMode = .blocks
    @Published public var tabs: [TerminalTab] = []
    @Published public var activeTabID: UUID
    @Published public var previewPort: Int = 8000
    @Published public var showPreviewSheet: Bool = false
    @Published public var showFilesSheet: Bool = false
    @Published public var isExecuting: Bool = false

    public var activeTab: TerminalTab {
        if let found = tabs.first(where: { $0.id == activeTabID }) {
            return found
        }
        if let first = tabs.first {
            return first
        }
        return TerminalTab(title: "xnush · 1", cwd: paths.home.path)
    }

    public init(
        paths: RuntimePaths? = nil,
        daemon: BackgroundDaemonManager? = nil
    ) {
        let resolvedPaths = paths ?? RuntimePaths()
        try? resolvedPaths.ensureDirectories()

        let resolvedDaemon = daemon ?? BackgroundDaemonManager.shared
        let resolvedJIT = EmbeddedJITManager(paths: resolvedPaths)
        let resolvedJava = JavaRuntimeManager(paths: resolvedPaths, jitManager: resolvedJIT)
        let resolvedVault = SigningVault(paths: resolvedPaths)
        let resolvedPackages = PackageManager(
            paths: resolvedPaths,
            signingVault: resolvedVault,
            backgroundDownloads: resolvedDaemon.downloads
        )
        let resolvedBroker = ProcessBroker()

        self.paths = resolvedPaths
        self.logger = XNUBoxLogger.shared
        self.daemon = resolvedDaemon
        self.jit = resolvedJIT
        self.java = resolvedJava
        self.signingVault = resolvedVault
        self.packages = resolvedPackages
        self.broker = resolvedBroker

        let firstTab = TerminalTab(
            title: "xnush · 1",
            cwd: resolvedPaths.home.path,
            blocks: [
                CommandBlock(
                    command: "help",
                    cwd: resolvedPaths.home.path,
                    tierBadge: "XNUBox",
                    output: Self.welcomeBanner(jit: resolvedJIT, java: resolvedJava)
                )
            ],
            ttyLines: [
                "XNUBox Native Workbench (Swift 6 / ARM64 / iOS 17–27)",
                "Введите `help`, `jit status`, `java -version`, `pkg update`, `ps` или `daemon status`."
            ]
        )
        self.tabs = [firstTab]
        self.activeTabID = firstTab.id

        wireKillProtectionHooks()
    }

    public func wireKillProtectionHooks() {
        jit.webKitRuntime.onStdout = { [weak self] text in
            self?.updateActiveTab { $0.ttyLines.append("[js] \(text)") }
            self?.daemon.pipController.appendStdoutLine("[js] \(text)")
        }
        jit.webKitRuntime.onStderr = { [weak self] text in
            self?.updateActiveTab { $0.ttyLines.append("[js err] \(text)") }
            self?.daemon.pipController.appendStdoutLine("[js err] \(text)")
        }
        java.onProgressText = { [weak self] text in
            self?.daemon.pipController.appendStdoutLine(text)
        }
        daemon.killGuard.onCollectTabsForSnapshot = { [weak self] in
            self?.tabs.map { $0.toSnapshot() } ?? []
        }
        daemon.killGuard.onPauseNonCriticalWorkers = { [weak self] all in
            self?.broker.pauseNonCriticalWorkers(all: all)
            if all {
                self?.broker.shutdownIPCForBackgroundSuspension()
            }
        }
        daemon.killGuard.onOffloadOldScrollbackToDisk = { [weak self] aggressive in
            guard let self else { return }
            let keepCount = aggressive ? 20 : 60
            for idx in self.tabs.indices {
                if self.tabs[idx].blocks.count > keepCount {
                    self.tabs[idx].blocks = Array(self.tabs[idx].blocks.suffix(keepCount))
                }
                if self.tabs[idx].ttyLines.count > keepCount * 4 {
                    self.tabs[idx].ttyLines = Array(self.tabs[idx].ttyLines.suffix(keepCount * 4))
                }
            }
        }
    }

    public func addTab() {
        let num = tabs.count + 1
        let tab = TerminalTab(title: "xnush · \(num)", cwd: paths.home.path)
        tabs.append(tab)
        activeTabID = tab.id
    }

    public func closeTab(id: UUID) {
        guard tabs.count > 1 else { return }
        tabs.removeAll { $0.id == id }
        if activeTabID == id, let first = tabs.first {
            activeTabID = first.id
        }
    }

    public func executeCommand(_ rawInput: String) async {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let start = Date()
        isExecuting = true
        defer { isExecuting = false }

        appendHistory(trimmed)

        let backgrounded = trimmed.hasSuffix("&")
        let cleanLine = backgrounded ? trimmed.dropLast().trimmingCharacters(in: .whitespaces) : trimmed
        let parts = cleanLine.split(separator: " ").map(String.init)
        guard let cmd = parts.first?.lowercased() else { return }
        let args = Array(parts.dropFirst())

        let currentCWD = activeTab.cwd
        let currentEnv = activeTab.env
        var output = ""
        var exitCode: Int32 = 0
        var tierBadge = "Tier 1"

        switch cmd {
        case "help":
            output = """
            Команды XNUBox:
              jit status | attach | probe | wasm
              java <args...> | javac <args...> | java-status
              pkg update | list | search <q> | install <name>
              daemon on | off | status | lease add/drop <label>
              pip on | off
              cert status
              ps | kill <pid>
              preview <port>
              uname -a | pwd | ls | cd <dir> | env | echo <text> | clear
            Тяжёлые команды (python, java, javac, git, clang, ffmpeg, ssh, mosh, iso, &) идут в Tier 2 (NSExtension).
            """

        case "clear":
            updateActiveTab { tab in
                tab.blocks.removeAll()
                tab.ttyLines.removeAll()
            }
            return

        case "pwd":
            output = currentCWD

        case "echo":
            output = args.joined(separator: " ")

        case "env":
            output = currentEnv.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }.joined(separator: "\n")

        case "uname":
            output = "XNUBox iOS arm64 · \(ProcessInfo.processInfo.operatingSystemVersionString) · \(jit.activeMode.rawValue)"

        case "cd":
            let target = args.first ?? paths.home.path
            let resolved = target.hasPrefix("/")
                ? URL(fileURLWithPath: target).standardizedFileURL.path
                : URL(fileURLWithPath: currentCWD).appendingPathComponent(target).standardizedFileURL.path
            if FileManager.default.fileExists(atPath: resolved) {
                updateActiveTab { $0.cwd = resolved }
                output = resolved
            } else {
                output = "cd: каталог не найден: \(resolved)"
                exitCode = 1
            }

        case "ls":
            let target = args.first ?? currentCWD
            let items = (try? FileManager.default.contentsOfDirectory(atPath: target))?.sorted() ?? []
            output = items.isEmpty ? "(пусто)" : items.joined(separator: "  ")

        case "jit":
            tierBadge = "JIT"
            output = await jit.handleCLICommand(args)

        case "java-status":
            tierBadge = "JVM"
            output = java.formatStatusReport()

        case "java", "javac":
            tierBadge = "Tier 2 · JVM"
            let spec = java.buildInvocation(tool: cmd, userArgs: args)
            let launched = await broker.runTier2(
                command: cmd,
                args: spec.arguments,
                cwd: currentCWD,
                env: currentEnv.merging(["JAVA_HOME": spec.javaHome.path]) { _, new in new },
                maxHeapMB: spec.maxHeapMB,
                javaProfile: spec.profile.rawValue
            )
            exitCode = launched.response.exitCode
            let header = "Профиль: \(spec.profile.rawValue)\nКоманда: \(spec.commandLinePreview)\nJDK установлен: \(spec.jdkInstalled ? "ДА" : "НЕТ")"
            let body = [launched.response.stdout, launched.response.stderr].filter { !$0.isEmpty }.joined(separator: "\n")
            output = "\(header)\n\(body)"

        case "pkg":
            tierBadge = "pkg"
            output = await packages.handleCLICommand(args)

        case "daemon":
            tierBadge = "Daemon"
            output = daemon.handleCLICommand(args)

        case "pip":
            tierBadge = "PiP"
            let sub = args.first?.lowercased() ?? "on"
            if sub == "off" {
                daemon.pipController.stopPiP()
                output = "PiP Live Terminal остановлен."
            } else {
                daemon.pipController.startPiP()
                output = "PiP Live Terminal запущен."
            }

        case "cert":
            tierBadge = "Vault"
            let certText = signingVault.certificateInfo.map { "\($0.commonName) (Team: \($0.teamID ?? "—"))" } ?? "не импортирован"
            let provText = signingVault.provisioningInfo.map { "\($0.name) (AppID: \($0.appID ?? "—"))" } ?? "не импортирован"
            output = "p12: \(certText)\nmobileprovision: \(provText)\nSign cache entries: \(signingVault.cachedEntries.count)"

        case "ps":
            tierBadge = "Broker"
            if broker.processes.isEmpty {
                output = "Нет зарегистрированных воркеров."
            } else {
                output = broker.processes.prefix(20).map {
                    "PID \($0.pid) [\($0.tier.rawValue)] \($0.state.rawValue) — \($0.commandLine)"
                }.joined(separator: "\n")
            }

        case "kill":
            tierBadge = "Broker"
            if let pidStr = args.first, let pid = Int32(pidStr) {
                broker.kill(pid: pid)
                output = "SIGKILL отправлен PID \(pid)."
            } else {
                output = "Использование: kill <pid>"
                exitCode = 1
            }

        case "preview":
            if let p = args.first, let port = Int(p), (1...65535).contains(port) {
                previewPort = port
            }
            showPreviewSheet = true
            output = "Live Preview: http://127.0.0.1:\(previewPort)"

        case "logs":
            tierBadge = "Logs"
            if args.first?.lowercased() == "clear" {
                logger.clearLog()
                output = "xnubox.log очищен."
            } else {
                output = String(logger.readFullLog().suffix(3000))
            }

        case "ssh", "mosh":
            tierBadge = "Tier 2 · Net"
            let host = args.first ?? "user@host"
            let plan = RemoteShellHelper.buildCommand(host: host, preferMosh: cmd == "mosh")
            let launched = await broker.runTier2(
                command: cmd,
                args: args,
                cwd: currentCWD,
                env: currentEnv
            )
            exitCode = launched.response.exitCode
            output = "План: \(plan.command)\n\(plan.recommendationNote ?? "")\n\(launched.response.stderr)"

        default:
            let tier = broker.classifyTier(command: cmd, args: args, backgrounded: backgrounded)
            tierBadge = tier.rawValue
            if tier == .tier2Extension {
                let launched = await broker.runTier2(
                    command: cmd,
                    args: args,
                    cwd: currentCWD,
                    env: currentEnv
                )
                exitCode = launched.response.exitCode
                output = [launched.response.stdout, launched.response.stderr].filter { !$0.isEmpty }.joined(separator: "\n")
            } else {
                let res = await broker.runTier1(commandLine: trimmed, cwd: currentCWD) {
                    ("Команда «\(cmd)» не найдена в built-in и rootfs/usr/local/bin. Установите пакет через `pkg` или выполните `help`.", 127)
                }
                exitCode = res.exitCode
                output = "[PID \(res.pid)] \(res.output)"
            }
        }

        let elapsed = Int(Date().timeIntervalSince(start) * 1000)
        let block = CommandBlock(
            command: trimmed,
            cwd: currentCWD,
            tierBadge: tierBadge,
            startedAt: start,
            output: output,
            exitCode: exitCode,
            durationMs: elapsed
        )
        updateActiveTab { tab in
            tab.blocks.append(block)
            tab.ttyLines.append("$ \(trimmed)")
            tab.ttyLines.append(contentsOf: output.split(separator: "\n", omittingEmptySubsequences: false).map(String.init))
        }
        daemon.pipController.appendStdoutLine("$ \(trimmed)")
    }

    private func updateActiveTab(_ mutate: (inout TerminalTab) -> Void) {
        guard let idx = tabs.firstIndex(where: { $0.id == activeTabID }) else { return }
        mutate(&tabs[idx])
    }

    private func appendHistory(_ cmd: String) {
        updateActiveTab { tab in
            tab.history.append(cmd)
            if tab.history.count > 200 {
                tab.history.removeFirst(tab.history.count - 200)
            }
        }
    }

    private static func welcomeBanner(jit: EmbeddedJITManager, java: JavaRuntimeManager) -> String {
        let jitState = jit.codeSigningStatus.isDebugged ? "CS_DEBUGGED (Native JIT)" : "JIT-less + WKWebView JS/Wasm"
        return """
        XNUBox Native Workbench · Swift 6 · ARM64
        JIT: \(jitState) [\(jit.codeSigningStatus.hexDescription)]
        JVM: \(java.activeProfile.rawValue) (auto -Xmx\(java.recommendedMaxHeapMB())m)
        Введите `help` для списка команд.
        """
    }
}
