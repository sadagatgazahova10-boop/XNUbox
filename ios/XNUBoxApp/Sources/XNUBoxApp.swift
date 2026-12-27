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
        // Устанавливаем перехватчик непойманных исключений и файловый лог `Documents/xnubox.log`.
        // Никаких AVAudioSession, CLLocationManager, PiP, WKWebView или BGTaskScheduler.register
        // при холодном старте — все фоновые подсистемы активируются только по явному действию пользователя.
        XNUBoxLogger.shared.installCrashHandler()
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
                .tint(XNUTheme.white)
        }
    }
}

/// Корневая оболочка XNUBox: ровно 3 равноширинные монохромные вкладки
/// (`Terminal`, `Packages`, `System`) со строгим соблюдением Safe Area.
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
                        daemon: workspace.daemon
                    )
                case .packages:
                    PackagesView(packages: workspace.packages)
                case .system:
                    SystemView(
                        workspace: workspace,
                        jit: workspace.jit,
                        java: workspace.java,
                        vault: workspace.signingVault,
                        daemon: workspace.daemon,
                        broker: workspace.broker,
                        logger: workspace.logger
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            bottomTabBar
        }
        .background(XNUTheme.black.ignoresSafeArea())
    }

    private var bottomTabBar: some View {
        HStack(spacing: 0) {
            tabButton(.terminal, icon: "terminal")
            tabButton(.packages, icon: "shippingbox")
            tabButton(.system, icon: "slider.horizontal.3")
        }
        .frame(height: 52)
        .background(XNUTheme.black)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(XNUTheme.hairline)
                .frame(height: 0.5)
        }
    }

    private func tabButton(_ section: WorkbenchSection, icon: String) -> some View {
        let selected = workspace.activeSection == section
        return Button {
            workspace.activeSection = section
        } label: {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .regular))
                Text(section.rawValue)
                    .font(.system(size: 10, weight: selected ? .semibold : .regular, design: .monospaced))
                    .lineLimit(1)
            }
            .foregroundStyle(selected ? XNUTheme.white : XNUTheme.muted)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
