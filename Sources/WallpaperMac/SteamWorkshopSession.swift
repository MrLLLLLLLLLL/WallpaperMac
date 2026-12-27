import Foundation
import WebKit
import WallpaperMacCore

/// The SteamCMD download cache cannot authenticate a website. WebKit manages
/// the user's separate Steam Community login without exporting any cookies.
@MainActor
final class SteamWorkshopSession: ObservableObject {
    typealias PageLoader = @MainActor (URL, WKWebsiteDataStore) async throws -> WorkshopCommunityPage
    static let shared = SteamWorkshopSession()

    enum CommunityState {
        case signedOut, checking, signedIn, expired
    }

    @Published private(set) var state: CommunityState
    @Published private(set) var revision = UUID()
    @Published private(set) var usingPublicFallback = false
    @Published private(set) var clearing = false
    @Published private(set) var source = WorkshopQuerySource.publicWorkshop
    private var cachedClient: WorkshopBrowseClient?
    private let defaults: UserDefaults
    private let loadPage: PageLoader
    private static let rememberedKey = "WallpaperMac.steamCommunitySignedIn"
    private var store: WKWebsiteDataStore?

    init(
        defaults: UserDefaults = .standard, store: WKWebsiteDataStore? = nil,
        loadPage: @escaping PageLoader = { url, store in
            try await SteamCommunityPageRequest(store: store).load(url)
        }
    ) {
        self.defaults = defaults
        self.store = store
        self.loadPage = loadPage
        if #available(macOS 14, *), defaults.bool(forKey: Self.rememberedKey) {
            state = .checking
        } else {
            state = .signedOut
        }
    }

    var websiteDataStore: WKWebsiteDataStore {
        if let store { return store }
        let newStore: WKWebsiteDataStore
        if #available(macOS 14, *) {
            // Dedicated profile, never shared with wallpaper WebViews.
            newStore = WKWebsiteDataStore(forIdentifier: UUID(uuidString: "10CFBBF4-DEB8-4869-98F9-EE7F1858AB9B")!)
        } else {
            newStore = .nonPersistent()
        }
        store = newStore
        return newStore
    }

    func client(steamLoggedIn: Bool) -> WorkshopBrowseClient {
        let next: WorkshopQuerySource = clearing || usingPublicFallback ? .publicWorkshop :
            WorkshopQuerySource(steamLoggedIn: steamLoggedIn, communitySession: state == .signedIn || state == .checking)
        if let cachedClient, next == source { return cachedClient }
        source = next
        let client: WorkshopBrowseClient
        switch next {
        case .publicWorkshop:
            client = WorkshopBrowseClient()
        case .steamCommunity:
            let current = revision
            client = WorkshopBrowseClient { [weak self] url in
                guard let self else { throw CancellationError() }
                return try await self.load(url, revision: current)
            }
        }
        cachedClient = client
        return client
    }

    private func load(_ url: URL, revision: UUID) async throws -> WorkshopCommunityPage {
        guard self.revision == revision else { throw CancellationError() }
        let page = try await requestPage(url, revision: revision)
        if page.signedIn {
            if state != .signedIn {
                let restoring = state == .checking
                state = .signedIn
                rememberLogin()
                if !restoring {
                    resetClient()
                    throw CancellationError()
                }
            }
        } else if state == .signedIn || state == .checking {
            // Discard all personalized pages and restart the visible query.
            defaults.removeObject(forKey: Self.rememberedKey)
            state = .expired
            resetClient()
            throw CancellationError()
        }
        return page
    }

    /// An obsolete failure must not switch a newly signed-in account to
    /// public results, just as an obsolete success must not populate its grid.
    private func requestPage(_ url: URL, revision: UUID) async throws -> WorkshopCommunityPage {
        do {
            let page = try await loadPage(url, websiteDataStore)
            try Task.checkCancellation()
            guard self.revision == revision else { throw CancellationError() }
            return page
        } catch {
            guard self.revision == revision, !Task.isCancelled else { throw CancellationError() }
            throw error
        }
    }

    func confirmLogin() async throws -> Bool {
        guard !clearing else { throw CancellationError() }
        let url = WorkshopBrowseClient.browseURL(for: WorkshopBrowseQuery())
        let page = try await requestPage(url, revision: revision)
        guard page.signedIn else { return false }
        state = .signedIn
        rememberLogin()
        resetClient()
        return true
    }

    private func rememberLogin() {
        if #available(macOS 14, *), websiteDataStore.isPersistent {
            defaults.set(true, forKey: Self.rememberedKey)
        }
    }

    func signOut() async {
        guard !clearing else { return }
        clearing = true
        state = .signedOut
        defaults.removeObject(forKey: Self.rememberedKey)
        resetClient()
        await websiteDataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        clearing = false
        resetClient()
    }

    /// Keep a failed Community load out of the signed-in result cache. Only
    /// active queries may trigger a fallback, never background prefetch.
    func fallBackIfNeeded(_ error: Error) -> Bool {
        guard source == .steamCommunity, !usingPublicFallback,
              let error = error as? WorkshopBrowseClient.BrowseError else { return false }
        switch error {
        case .layoutChanged, .network:
            resetClient(publicFallback: true)
            return true
        default:
            return false
        }
    }

    func resetClient(publicFallback: Bool = false) {
        usingPublicFallback = publicFallback
        cachedClient = nil
        revision = UUID()
    }
}
