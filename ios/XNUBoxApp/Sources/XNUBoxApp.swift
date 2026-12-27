import SwiftUI
import UIKit
import XNUBoxBackground

@MainActor
final class XNUBoxAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        let daemon = BackgroundDaemonManager.shared

        // Регистрация обработчиков iOS 26+ BGContinuedProcessingTask (<bundleID>.continued.*)
        for suffix in ["ffmpeg", "build", "extract"] {
            try? daemon.continuedTasks.registerHandler(identifier: suffix) { progress, isCancelled in
                progress.totalUnitCount = 100
                for step in 1...100 {
                    if isCancelled() { return false }
                    progress.completedUnitCount = Int64(step)
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                return true
            }
        }

        // Хуки защиты от Jetsam и снапшота вкладок
        daemon.killGuard.onCollectTabsForSnapshot = {
            [
                TerminalTabSnapshot(
                    tabID: "main",
                    cwd: FileManager.default.currentDirectoryPath,
                    env: ProcessInfo.processInfo.environment,
                    history: []
                )
            ]
        }

        return true
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        BackgroundDaemonManager.shared.downloads.backgroundEventsCompletionHandler = completionHandler
    }
}

@main
struct XNUBoxApp: App {
    @UIApplicationDelegateAdaptor(XNUBoxAppDelegate.self) private var appDelegate
    @StateObject private var daemon = BackgroundDaemonManager.shared

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                XNUBoxRootView(daemon: daemon)
            }
        }
    }
}

struct XNUBoxRootView: View {
    @ObservedObject var daemon: BackgroundDaemonManager
    @State private var commandInput: String = ""
    @State private var logLines: [String] = [
        "XNUBox iOS · BackgroundDaemonManager готов.",
        "Команды: daemon on | daemon off | daemon status | daemon lease add sshd | pip on | pip off | mosh user@host"
    ]
    @State private var showSettings = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(logLines.enumerated()), id: \.offset) { idx, line in
                            Text(line)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(idx)
                        }
                    }
                    .padding(12)
                }
                .onChange(of: logLines.count) { _, newCount in
                    if newCount > 0 {
                        proxy.scrollTo(newCount - 1, anchor: .bottom)
                    }
                }
            }

            Divider()

            HStack(spacing: 8) {
                TextField("daemon status", text: $commandInput)
                    .font(.system(size: 13, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.send)
                    .onSubmit(runInput)

                Button("Выполнить", action: runInput)
                    .buttonStyle(.borderedProminent)
            }
            .padding(12)
        }
        .navigationTitle("XNUBox")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                DaemonStatusBadgeView(manager: daemon)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Фон") {
                    showSettings = true
                }
            }
        }
        .sheet(isPresented: $showSettings) {
            NavigationStack {
                BackgroundSettingsView(manager: daemon)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Готово") { showSettings = false }
                        }
                    }
            }
        }
    }

    private func runInput() {
        let trimmed = commandInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        commandInput = ""
        appendLog("$ \(trimmed)")

        let parts = trimmed.split(separator: " ").map(String.init)
        guard let cmd = parts.first?.lowercased() else { return }

        switch cmd {
        case "daemon":
            let out = daemon.handleCLICommand(Array(parts.dropFirst()))
            appendLog(out)
        case "pip":
            let arg = parts.dropFirst().first?.lowercased() ?? "on"
            if arg == "off" {
                daemon.pipController.stopPiP()
                appendLog("PiP Live Terminal выключен.")
            } else {
                daemon.pipController.startPiP()
                appendLog("PiP Live Terminal запущен.")
            }
        case "ssh", "mosh":
            let host = parts.dropFirst().first ?? "user@host"
            let plan = RemoteShellHelper.buildCommand(host: host, preferMosh: cmd == "mosh")
            appendLog("Команда: \(plan.command)")
            if let note = plan.recommendationNote {
                appendLog("Совет: \(note)")
            }
        default:
            appendLog("Неизвестная команда: \(cmd)")
        }
    }

    private func appendLog(_ text: String) {
        logLines.append(text)
        daemon.pipController.appendStdoutLine(text)
    }
}
