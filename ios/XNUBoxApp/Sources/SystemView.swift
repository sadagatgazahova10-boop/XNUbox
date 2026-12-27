import SwiftUI
import UIKit
import UniformTypeIdentifiers
import XNUBoxBackground
import XNUBoxCore

/// Вкладка `System` — единая точка управления рантаймом, JIT, Java, подписью,
/// фоновым демоном, PiP и логами.
/// Сверху — строго симметричная сетка `2×2` одинаковых карточек,
/// ниже — единый сгруппированный список строк `48pt` с переходами по `NavigationStack`.
struct SystemView: View {
    @ObservedObject var workspace: RuntimeWorkspace
    @ObservedObject var jit: EmbeddedJITManager
    @ObservedObject var java: JavaRuntimeManager
    @ObservedObject var vault: SigningVault
    @ObservedObject var daemon: BackgroundDaemonManager
    @ObservedObject var broker: ProcessBroker
    @ObservedObject var logger: XNUBoxLogger

    private let gridColumns = [
        GridItem(.flexible(), spacing: XNUTheme.blockSpacing),
        GridItem(.flexible(), spacing: XNUTheme.blockSpacing)
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: XNUTheme.blockSpacing) {
                    statusGrid

                    if let lastErr = logger.lastErrorSummary {
                        lastErrorStrip(lastErr)
                    }

                    groupedNavigationList
                }
                .padding(.horizontal, XNUTheme.pagePadding)
                .padding(.vertical, XNUTheme.blockSpacing)
            }
            .background(XNUTheme.black.ignoresSafeArea())
            .navigationTitle("System")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbarBackground(XNUTheme.black, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
        }
        .tint(XNUTheme.white)
    }

    // MARK: - 2x2 Symmetrical Status Grid

    private var statusGrid: some View {
        LazyVGrid(columns: gridColumns, spacing: XNUTheme.blockSpacing) {
            statusCard(
                title: "JIT",
                active: jit.codeSigningStatus.isDebugged,
                detail: jit.codeSigningStatus.isDebugged ? "CS_DEBUGGED" : "JIT-less"
            )
            statusCard(
                title: "JAVA",
                active: java.isJDKInstalled,
                detail: java.installedJDKVersion ?? "Not installed"
            )
            statusCard(
                title: "CERT",
                active: vault.hasCertificate,
                detail: vault.certificateInfo?.teamID ?? (vault.hasCertificate ? "Imported" : "Ad-hoc")
            )
            statusCard(
                title: "DAEMON",
                active: daemon.isAudioLoopActive || daemon.fallbackLocation.isEnabled,
                detail: daemon.isAudioLoopActive ? "Audio Keep-Alive" : "Standby"
            )
        }
    }

    private func statusCard(title: String, active: Bool, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(XNUTheme.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                MonoStatusBadge(active ? .on : .off)
            }

            Text(detail)
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .foregroundStyle(XNUTheme.white)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading)
        .xnuCard()
    }

    // MARK: - Compact Last Error Strip

    private func lastErrorStrip(_ message: String) -> some View {
        HStack(spacing: 8) {
            MonoStatusBadge(.error)
            Text(message)
                .font(.system(size: 11, weight: .regular, design: .monospaced))
                .foregroundStyle(XNUTheme.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Button("Copy") {
                UIPasteboard.general.string = logger.readFullLog()
            }
            .buttonStyle(MonoSecondaryButtonStyle(compact: true))
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .background(XNUTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: XNUTheme.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: XNUTheme.cardRadius, style: .continuous)
                .strokeBorder(XNUTheme.white.opacity(0.28), lineWidth: 0.5)
        )
    }

    // MARK: - Grouped 48pt Row List

    private var groupedNavigationList: some View {
        VStack(spacing: 0) {
            navRow(title: "Runtime & Worker", value: broker.isStandaloneBuild ? "Standalone" : "Worker") {
                RuntimeWorkerDetailView(broker: broker, java: java)
            }
            divider
            navRow(title: "JIT & Pairing", value: jit.codeSigningStatus.isDebugged ? "ON" : "OFF") {
                JITPairingDetailView(jit: jit)
            }
            divider
            navRow(title: "Java Runtime", value: java.installedJDKVersion ?? "None") {
                JavaRuntimeDetailView(java: java)
            }
            divider
            navRow(title: "Signing", value: "\(vault.cachedEntries.count) cached") {
                SigningDetailView(vault: vault)
            }
            divider
            navRow(title: "Background & PiP", value: daemon.isAudioLoopActive ? "ON" : "OFF") {
                BackgroundPiPDetailView(daemon: daemon)
            }
            divider
            navRow(title: "Logs", value: "\(logger.recentEntries.count)") {
                LogsDetailView(logger: logger)
            }
        }
        .xnuCard(padding: 0)
    }

    private func navRow<Destination: View>(
        title: String,
        value: String,
        @ViewBuilder destination: () -> Destination
    ) -> some View {
        NavigationLink(destination: destination) {
            HStack(spacing: 12) {
                Text(title)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(XNUTheme.white)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(value)
                    .font(.system(size: 12, weight: .regular, design: .monospaced))
                    .foregroundStyle(XNUTheme.secondary)
                    .lineLimit(1)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(XNUTheme.muted)
            }
            .padding(.horizontal, XNUTheme.cardPadding)
            .frame(height: XNUTheme.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var divider: some View {
        Rectangle()
            .fill(XNUTheme.hairline)
            .frame(height: 0.5)
            .padding(.leading, XNUTheme.cardPadding)
    }
}

// MARK: - Detail 1: Runtime & Worker

private struct RuntimeWorkerDetailView: View {
    @ObservedObject var broker: ProcessBroker
    @ObservedObject var java: JavaRuntimeManager

    var body: some View {
        ScrollView {
            VStack(spacing: XNUTheme.blockSpacing) {
                VStack(alignment: .leading, spacing: 10) {
                    detailKV("Mode", broker.isStandaloneBuild ? "Standalone (no .appex)" : "Full + XNUBoxWorker")
                    detailKV("Transport", broker.transportSummary)
                    detailKV("Available RAM", "\(java.availableMemoryMB()) MB")
                    detailKV("Auto JVM Heap", "-Xmx\(java.recommendedMaxHeapMB())m")
                    detailKV("Active Processes", "\(broker.runningProcesses.count)")
                }
                .xnuCard()

                HStack(spacing: 8) {
                    Button("Pause Workers") {
                        broker.pauseNonCriticalWorkers(all: false)
                    }
                    .buttonStyle(MonoSecondaryButtonStyle())
                    .frame(maxWidth: .infinity)

                    Button("Close IPC") {
                        broker.shutdownIPCForBackgroundSuspension()
                    }
                    .buttonStyle(MonoSecondaryButtonStyle())
                    .frame(maxWidth: .infinity)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Process History")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(XNUTheme.white)

                    if broker.processes.isEmpty {
                        Text("No processes launched yet.")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(XNUTheme.secondary)
                    } else {
                        ForEach(broker.processes.prefix(20)) { proc in
                            HStack(spacing: 8) {
                                Text("PID \(proc.pid)")
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(XNUTheme.white)
                                Text(proc.commandLine)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(XNUTheme.secondary)
                                    .lineLimit(1)
                                Spacer()
                                Text(proc.state.rawValue.uppercased())
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(XNUTheme.muted)
                            }
                            .frame(height: 32)
                        }
                    }
                }
                .xnuCard()
            }
            .padding(XNUTheme.pagePadding)
        }
        .background(XNUTheme.black.ignoresSafeArea())
        .navigationTitle("Runtime & Worker")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Detail 2: JIT & Pairing

private struct JITPairingDetailView: View {
    @ObservedObject var jit: EmbeddedJITManager

    @State private var portText: String = ""
    @State private var showPairingImporter: Bool = false
    @State private var wasmResult: String?

    var body: some View {
        ScrollView {
            VStack(spacing: XNUTheme.blockSpacing) {
                VStack(alignment: .leading, spacing: 10) {
                    detailKV("Status", jit.codeSigningStatus.isDebugged ? "● ON (CS_DEBUGGED)" : "○ OFF (JIT-less)")
                    detailKV("csops Flags", jit.codeSigningStatus.hexDescription)
                    detailKV("Attach Phase", jit.attachPhase.rawValue)
                    detailKV("Pairing", pairingSummary)
                }
                .xnuCard()

                VStack(alignment: .leading, spacing: 10) {
                    Text("Loopback Profile")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(XNUTheme.white)

                    HStack(spacing: 8) {
                        monoField("Host", text: $jit.loopbackProfile.host)
                        monoField("Port", text: $portText)
                            .keyboardType(.numberPad)
                            .frame(width: 84)
                            .onChange(of: portText) { _, newVal in
                                if let p = UInt16(newVal) {
                                    jit.loopbackProfile.port = p
                                }
                            }
                    }

                    Toggle("Use TLS", isOn: $jit.loopbackProfile.useTLS)
                        .font(.system(size: 13))
                        .foregroundStyle(XNUTheme.white)
                        .tint(XNUTheme.white)

                    Toggle("TXM Compatible Attach", isOn: $jit.loopbackProfile.useTXMCompatibleAttach)
                        .font(.system(size: 13))
                        .foregroundStyle(XNUTheme.white)
                        .tint(XNUTheme.white)
                }
                .xnuCard()

                if let err = jit.lastAttachError {
                    HStack(spacing: 8) {
                        MonoStatusBadge(.error)
                        Text(err)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(XNUTheme.secondary)
                        Spacer()
                    }
                    .xnuCard()
                }

                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Button {
                            Task { await jit.attemptBuiltInAttach() }
                        } label: {
                            Text(jit.isAttaching ? "Attaching…" : "Attach JIT")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(MonoPrimaryButtonStyle())
                        .disabled(jit.isAttaching)

                        Button {
                            showPairingImporter = true
                        } label: {
                            Text("Import Pairing")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(MonoSecondaryButtonStyle())
                    }

                    HStack(spacing: 8) {
                        Button {
                            _ = jit.runMAPJITProbe()
                        } label: {
                            Text("MAP_JIT Probe")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(MonoSecondaryButtonStyle())

                        Button {
                            Task { wasmResult = await jit.webKitRuntime.runWasmSmokeTest() }
                        } label: {
                            Text("Wasm Test")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(MonoSecondaryButtonStyle())
                    }
                }

                if let probe = jit.lastProbeResult {
                    Text(probe.summary)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(XNUTheme.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .xnuCard()
                }

                if let wasmResult {
                    Text(wasmResult)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(XNUTheme.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .xnuCard()
                }
            }
            .padding(XNUTheme.pagePadding)
        }
        .background(XNUTheme.black.ignoresSafeArea())
        .navigationTitle("JIT & Pairing")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            portText = String(jit.loopbackProfile.port)
            jit.refreshStatus()
        }
        .fileImporter(
            isPresented: $showPairingImporter,
            allowedContentTypes: [.data, .item]
        ) { result in
            if case let .success(url) = result {
                do {
                    try jit.importPairingFile(from: url)
                } catch {
                    XNUBoxLogger.shared.error("Pairing import failed: \(error.localizedDescription)", category: "JIT")
                }
            }
        }
    }

    private var pairingSummary: String {
        guard let meta = jit.pairingMetadata else { return "Missing" }
        if meta.hasExpiredCertificate { return "Expired" }
        return meta.isMinimallyValid ? "Valid" : "Incomplete"
    }
}

// MARK: - Detail 3: Java Runtime

private struct JavaRuntimeDetailView: View {
    @ObservedObject var java: JavaRuntimeManager
    @State private var showArchiveImporter: Bool = false

    var body: some View {
        ScrollView {
            VStack(spacing: XNUTheme.blockSpacing) {
                VStack(alignment: .leading, spacing: 10) {
                    detailKV("JDK", java.installedJDKVersion ?? "Not installed")
                    detailKV("Profile", java.activeProfile.rawValue)
                    detailKV("Auto Heap", "-Xmx\(java.recommendedMaxHeapMB())m")
                    detailKV("Download", downloadStateLabel)
                }
                .xnuCard()

                VStack(alignment: .leading, spacing: 10) {
                    Text("OpenJDK ARM64 Archive")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(XNUTheme.white)

                    monoField("https://mirror/openjdk-arm64.tar.gz", text: $java.jdkMirrorURL)
                    monoField("Optional SHA-256", text: $java.expectedJDKSHA256)

                    HStack(spacing: 8) {
                        Button {
                            java.startJDKDownload()
                        } label: {
                            Text("Download")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(MonoPrimaryButtonStyle())

                        Button {
                            showArchiveImporter = true
                        } label: {
                            Text("Import Local")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(MonoSecondaryButtonStyle())
                    }
                }
                .xnuCard()

                if case let .failed(msg) = java.downloadState {
                    HStack(spacing: 8) {
                        MonoStatusBadge(.error)
                        Text(msg)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(XNUTheme.secondary)
                            .lineLimit(2)
                        Spacer(minLength: 4)
                        Button("Retry") {
                            java.startJDKDownload()
                        }
                        .buttonStyle(MonoSecondaryButtonStyle(compact: true))
                    }
                    .xnuCard()
                }
            }
            .padding(XNUTheme.pagePadding)
        }
        .background(XNUTheme.black.ignoresSafeArea())
        .navigationTitle("Java Runtime")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { java.refreshProfileAndJDK() }
        .fileImporter(
            isPresented: $showArchiveImporter,
            allowedContentTypes: [.data, .item]
        ) { result in
            if case let .success(url) = result {
                do {
                    try java.importLocalJDKArchive(from: url)
                } catch {
                    XNUBoxLogger.shared.error("Local JDK import failed: \(error.localizedDescription)", category: "Java")
                }
            }
        }
    }

    private var downloadStateLabel: String {
        switch java.downloadState {
        case .idle: return "Idle"
        case let .downloading(progress): return "\(Int((progress * 100).rounded()))%"
        case .verifyingSHA256: return "Verifying SHA-256"
        case .extracting: return "Extracting"
        case let .completed(version): return "Ready (\(version))"
        case .failed: return "Failed"
        }
    }
}

// MARK: - Detail 4: Signing

private struct SigningDetailView: View {
    @ObservedObject var vault: SigningVault

    @State private var p12Password: String = ""
    @State private var showP12Importer: Bool = false
    @State private var showProfileImporter: Bool = false
    @State private var resignSummary: String?

    var body: some View {
        ScrollView {
            VStack(spacing: XNUTheme.blockSpacing) {
                VStack(alignment: .leading, spacing: 10) {
                    detailKV("Certificate", vault.certificateInfo?.commonName ?? "Not imported")
                    detailKV("Profile", vault.provisioningInfo?.name ?? "Not imported")
                    detailKV("Team ID", vault.provisioningInfo?.teamID ?? vault.certificateInfo?.teamID ?? "—")
                    detailKV("Cached Mach-O", "\(vault.cachedEntries.count)")
                }
                .xnuCard()

                VStack(alignment: .leading, spacing: 10) {
                    SecureField(".p12 password", text: $p12Password)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(XNUTheme.white)
                        .padding(.horizontal, 10)
                        .frame(height: 38)
                        .background(XNUTheme.elevated)
                        .clipShape(RoundedRectangle(cornerRadius: XNUTheme.controlRadius, style: .continuous))

                    HStack(spacing: 8) {
                        Button {
                            showP12Importer = true
                        } label: {
                            Text("Import .p12")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(MonoPrimaryButtonStyle())

                        Button {
                            showProfileImporter = true
                        } label: {
                            Text("Import Profile")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(MonoSecondaryButtonStyle())
                    }

                    HStack(spacing: 8) {
                        Button {
                            let res = vault.resignAllCachedBinaries()
                            resignSummary = "Resigned: \(res.resigned), failed: \(res.failed)"
                        } label: {
                            Text("Re-sign All")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(MonoSecondaryButtonStyle())

                        Button {
                            vault.clearCache()
                            resignSummary = "Signature cache cleared."
                        } label: {
                            Text("Clear Cache")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(MonoSecondaryButtonStyle())
                    }
                }
                .xnuCard()

                if let err = vault.lastError {
                    HStack(spacing: 8) {
                        MonoStatusBadge(.error)
                        Text(err)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(XNUTheme.secondary)
                        Spacer()
                    }
                    .xnuCard()
                } else if let resignSummary {
                    Text(resignSummary)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(XNUTheme.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .xnuCard()
                }
            }
            .padding(XNUTheme.pagePadding)
        }
        .background(XNUTheme.black.ignoresSafeArea())
        .navigationTitle("Signing")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(
            isPresented: $showP12Importer,
            allowedContentTypes: [.data, .item]
        ) { result in
            if case let .success(url) = result {
                _ = try? vault.importP12(from: url, password: p12Password)
            }
        }
        .fileImporter(
            isPresented: $showProfileImporter,
            allowedContentTypes: [.data, .item]
        ) { result in
            if case let .success(url) = result {
                _ = try? vault.importProvisioningProfile(from: url)
            }
        }
    }
}

// MARK: - Detail 5: Background & PiP

private struct BackgroundPiPDetailView: View {
    @ObservedObject var daemon: BackgroundDaemonManager
    @ObservedObject var pip: PiPTerminalController

    init(daemon: BackgroundDaemonManager) {
        self.daemon = daemon
        self.pip = daemon.pipController
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                MonoStatusBadge(pip.isActive ? .on : .off, label: pip.isActive ? "PiP ON" : "PiP OFF")
                Spacer()
                Button(pip.isActive ? "Stop PiP" : "Start PiP") {
                    if pip.isActive {
                        pip.stopPiP()
                    } else {
                        pip.startPiP()
                    }
                }
                .buttonStyle(MonoSecondaryButtonStyle(compact: true))
            }
            .padding(.horizontal, XNUTheme.pagePadding)
            .padding(.vertical, 10)
            .background(XNUTheme.surface)
            .overlay(alignment: .bottom) {
                Rectangle().fill(XNUTheme.hairline).frame(height: 0.5)
            }

            BackgroundSettingsView(manager: daemon)
        }
        .background(XNUTheme.black.ignoresSafeArea())
        .navigationTitle("Background & PiP")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Detail 6: Logs (`Documents/xnubox.log`)

private struct LogsDetailView: View {
    @ObservedObject var logger: XNUBoxLogger
    @State private var fullLog: String = ""
    @State private var copiedNotice: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button(copiedNotice ? "Copied" : "Copy log") {
                    UIPasteboard.general.string = logger.readFullLog()
                    copiedNotice = true
                    Task {
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        copiedNotice = false
                    }
                }
                .buttonStyle(MonoPrimaryButtonStyle(compact: true))

                Button("Reload") {
                    fullLog = logger.readFullLog()
                }
                .buttonStyle(MonoSecondaryButtonStyle(compact: true))

                Spacer()

                Button("Clear") {
                    logger.clearLog()
                    fullLog = logger.readFullLog()
                }
                .buttonStyle(MonoSecondaryButtonStyle(compact: true))
            }
            .padding(.horizontal, XNUTheme.pagePadding)
            .padding(.vertical, 10)
            .background(XNUTheme.surface)
            .overlay(alignment: .bottom) {
                Rectangle().fill(XNUTheme.hairline).frame(height: 0.5)
            }

            ScrollView {
                Text(fullLog)
                    .font(.system(size: 11, weight: .regular, design: .monospaced))
                    .foregroundStyle(XNUTheme.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(XNUTheme.pagePadding)
            }
            .background(XNUTheme.black)
        }
        .navigationTitle("Logs")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            fullLog = logger.readFullLog()
        }
    }
}

// MARK: - Shared Monochrome Helpers

private func detailKV(_ key: String, _ value: String) -> some View {
    HStack(spacing: 8) {
        Text(key)
            .font(.system(size: 12, weight: .regular))
            .foregroundStyle(XNUTheme.secondary)
            .lineLimit(1)
        Spacer(minLength: 8)
        Text(value)
            .font(.system(size: 12, weight: .medium, design: .monospaced))
            .foregroundStyle(XNUTheme.white)
            .lineLimit(1)
            .truncationMode(.middle)
    }
}

private func monoField(_ placeholder: String, text: Binding<String>) -> some View {
    TextField(placeholder, text: text)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .font(.system(size: 12, weight: .regular, design: .monospaced))
        .foregroundStyle(XNUTheme.white)
        .tint(XNUTheme.white)
        .padding(.horizontal, 10)
        .frame(height: 38)
        .background(XNUTheme.elevated)
        .clipShape(RoundedRectangle(cornerRadius: XNUTheme.controlRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: XNUTheme.controlRadius, style: .continuous)
                .strokeBorder(XNUTheme.hairline, lineWidth: 0.5)
        )
}
