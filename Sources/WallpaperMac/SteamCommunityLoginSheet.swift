import SwiftUI
import WebKit

/// Only Steam's own page handles the interactive Community sign-in.
struct SteamCommunityLoginSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var session: SteamWorkshopSession
    @State private var verification: Task<Void, Never>?
    @State private var message: String?
    @State private var pageFailed = false

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Label("登录 Steam 社区", systemImage: "lock.shield")
                    .font(.headline)
                Spacer()
                Text("steamcommunity.com").foregroundStyle(.secondary)
            }
            Text("社区登录用于搜索和浏览。下载仍使用 SteamCMD 账号。可用 Steam 手机应用扫码登录。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Group {
                if pageFailed {
                    VStack(spacing: 12) {
                        Label("无法打开 Steam 社区登录页，请检查网络连接。", systemImage: "wifi.exclamationmark")
                        Button("重新加载") { pageFailed = false }
                    }
                } else {
                    SteamCommunityLoginPage(
                        store: session.websiteDataStore,
                        didReturn: verify,
                        didFail: { pageFailed = true }
                    )
                }
            }
            .frame(maxWidth: .infinity, minHeight: 420, maxHeight: .infinity)
            HStack {
                if let message {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if verification != nil { ProgressView().controlSize(.small) }
                Button("取消") {
                    verification?.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button("完成登录", action: verify)
                    .buttonStyle(.borderedProminent)
                    .disabled(verification != nil || pageFailed)
            }
        }
        .padding(18)
        .frame(width: 780, height: 610)
        .onDisappear { verification?.cancel() }
    }

    private func verify() {
        guard verification == nil else { return }
        message = nil
        verification = Task { @MainActor in
            defer { verification = nil }
            do {
                if try await session.confirmLogin() {
                    dismiss()
                } else {
                    message = "Steam 尚未确认登录，请在页面完成验证后重试。"
                }
            } catch is CancellationError {
                return
            } catch {
                message = "无法验证社区登录，请检查网络后重试。"
            }
        }
    }
}

private struct SteamCommunityLoginPage: NSViewRepresentable {
    let store: WKWebsiteDataStore
    let didReturn: () -> Void
    let didFail: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(didReturn: didReturn, didFail: didFail) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        let login = URL(string: "https://steamcommunity.com/login/home/?goto=workshop%2Fbrowse%2F%3Fappid%3D431960")!
        webView.load(URLRequest(url: login))
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        view.navigationDelegate = nil
        view.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        let didReturn: () -> Void
        let didFail: () -> Void
        init(didReturn: @escaping () -> Void, didFail: @escaping () -> Void) {
            self.didReturn = didReturn
            self.didFail = didFail
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url, url.scheme == "https", url.port == nil,
                  let host = url.host, ["steamcommunity.com", "login.steampowered.com", "store.steampowered.com"].contains(host)
            else { return .cancel }
            return .allow
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            if response.isForMainFrame, let http = response.response as? HTTPURLResponse, http.statusCode >= 400 {
                didFail()
                return .cancel
            }
            return .allow
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if (error as? URLError)?.code != .cancelled { didFail() }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if (error as? URLError)?.code != .cancelled { didFail() }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { didFail() }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let url = webView.url, url.host == "steamcommunity.com",
                  url.path == "/workshop/browse" || url.path == "/" || url.path.hasPrefix("/my") else { return }
            didReturn()
        }
    }
}
