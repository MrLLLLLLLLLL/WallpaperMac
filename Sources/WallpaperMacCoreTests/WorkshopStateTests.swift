import Foundation
import WallpaperMacCore

private final class PreviewTestFileManager: FileManager, @unchecked Sendable {
    var scans = 0
    var failDeletes = false

    override func contentsOfDirectory(at url: URL, includingPropertiesForKeys keys: [URLResourceKey]?,
                                      options mask: FileManager.DirectoryEnumerationOptions = []) throws -> [URL] {
        scans += 1
        return try super.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: mask)
    }

    override func removeItem(at url: URL) throws {
        if failDeletes { throw CocoaError(.fileWriteNoPermission) }
        try super.removeItem(at: url)
    }
}

func testWorkshopPreviewIndexAndCoalescing() async throws {
    let fm = PreviewTestFileManager()
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let body = try tinyPreviewPNGData()
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [UpdateDownloadMockURLProtocol.self]
    configuration.timeoutIntervalForResource = 4
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    UpdateDownloadMockURLProtocol.install { _ in
        .init(statusCode: 200, headers: [:], body: body)
    }
    let cache = WorkshopPreviewCache(directory: root, session: session, fileManager: fm)
    let first = URL(string: "https://preview.test/shared")!
    try await withThrowingTaskGroup(of: Data.self) { group in
        for _ in 0..<24 { group.addTask { try await cache.imageData(for: first) } }
        for try await data in group { try expect(data, equals: body, "each subscriber gets the image") }
    }
    try expect(UpdateDownloadMockURLProtocol.requests().count, equals: 1, "same URL has only one request")
    for index in 1..<1000 {
        _ = try await cache.imageData(for: URL(string: "https://preview.test/\(index)")!)
        let snapshot = await cache.snapshot()
        try expect(snapshot.itemCount, equals: index + 1, "snapshot reflects each write")
    }
    try expect(fm.scans <= 2, "writes and snapshots reuse the index, scans: \(fm.scans)")
    let file = try require(try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first, "written preview")
    try fm.removeItem(at: file)
    let afterDelete = await cache.snapshot()
    try expect(afterDelete.itemCount, equals: 999, "external delete is reconciled")
    try await cache.clear()
    _ = try await cache.imageData(for: first)
    fm.failDeletes = true
    await cache.setMaximumBytes(0)
    let failed = await cache.snapshot()
    try expect(failed.usedBytes, equals: Int64(body.count), "a failed eviction cannot reclaim space")
    do {
        try await cache.clear()
        throw TestFailure(message: "clear should report failed deletion")
    } catch CocoaError.fileWriteNoPermission {}
    let remaining = await cache.snapshot()
    try expect(remaining.itemCount, equals: 1, "failed clear retains the index")
    fm.failDeletes = false
    try await cache.clear()
    let empty = await cache.snapshot()
    try expect(empty.itemCount, equals: 0, "clear retries successfully")

    await cache.setMaximumBytes(1_048_576)
    UpdateDownloadMockURLProtocol.install { _ in
        .init(statusCode: 200, headers: [:], body: body, stallAfter: 4)
    }
    let pending = Task { try await cache.imageData(for: first) }
    for _ in 0..<100 where UpdateDownloadMockURLProtocol.requests().isEmpty {
        try await Task.sleep(for: .milliseconds(10))
    }
    try expect(!UpdateDownloadMockURLProtocol.requests().isEmpty, "stalled request has started")
    try await cache.clear()
    let stale = try? await pending.value
    try expect(stale == nil, "clear cancels outstanding work")
    let cleared = await cache.snapshot()
    try expect(cleared.itemCount, equals: 0, "pending work cannot repopulate cleared cache")
    UpdateDownloadMockURLProtocol.install { _ in
        .init(statusCode: 200, headers: [:], body: body)
    }
    let retry = try await cache.imageData(for: first)
    try expect(retry, equals: body, "subsequent requests do not join the cancelled transfer")
}

