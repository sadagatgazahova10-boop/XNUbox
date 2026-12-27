import SwiftUI
import WebKit
import XNUBoxCore

struct LivePreviewView: View {
    @ObservedObject var workspace: RuntimeWorkspace
    @State private var portInput: String = "8000"
    @State private var reloadToken = UUID()

    private var previewURL: URL {
        let validPort = min(max(workspace.previewPort, 1), 65535)
        return URL(string: "http://127.0.0.1:\(validPort)")!
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Text("http://127.0.0.1:")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(XNUTheme.cyan)
                TextField("8000", text: $portInput)
                    .font(.system(size: 12, design: .monospaced))
                    .keyboardType(.numberPad)
                    .foregroundStyle(XNUTheme.textPrimary)
                    .frame(width: 72)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 8).fill(XNUTheme.obsidian.opacity(0.6)))
                Button("Открыть") {
                    if let parsed = Int(portInput), (1...65535).contains(parsed) {
                        workspace.previewPort = parsed
                        reloadToken = UUID()
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(XNUTheme.cyan)
                Spacer()
                Button {
                    reloadToken = UUID()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .foregroundStyle(XNUTheme.textPrimary)
                }
                .buttonStyle(.bordered)
            }
            .padding(10)
            .xnuGlass()
            .padding(.horizontal, 12)
            .padding(.top, 8)

            LoopbackWebView(url: previewURL, reloadToken: reloadToken)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(XNUTheme.hairline, lineWidth: 1)
                )
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
        }
        .background(XNUTheme.obsidian.ignoresSafeArea())
        .onAppear {
            portInput = "\(workspace.previewPort)"
        }
    }
}

private struct LoopbackWebView: UIViewRepresentable {
    let url: URL
    let reloadToken: UUID

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = UIColor(red: 9.0 / 255.0, green: 9.0 / 255.0, blue: 11.0 / 255.0, alpha: 1.0)
        webView.navigationDelegate = context.coordinator
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        if context.coordinator.lastURL != url || context.coordinator.lastToken != reloadToken {
            context.coordinator.lastURL = url
            context.coordinator.lastToken = reloadToken
            uiView.load(URLRequest(url: url))
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var lastURL: URL?
        var lastToken: UUID?

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            // Безопасность: Live Preview разрешает только loopback 127.0.0.1 / localhost.
            let host = navigationAction.request.url?.host?.lowercased() ?? ""
            if host == "127.0.0.1" || host == "localhost" || host.isEmpty {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
        }
    }
}
