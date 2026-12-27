import AppKit
import WallpaperMacCore
import WebKit

private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

private func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw Failure(message) }
}

@MainActor
private final class FakeCommunity {
    var signedIn = false
    var requests = 0
    var holdNext = false
    var pending: CheckedContinuation<WorkshopCommunityPage, Error>?

    func load(_ url: URL, store: WKWebsiteDataStore) async throws -> WorkshopCommunityPage {
        try require(!store.isPersistent && url.host == "steamcommunity.com", "unexpected profile or destination")
        requests += 1
        if holdNext {
            holdNext = false
            return try await withCheckedThrowingContinuation { pending = $0 }
        }
        let payload = """
        {"signedIn":\(signedIn),"currentPage":1,"totalPages":1,"results":[]}
        """
        return try WorkshopCommunityPage(json: Data(payload.utf8))
    }
}

@main
@MainActor
private enum WorkshopSessionProbe {
    static func main() async {
        do {
            try await run()
            print("WORKSHOP_SESSION_TEST_PASSED")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }

    static func run() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let suite = "WallpaperMac.WorkshopSessionProbe." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = FakeCommunity()
        let session = SteamWorkshopSession(defaults: defaults, store: .nonPersistent(), loadPage: fixture.load)
        let guest = session.client(steamLoggedIn: false)
        try require(session.source == .publicWorkshop, "guest should use the public client")
        let steam = session.client(steamLoggedIn: true)
        try require(guest !== steam && session.source == .steamCommunity, "SteamCMD should enable Community queries")
        let query = WorkshopBrowseQuery()
        _ = try await steam.browse(for: query)
        try require(try await !session.confirmLogin(), "SteamCMD alone cannot verify a Community account")
        fixture.signedIn = true
        try require(try await session.confirmLogin(), "Community login was not recognized")
        let signedIn = session.client(steamLoggedIn: false)
        try require(session.source == .steamCommunity && signedIn !== steam, "Community login should work independently")
        let before = fixture.requests
        _ = try await signedIn.browse(for: query)
        try require(fixture.requests == before + 1, "signed-in query reused guest results")
        fixture.signedIn = false
        do {
            _ = try await signedIn.browse(for: WorkshopBrowseQuery(search: "expired"))
            throw Failure("an expired session returned results")
        } catch is CancellationError {}
        try require(session.state == .expired, "expired session was not detected")
        try require(session.client(steamLoggedIn: false) !== signedIn && session.source == .publicWorkshop,
                    "expired session retained the previous client")

        for fail in [false, true] {
            fixture.signedIn = true
            try require(try await session.confirmLogin(), "unable to sign in again")
            let current = session.client(steamLoggedIn: true)
            fixture.holdNext = true
            let request = Task { try await current.browse(for: query) }
            for _ in 0..<200 where fixture.pending == nil { try await Task.sleep(for: .milliseconds(5)) }
            guard let pending = fixture.pending else { throw Failure("no pending query") }
            fixture.pending = nil
            await session.signOut()
            if fail {
                pending.resume(throwing: WorkshopBrowseClient.BrowseError.layoutChanged)
            } else {
                pending.resume(returning: try await fixture.load(WorkshopBrowseClient.browseURL(for: query),
                                                                 store: session.websiteDataStore))
            }
            do {
                _ = try await request.value
                throw Failure("late results reached a signed-out user")
            } catch is CancellationError {}
            try require(session.state == .signedOut && !session.usingPublicFallback, "stale response changed login state")
        }
        let original = session.client(steamLoggedIn: true)
        try require(session.fallBackIfNeeded(WorkshopBrowseClient.BrowseError.layoutChanged), "failed to fall back")
        try require(session.client(steamLoggedIn: true) !== original && session.source == .publicWorkshop,
                    "fallback reused Community results")
        session.resetClient()
        _ = session.client(steamLoggedIn: true)
        try require(session.source == .steamCommunity, "retry should restore the preferred source")
        try require(!session.fallBackIfNeeded(WorkshopBrowseClient.BrowseError.presetHidden),
                    "hidden presets must not change the query source")
    }
}
