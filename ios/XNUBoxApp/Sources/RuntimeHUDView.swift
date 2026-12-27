import SwiftUI
import UniformTypeIdentifiers
import XNUBoxBackground
import XNUBoxCore

struct RuntimeHUDView: View {
    @ObservedObject var workspace: RuntimeWorkspace
    @ObservedObject var jit: EmbeddedJITManager
    @ObservedObject var java: JavaRuntimeManager
    @ObservedObject var broker: ProcessBroker
    @ObservedObject var vault: SigningVault

    @State private var showPairingImporter = false
    @State private var showP12Importer = false
    @State private var showProvisionImporter = false
    @State private var p12Password = ""
    @State private var pendingP12URL: URL?
    @State private var showP12PasswordAlert = false
    @State private var feedbackMessage: String?
    @State private var wasmOutput: String?

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                jitSection
                javaSection
                workersSection
                certVaultSection
                daemonSection
            }
            .padding(12)
        }
        .background(XNUTheme.obsidian.ignoresSafeArea())
        .fileImporter(
            isPresented: $showPairingImporter,
            allowedContentTypes: [.data, .propertyList, .xml],
            allowsMultipleSelection: false
        ) { result in
            if case let .success(urls) = result, let url = urls.first {
                do {
                    try jit.importPairingFile(from: url)
                    feedbackMessage = "Pairing-файл импортирован."
                } catch {
                    feedbackMessage = error.localizedDescription
                }
            }
        }
        .fileImporter(
            isPresented: $showP12Importer,
            allowedContentTypes: [.pkcs12, .data],
            allowsMultipleSelection: false
        ) { result in
            if case let .success(urls) = result, let url = urls.first {
                pendingP12URL = url
                p12Password = ""
                showP12PasswordAlert = true
            }
        }
        .fileImporter(
            isPresented: $showProvisionImporter,
            allowedContentTypes: [.data],
            allowsMultipleSelection: false
        ) { result in
            if case let .success(urls) = result, let url = urls.first {
                do {
                    try vault.importProvisioningProfile(from: url)
                    feedbackMessage = "Provisioning profile импортирован."
                } catch {
                    feedbackMessage = error.localizedDescription
                }
            }
        }
        .alert("Пароль от .p12", isPresented: $showP12PasswordAlert) {
            SecureField("Пароль", text: $p12Password)
            Button("Импорт") {
                guard let url = pendingP12URL else { return }
                do {
                    try vault.importP12(from: url, password: p12Password)
                    feedbackMessage = "Сертификат сохранён в Keychain."
                } catch {
                    feedbackMessage = error.localizedDescription
                }
            }
            Button("Отмена", role: .cancel) {}
        }
    }

    private var jitSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Встроенный JIT")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(XNUTheme.textPrimary)
                Spacer()
                StatusChip(
                    label: "csops",
                    value: jit.codeSigningStatus.isDebugged ? "CS_DEBUGGED" : jit.codeSigningStatus.hexDescription,
                    tint: jit.codeSigningStatus.isDebugged ? XNUTheme.mint : XNUTheme.amber
                )
            }

            Text("Режим: \(jit.activeMode.rawValue)")
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(XNUTheme.cyan)

            Text("Профиль: \(jit.loopbackProfile.name) (\(jit.loopbackProfile.host):\(jit.loopbackProfile.port)). LocalDevVPN удалён из App Store — используйте sing-box MT Loopback. Для iOS 26/27 TXM приватные ID вынесены в конфиг (TODO).")
                .font(.system(size: 11))
                .foregroundStyle(XNUTheme.textMuted)

            HStack {
                Text("Pairing:")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(XNUTheme.textMuted)
                Text(jit.pairingMetadata?.isMinimallyValid == true ? "OK (\(jit.pairingMetadata?.hostID?.prefix(8) ?? "—")…)" : "не импортирован")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(jit.pairingMetadata?.isMinimallyValid == true ? XNUTheme.mint : XNUTheme.amber)
            }

            if let err = jit.lastAttachError {
                Text(err)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(XNUTheme.coral)
            }

            if let probe = jit.lastProbeResult {
                Text(probe.summary)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(probe.succeeded ? XNUTheme.mint : XNUTheme.amber)
            }

            if let wasmOutput {
                Text(wasmOutput)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(XNUTheme.mint)
            }

            if let feedbackMessage {
                Text(feedbackMessage)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(XNUTheme.cyan)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Button("Импорт .mobiledevicepairing") {
                        showPairingImporter = true
                    }
                    .buttonStyle(.bordered)
                    .tint(XNUTheme.cyan)

                    Button(jit.isAttaching ? "Attach…" : "Built-in Attach") {
                        Task { await jit.attemptBuiltInAttach() }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(XNUTheme.cyan)
                    .disabled(jit.isAttaching)

                    Button("Probe MAP_JIT") {
                        jit.runMAPJITProbe()
                    }
                    .buttonStyle(.bordered)
                    .tint(XNUTheme.amber)

                    Button("WKWebView Wasm") {
                        Task {
                            wasmOutput = await jit.webKitRuntime.runWasmSmokeTest()
                        }
                    }
                    .buttonStyle(.bordered)
                    .tint(XNUTheme.mint)
                }
            }
        }
        .padding(12)
        .xnuGlass(border: jit.codeSigningStatus.isDebugged ? XNUTheme.mint.opacity(0.35) : XNUTheme.amber.opacity(0.25))
    }

    private var javaSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Java Runtime (JVM)")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(XNUTheme.textPrimary)
                Spacer()
                StatusChip(
                    label: "JVM",
                    value: java.activeProfile.usesNativeJIT ? "HotSpot JIT" : "Zero Int",
                    tint: java.activeProfile.usesNativeJIT ? XNUTheme.mint : XNUTheme.cyan
                )
            }

            Text(java.formatStatusReport())
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(XNUTheme.textPrimary.opacity(0.88))

            HStack(spacing: 8) {
                Button("Обновить статус") {
                    java.refreshProfileAndJDK()
                }
                .buttonStyle(.bordered)
                .tint(XNUTheme.cyan)

                Button("Тест java -version") {
                    workspace.activeSection = .terminal
                    Task { await workspace.executeCommand("java -version") }
                }
                .buttonStyle(.borderedProminent)
                .tint(XNUTheme.cyan)
            }
        }
        .padding(12)
        .xnuGlass()
    }

    private var workersSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Живые воркеры (ProcessBroker)")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(XNUTheme.textPrimary)
                Spacer()
                Text("\(broker.runningProcesses.count) run / \(broker.processes.count) total")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(XNUTheme.textMuted)
            }

            if broker.processes.isEmpty {
                Text("Очередь пуста. Тяжёлые команды (java, python, git, clang, ffmpeg, ssh, &) уйдут в Tier 2 (NSExtension).")
                    .font(.system(size: 11))
                    .foregroundStyle(XNUTheme.textMuted)
            } else {
                ForEach(broker.processes.prefix(8)) { proc in
                    HStack(alignment: .center, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("PID \(proc.pid) · \(proc.commandLine)")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(XNUTheme.textPrimary)
                                .lineLimit(1)
                            Text("\(proc.tier.rawValue) · \(proc.state.rawValue)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(proc.state == .running ? XNUTheme.mint : XNUTheme.textMuted)
                        }
                        Spacer()
                        if proc.state == .running {
                            Button("Kill") {
                                broker.kill(pid: proc.pid)
                            }
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .buttonStyle(.bordered)
                            .tint(XNUTheme.coral)
                        }
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(XNUTheme.surfaceElevated.opacity(0.6)))
                }
            }
        }
        .padding(12)
        .xnuGlass()
    }

    private var certVaultSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Signing Vault (.p12 + .mobileprovision)")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(XNUTheme.textPrimary)
                Spacer()
                StatusChip(
                    label: "CERT",
                    value: vault.hasCertificate ? "Ready" : "Ad-hoc",
                    tint: vault.hasCertificate ? XNUTheme.mint : XNUTheme.amber
                )
            }

            Text("Сертификат: \(vault.certificateInfo?.commonName ?? "не загружен")")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(XNUTheme.textPrimary.opacity(0.88))
            Text("Профиль: \(vault.provisioningInfo?.name ?? "не загружен") | Хэш-кеш: \(vault.cachedEntries.count) шт.")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(XNUTheme.textMuted)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Button("Импорт .p12") { showP12Importer = true }
                        .buttonStyle(.bordered)
                        .tint(XNUTheme.cyan)
                    Button("Импорт .mobileprovision") { showProvisionImporter = true }
                        .buttonStyle(.bordered)
                        .tint(XNUTheme.cyan)
                    Button("Очистить кеш") { vault.clearCache() }
                        .buttonStyle(.bordered)
                        .tint(XNUTheme.coral)
                }
            }
        }
        .padding(12)
        .xnuGlass()
    }

    private var daemonSection: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("BackgroundDaemonManager")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(XNUTheme.textPrimary)
                Text(workspace.daemon.headerBadgeText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(XNUTheme.mint)
            }
            Spacer()
            Button("Открыть") {
                workspace.activeSection = .daemon
            }
            .buttonStyle(.bordered)
            .tint(XNUTheme.mint)
        }
        .padding(12)
        .xnuGlass()
    }
}
