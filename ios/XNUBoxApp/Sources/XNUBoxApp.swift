import SwiftUI
import UIKit
import XNUBoxBackground
import XNUBoxCore

@MainActor
final class XNUBoxAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        let daemon = BackgroundDaemonManager.shared

        // Регистрация обработчиков iOS 26+ BGContinuedProcessingTask (<bundleID>.continued.*)
        for suffix in ["ffmpeg", "build", "extract"] {
            try? daemon.continuedTasks.registerHandler(identifier: suffix) { onProgress, isCancelled in
                for step in 1...100 {
                    if isCancelled() { return false }
                    onProgress(Double(step) / 100.0)
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                return true
            }
        }

        // Принудительно связываем RuntimeWorkspace (включая KillProtectionGuard хуки).
        _ = RuntimeWorkspace.shared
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
    @StateObject private var workspace = RuntimeWorkspace.shared

    var body: some Scene {
        WindowGroup {
            XNUBoxShellView(workspace: workspace)
                .preferredColorScheme(.dark)
        }
    }
}

private struct XNUBoxShellView: View {
    @ObservedObject var workspace: RuntimeWorkspace

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch workspace.activeSection {
                case .terminal:
                    TerminalWorkbenchView(
                        workspace: workspace,
                        jit: workspace.jit,
                        java: workspace.java,
                        broker: workspace.broker
                    )
                case .packages:
                    PackagesView(packages: workspace.packages)
                case .preview:
                    LivePreviewView(workspace: workspace)
                case .runtime:
                    RuntimeHUDView(
                        workspace: workspace,
                        jit: workspace.jit,
                        java: workspace.java,
                        broker: workspace.broker,
                        vault: workspace.signingVault
                    )
                case .daemon:
                    NavigationStack {
                        BackgroundSettingsView(manager: workspace.daemon)
                            .navigationTitle("Background Daemon")
                            .navigationBarTitleDisplayMode(.inline)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            bottomTabBar
        }
        .background(XNUTheme.obsidian.ignoresSafeArea())
    }

    private var bottomTabBar: some View {
        HStack(spacing: 0) {
            tabButton(.terminal, icon: "terminal.fill")
            tabButton(.packages, icon: "shippingbox.fill")
            tabButton(.preview, icon: "globe")
            tabButton(.runtime, icon: "cpu.fill")
            tabButton(.daemon, icon: "waveform.path")
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 6)
        .background(XNUTheme.surface.opacity(0.94))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(XNUTheme.hairline)
                .frame(height: 1)
        }
    }

    private func tabButton(_ section: WorkbenchSection, icon: String) -> some View {
        let selected = workspace.activeSection == section
        return Button {
            workspace.activeSection = section
        } label: {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                Text(section.rawValue)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
            }
            .foregroundStyle(selected ? XNUTheme.cyan : XNUTheme.textMuted)
            .frame(maxWidth: .infinity)
        }
    }
}