func testWorkshopSessionBoundaries() throws {
    let suite = "wm.logout.\(UUID().uuidString)"
    let defaults = try require(UserDefaults(suiteName: suite), "isolated defaults")
    defer { defaults.removePersistentDomain(forName: suite) }
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    let config = SteamSessionConfiguration.standard(rootDirectory: root)
    let store = SteamSessionStore(defaults: defaults)
    try store.prepareHome(config)
    store.saveUsername("tester")
    try store.writeSessionMarker(username: "other", configuration: config)
    try expect(!store.isLoggedIn(configuration: config), "mismatched account marker is not current")
    try store.writeSessionMarker(username: "TESTER", configuration: config)
    try expect(store.isLoggedIn(configuration: config), "account matching ignores case")

    let external = root.appendingPathComponent("separate-client")
    try fm.createDirectory(at: external, withIntermediateDirectories: true)
    let outside = external.appendingPathComponent("config.vdf")
    let sentinel = Data("keep".utf8)
    try sentinel.write(to: outside)
    let link = config.steamHomeDirectory.appendingPathComponent(".steam")
    try fm.createSymbolicLink(at: link, withDestinationURL: external)
    do {
        try store.logout(configuration: config)
        throw TestFailure(message: "logout through a symlink must fail")
    } catch is SteamSessionStore.LogoutError {}
    let unchanged = try Data(contentsOf: outside)
    try expect(unchanged, equals: sentinel, "external Steam files untouched")
    try expect(store.savedUsername, equals: "tester", "failed logout can be retried")
    try fm.removeItem(at: link)
    let nested = link.appendingPathComponent("steam/config", isDirectory: true)
    try fm.createDirectory(at: nested, withIntermediateDirectories: true)
    let cached = nested.appendingPathComponent("config.vdf")
    let other = nested.appendingPathComponent("keep.txt")
    try sentinel.write(to: cached)
    try sentinel.write(to: other)
    try store.logout(configuration: config)
    try expect(!fm.fileExists(atPath: cached.path), "known nested session file removed")
    try expect(fm.fileExists(atPath: other.path), "unrelated file remains")
    try expect(store.savedUsername == nil, "logout completed after retry")

    let alias = root.appendingPathComponent("alias", isDirectory: true)
    try fm.createSymbolicLink(at: alias, withDestinationURL: root)
    let linkedConfig = SteamSessionConfiguration.standard(rootDirectory: alias)
    try sentinel.write(to: cached)
    do {
        try store.logout(configuration: linkedConfig)
        throw TestFailure(message: "a redirected home parent must not authorize removal")
    } catch is SteamSessionStore.LogoutError {}
    try expect(fm.fileExists(atPath: cached.path), "a redirected home is untouched")
}

func testWorkshopQuerySourceUsesAvailableSession() throws {
    try expect(WorkshopQuerySource(steamLoggedIn: false, communitySession: false),
               equals: .publicWorkshop, "guests can still browse without a sign-in")
    for (steam, community) in [(true, false), (false, true), (true, true)] {
        try expect(WorkshopQuerySource(steamLoggedIn: steam, communitySession: community),
                   equals: .steamCommunity, "a Steam or Community login selects Steam queries")
    }
}

