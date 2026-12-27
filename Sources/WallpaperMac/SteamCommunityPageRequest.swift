import Foundation
import WebKit
import WallpaperMacCore

/// Loads a single, read-only Workshop document in the same isolated WebKit
/// store as the official sign-in sheet. Only listing pages need Steam's
/// inline bootstrap. No scripts or other subresources are downloaded.
/// Concurrent prefetch and active requests never navigate each other's view.
@MainActor
final class SteamCommunityPageRequest: NSObject, WKNavigationDelegate {
    private typealias BrowseError = WorkshopBrowseClient.BrowseError
    private var webView: WKWebView?
    private var continuation: CheckedContinuation<WorkshopCommunityPage, Error>?
    private var timeout: Task<Void, Never>?
    private let store: WKWebsiteDataStore

    init(store: WKWebsiteDataStore) {
        self.store = store
    }

    // Only the HTML document is needed. Skip previews, styles, scripts and
    // other subresources, especially when warming the neighboring pages.
    private static let rules = Task { @MainActor in
        let rules = #"""
        [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
         {"trigger":{"url-filter":"^https://steamcommunity\\.com/","resource-type":["document"]},"action":{"type":"ignore-previous-rules"}}]
        """#
        return try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "WallpaperMac.WorkshopDocument", encodedContentRuleList: rules
        )
    }

    func load(_ url: URL) async throws -> WorkshopCommunityPage {
        guard let ruleList = try? await Self.rules.value else { throw BrowseError.layoutChanged }
        try Task.checkCancellation()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        configuration.defaultWebpagePreferences.allowsContentJavaScript = url.path == "/workshop/browse"
        configuration.userContentController.add(ruleList)
        let view = WKWebView(frame: .zero, configuration: configuration)
        webView = view
        view.navigationDelegate = self
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                timeout = Task {
                    do { try await Task.sleep(for: .seconds(25)) } catch { return }
                    finish(.failure(BrowseError.network("Steam 社区请求超时")))
                }
                let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
                if view.load(request) == nil { finish(.failure(BrowseError.layoutChanged)) }
            }
        } onCancel: {
            Task { @MainActor in self.finish(.failure(CancellationError())) }
        }
    }

    private func finish(_ result: Result<WorkshopCommunityPage, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timeout?.cancel()
        timeout = nil
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        webView = nil
        continuation.resume(with: result)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard action.targetFrame?.isMainFrame == true else { return .cancel }
        guard let url = action.request.url, url.scheme == "https", url.host == "steamcommunity.com",
              url.port == nil, ["/workshop/browse", "/sharedfiles/filedetails"].contains(url.path) else {
            finish(.failure(BrowseError.layoutChanged))
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if let http = response.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            finish(.failure(BrowseError.httpStatus(http.statusCode)))
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(.failure(BrowseError.network(error.localizedDescription)))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(.failure(BrowseError.network(error.localizedDescription)))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(.failure(BrowseError.network("Steam 社区页面已关闭")))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webView.evaluateJavaScript(Self.readResults, in: nil, in: .page) { [weak self] result in
            do {
                guard let json = try result.get() as? String else { throw BrowseError.layoutChanged }
                self?.finish(.success(try WorkshopCommunityPage(json: Data(json.utf8))))
            } catch {
                self?.finish(.failure(error as? BrowseError ?? BrowseError.layoutChanged))
            }
        }
    }

    /// Extract only Workshop fields. Never return the whole document, the
    /// signed-in user's configuration, or the other queries on the page.
    static let readResults = #"""
    (() => {
        if (location.origin !== "https://steamcommunity.com") return null;
        if (location.pathname === "/workshop/browse/") {
            const script = document.getElementById("valve-ssr-data");
            const data = script ? JSON.parse(script.textContent) : null;
            const context = data?.renderContext ?? window.SSR?.renderContext;
            const queries = JSON.parse(context.queryData).queries;
            const page = queries.find(q => q.queryKey[0] === "workshop_browse" &&
                Number(q.queryKey[1]?.appid) === 431960)?.state.data;
            if (page?.eresult !== 1 || !Array.isArray(page.results)) return null;
            return JSON.stringify({
                signedIn: (data?.UserConfig ?? window.UserConfig).logged_in,
                currentPage: page.current_page, totalPages: page.total_pages,
                results: page.results.filter(row => !row.banned).map(row => ({
                    id: row.publishedfileid, appID: row.consumer_appid, title: row.title,
                    tags: row.tags.map(t => t.tag), preview: row.preview_url || null,
                    size: String(row.file_size), description: row.short_description
                }))
            });
        }
        if (location.pathname !== "/sharedfiles/filedetails/") return null;
        const signedIn = JSON.parse(document.querySelector("#application_config").dataset.userinfo).logged_in;
        const appID = Number(document.querySelector("#sharedfiles_content_ctn")?.dataset.miniprofileAppid);
        const title = document.querySelector(".workshopItemTitle")?.textContent.trim();
        const tags = Array.from(document.querySelectorAll(".workshopTags a"))
            .flatMap(a => new URL(a.href).searchParams.getAll("requiredtags[]"));
        if (!appID || !title || !tags.length) return null;
        const size = document.querySelector(".detailsStatRight")?.textContent.trim().match(/^([\d.,]+)\s*([KMGT]?B)$/i);
        const units = { B: 1, KB: 1024, MB: 1024 ** 2, GB: 1024 ** 3, TB: 1024 ** 4 };
        const bytes = size ? Math.round(Number(size[1].replace(/,/g, "")) * units[size[2].toUpperCase()]) : null;
        return JSON.stringify({signedIn, currentPage: 1, totalPages: 1, results: [{
            id: new URL(location.href).searchParams.get("id"), appID, title, tags,
            preview: document.querySelector('meta[property="og:image"]')?.content || null,
            size: bytes ? String(bytes) : null,
            description: document.querySelector(".workshopItemDescription")?.innerText.trim()
        }]});
    })()
    """#
}
