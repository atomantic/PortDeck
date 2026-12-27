import SwiftUI
import WebKit

struct RemoteDesktopDestination: Identifiable {
    let id = UUID()
    let instanceName: String
    let url: URL
    var tunnelToken: String? = nil
}

/// Decides how the viewer reacts to scene phase changes. Kept free of SwiftUI
/// state so the rules can be unit tested.
enum RemoteDesktopForegroundPolicy {
    /// The live frame must be hidden whenever the app is not in the active
    /// foreground, including `.inactive` (App Switcher, Control Center).
    static func coversFrame(in phase: ScenePhase) -> Bool {
        phase != .active
    }

    /// Tailcat sessions close when the app moves to the background.
    static func dismissesSession(in phase: ScenePhase, tunnelToken: String?) -> Bool {
        phase == .background && tunnelToken != nil
    }
}

struct RemoteDesktopView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let destination: RemoteDesktopDestination

    var body: some View {
        let covered = RemoteDesktopForegroundPolicy.coversFrame(in: scenePhase)
        ZStack(alignment: .topTrailing) {
            // The web view stays in the hierarchy while covered so the direct
            // session's WKWebView state survives a round trip to the background.
            RemoteDesktopWebView(url: destination.url, tunnelToken: destination.tunnelToken)
                .ignoresSafeArea()
                .accessibilityLabel("Remote desktop for \(destination.instanceName)")
                .accessibilityHidden(covered)

            if covered {
                Color.black
                    .ignoresSafeArea()
                    .transition(.identity)
                    .accessibilityHidden(true)
            }

            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.headline)
                    .frame(width: 38, height: 38)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .foregroundStyle(.primary)
            .padding(.top, 8)
            .padding(.trailing, 10)
            .accessibilityLabel("Close remote desktop")
        }
        .animation(nil, value: covered)
        .privacySensitive()
        .background(Color.black)
        .statusBarHidden()
        .onChange(of: scenePhase) {
            if RemoteDesktopForegroundPolicy.dismissesSession(in: scenePhase, tunnelToken: destination.tunnelToken) {
                dismiss()
            }
        }
    }
}

private struct RemoteDesktopWebView: UIViewRepresentable {
    let url: URL
    let tunnelToken: String?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.allowsInlineMediaPlayback = true
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.bounces = false
        webView.isOpaque = false
        webView.backgroundColor = .black
        context.coordinator.loadedURL = url
        load(webView)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        guard context.coordinator.loadedURL != url else { return }
        context.coordinator.loadedURL = url
        load(webView)
    }

    private func load(_ webView: WKWebView) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        guard let tunnelToken else { webView.load(request); return }
        // A separate non-persistent data store per viewer prevents localhost
        // cookies from crossing profiles. The cookie also admits WebSockets and
        // same-origin subresources after the initial authorized navigation.
        request.setValue(tunnelToken, forHTTPHeaderField: "X-PortDeck-Tunnel")
        guard let cookie = HTTPCookie(properties: [
            .name: "PortDeckTunnel", .value: tunnelToken, .domain: "127.0.0.1",
            .path: "/", .discard: "TRUE", HTTPCookiePropertyKey("HttpOnly"): "TRUE"
        ]) else { return }
        webView.configuration.websiteDataStore.httpCookieStore.setCookie(cookie) {
            webView.load(request)
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var loadedURL: URL?

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard let destination = navigationAction.request.url, let loadedURL else {
                decisionHandler(.cancel)
                return
            }
            let sameOrigin = destination.scheme == loadedURL.scheme
                && destination.host == loadedURL.host
                && destination.port == loadedURL.port
            decisionHandler(sameOrigin ? .allow : .cancel)
        }
    }
}