func testWorkshopCommunityQueryAndPrefetch() async throws {
    actor SteamFixture {
        var requests: [URL] = []
        func respond(_ url: URL) throws -> WorkshopCommunityPage {
            requests.append(url)
            guard url.host == "steamcommunity.com", url.scheme == "https" else {
                throw TestFailure(message: "unexpected Steam destination")
            }
            let regular = #"{"id":"1234567890","appID":431960,"title":"Sky","tags":["Scene","Sky"],"size":"4500","preview":"https://images.steamusercontent.com/ugc/a"}"#
            let preset = #"{"id":"2234567890","appID":431960,"title":"Preset","tags":["Scene"," PRESET ","Sky"]}"#
            let other = #"{"id":"3234567890","appID":730,"title":"Other app","tags":["Scene"]}"#
            let invalid = #"{"id":"../../../a","appID":431960,"title":"Invalid","tags":["Scene"]}"#
            let params = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let number = params.first { $0.name == "p" }?.value ?? "1"
            let rows = url.path == "/workshop/browse" ? [regular, preset, regular, other, invalid] : [preset]
            let data = """
            {"signedIn":true,"currentPage":\(number),"totalPages":2,"results":[\(rows.joined(separator: ","))]}
            """
            return try WorkshopCommunityPage(json: Data(data.utf8))
        }
    }

    let fixture = SteamFixture()
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [WorkshopBrowseMockURLProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    WorkshopBrowseMockURLProtocol.install { _, _ in .init(statusCode: 404, body: Data()) }
    let browser = WorkshopBrowseClient(session: session, metadataClient: WorkshopMetadataClient(session: session)) {
        try await fixture.respond($0)
    }
    let query = WorkshopBrowseQuery(search: "云 + rain & snow", kindFilter: .scene, sort: .newest)
    let page = try await browser.browse(for: query)
    try expect(page.items.map(\.title), equals: ["Sky"], "filter wrong app, duplicates, malformed IDs and presets")
    try expect(page.items.first?.fileSizeBytes, equals: 4500, "community details include sizes")
    try expect(page.items.first?.previewURL?.host, equals: "images.steamusercontent.com", "preview retained")
    try expect(page.hasNext, "Steam pagination is authoritative even for short pages")
    await browser.prefetch(around: query)
    var next = query
    next.page += 1
    let cached = try await browser.browse(for: next)
    try expect(!cached.hasNext && cached.items == page.items, "the prefetched page uses the same visibility rules")
    var optedIn = query
    optedIn.showPresets = true
    let both = try await browser.browse(for: optedIn)
    try expect(both.items.map(\.title), equals: ["Sky", "Preset"], "opted-in Steam results stay separate")
    try expect(both.items.last?.isImportable == false, "showing a preset never offers it for download")

    do {
        _ = try await browser.lookup(itemID: "2234567890")
        throw TestFailure(message: "direct Steam lookup must respect showPresets")
    } catch WorkshopBrowseClient.BrowseError.presetHidden {}
    let single = try await browser.lookup(itemID: "2234567890", showPresets: true)
    try expect(single.isPreset, "an opted-in preset lookup uses the Steam item page")
    for badID in ["1234567890&other=1", "1234567890"] {
        do {
            _ = try await browser.lookup(itemID: badID)
            throw TestFailure(message: "reject malformed IDs and responses for another item")
        } catch WorkshopMetadataError.unavailable {}
    }
    let requests = await fixture.requests
    try expect(requests.count, equals: 6, "two pages plus opt-in, three lookups, no duplicate page requests")
    try expect(requests[0], equals: WorkshopBrowseClient.browseURL(for: query), "preserve Steam filters and encoded search")
    try expect(requests[1].absoluteString.contains("p=2"), "prefetch uses Steam's next page")
    try expect(!requests[2].absoluteString.contains("Preset"), "showing presets includes ordinary results")
    try expect(requests[3].path, equals: "/sharedfiles/filedetails", "use Community for direct IDs")
    try expect(WorkshopBrowseMockURLProtocol.requestCount, equals: 0, "do not re-query account results anonymously")
}

func testWorkshopCommunityValidation() throws {
    let empty = try WorkshopCommunityPage(json: Data(#"{"signedIn":false,"currentPage":1,"totalPages":0,"results":[]}"#.utf8))
    try expect(!empty.signedIn && !empty.page.hasNext && empty.page.items.isEmpty, "a guest response cannot establish login")
    for malformed in [
        #"{"currentPage":1,"totalPages":1,"results":[]}"#,
        #"{"signedIn":true,"currentPage":0,"totalPages":1,"results":[]}"#,
        #"{"signedIn":true,"currentPage":1,"totalPages":1,"results":[{"id":"1234567890","appID":431960,"title":"missing tags"}]}"#
    ] {
        do {
            _ = try WorkshopCommunityPage(json: Data(malformed.utf8))
            throw TestFailure(message: "a partial Community response cannot be trusted as an empty page or a non-preset")
        } catch WorkshopBrowseClient.BrowseError.layoutChanged {}
    }
}
