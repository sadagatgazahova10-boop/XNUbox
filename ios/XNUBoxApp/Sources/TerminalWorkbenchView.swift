import SwiftUI
import UIKit
import XNUBoxBackground
import XNUBoxCore

/// Главный экран терминала XNUBox — строгий чёрно-белый OLED-минимализм.
/// 1-строчный симметричный header (`●` слева, `XNUBox` строго по центру, `⋯` меню справа),
/// максимум `#000000` холста, 1 ряд из 8 равноширинных клавиш (`36pt`, `6pt` gap, `6pt` radius)
/// и лаконичная строка ввода.
struct TerminalWorkbenchView: View {
    @ObservedObject var workspace: RuntimeWorkspace
    @ObservedObject var jit: EmbeddedJITManager
    @ObservedObject var daemon: BackgroundDaemonManager

    @State private var inputText: String = ""
    @State private var ctrlArmed: Bool = false
    @State private var altArmed: Bool = false
    @State private var historyCursor: Int?

    var body: some View {
        VStack(spacing: 0) {
            topHeader
            terminalCanvas
            accessoryKeyBar
            commandInputBar
        }
        .background(XNUTheme.black)
        .sheet(isPresented: $workspace.showPreviewSheet) {
            LivePreviewView(workspace: workspace)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $workspace.showFilesSheet) {
            FileExplorerSheet(workspace: workspace)
                .preferredColorScheme(.dark)
        }
    }

    // MARK: - 1-Line Symmetric Header

    private var topHeader: some View {
        ZStack {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Text(isRuntimeActive ? "●" : "○")
                        .font(.system(size: 11, weight: .regular, design: .monospaced))
                        .foregroundStyle(isRuntimeActive ? XNUTheme.white : XNUTheme.muted)

                    if workspace.tabs.count > 1 {
                        Text("\(activeTabNumber)/\(workspace.tabs.count)")
                            .font(.system(size: 11, weight: .regular, design: .monospaced))
                            .foregroundStyle(XNUTheme.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(minWidth: 32, alignment: .leading)

                Spacer()

                Menu {
                    Button {
                        workspace.displayMode = (workspace.displayMode == .blocks) ? .classicTTY : .blocks
                    } label: {
                        Label(
                            workspace.displayMode == .blocks ? "Classic TTY" : "Command Blocks",
                            systemImage: workspace.displayMode == .blocks ? "rectangle.fill" : "square.stack"
                        )
                    }

                    Button {
                        workspace.addTab()
                    } label: {
                        Label("New Tab", systemImage: "plus")
                    }

                    if workspace.tabs.count > 1 {
                        Menu("Switch Tab") {
                            ForEach(workspace.tabs) { tab in
                                Button(tab.id == workspace.activeTabID ? "● \(tab.title)" : tab.title) {
                                    workspace.activeTabID = tab.id
                                }
                            }
                        }

                        Button(role: .destructive) {
                            workspace.closeTab(id: workspace.activeTabID)
                        } label: {
                            Label("Close Tab", systemImage: "xmark")
                        }
                    }

                    Divider()

                    Button {
                        workspace.showPreviewSheet = true
                    } label: {
                        Label("Live Preview", systemImage: "globe")
                    }

                    Button {
                        workspace.showFilesSheet = true
                    } label: {
                        Label("Files", systemImage: "folder")
                    }

                    Divider()

                    Button {
                        Task { await workspace.executeCommand("clear") }
                    } label: {
                        Label("Clear", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 16, weight: .regular))
                        .foregroundStyle(XNUTheme.white)
                        .frame(width: 32, height: 32, alignment: .trailing)
                        .contentShape(Rectangle())
                }
            }

            Text("XNUBox")
                .font(.system(size: 15, weight: .semibold))
                .tracking(0.4)
                .foregroundStyle(XNUTheme.white)
                .lineLimit(1)
        }
        .padding(.horizontal, XNUTheme.pagePadding)
        .frame(height: 44)
        .background(XNUTheme.black)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(XNUTheme.hairline)
                .frame(height: 0.5)
        }
    }

    private var isRuntimeActive: Bool {
        jit.codeSigningStatus.isDebugged || daemon.isAudioLoopActive || workspace.isExecuting
    }

    private var activeTabNumber: Int {
        if let idx = workspace.tabs.firstIndex(where: { $0.id == workspace.activeTabID }) {
            return idx + 1
        }
        return 1
    }

    // MARK: - OLED #000000 Terminal Area

