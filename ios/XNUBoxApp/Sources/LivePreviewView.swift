import SwiftUI
import WebKit
import XNUBoxCore

/// Локальный Live Preview для `127.0.0.1:<port>`.
/// Никогда не создаёт `WKWebView` при старте и никогда не показывает системную страницу 404:
/// сначала проверяет доступность порта через короткий HTTP-probe и рендерит строгий монохромный empty-state,
/// если локальный сервер не отвечает или вернул 404.
struct LivePreviewView: View {
    @ObservedObject var workspace: RuntimeWorkspace
    @Environment(\.dismiss) private var dismiss

    @State private var portText: String = ""
    @State private var pathText: String = "/"
    @State private var probeState: PreviewProbeState = .idle
    @State private var reloadToken: UUID = UUID()

    enum PreviewProbeState: Equatable {
        case idle
        case checking
        case ready(URL)
        case offline(String)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            addressBar
            contentArea
        }
        .background(XNUTheme.black.ignoresSafeArea())
        .onAppear {
            if portText.isEmpty {
                portText = String(workspace.previewPort)
            }
            Task { await probeServer() }
        }
    }

    private var header: some View {
        ZStack {
            HStack {
                switch probeState {
                case .ready:
                    MonoStatusBadge(.on, label: "LIVE")
                case .checking:
                    MonoStatusBadge(.warn, label: "CHECK")
                case .idle, .offline:
                    MonoStatusBadge(.off, label: "OFF")
                }
                Spacer()
                Button("Done") {
                    dismiss()
                }
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .foregroundStyle(XNUTheme.white)
            }

            Text("Preview")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(XNUTheme.white)
                .lineLimit(1)
        }
        .padding(.horizontal, XNUTheme.pagePadding)
        .frame(height: 44)
        .background(XNUTheme.black)
        .overlay(alignment: .bottom) {
            Rectangle().fill(XNUTheme.hairline).frame(height: 0.5)
        }
    }

    private var addressBar: some View {
        HStack(spacing: 8) {
            Text("127.0.0.1:")
                .font(.system(size: 12, weight: .regular, design: .monospaced))
                .foregroundStyle(XNUTheme.secondary)
                .lineLimit(1)

            TextField("8000", text: $portText)
                .keyboardType(.numberPad)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .foregroundStyle(XNUTheme.white)
                .frame(width: 56)
                .padding(.horizontal, 8)
                .frame(height: 32)
                .background(XNUTheme.elevated)
                .clipShape(RoundedRectangle(cornerRadius: XNUTheme.controlRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: XNUTheme.controlRadius, style: .continuous)
                        .strokeBorder(XNUTheme.hairline, lineWidth: 0.5)
                )

            TextField("/", text: $pathText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.system(size: 12, weight: .regular, design: .monospaced))
                .foregroundStyle(XNUTheme.white)
                .padding(.horizontal, 8)
                .frame(height: 32)
                .background(XNUTheme.elevated)
                .clipShape(RoundedRectangle(cornerRadius: XNUTheme.controlRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: XNUTheme.controlRadius, style: .continuous)
                        .strokeBorder(XNUTheme.hairline, lineWidth: 0.5)
                )

            Button("Go") {
                Task { await probeServer() }
            }
            .buttonStyle(MonoPrimaryButtonStyle(compact: true))
        }
        .padding(.horizontal, XNUTheme.pagePadding)
        .padding(.vertical, 10)
        .background(XNUTheme.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(XNUTheme.hairline).frame(height: 0.5)
        }
    }

    @ViewBuilder
    private var contentArea: some View {
        switch probeState {
        case .ready(let url):
            MonochromeWebView(url: url, reloadToken: reloadToken) { failReason in
                probeState = .offline(failReason)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .checking:
            VStack(spacing: 12) {
                ProgressView()
                    .tint(XNUTheme.white)
                Text("Probing 127.0.0.1:\(resolvedPort)…")
                    .font(.system(size: 12, weight: .regular, design: .monospaced))
                    .foregroundStyle(XNUTheme.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .idle, .offline:
            let detail: String = {
                if case let .offline(msg) = probeState { return msg }
                return "Port \(resolvedPort) is not listening."
            }()

            VStack(spacing: 12) {
                Text("○")
                    .font(.system(size: 28, weight: .light, design: .monospaced))
                    .foregroundStyle(XNUTheme.muted)

                Text("No active server")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(XNUTheme.white)

                Text(detail)
                    .font(.system(size: 12, weight: .regular, design: .monospaced))
                    .foregroundStyle(XNUTheme.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)

                HStack(spacing: 8) {
                    Button("Retry") {
                        Task { await probeServer() }
                    }
                    .buttonStyle(MonoPrimaryButtonStyle(compact: true))

                    Button("Port 8000") {
                        portText = "8000"
                        pathText = "/"
                        Task { await probeServer() }
                    }
                    .buttonStyle(MonoSecondaryButtonStyle(compact: true))
                }
                .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(XNUTheme.black)
        }
    }

    private var resolvedPort: Int {
        if let parsed = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)),
           (1...65535).contains(parsed) {
            return parsed
        }
        return workspace.previewPort
    }

    private func buildTargetURL() -> URL? {
        let port = resolvedPort
        workspace.previewPort = port
        var cleanPath = pathText.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanPath.isEmpty { cleanPath = "/" }
        if !cleanPath.hasPrefix("/") { cleanPath = "/" + cleanPath }
        return URL(string: "http://127.0.0.1:\(port)\(cleanPath)")
    }

    private func probeServer() async {
        guard let url = buildTargetURL() else {
            probeState = .offline("Invalid localhost URL.")
            return
        }

        probeState = .checking
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2.0
        config.timeoutIntervalForResource = 3.0
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData

        do {
            let (_, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse {
                if http.statusCode == 404 {
                    probeState = .offline("HTTP 404 on \(url.absoluteString)")
                    return
                }
                if http.statusCode >= 500 {
                    probeState = .offline("HTTP \(http.statusCode) on \(url.absoluteString)")
                    return
                }
            }
            reloadToken = UUID()
            probeState = .ready(url)
        } catch {
            probeState = .offline("No active server on 127.0.0.1:\(resolvedPort)")
        }
    }
}

private struct MonochromeWebView: UIViewRepresentable {
    let url: URL
    let reloadToken: UUID
    let onFailure: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onFailure: onFailure)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        let view = WKWebView(frame: .zero, configuration: config)
        view.isOpaque = false
        view.backgroundColor = .black
        view.scrollView.backgroundColor = .black
        view.navigationDelegate = context.coordinator
        context.coordinator.lastLoadedToken = reloadToken
        view.load(URLRequest(url: url))
        return view
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.onFailure = onFailure
        if context.coordinator.lastLoadedToken != reloadToken {
            context.coordinator.lastLoadedToken = reloadToken
            webView.load(URLRequest(url: url))
        }
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var lastLoadedToken: UUID?
        var onFailure: (String) -> Void

        init(onFailure: @escaping (String) -> Void) {
            self.onFailure = onFailure
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation?, withError error: Error) {
            onFailure(error.localizedDescription)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?, withError error: Error) {
            onFailure(error.localizedDescription)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationResponse: WKNavigationResponse,
            decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
        ) {
            if let http = navigationResponse.response as? HTTPURLResponse, http.statusCode == 404 {
                decisionHandler(.cancel)
                onFailure("HTTP 404 on \(http.url?.absoluteString ?? "localhost")")
                return
            }
            decisionHandler(.allow)
        }
    }
}
