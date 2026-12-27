import SwiftUI
import XNUBoxBackground
import XNUBoxCore

struct TerminalWorkbenchView: View {
    @ObservedObject var workspace: RuntimeWorkspace
    @ObservedObject var jit: EmbeddedJITManager
    @ObservedObject var java: JavaRuntimeManager
    @ObservedObject var broker: ProcessBroker
    @State private var commandInput: String = ""
    @State private var historyCursor: Int? = nil

    private let accessoryKeys: [(label: String, insert: String)] = [
        ("Esc", "\u{1B}"),
        ("Tab", "\t"),
        ("Ctrl", "Ctrl+"),
        ("Alt", "Alt+"),
        ("|", " | "),
        ("/", "/"),
        ("~", "~"),
        ("&", " &"),
        ("java", "java -version"),
        ("pkg", "pkg list"),
        ("jit", "jit status")
    ]

    var body: some View {
        VStack(spacing: 8) {
            tabStrip
            compactRuntimeBar

            if workspace.displayMode == .blocks {
                commandBlocksView
            } else {
                MetalTerminalView(lines: workspace.activeTab.ttyLines)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(XNUTheme.hairline, lineWidth: 1)
                    )
                    .padding(.horizontal, 12)
            }

            floatingAccessoryBar
            commandInputBar
        }
        .padding(.bottom, 6)
        .background(XNUTheme.obsidian.ignoresSafeArea())
    }

    private var tabStrip: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(workspace.tabs) { tab in
                        let selected = tab.id == workspace.activeTabID
                        HStack(spacing: 6) {
                            Text(tab.title)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(selected ? XNUTheme.cyan : XNUTheme.textMuted)
                            if workspace.tabs.count > 1 {
                                Button {
                                    workspace.closeTab(id: tab.id)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(XNUTheme.textMuted)
                                }
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(selected ? XNUTheme.cyan.opacity(0.14) : XNUTheme.surface)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(selected ? XNUTheme.cyan.opacity(0.4) : XNUTheme.hairline, lineWidth: 1)
                        )
                        .onTapGesture {
                            workspace.activeTabID = tab.id
                            historyCursor = nil
                        }
                    }

                    Button {
                        workspace.addTab()
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(XNUTheme.textPrimary)
                            .frame(width: 28, height: 28)
                            .background(RoundedRectangle(cornerRadius: 9).fill(XNUTheme.surface))
                            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(XNUTheme.hairline, lineWidth: 1))
                    }
                }
                .padding(.leading, 12)
            }

            Picker("Режим", selection: $workspace.displayMode) {
                ForEach(TerminalDisplayMode.allCases, id: \.self) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 150)
            .padding(.trailing, 12)
        }
        .padding(.top, 6)
    }

    private var compactRuntimeBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                StatusChip(
                    label: "JIT",
                    value: jit.codeSigningStatus.isDebugged ? "CS_DEBUGGED" : "JIT-less",
                    tint: jit.codeSigningStatus.isDebugged ? XNUTheme.mint : XNUTheme.amber
                )
                StatusChip(
                    label: "JVM",
                    value: java.activeProfile.usesNativeJIT ? "HotSpot" : "Zero",
                    tint: XNUTheme.cyan
                )
                StatusChip(
                    label: "PROC",
                    value: "\(broker.runningProcesses.count) act",
                    tint: broker.runningProcesses.isEmpty ? XNUTheme.textMuted : XNUTheme.mint
                )
                DaemonStatusBadgeView(manager: workspace.daemon)
            }
            .padding(.horizontal, 12)
        }
    }

    private var commandBlocksView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(workspace.activeTab.blocks) { block in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Text("$ \(block.command)")
                                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                                    .foregroundStyle(XNUTheme.cyan)
                                    .lineLimit(1)
                                Spacer()
                                Text(block.tierBadge)
                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                    .foregroundStyle(XNUTheme.amber)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(XNUTheme.amber.opacity(0.12)))
                                Text(block.exitCode == 0 ? "0" : "\(block.exitCode)")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(block.exitCode == 0 ? XNUTheme.mint : XNUTheme.coral)
                            }
                            if !block.output.isEmpty {
                                Text(block.output)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(XNUTheme.textPrimary.opacity(0.92))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding(10)
                        .xnuGlass(
                            cornerRadius: 12,
                            border: block.exitCode == 0 ? XNUTheme.hairline : XNUTheme.coral.opacity(0.35)
                        )
                        .id(block.id)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
            }
            .onChange(of: workspace.activeTab.blocks.count) { _, _ in
                if let lastID = workspace.activeTab.blocks.last?.id {
                    withAnimation(.easeOut(duration: 0.16)) {
                        proxy.scrollTo(lastID, anchor: .bottom)
                    }
                }
            }
        }
    }

    private var floatingAccessoryBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Button {
                    stepHistory(older: true)
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(XNUTheme.textPrimary)
                        .frame(width: 30, height: 28)
                        .xnuGlass(cornerRadius: 8)
                }
                Button {
                    stepHistory(older: false)
                } label: {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(XNUTheme.textPrimary)
                        .frame(width: 30, height: 28)
                        .xnuGlass(cornerRadius: 8)
                }
                Button {
                    if let first = workspace.broker.runningProcesses.first {
                        workspace.broker.kill(pid: first.pid)
                    }
                } label: {
                    Text("SIGINT")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(XNUTheme.coral)
                        .padding(.horizontal, 8)
                        .frame(height: 28)
                        .xnuGlass(cornerRadius: 8, border: XNUTheme.coral.opacity(0.35))
                }

                ForEach(accessoryKeys, id: \.label) { item in
                    Button {
                        if item.label == "java" || item.label == "pkg" || item.label == "jit" {
                            commandInput = item.insert
                        } else {
                            commandInput += item.insert
                        }
                    } label: {
                        Text(item.label)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(XNUTheme.textPrimary)
                            .padding(.horizontal, 9)
                            .frame(height: 28)
                            .xnuGlass(cornerRadius: 8)
                    }
                }
            }
            .padding(.horizontal, 12)
        }
    }

    private var commandInputBar: some View {
        HStack(spacing: 8) {
            Text("$")
                .font(.system(size: 14, weight: .bold, design: .monospaced))
                .foregroundStyle(XNUTheme.cyan)
            TextField("jit status · java -version · pkg update", text: $commandInput)
                .font(.system(size: 13, design: .monospaced))
                .foregroundStyle(XNUTheme.textPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.send)
                .onSubmit(submitCommand)

            Button(action: submitCommand) {
                if workspace.isExecuting {
                    ProgressView()
                        .tint(XNUTheme.obsidian)
                        .frame(width: 28, height: 28)
                } else {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(XNUTheme.cyan)
                }
            }
            .disabled(workspace.isExecuting)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .xnuGlass(cornerRadius: 14, border: XNUTheme.cyan.opacity(0.24))
        .padding(.horizontal, 12)
    }

    private func submitCommand() {
        let cmd = commandInput
        commandInput = ""
        historyCursor = nil
        Task {
            await workspace.executeCommand(cmd)
        }
    }

    private func stepHistory(older: Bool) {
        let history = workspace.activeTab.history
        guard !history.isEmpty else { return }
        if older {
            let next = (historyCursor ?? history.count) - 1
            let clamped = max(0, next)
            historyCursor = clamped
            commandInput = history[clamped]
        } else if let current = historyCursor {
            let next = current + 1
            if next >= history.count {
                historyCursor = nil
                commandInput = ""
            } else {
                historyCursor = next
                commandInput = history[next]
            }
        }
    }
}