    @ViewBuilder
    private var terminalCanvas: some View {
        if workspace.displayMode == .classicTTY {
            MetalTerminalView(lines: workspace.activeTab.ttyLines)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(XNUTheme.black)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: XNUTheme.blockSpacing) {
                        ForEach(workspace.activeTab.blocks) { block in
                            CommandBlockRow(block: block)
                                .id(block.id)
                        }
                    }
                    .padding(.horizontal, XNUTheme.pagePadding)
                    .padding(.vertical, XNUTheme.blockSpacing)
                }
                .background(XNUTheme.black)
                .onChange(of: workspace.activeTab.blocks.count) { _, _ in
                    if let lastID = workspace.activeTab.blocks.last?.id {
                        withAnimation(.easeOut(duration: 0.14)) {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Symmetric 8-Key Accessory Row (36pt height, 6pt gap, 6pt radius)

    private var accessoryKeyBar: some View {
        HStack(spacing: 6) {
            keyButton("ESC") {
                inputText = ""
                ctrlArmed = false
                altArmed = false
            }
            keyButton("TAB") {
                autocompleteInput()
            }
            keyButton("CTRL", active: ctrlArmed) {
                ctrlArmed.toggle()
            }
            keyButton("ALT", active: altArmed) {
                altArmed.toggle()
            }
            keyButton("|") { inputText += "|" }
            keyButton("/") { inputText += "/" }
            keyButton("~") { inputText += "~" }
            keyButton("→") { recallPreviousCommand() }
        }
        .padding(.horizontal, XNUTheme.pagePadding)
        .padding(.top, 8)
        .padding(.bottom, 6)
        .background(XNUTheme.black)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(XNUTheme.hairline)
                .frame(height: 0.5)
        }
    }

    private func keyButton(_ label: String, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .foregroundStyle(active ? XNUTheme.black : XNUTheme.white)
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .background(active ? XNUTheme.white : XNUTheme.surface)
                .clipShape(RoundedRectangle(cornerRadius: XNUTheme.controlRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: XNUTheme.controlRadius, style: .continuous)
                        .strokeBorder(active ? XNUTheme.white : XNUTheme.hairline, lineWidth: 0.5)
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Monochrome Input Bar

    private var commandInputBar: some View {
        HStack(spacing: 8) {
            Text("$")
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                .foregroundStyle(XNUTheme.white)

            TextField("command", text: $inputText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.system(size: 13, weight: .regular, design: .monospaced))
                .foregroundStyle(XNUTheme.white)
                .tint(XNUTheme.white)
                .submitLabel(.send)
                .onSubmit { submitCommand() }

            if workspace.isExecuting {
                ProgressView()
                    .tint(XNUTheme.white)
                    .scaleEffect(0.75)
                    .frame(width: 30, height: 30)
            } else {
                Button {
                    submitCommand()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(XNUTheme.black)
                        .frame(width: 30, height: 30)
                        .background(XNUTheme.white)
                        .clipShape(RoundedRectangle(cornerRadius: XNUTheme.controlRadius, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .background(XNUTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: XNUTheme.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: XNUTheme.cardRadius, style: .continuous)
                .strokeBorder(XNUTheme.hairline, lineWidth: 0.5)
        )
        .padding(.horizontal, XNUTheme.pagePadding)
        .padding(.bottom, 10)
        .background(XNUTheme.black)
    }

    // MARK: - Actions

    private func submitCommand() {
        let cmd = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { return }
        if ctrlArmed && cmd.lowercased() == "c" {
            inputText = ""
            ctrlArmed = false
            return
        }
        inputText = ""
        ctrlArmed = false
        altArmed = false
        historyCursor = nil
        Task { await workspace.executeCommand(cmd) }
    }

    private func autocompleteInput() {
        let candidates = [
            "help", "jit status", "jit probe", "jit wasm",
            "java-status", "pkg update", "pkg list", "pkg search ",
            "daemon status", "ps", "preview 8000", "logs", "clear"
        ]
        let lower = inputText.lowercased()
        if let match = candidates.first(where: { $0.hasPrefix(lower) && $0 != lower }) {
            inputText = match
        } else if inputText.isEmpty {
            inputText = "help"
        }
    }

    private func recallPreviousCommand() {
        let history = workspace.activeTab.history
        guard !history.isEmpty else { return }
        if let cur = historyCursor {
            let next = max(0, cur - 1)
            historyCursor = next
            inputText = history[next]
        } else {
            let last = history.count - 1
            historyCursor = last
            inputText = history[last]
        }
    }
}

private struct CommandBlockRow: View {
    let block: CommandBlock

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("$ \(block.command)")
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(XNUTheme.white)
                    .lineLimit(2)

                Spacer(minLength: 8)

                if let code = block.exitCode, code != 0 {
                    MonoStatusBadge(.error, label: "\(code)")
                } else {
                    Text(block.tierBadge)
                        .font(.system(size: 10, weight: .regular, design: .monospaced))
                        .foregroundStyle(XNUTheme.muted)
                        .lineLimit(1)
                }
            }

            if !block.output.isEmpty {
                Text(block.output)
                    .font(.system(size: 12, weight: .regular, design: .monospaced))
                    .foregroundStyle(XNUTheme.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .xnuCard()
        .contextMenu {
            Button("Copy Command") {
                UIPasteboard.general.string = block.command
            }
            Button("Copy Output") {
                UIPasteboard.general.string = block.output
            }
        }
    }
}
