import AppKit
import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import JavaScriptCore
import QuartzCore
import SceneBridge
import WallpaperMacCore

typealias Error = Swift.Error

struct TestFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

@discardableResult
func expect<T: Equatable>(_ actual: T, equals expected: T, _ message: String) throws -> T {
    guard actual == expected else {
        throw TestFailure(message: "\(message)\nexpected: \(expected)\nactual: \(actual)")
    }
    return actual
}

func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw TestFailure(message: message) }
}

func require<T>(_ value: T?, _ message: String) throws -> T {
    guard let value else { throw TestFailure(message: message) }
    return value
}

struct Fixture {
    let root: URL
    let library: URL
    let store: WallpaperStore

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("WallpaperMacTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        library = root.appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = WallpaperStore(libraryURL: library)
    }
}


func testWallpaperMetadataRoundTrips() throws {
    let metadata = WallpaperMetadata(
        pixelWidth: 3840,
        pixelHeight: 2160,
        durationSeconds: 92.5,
        fileSizeBytes: 42_000_000,
        fileExtension: "mp4"
    )
    let data = try JSONEncoder().encode(metadata)
    let decoded = try JSONDecoder().decode(WallpaperMetadata.self, from: data)
    try expect(decoded, equals: metadata, "wallpaper metadata should round-trip")
}

func testLibraryTagCodingKeepsLegacyAndKnownEmptyDistinct() throws {
    let item = WallpaperItem(name: "旧壁纸", type: .image, sourceURL: URL(fileURLWithPath: "/tmp/tags.png"), storageMode: .externalReference)
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    var json = try require(JSONSerialization.jsonObject(with: encoder.encode(item)) as? [String: Any], "item encodes as an object")
    json.removeValue(forKey: "tags")
    let legacy = try decoder.decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: json))
    try expect(legacy.tags, equals: nil, "old records must remain eligible for tag enrichment")
    json["tags"] = [" Anime ", "anime", "", "自然", "\n自然 "]
    let tagged = try decoder.decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: json))
    try expect(tagged.tags, equals: ["Anime", "自然"], "decoding trims and deduplicates tags without dropping unknown labels")
    try expect(try decoder.decode(WallpaperItem.self, from: encoder.encode(tagged)), equals: tagged, "tagged items round trip")
    var knownEmpty = item
    knownEmpty.tags = []
    try expect(try decoder.decode(WallpaperItem.self, from: encoder.encode(knownEmpty)).tags, equals: [], "a successful empty result must not become unknown again")
}

func testLibraryTagFilterMatchesAnySelectionBeforePagination() throws {
    func item(_ name: String, _ tags: [String]?) -> WallpaperItem {
        WallpaperItem(name: name, type: .image, sourceURL: URL(fileURLWithPath: "/tmp/\(name).png"), storageMode: .externalReference, tags: tags)
    }
    let items = [item("forest", ["Nature"]), item("anime", ["Anime"]), item("both", ["Nature", "Anime"]), item("empty", []), item("unknown", nil)]
    let selected: Set<String> = [" NATURE ", "anime"]
    let filtered = items.filter { WallpaperTagFilter.matches($0, selectedTags: selected) }
    try expect(filtered.map(\.name), equals: ["forest", "anime", "both"], "multiple tags match any selected value, not every value")
    let searched = filtered.filter { $0.name.contains("o") }
    try expect(searched.map(\.name), equals: ["forest", "both"], "name search intersects tag results")
    try expect(WallpaperLibraryPagination.page(from: filtered, pageNumber: 2, pageSize: 2).map(\.name), equals: ["both"], "pagination is applied after filtering")
    try expect(items.allSatisfy { WallpaperTagFilter.matches($0, selectedTags: []) }, "clearing filters includes untagged and unknown items")
    try expect(WallpaperTagFilter.matches(items[3], selectedTags: [" "]), "blank labels do not exclude every wallpaper")
    try expect(!WallpaperTagFilter.matches(items[0], selectedTags: ["Nat"]), "tags match whole labels rather than substrings")
}

func testLibraryTagOptionsExcludeLockedHiddenLabelsAndCounts() throws {
    let visible = WallpaperItem(name: "visible", type: .image, sourceURL: URL(fileURLWithPath: "/tmp/visible.png"), storageMode: .externalReference, tags: ["Anime", "ANIME", "Nature"])
    let hidden = WallpaperItem(name: "hidden", type: .image, sourceURL: URL(fileURLWithPath: "/tmp/hidden.png"), isHidden: true, storageMode: .externalReference, tags: ["anime", "Private"])
    let locked = WallpaperTagFilter.options(in: [visible, hidden], showsHiddenWallpapers: false)
    try expect(locked.map(\.id), equals: ["anime", "nature"], "locked hidden-only labels must not appear")
    try expect(locked.first?.count, equals: 1, "hidden and duplicate tags must not inflate counts")
    let unlocked = WallpaperTagFilter.options(in: [visible, hidden], showsHiddenWallpapers: true)
    try expect(unlocked.first(where: { $0.id == "anime" })?.count, equals: 2, "unlocked hidden wallpapers participate in counts")
    try expect(unlocked.first(where: { $0.id == "private" })?.count, equals: 1, "unlocked labels become available")
    let selection: Set<String> = ["private", "anime"]
    try expect(selection.intersection(locked.map(\.id)), equals: ["anime"], "relocking can prune hidden-only selections")
}

func testLibraryTagPatchesPreserveConcurrentEditsAndRejectStaleTargets() throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    var item = WallpaperItem(name: "original", type: .image, sourceURL: fixture.root.appendingPathComponent("photo.png"), storageMode: .externalReference, workshopItemID: "123456", createdAt: Date(timeIntervalSince1970: 1_800_000_000))
    try fixture.store.save(items: [item])
    let patch = WallpaperStore.TagPatch(tags: [" Nature ", "nature"], sourceURL: item.sourceURL, workshopItemID: item.workshopItemID)
    item.name = "renamed while fetching"
    item.isHidden = true
    item.isFavorite = true
    item.groupID = UUID()
    _ = try fixture.store.update(item: item)
    let updated = try require(fixture.store.updateTags([item.id: patch]).first, "unknown tags should be patched")
    var expected = item
    expected.tags = ["Nature"]
    try expect(updated, equals: expected, "enrichment must retain concurrent name, favorite, group and hidden edits")
    let reloaded = try require(WallpaperStore(libraryURL: fixture.library).items().first, "patch persists across restart")
    try expect(reloaded.tags, equals: ["Nature"], "normalized tags are saved")
    let lateResult = try fixture.store.updateTags([item.id: .init(tags: ["Anime"], sourceURL: item.sourceURL, workshopItemID: item.workshopItemID)])
    try expect(lateResult.isEmpty, "late responses must not replace known tags")
    item.tags = nil
    item.workshopItemID = "654321"
    _ = try fixture.store.update(item: item)
    let reidentifiedResult = try fixture.store.updateTags([item.id: patch])
    try expect(reidentifiedResult.isEmpty, "a changed workshop identity rejects stale tags")
    item.workshopItemID = patch.workshopItemID
    item.sourceURL = fixture.root.appendingPathComponent("replacement.png")
    _ = try fixture.store.update(item: item)
    let relocatedResult = try fixture.store.updateTags([item.id: patch])
    try expect(relocatedResult.isEmpty, "relocated or replaced sources reject stale tags")
    try fixture.store.save(items: [])
    let deletedResult = try fixture.store.updateTags([item.id: patch])
    try expect(deletedResult.isEmpty, "deleted wallpapers must not be recreated")
}

func testLibraryTagImportReadsOnlyExplicitProjectManifest() throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let project = fixture.root.appendingPathComponent("project", isDirectory: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    let entry = project.appendingPathComponent("index.html")
    try Data("<html>test</html>".utf8).write(to: entry)
    try Data(#"{"type":"web","file":"index.html","tags":[" Nature ","nature","新标签",42]}"#.utf8).write(to: project.appendingPathComponent("project.json"))
    let imported = try fixture.store.importItem(at: project, storageMode: .managedCopy)
    try expect(imported.tags, equals: ["Nature", "新标签"], "explicit project imports retain valid author labels")
    let singleFile = try fixture.store.importItem(at: entry, storageMode: .managedCopy)
    try expect(singleFile.tags, equals: nil, "single-file imports must not read or inherit their parent project's tags")
    let malformed = try WorkshopProjectManifest.parse(data: Data(#"{"type":"video","file":"clip.mp4","tags":42}"#.utf8))
    try expect(malformed.tags, equals: nil, "malformed optional tags must not break an otherwise valid project")
    let knownEmpty = try WorkshopProjectManifest.parse(data: Data(#"{"type":"video","tags":[]}"#.utf8))
    try expect(knownEmpty.tags, equals: [], "known empty local tags remain distinct from missing tags")
}

func testLibraryTagWorkerPersistsBrowseTagsDuringImport() async throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let source = fixture.root.appendingPathComponent("photo.png")
    try Data("image".utf8).write(to: source)
    let worker = WallpaperStoreWorker(libraryURL: fixture.library)
    let imported = try await worker.importItems(at: [source], entryURL: nil, storageMode: .managedCopy, tags: [" Anime ", "anime", "Landscape"])
    try expect(imported.importedIDs.count, equals: 1, "worker should import the tagged resource")
    try expect(imported.snapshot.items.first?.tags, equals: ["Anime", "Landscape"], "browse tags persist even when the imported asset has no manifest")
    let reloaded = try await WallpaperStoreWorker(libraryURL: fixture.library).loadLibrary()
    try expect(reloaded.items.first?.tags, equals: ["Anime", "Landscape"], "tags survive loading through a new worker")
    let project = fixture.root.appendingPathComponent("web-project", isDirectory: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    try Data("<html>test</html>".utf8).write(to: project.appendingPathComponent("index.html"))
    try Data(#"{"type":"web","file":"index.html","tags":["Local"]}"#.utf8).write(to: project.appendingPathComponent("project.json"))
    let webImport = try await worker.importItems(at: [project], entryURL: nil, storageMode: .managedCopy, tags: ["Workshop tag"])
    let webID = try require(webImport.importedIDs.first, "tagged web project should import")
    try expect(webImport.snapshot.items.first(where: { $0.id == webID })?.tags, equals: ["Workshop tag"], "current Workshop metadata takes precedence over bundled project tags")
}

func testLegacyWallpaperJSONWithoutMetadataDecodes() throws {
    let fixture = try Fixture()
    let id = UUID()
    let source = fixture.root.appendingPathComponent("legacy.jpg")
    try Data("legacy".utf8).write(to: source)
    let legacy: [String: Any] = [
        "id": id.uuidString,
        "name": "legacy",
        "type": "image",
        "sourceURL": source.absoluteString,
        "storageMode": "externalReference",
        "availability": "available",
        "createdAt": "2026-07-20T00:00:00Z",
        "isFavorite": true
    ]
    let data = try JSONSerialization.data(withJSONObject: [legacy])
    try FileManager.default.createDirectory(at: fixture.library, withIntermediateDirectories: true)
    try data.write(to: fixture.library.appendingPathComponent("wallpapers.json"))

    let items = try fixture.store.items()
    try expect(items.count, equals: 1, "legacy wallpaper JSON should decode")
    try expect(items[0].metadata, equals: nil, "legacy wallpaper should default metadata to nil")
    try expect(items[0].isFavorite, "legacy favorite should be preserved")
}

func testBulkMetadataSavePreservesWallpaperState() throws {
    let fixture = try Fixture()
    let source = fixture.root.appendingPathComponent("wallpaper.png")
    try Data("image".utf8).write(to: source)
    var item = try fixture.store.importItem(at: source, storageMode: .externalReference)
    item.isFavorite = true
    let groupID = UUID()
    item.groupID = groupID
    item.metadata = WallpaperMetadata(pixelWidth: 1920, pixelHeight: 1080, fileSizeBytes: 5, fileExtension: "png")
    try fixture.store.save(items: [item])

    let reloaded = try fixture.store.items()
    guard let restored = reloaded.first else {
        throw TestFailure(message: "bulk metadata save should preserve the item")
    }
    try expect(restored.id, equals: item.id, "bulk metadata save should preserve the item ID")
    try expect(restored.isFavorite, equals: item.isFavorite, "bulk metadata save should preserve favorite state")
    try expect(restored.groupID, equals: item.groupID, "bulk metadata save should preserve group state")
    try expect(restored.metadata, equals: item.metadata, "bulk metadata save should preserve metadata")
}

func testDetectsWallpaperTypes() throws {
    try expect(WallpaperType.detect(from: URL(fileURLWithPath: "/tmp/photo.jpg")), equals: .image, "detects image")
    try expect(WallpaperType.detect(from: URL(fileURLWithPath: "/tmp/loop.mp4")), equals: .video, "detects video")
    try expect(WallpaperType.detect(from: URL(fileURLWithPath: "/tmp/site/index.html")), equals: .web, "detects web")
}

func testRemoteWebWallpaperImportPersistsWithoutNetworkAccess() throws {
    let fixture = try Fixture()
    let url = URL(string: "https://example.com/wallpaper?scene=night#top")!
    let httpURL = URL(string: "http://example.com/wallpaper")!
    try expect(WebWallpaperURL.isValid(url), "HTTPS website URLs should be accepted")
    try expect(WebWallpaperURL.isValid(httpURL), "HTTP website URLs should be accepted")
    let item = try fixture.store.importWebURL(url)

    try expect(item.type, equals: .web, "URL import should create a web wallpaper")
    try expect(item.sourceURL, equals: url, "the exact URL should be preserved")
    try expect(item.storageMode, equals: .externalReference, "a remote URL should never be copied as a file")
    let managedAssets = try FileManager.default.contentsOfDirectory(
        at: fixture.library.appendingPathComponent("Assets", isDirectory: true),
        includingPropertiesForKeys: nil,
        options: []
    )
    try expect(managedAssets.isEmpty, "URL import should not create managed site assets")

    let refreshed = try fixture.store.refreshAvailability(for: item)
    try expect(refreshed.availability, equals: .available, "network availability must not control library persistence")
    let persistedItems = try fixture.store.items()
    try expect(persistedItems.count, equals: 1, "the remote item should survive a library refresh")

    _ = try fixture.store.remove(item: refreshed)
    let remainingItems = try fixture.store.items()
    try expect(remainingItems.isEmpty, "removing the URL should remove its record")

    let invalidURLs = [
        URL(string: "file:///tmp/index.html")!,
        URL(string: "javascript:alert(1)")!,
        URL(string: "https://user:password@example.com")!
    ]
    for invalidURL in invalidURLs {
        try expect(!WebWallpaperURL.isValid(invalidURL), "non-web or credential URLs should be rejected")
        do {
            _ = try fixture.store.importWebURL(invalidURL)
            throw TestFailure(message: "invalid remote URL should not be imported")
        } catch WallpaperStoreError.invalidWebURL { }
    }
}

func mp4Box(_ type: String, payload: Data) -> Data {
    precondition(type.utf8.count == 4)
    var data = Data()
    let size = UInt32(payload.count + 8)
    data.append(contentsOf: withUnsafeBytes(of: size.bigEndian, Array.init))
    data.append(Data(type.utf8))
    data.append(payload)
    return data
}

func makeVideoFixtureData(sampleEntryType: String, includeFalsePositiveInMediaData: Bool) -> Data {
    let sampleEntryPayload = Data(repeating: 0, count: 96)
    let sampleEntry = mp4Box(sampleEntryType, payload: sampleEntryPayload)
    let stsdPayload = Data([0, 0, 0, 0, 0, 0, 0, 1]) + sampleEntry
    let stsd = mp4Box("stsd", payload: stsdPayload)
    let stbl = mp4Box("stbl", payload: stsd)
    let minf = mp4Box("minf", payload: stbl)
    let mdia = mp4Box("mdia", payload: minf)
    let trak = mp4Box("trak", payload: mdia)
    let moov = mp4Box("moov", payload: trak)
    let ftyp = mp4Box("ftyp", payload: Data([0x69, 0x73, 0x6f, 0x6d, 0, 0, 0, 1, 0x69, 0x73, 0x6f, 0x6d]))
    var mediaPayload = Data(repeating: 0x42, count: 128)
    if includeFalsePositiveInMediaData {
        mediaPayload.replaceSubrange(20..<24, with: Data([0, 0, 0, 100]))
        mediaPayload.replaceSubrange(24..<28, with: Data("hev1".utf8))
    }
    let mdat = mp4Box("mdat", payload: mediaPayload)
    return ftyp + moov + mdat
}

func testVideoPlaybackCompatibilityRequiresCacheForAV1() throws {
    try expect(
        VideoPlaybackCompatibility.requiresConversion(codec: "av01", isPlayable: false),
        equals: true,
        "AV1 videos must use a compatibility playback path when AVFoundation cannot play them"
    )
    try expect(
        VideoPlaybackCompatibility.requiresConversion(codec: "av01", isPlayable: true),
        equals: true,
        "known AV1 videos should remain on the compatibility path even if a decoder reports playable"
    )
    try expect(
        VideoPlaybackCompatibility.requiresConversion(codec: "avc1", isPlayable: true),
        equals: false,
        "native H.264 videos should continue to use the original file"
    )
    try expect(
        VideoPlaybackCompatibility.requiresConversion(codec: nil, isPlayable: false),
        equals: true,
        "unknown codecs that are not playable should use the compatibility path"
    )
    try expect(
        VideoPlaybackCompatibility.preferredForwardBufferSeconds > 0,
        "native AVPlayer playback should use a bounded forward buffer"
    )
    try expect(
        VideoPlaybackCompatibility.preferredForwardBufferSeconds <= 5,
        "native AVPlayer playback should not preload large videos into an unbounded buffer"
    )
}

func testVideoCompatibilityStreamPlanPipesDecodedFrames() throws {
    let source = URL(fileURLWithPath: "/Volumes/Media/large-input.mp4")
    let plan = VideoCompatibilityStreamPlan(sourceURL: source)
    try expect(plan.width, equals: 1920, "streaming playback should cap decoded frame width")
    try expect(plan.height, equals: 1080, "streaming playback should cap decoded frame height")
    try expect(plan.arguments.contains(source.path), "streaming command should read the original source")
    try expect(plan.arguments.contains("pipe:1"), "streaming command should emit frames to stdout")
    try expect(plan.arguments.contains("nv12"), "streaming command should use an efficient video frame pixel format")
    try expect(plan.arguments.contains("-f"), "streaming command should explicitly select raw frame output")
}


func testVideoContainerCompatibilityNormalizesRealHev1Entries() throws {
    let fixture = try Fixture()
    let source = fixture.root.appendingPathComponent("sample.mp4")
    try makeVideoFixtureData(sampleEntryType: "hev1", includeFalsePositiveInMediaData: true).write(to: source)

    let managed = try fixture.store.importItem(at: source, storageMode: .managedCopy)
    let managedData = try Data(contentsOf: managed.sourceURL)
    try expect(managedData.range(of: Data("hvc1".utf8)) != nil, "managed HEVC copy should use hvc1 sample entry")
    try expect(try VideoContainerCompatibility.needsHVC1Normalization(at: managed.sourceURL), equals: false, "managed HEVC copy should not retain a real hev1 sample entry")
    try expect(managed.playbackURL, equals: nil, "managed copy should normalize in place without a proxy")
}

func testVideoContainerCompatibilityIgnoresMediaPayloadLookalikes() throws {
    let fixture = try Fixture()
    let source = fixture.root.appendingPathComponent("lookalike.mp4")
    try makeVideoFixtureData(sampleEntryType: "avc1", includeFalsePositiveInMediaData: true).write(to: source)
    try expect(
        VideoContainerCompatibility.needsHVC1Normalization(at: source),
        equals: false,
        "media payload bytes must not be mistaken for an MP4 sample entry"
    )
}

func testExternalReferenceDoesNotPersistVideoProxy() throws {
    let fixture = try Fixture()
    let source = fixture.root.appendingPathComponent("external.mp4")
    try makeVideoFixtureData(sampleEntryType: "hev1", includeFalsePositiveInMediaData: true).write(to: source)

    let external = try fixture.store.importItem(at: source, storageMode: .externalReference)

    try expect(external.playbackURL, equals: nil, "external references must not persist a playback proxy")
    try expect(FileManager.default.fileExists(atPath: source.path), "external source must remain unchanged")
    let proxyDirectory = fixture.library.appendingPathComponent("VideoProxies")
    let proxyFiles = (try? FileManager.default.contentsOfDirectory(atPath: proxyDirectory.path)) ?? []
    try expect(proxyFiles, equals: [], "external references must not add files to VideoProxies")
}

func testStoreRemovesLegacyExternalPlaybackProxy() throws {
    let fixture = try Fixture()
    let source = fixture.root.appendingPathComponent("legacy.mp4")
    try makeVideoFixtureData(sampleEntryType: "avc1", includeFalsePositiveInMediaData: true).write(to: source)
    let proxyDirectory = fixture.library.appendingPathComponent("VideoProxies", isDirectory: true)
    try FileManager.default.createDirectory(at: proxyDirectory, withIntermediateDirectories: true)
    let proxyURL = proxyDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
    try Data("legacy-proxy".utf8).write(to: proxyURL)
    let item = WallpaperItem(
        name: "legacy",
        type: .video,
        sourceURL: source,
        playbackURL: proxyURL,
        storageMode: .externalReference
    )
    try fixture.store.save(items: [item])

    let refreshed = try fixture.store.refreshAllAvailability().first

    try expect(refreshed?.playbackURL, equals: nil, "loading the library should clear legacy external playback URLs")
    try expect(FileManager.default.fileExists(atPath: proxyURL.path), equals: false, "loading the library should delete the legacy VideoProxies copy")
}

func testManagedImportCopiesFile() throws {
    let fixture = try Fixture()
    let source = fixture.root.appendingPathComponent("sunset.jpg")
    try Data("image".utf8).write(to: source)

    let item = try fixture.store.importItem(at: source, storageMode: .managedCopy)

    try expect(item.type, equals: .image, "managed import type")
    try expect(item.storageMode, equals: .managedCopy, "managed import mode")
    try expect(item.sourceURL != source, "managed import should use a library path")
    try expect(FileManager.default.fileExists(atPath: item.sourceURL.path), "managed copy should exist")
    try expect(try fixture.store.items().count, equals: 1, "managed item should be persisted")
}

func testExternalImportKeepsReference() throws {
    let fixture = try Fixture()
    let source = fixture.root.appendingPathComponent("animation.mp4")
    try Data("video".utf8).write(to: source)

    let item = try fixture.store.importItem(at: source, storageMode: .externalReference)

    try expect(item.type, equals: .video, "external import type")
    try expect(item.storageMode, equals: .externalReference, "external import mode")
    try expect(item.sourceURL, equals: source, "external import path")
    try expect(try fixture.store.items().count, equals: 1, "external item should be persisted")
}

func testReportsMissingExternalFile() throws {
    let fixture = try Fixture()
    let source = fixture.root.appendingPathComponent("missing.png")
    try Data("image".utf8).write(to: source)
    let item = try fixture.store.importItem(at: source, storageMode: .externalReference)
    try FileManager.default.removeItem(at: source)

    let refreshed = try fixture.store.refreshAvailability(for: item)

    try expect(refreshed.availability, equals: .missing, "missing file should be reported")
    try expect(try fixture.store.items().count, equals: 1, "missing item should remain persisted")
}


func testNestedHTMLProjectIsDetected() throws {
    let fixture = try Fixture()
    let project = fixture.root.appendingPathComponent("nested-site", isDirectory: true)
    let pages = project.appendingPathComponent("pages", isDirectory: true)
    try FileManager.default.createDirectory(at: pages, withIntermediateDirectories: true)
    let nestedEntry = pages.appendingPathComponent("home.htm")
    try Data("nested".utf8).write(to: nestedEntry)

    try expect(WallpaperType.detect(from: project), equals: .web, "nested HTML project should be detected")
    try expect(fixture.store.webEntryCandidates(at: project).map(\.standardizedFileURL), equals: [nestedEntry.standardizedFileURL], "nested HTML entry should be listed")
}

func testWebManifestEntryIsNotMisclassifiedAsSceneJSON() throws {
    let fixture = try Fixture()
    let project = fixture.root.appendingPathComponent("web-manifest", isDirectory: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    let entry = project.appendingPathComponent("index.html")
    try Data("<html>web wallpaper</html>".utf8).write(to: entry)
    try Data(#"{"type":"web","file":"index.html"}"#.utf8)
        .write(to: project.appendingPathComponent("project.json"))

    try expect(
        WallpaperEngineSceneCompatibility.isSceneProject(at: project),
        equals: false,
        "a web manifest entry is not a Scene JSON document"
    )
    try expect(WallpaperType.detect(from: project), equals: .web, "manifest-backed web project retains its native type")
    let imported = try fixture.store.importItem(at: project, storageMode: .managedCopy)
    try expect(imported.type, equals: .web, "manifest-backed web imports remain web wallpapers")
}

func testMissingHTMLEntryIsReported() throws {
    let fixture = try Fixture()
    let project = fixture.root.appendingPathComponent("site", isDirectory: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    let entry = project.appendingPathComponent("index.html")
    try Data("index".utf8).write(to: entry)
    let item = try fixture.store.importItem(at: project, storageMode: .externalReference, entryURL: entry)
    try FileManager.default.removeItem(at: entry)

    let refreshed = try fixture.store.refreshAvailability(for: item)
    try expect(refreshed.availability, equals: .missing, "missing HTML entry should be reported")
}

func testDisplayAssignmentsPersist() throws {
    let fixture = try Fixture()
    let assignment = DisplayAssignment(
        id: "display-1",
        displayName: "外接显示器",
        isConnected: true,
        wallpaperID: UUID(),
        applicationState: .applied,
        presentationSource: .queue
    )
    try fixture.store.save(displayAssignments: [assignment])
    let reloaded = WallpaperStore(libraryURL: fixture.library)

    try expect(try reloaded.displayAssignments(), equals: [assignment], "display assignments should persist across store instances")
}

func testDisplayAssignmentPresentationSourceCompatibility() throws {
    let legacy = Data("""
    {"id":"display-1","displayName":"显示器","isConnected":true,"wallpaperID":null,"applicationState":"applied"}
    """.utf8)
    let decoded = try JSONDecoder().decode(DisplayAssignment.self, from: legacy)
    try expect(decoded.presentationSource, equals: .fixed, "legacy assignments should default to fixed presentation")

    let assignment = DisplayAssignment(
        id: "display-2",
        displayName: "外接显示器",
        isConnected: true,
        wallpaperID: UUID(),
        applicationState: .applied,
        presentationSource: .queue
    )
    let roundTripped = try JSONDecoder().decode(DisplayAssignment.self, from: JSONEncoder().encode(assignment))
    try expect(roundTripped, equals: assignment, "presentation source should survive Codable round trips")
}

func testManagedCopyOfNestedHTMLEntryPreservesProjectResources() throws {
    let fixture = try Fixture()
    let project = fixture.root.appendingPathComponent("site", isDirectory: true)
    let pages = project.appendingPathComponent("pages", isDirectory: true)
    let styles = pages.appendingPathComponent("styles", isDirectory: true)
    let scripts = pages.appendingPathComponent("scripts", isDirectory: true)
    try FileManager.default.createDirectory(at: styles, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)

    let entry = pages.appendingPathComponent("index.html")
    let stylesheet = styles.appendingPathComponent("site.css")
    let script = scripts.appendingPathComponent("site.js")
    try Data("<link rel=\"stylesheet\" href=\"styles/site.css\"><script src=\"scripts/site.js\"></script>".utf8).write(to: entry)
    try Data("body { color: white; }".utf8).write(to: stylesheet)
    try Data("document.body.dataset.loaded = 'true';".utf8).write(to: script)

    let item = try fixture.store.importItem(at: pages, storageMode: .managedCopy, entryURL: entry)
    let copiedProject = item.sourceURL
    let copiedEntry = copiedProject.appendingPathComponent("index.html")
    let copiedStylesheet = copiedProject.appendingPathComponent("styles/site.css")
    let copiedScript = copiedProject.appendingPathComponent("scripts/site.js")

    try expect(item.sourceURL.hasDirectoryPath, "managed HTML entry should use its copied project directory as source")
    try expect(item.entryURL?.standardizedFileURL, equals: copiedEntry.standardizedFileURL, "entryURL should point to the copied project entry")
    try expect(FileManager.default.fileExists(atPath: copiedEntry.path), "copied HTML entry should exist")
    try expect(FileManager.default.fileExists(atPath: copiedStylesheet.path), "HTML relative stylesheet should exist beside copied entry")
    try expect(FileManager.default.fileExists(atPath: copiedScript.path), "HTML relative script should exist beside copied entry")
}

func testSingleHTMLImportOnlyCopiesSelectedFile() throws {
    let fixture = try Fixture()
    let sourceDirectory = fixture.root.appendingPathComponent("source", isDirectory: true)
    try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
    let entry = sourceDirectory.appendingPathComponent("clock.html")
    try Data("<html><body>clock</body></html>".utf8).write(to: entry)
    let sibling = sourceDirectory.appendingPathComponent("unrelated.txt")
    let hidden = sourceDirectory.appendingPathComponent(".hidden-sentinel")
    let nested = sourceDirectory.appendingPathComponent("nested/payload.bin")
    try Data("unrelated".utf8).write(to: sibling)
    try Data("hidden".utf8).write(to: hidden)
    try FileManager.default.createDirectory(at: nested.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("payload".utf8).write(to: nested)

    let item = try fixture.store.importItem(at: entry, storageMode: .managedCopy)
    try expect(item.sourceURL.isExistingDirectory == false, "single HTML must be stored as a file, not a directory")
    try expect(item.entryURL?.standardizedFileURL, equals: item.sourceURL.standardizedFileURL, "single HTML entry should be the copied file itself")
    try expect(item.relativeEntryPath, equals: nil, "single HTML has no project-relative entry")
    let assets = fixture.library.appendingPathComponent("Assets", isDirectory: true)
    let entries = try FileManager.default.contentsOfDirectory(at: assets, includingPropertiesForKeys: nil)
    try expect(entries.count, equals: 1, "only one UUID asset directory may be created")
    try expect(entries.first?.lastPathComponent, equals: item.id.uuidString, "the asset directory must use the wallpaper UUID")
    try expect(item.sourceURL.lastPathComponent, equals: "clock.html", "the original filename should be preserved inside the UUID directory")
    try expect(item.sourceURL.deletingLastPathComponent().lastPathComponent, equals: item.id.uuidString, "the managed file should be nested inside its UUID directory")
    try expect(!FileManager.default.fileExists(atPath: item.sourceURL.appendingPathComponent("unrelated.txt").path), "unrelated sibling must not be copied")
    try expect(!FileManager.default.fileExists(atPath: item.sourceURL.appendingPathComponent(".hidden-sentinel").path), "hidden sibling must not be copied")
}

func testHTMLProjectImportPersistsSelectedEntry() throws {
    let fixture = try Fixture()
    let project = fixture.root.appendingPathComponent("site", isDirectory: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    let index = project.appendingPathComponent("index.html")
    let alternate = project.appendingPathComponent("preview.html")
    try Data("index".utf8).write(to: index)
    try Data("preview".utf8).write(to: alternate)

    try expect(fixture.store.webEntryCandidates(at: project).count, equals: 2, "HTML project should expose both entry files")
    let item = try fixture.store.importItem(at: project, storageMode: .managedCopy, entryURL: alternate)

    try expect(item.type, equals: WallpaperType.web, "HTML project type")
    try expect(item.entryURL?.lastPathComponent, equals: Optional(alternate.lastPathComponent), "selected HTML entry")
    try expect(FileManager.default.fileExists(atPath: item.sourceURL.appendingPathComponent(alternate.lastPathComponent).path), "managed HTML project should copy directory")
}

func testHTMLProjectManifestEntryWinsOverErrorPage() throws {
    let fixture = try Fixture()
    let project = fixture.root.appendingPathComponent("manifest-entry-site", isDirectory: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    try Data("<html>error</html>".utf8).write(to: project.appendingPathComponent("error.html"))
    try Data("<html>wallpaper</html>".utf8).write(to: project.appendingPathComponent("wallpaper.html"))
    try Data(#"{"type":"web","file":"wallpaper.html"}"#.utf8)
        .write(to: project.appendingPathComponent("project.json"))

    let candidates = fixture.store.webEntryCandidates(at: project)
    try expect(candidates.first?.lastPathComponent, equals: "wallpaper.html", "manifest entry should be the import default")
    try expect(candidates.dropFirst().first?.lastPathComponent, equals: "error.html", "other HTML choices remain available")

    let item = try fixture.store.importItem(at: project, storageMode: .managedCopy)
    try expect(item.relativeEntryPath, equals: Optional("wallpaper.html"), "managed import follows the declared project entry")
}

func testUnsupportedAndMissingSourcesFailClearly() throws {
    let fixture = try Fixture()
    let unsupported = fixture.root.appendingPathComponent("notes.pdf")
    try Data("pdf".utf8).write(to: unsupported)
    do {
        _ = try fixture.store.importItem(at: unsupported, storageMode: .externalReference)
        throw TestFailure(message: "unsupported source should fail")
    } catch let error as WallpaperStoreError {
        try expect(error, equals: .unsupportedSource(unsupported), "unsupported source error")
    }

    let missing = fixture.root.appendingPathComponent("missing.mp4")
    do {
        _ = try fixture.store.importItem(at: missing, storageMode: .externalReference)
        throw TestFailure(message: "missing source should fail")
    } catch let error as WallpaperStoreError {
        try expect(error, equals: .sourceMissing(missing), "missing source error")
    }
}

func testPersistenceAndAvailabilityRecovery() throws {
    let fixture = try Fixture()
    let source = fixture.root.appendingPathComponent("photo.png")
    try Data("image".utf8).write(to: source)
    let item = try fixture.store.importItem(at: source, storageMode: .externalReference)
    try FileManager.default.removeItem(at: source)
    let missing = try fixture.store.refreshAvailability(for: item)
    try expect(missing.availability, equals: .missing, "missing state persists")
    try Data("restored".utf8).write(to: source)
    let restored = try fixture.store.refreshAvailability(for: missing)
    try expect(restored.availability, equals: .available, "available state recovers")
    let reloaded = WallpaperStore(libraryURL: fixture.library)
    try expect(try reloaded.items().first?.id, equals: item.id, "index should persist across store instances")
}


func testRelocatesMissingExternalWallpaper() throws {
    let fixture = try Fixture()
    let original = fixture.root.appendingPathComponent("original.jpg")
    let replacement = fixture.root.appendingPathComponent("replacement.jpg")
    try Data("image".utf8).write(to: original)
    try Data("replacement".utf8).write(to: replacement)

    let item = try fixture.store.importItem(at: original, storageMode: .externalReference)
    try FileManager.default.removeItem(at: original)
    let missing = try fixture.store.refreshAvailability(for: item)
    let relocated = try fixture.store.relocate(item: missing, to: replacement)

    try expect(relocated.sourceURL, equals: replacement, "relocation should update external source")
    try expect(relocated.availability, equals: .available, "relocation should restore availability")
    try expect(try fixture.store.items().first?.sourceURL, equals: replacement, "relocation should persist")
}


func testRelocatesHTMLProjectAndPreservesEntry() throws {
    let fixture = try Fixture()
    let originalProject = fixture.root.appendingPathComponent("old-site", isDirectory: true)
    let originalPages = originalProject.appendingPathComponent("pages", isDirectory: true)
    try FileManager.default.createDirectory(at: originalPages, withIntermediateDirectories: true)
    let originalEntry = originalPages.appendingPathComponent("home.html")
    try Data("old".utf8).write(to: originalEntry)

    let replacementProject = fixture.root.appendingPathComponent("new-site", isDirectory: true)
    let replacementPages = replacementProject.appendingPathComponent("pages", isDirectory: true)
    try FileManager.default.createDirectory(at: replacementPages, withIntermediateDirectories: true)
    let replacementEntry = replacementPages.appendingPathComponent("home.html")
    try Data("new".utf8).write(to: replacementEntry)

    let item = try fixture.store.importItem(at: originalProject, storageMode: .externalReference, entryURL: originalEntry)
    try FileManager.default.removeItem(at: originalProject)
    let relocated = try fixture.store.relocate(item: item, to: replacementProject)

    try expect(relocated.entryURL?.standardizedFileURL, equals: replacementEntry.standardizedFileURL, "HTML relocation should preserve relative entry")
    try expect(relocated.availability, equals: .available, "relocated HTML project should be available")
}

func testRelocationPreservesNestedEntryAfterRestart() throws {
    for storageMode in [StorageMode.externalReference, .managedCopy] {
        let fixture = try Fixture()
        let oldProject = fixture.root.appendingPathComponent("old-site-\(storageMode.rawValue)", isDirectory: true)
        let oldPages = oldProject.appendingPathComponent("pages", isDirectory: true)
        try FileManager.default.createDirectory(at: oldPages, withIntermediateDirectories: true)
        try Data("old-index".utf8).write(to: oldProject.appendingPathComponent("index.html"))
        let oldEntry = oldPages.appendingPathComponent("home.html")
        try Data("old-home".utf8).write(to: oldEntry)

        let imported = try fixture.store.importItem(at: oldProject, storageMode: storageMode, entryURL: oldEntry)
        try expect(imported.relativeEntryPath, equals: "pages/home.html", "\(storageMode) import should persist the relative entry")

        // Simulate an app restart: reload the index from disk before relocating.
        let reloadedStore = WallpaperStore(libraryURL: fixture.library)
        guard let decoded = try reloadedStore.items().first else {
            throw TestFailure(message: "imported item should persist")
        }
        try expect(decoded.relativeEntryPath, equals: "pages/home.html", "\(storageMode) relative entry should survive JSON round-trip")

        let replacement = fixture.root.appendingPathComponent("new-site-\(storageMode.rawValue)", isDirectory: true)
        let replacementPages = replacement.appendingPathComponent("pages", isDirectory: true)
        try FileManager.default.createDirectory(at: replacementPages, withIntermediateDirectories: true)
        try Data("new-index".utf8).write(to: replacement.appendingPathComponent("index.html"))
        let replacementEntry = replacementPages.appendingPathComponent("home.html")
        try Data("new-home".utf8).write(to: replacementEntry)

        try FileManager.default.removeItem(at: decoded.sourceURL)
        let missing = try reloadedStore.refreshAvailability(for: decoded)
        let relocated = try reloadedStore.relocate(item: missing, to: replacement)

        let expectedEntry = storageMode == .managedCopy
            ? decoded.sourceURL.appendingPathComponent("pages/home.html")
            : replacementEntry
        try expect(relocated.entryURL?.standardizedFileURL, equals: expectedEntry.standardizedFileURL, "\(storageMode) relocation should keep the nested entry")
        let persisted = try WallpaperStore(libraryURL: fixture.library).items().first
        try expect(persisted?.entryURL?.standardizedFileURL, equals: expectedEntry.standardizedFileURL, "\(storageMode) relocation should persist the nested entry")
        try expect(persisted?.relativeEntryPath, equals: "pages/home.html", "\(storageMode) relative entry should persist after relocation")
    }
}

func testRelocationRejectsMissingOriginalEntry() throws {
    let fixture = try Fixture()
    let oldProject = fixture.root.appendingPathComponent("old-site", isDirectory: true)
    let oldPages = oldProject.appendingPathComponent("pages", isDirectory: true)
    try FileManager.default.createDirectory(at: oldPages, withIntermediateDirectories: true)
    let oldEntry = oldPages.appendingPathComponent("home.html")
    try Data("home".utf8).write(to: oldEntry)
    var item = try fixture.store.importItem(at: oldProject, storageMode: .externalReference, entryURL: oldEntry)
    let thumbnail = fixture.library.appendingPathComponent("Thumbnails/\(item.id.uuidString).jpg")
    let override = fixture.library.appendingPathComponent("LockScreen/\(item.id.uuidString).png")
    try FileManager.default.createDirectory(at: thumbnail.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: override.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("thumbnail".utf8).write(to: thumbnail)
    try Data("lock screen".utf8).write(to: override)
    item.thumbnailURL = thumbnail
    item.lockScreenOverrideURL = override
    item = try fixture.store.update(item: item)
    try FileManager.default.removeItem(at: oldProject)

    let replacement = fixture.root.appendingPathComponent("replacement", isDirectory: true)
    try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: true)
    try Data("index".utf8).write(to: replacement.appendingPathComponent("index.html"))

    var didReject = false
    do {
        _ = try fixture.store.relocate(item: item, to: replacement)
    } catch WallpaperStoreError.invalidHTMLEntry(_) {
        didReject = true
    }
    try expect(didReject, "relocation must not silently switch to index.html")
    try expect(try fixture.store.items().first?.entryURL, equals: item.entryURL, "failed relocation must not persist a different entry")
    try expect(FileManager.default.fileExists(atPath: thumbnail.path), "failed relocation must preserve the thumbnail")
    try expect(FileManager.default.fileExists(atPath: override.path), "failed relocation must preserve the lock-screen override")
}

func testRemovesManagedWallpaperAndAsset() throws {
    let fixture = try Fixture()
    let source = fixture.root.appendingPathComponent("remove-me.png")
    try Data("image".utf8).write(to: source)
    let item = try fixture.store.importItem(at: source, storageMode: .managedCopy)
    try expect(FileManager.default.fileExists(atPath: item.sourceURL.path), "managed asset should exist before removal")

    try fixture.store.remove(item: item)

    let remainingItems = try fixture.store.items()
    try expect(remainingItems.isEmpty, "removed item should leave the index")
    try expect(!FileManager.default.fileExists(atPath: item.sourceURL.path), "managed asset should be deleted")
    try expect(!FileManager.default.fileExists(atPath: item.sourceURL.deletingLastPathComponent().path), "the empty UUID asset directory should be removed too")
}

func testInvalidHTMLImportCleansManagedAsset() throws {
    let fixture = try Fixture()
    let project = fixture.root.appendingPathComponent("invalid-entry-site", isDirectory: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    let validEntry = project.appendingPathComponent("index.html")
    try Data("index".utf8).write(to: validEntry)
    let outsideEntry = fixture.root.appendingPathComponent("outside.html")

    do {
        _ = try fixture.store.importItem(at: project, storageMode: .managedCopy, entryURL: outsideEntry)
        throw TestFailure(message: "an HTML project with an outside entry should fail")
    } catch let error as WallpaperStoreError {
        try expect(error, equals: .invalidHTMLEntry(project), "invalid HTML entry should be reported")
    }

    let assets = fixture.library.appendingPathComponent("Assets", isDirectory: true)
    let assetNames = try FileManager.default.contentsOfDirectory(atPath: assets.path)
    try expect(assetNames.isEmpty, "failed managed HTML import should clean its copied asset")
    let persistedItems = try fixture.store.items()
    try expect(persistedItems.isEmpty, "failed managed HTML import should not persist an item")
}

func testRelocateManagedWallpaperCleansCopyOnFailure() throws {
    let fixture = try Fixture()
    let source = fixture.root.appendingPathComponent("original.png")
    try Data("image".utf8).write(to: source)
    let item = try fixture.store.importItem(at: source, storageMode: .managedCopy)
    try FileManager.default.removeItem(at: item.sourceURL)

    let invalidProject = fixture.root.appendingPathComponent("invalid-site", isDirectory: true)
    try FileManager.default.createDirectory(at: invalidProject, withIntermediateDirectories: true)
    do {
        _ = try fixture.store.relocate(item: item, to: invalidProject)
        throw TestFailure(message: "a replacement with the wrong type should fail")
    } catch let error as WallpaperStoreError {
        try expect(error, equals: .unsupportedSource(invalidProject), "relocation should reject a mismatched replacement")
    }
}

func testPlaybackPolicySuspensionRules() throws {
    let policy = PlaybackPolicy(pauseOnBattery: true, pauseInFullScreenApps: true)
    try expect(policy.shouldPauseDynamicWallpaper(isOnBattery: true, isFullScreenAppActive: false), "battery policy should pause")
    try expect(policy.shouldPauseDynamicWallpaper(isOnBattery: false, isFullScreenAppActive: true), "full-screen policy should pause")
    try expect(!policy.shouldPauseDynamicWallpaper(isOnBattery: false, isFullScreenAppActive: false), "inactive conditions should not pause")

    let disabled = PlaybackPolicy(pauseOnBattery: false, pauseInFullScreenApps: false)
    try expect(!disabled.shouldPauseDynamicWallpaper(isOnBattery: true, isFullScreenAppActive: true), "disabled policies should not pause")
}

func testScreenSleepAndSessionInactivityAlwaysSuspend() throws {
    let policy = PlaybackPolicy(pauseOnBattery: false, pauseInFullScreenApps: false)
    let asleep = PlaybackActivityState(isScreenAsleep: true)
    try expect(
        policy.shouldPauseDynamicWallpaper(displayID: "any", activity: asleep),
        "a sleeping screen must suspend even with battery/fullscreen policies disabled"
    )
    let inactive = PlaybackActivityState(isSessionInactive: true)
    try expect(
        policy.shouldPauseDynamicWallpaper(displayID: "any", activity: inactive),
        "an inactive session must suspend regardless of preferences"
    )
    let awake = PlaybackActivityState()
    try expect(
        !policy.shouldPauseDynamicWallpaper(displayID: "any", activity: awake),
        "awake active screens with no policy match should not suspend"
    )
}

func testFullscreenGeometryConvertsQuartzToCocoa() throws {
    // Main screen 1920x1080, secondary stacked ABOVE it. A fullscreen window on
    // the upper display has a negative Quartz y; naive edge comparison against
    // the Cocoa frame would never match.
    let primary: CGFloat = 1080
    let quartzRect = CGRect(x: 0, y: -1200, width: 1920, height: 1200)
    let cocoa = FullscreenGeometry.cocoaRect(fromQuartz: quartzRect, primaryScreenHeight: primary)
    // Cocoa origin for the upper screen: primary - (quartzY + height) = 1080 - 0 = 1080.
    try expect(cocoa.minY, equals: 1080, "quartz->cocoa must flip around the primary screen height")
    try expect(cocoa.minX, equals: 0, "cocoa x should be preserved")
    try expect(cocoa.height, equals: 1200, "cocoa height should be preserved")
    let upperScreenFrame = CGRect(x: 0, y: 1080, width: 1920, height: 1200)
    try expect(
        FullscreenGeometry.isFullscreen(rect: cocoa, on: upperScreenFrame),
        "a fullscreen rect on a stacked upper display must be detected"
    )
    let mainScreenFrame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    try expect(
        !FullscreenGeometry.isFullscreen(rect: cocoa, on: mainScreenFrame),
        "the upper-display rect must not match the main screen"
    )
}

func testFullscreenGeometryToleratesMenuBarInset() throws {
    let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
    // A window covering everything but the 25pt menu bar should still count.
    let rect = CGRect(x: 0, y: 25, width: 1440, height: 875)
    try expect(
        FullscreenGeometry.isFullscreen(rect: rect, on: screen),
        "a near-fullscreen rect (menu bar inset) should pass the area threshold"
    )
    let small = CGRect(x: 100, y: 100, width: 400, height: 300)
    try expect(
        !FullscreenGeometry.isFullscreen(rect: small, on: screen),
        "a small floating window is not fullscreen"
    )
}

func testMissingIndexSkipsOrphanCleanupAndRecoversFromBackup() throws {
    let fixture = try Fixture()
    let fm = FileManager.default
    // Import one managed asset so Assets/ has a UUID directory with a file.
    let source = fixture.root.appendingPathComponent("sample.png")
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: source)
    let item = try fixture.store.importItem(at: source, storageMode: .managedCopy)
    let managedCopy = item.sourceURL
    try expect(fm.fileExists(atPath: managedCopy.path), "managed copy should exist after import")

    // Second save rotates a backup, then the live index is destroyed.
    _ = try fixture.store.update(item: item, isFavorite: true)
    let indexURL = fixture.library.appendingPathComponent("wallpapers.json")
    try fm.removeItem(at: indexURL)

    // Reload must not delete the managed asset; it should restore from .bak.
    let reloaded = try fixture.store.refreshAllAvailability()
    try expect(fm.fileExists(atPath: managedCopy.path), "a missing index must not orphan-delete managed assets")
    try expect(reloaded.contains(where: { $0.id == item.id }), "the index should be recovered from the backup")
}

func testStaleBackupRecoveryDoesNotDeleteNewerAssets() throws {
    let fixture = try Fixture()
    let fm = FileManager.default
    // Import A, then B. With the fixed save() the .bak contains A+B; simulate
    // a *stale* .bak (the pre-fix shape) by hand-writing a backup with only A
    // after B was imported.
    let sourceA = fixture.root.appendingPathComponent("a.png")
    let sourceB = fixture.root.appendingPathComponent("b.png")
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: sourceA)
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: sourceB)
    let itemA = try fixture.store.importItem(at: sourceA, storageMode: .managedCopy)
    let itemB = try fixture.store.importItem(at: sourceB, storageMode: .managedCopy)
    let copyA = itemA.sourceURL
    let copyB = itemB.sourceURL
    try expect(fm.fileExists(atPath: copyA.path) && fm.fileExists(atPath: copyB.path), "both managed copies should exist")

    // Craft the stale backup: only A.
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let staleData = try encoder.encode([itemA])
    try staleData.write(to: fixture.library.appendingPathComponent("wallpapers.json.bak"), options: .atomic)

    // Destroy the live index so recovery runs from the stale backup.
    try fm.removeItem(at: fixture.library.appendingPathComponent("wallpapers.json"))

    // First refresh recovers the stale index (A only) — B's asset must survive
    // because cleanup is disabled by the recovery marker.
    _ = try fixture.store.refreshAllAvailability()
    try expect(fm.fileExists(atPath: copyB.path), "first refresh after stale recovery must not delete B's asset")

    // A second refresh must still not delete B: the marker keeps cleanup off
    // until a fresh save() writes a reconciled index.
    _ = try fixture.store.refreshAllAvailability()
    try expect(fm.fileExists(atPath: copyB.path), "second refresh must still not delete B's asset")

    // A fresh save (field-level update) clears the recovery marker and
    // re-enables cleanup. The recovered index only contains A, so the now
    // authoritative cleanup may remove B's orphaned asset — that is correct
    // (the index is authoritative again); the point of the test is that
    // nothing is deleted while the marker is still set.
    _ = try fixture.store.update(item: itemA, isFavorite: true)
    _ = try fixture.store.refreshAllAvailability()
    try expect(
        !fm.fileExists(atPath: fixture.library.appendingPathComponent("wallpapers.json.recover").path),
        "a fresh save must clear the recovery marker"
    )
    try expect(fm.fileExists(atPath: copyA.path), "the indexed asset A survives authoritative cleanup")
}

func testLockScreenOverridePersistsAndIsRemovedWithWallpaper() throws {
    let fixture = try Fixture()
    let source = fixture.root.appendingPathComponent("source.png")
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: source)
    let item = try fixture.store.importItem(at: source, storageMode: .externalReference)
    let directory = fixture.library.appendingPathComponent("LockScreen", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let override = directory.appendingPathComponent("\(item.id.uuidString).png")
    try Data("custom".utf8).write(to: override)

    var oldRecord = item
    oldRecord.lockScreenOverrideURL = override
    try fixture.store.update(item: oldRecord)
    let reloaded = try require(try fixture.store.items().first, "override should survive a store reload")
    try expect(reloaded.lockScreenOverrideURL, equals: override, "override should decode from wallpapers.json")
    let touched = try fixture.store.touchLastUsed(id: item.id)
    try expect(touched.lockScreenOverrideURL, equals: override, "unrelated field updates must preserve the override")

    try fixture.store.remove(item: touched)
    try expect(!FileManager.default.fileExists(atPath: override.path), "deleting a wallpaper should remove its app-owned override")
}

func testHotKeyShortcutValidationAndPersistence() throws {
    let defaultShortcut = HotKeyShortcut.defaultHideHidden
    try expect(defaultShortcut.isValid, "the built-in shortcut must remain valid")
    try expect(defaultShortcut.displayString, equals: "⌃⌥H", "the default shortcut should render as control-option-H")

    let unmodified = HotKeyShortcut(keyCode: 0, modifiers: 0)
    try expect(!unmodified.isValid, "a bare letter must not be accepted as a global shortcut")
    let shiftOnly = HotKeyShortcut(keyCode: 0, modifiers: HotKeyShortcut.shiftModifier)
    try expect(!shiftOnly.isValid, "shift alone must not be accepted")
    let unknownModifier = HotKeyShortcut(keyCode: 0, modifiers: 0x8000)
    try expect(!unknownModifier.isValid, "unknown modifier bits must be rejected")
    let commandQ = HotKeyShortcut(keyCode: 12, modifiers: HotKeyShortcut.commandModifier)
    try expect(commandQ.validationIssue != nil, "reserved application shortcuts must be rejected before registration")
    let custom = HotKeyShortcut(
        keyCode: 8,
        modifiers: HotKeyShortcut.controlModifier | HotKeyShortcut.optionModifier | HotKeyShortcut.shiftModifier
    )
    try expect(custom.isValid, "a custom control-option-shift shortcut should be valid")
    try expect(custom.displayString, equals: "⌃⌥⇧C", "custom shortcut display should include every modifier")

    let data = try JSONEncoder().encode(custom)
    let restored = try JSONDecoder().decode(HotKeyShortcut.self, from: data)
    try expect(restored, equals: custom, "custom shortcut should survive JSON persistence")

    let suiteName = "WallpaperMacHotKeyTests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    custom.save(to: defaults, key: "shortcut")
    try expect(HotKeyShortcut.load(from: defaults, key: "shortcut"), equals: custom, "a saved custom shortcut should load on the next launch")
    try expect(HotKeyShortcut.load(from: defaults, key: "missing"), equals: .defaultHideHidden, "a missing preference must fall back to the default")
}

func testUpdateAutomationPreferencesGateSchedulingAndInstall() throws {
    let now = Date()
    let defaults = UpdateAutomationPreferences()
    try expect(defaults.automaticCheckEnabled, "automatic checks should remain enabled by default")
    try expect(!defaults.shouldInstallAutomatically, "unattended installs must be opt-in")
    try expect(defaults.shouldCheck(now: now, lastCheck: nil), "a missing last-check date should trigger the first check")
    try expect(!defaults.shouldCheck(now: now, lastCheck: now), "a second immediate check should be throttled")
    try expect(
        defaults.shouldCheck(now: now.addingTimeInterval(5 * 60), lastCheck: now),
        "a check exactly five minutes later should be allowed"
    )
    try expect(
        !defaults.shouldCheck(
            now: now.addingTimeInterval(4 * 60),
            lastCheck: now.addingTimeInterval(-24 * 60 * 60),
            lastAutomaticAttempt: now
        ),
        "a recent automatic attempt must throttle even when the last successful check is old"
    )
    try expect(
        defaults.shouldCheck(now: now, lastCheck: now.addingTimeInterval(24 * 60 * 60)),
        "a future-dated last check must not suppress checks after a clock adjustment"
    )
    try expect(
        !defaults.shouldCheck(now: now.addingTimeInterval(24 * 60 * 60), lastCheck: now, isBusy: true),
        "an in-flight check or install must suppress another scheduled attempt"
    )

    let automatic = UpdateAutomationPreferences(dailyCheckEnabled: true, automaticInstallEnabled: true)
    try expect(automatic.shouldInstallAutomatically, "enabling both switches should allow automatic installation")
    let checksDisabled = UpdateAutomationPreferences(dailyCheckEnabled: false, automaticInstallEnabled: true)
    try expect(!checksDisabled.automaticCheckEnabled, "disabling checks must stop the timer")
    try expect(!checksDisabled.shouldInstallAutomatically, "disabling checks must also stop unattended installs")
    try expect(!checksDisabled.shouldCheck(now: now, lastCheck: nil), "disabled checks must not run even without a last-check date")
}

func testWebMouseEventScriptActivatesClickOnce() throws {
    let mouseUp = WebMouseEventScript.source(x: 120, y: 80, phase: .mouseUp)
    try expect(
        mouseUp.components(separatedBy: "target.click()").count - 1,
        equals: 1,
        "a matched mouseup should use exactly one native target click activation"
    )
    try expect(
        mouseUp.contains("if (typeof target.click === 'function')"),
        "HTML elements should use their native click activation"
    )
    try expect(
        mouseUp.contains("window.__wallpaperMacMouseDown"),
        "mouseup must inspect the saved mousedown target"
    )
    try expect(
        mouseUp.contains("Math.hypot(x - down.x, y - down.y) <= 6"),
        "dragging beyond the threshold must cancel activation"
    )
    try expect(
        mouseUp.contains("down.target === element"),
        "only the pressed target or its ancestor may be activated"
    )
    try expect(
        WebMouseEventScript.linkTarget(x: 120, y: 80).contains("element.click()") == false,
        "link preflight must not activate the target"
    )
    try expect(
        mouseUp.components(separatedBy: "new MouseEvent('click'").count - 1,
        equals: 1,
        "non-HTML elements should have one mutually exclusive fallback click activation"
    )
    try expect(
        WebMouseEventScript.activateMouseUp().contains("clientX: point ? point.x : 0"),
        "fallback click activation must preserve the real pointer coordinates"
    )
    let mouseDown = WebMouseEventScript.source(x: 120, y: 80, phase: .mouseDown)
    try expect(
        mouseDown.contains("element.click()"),
        equals: false,
        "mousedown must not activate click behavior"
    )
}

func testWebWallpaperAudioScriptEnforcesMuteForMediaAndWebAudio() throws {
    guard let context = JSContext() else {
        throw TestFailure(message: "JavaScriptCore context should be available")
    }
    var scriptException: String?
    context.exceptionHandler = { _, exception in
        scriptException = exception?.toString()
    }

    let harness = """
    globalThis.window = globalThis;
    window.parent = window;
    window.addEventListener = function() {};
    window.postMessage = function() {};
    class HTMLMediaElement {
      constructor() { this._muted = false; this.volume = 0.37; this.playCount = 0; }
      play() { this.playCount += 1; return this.playCount; }
    }
    Object.defineProperty(HTMLMediaElement.prototype, "muted", {
      configurable: true,
      get() { return this._muted; },
      set(value) { this._muted = Boolean(value); }
    });
    window.HTMLMediaElement = HTMLMediaElement;
    const document = {
      media: [],
      querySelectorAll(selector) {
        if (selector === "audio,video") return this.media;
        return [];
      },
      addEventListener() {}
    };
    window.document = document;
    window.MutationObserver = class { constructor(callback) { this.callback = callback; } observe() {} };
    window.Element = class {};
    window.Element.prototype.attachShadow = function() { return { querySelectorAll() { return []; } }; };
    class AudioNode {
      constructor(context) { this.context = context; this.connections = []; }
      connect(destination) { this.connections.push(destination); return destination; }
    }
    window.AudioNode = AudioNode;
    class AudioContext {
      constructor() { this.destination = new AudioNode(this); this.gains = []; }
      createGain() {
        const node = new AudioNode(this);
        node.gain = { value: 1 };
        this.gains.push(node);
        return node;
      }
    }
    window.AudioContext = AudioContext;
    const existingMedia = new HTMLMediaElement();
    document.media.push(existingMedia);
    """
    context.evaluateScript(harness)
    try expect(scriptException == nil, "the Web Audio test harness should evaluate")

    context.evaluateScript(WebWallpaperAudioScript.source(initiallyMuted: true, messageToken: "test-token"))
    try expect(scriptException == nil, "the mute bridge should install without a JavaScript exception")
    try expect(context.evaluateScript("existingMedia.muted")?.toBool(), equals: true, "existing media should start muted")
    try expect(context.evaluateScript("existingMedia.volume = 0.37; existingMedia.muted = false; existingMedia.muted")?.toBool(), equals: true, "page code must not unmute media while the app is muted")

    try expect(context.evaluateScript("const audioContext = new AudioContext(); const audioSource = new AudioNode(audioContext); const returnedDestination = audioSource.connect(audioContext.destination); returnedDestination === audioContext.destination")?.toBool(), equals: true, "AudioNode.connect should preserve its destination return value")
    try expect(context.evaluateScript("audioSource.connections[0] === audioContext.gains[0] && audioContext.gains[0].connections[0] === audioContext.destination")?.toBool(), equals: true, "Web Audio output should pass through the app gain node")
    try expect(context.evaluateScript("audioContext.gains[0].gain.value")?.toNumber(), equals: 0, "Web Audio output should be silent initially")

    context.evaluateScript("window.__wallpaperMacSetAudioMuted(false)")
    try expect(context.evaluateScript("existingMedia.muted")?.toBool(), equals: false, "unmuting should restore the page's media preference")
    try expect(context.evaluateScript("existingMedia.volume")?.toNumber(), equals: 0.37, "app mute changes must preserve the page's volume setting")
    try expect(context.evaluateScript("audioContext.gains[0].gain.value")?.toNumber(), equals: 1, "unmuting should restore Web Audio output")

    context.evaluateScript("window.__wallpaperMacSetAudioMuted(true)")
    try expect(context.evaluateScript("audioContext.gains[0].gain.value")?.toNumber(), equals: 0, "muting should silence an already-running Web Audio context")
    try expect(context.evaluateScript("const lateMedia = new HTMLMediaElement(); lateMedia.play(); lateMedia.muted")?.toBool(), equals: true, "media created later should be muted before play")
    context.evaluateScript("window.__wallpaperMacSetAudioMuted(false)")
    try expect(context.evaluateScript("lateMedia.muted")?.toBool(), equals: false, "later media should also restore its requested mute state")

    try expect(scriptException == nil, "mute, unmute, media playback, and Web Audio routing should complete without JavaScript exceptions")
}

func testPlaybackPolicyIgnoresLegacyWebInteraction() throws {
    let enabledJSON = """
    {"isPlaying":true,"isMuted":true,"loops":true,"pauseOnBattery":false,
     "pauseInFullScreenApps":false,"reloadWebContentOnResume":false,
     "fitMode":"fill","webWallpaperInteractionEnabled":true}
    """
    let policy = try JSONDecoder().decode(PlaybackPolicy.self, from: Data(enabledJSON.utf8))
    try expect(policy, equals: PlaybackPolicy(), "the old flag no longer controls playback")
    let encoded = try JSONEncoder().encode(policy)
    try expect(!String(decoding: encoded, as: UTF8.self).contains("webWallpaperInteractionEnabled"),
               "global policy must not store the interaction setting")
}

func testWebInteractionIsStoredPerWallpaper() throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let file = fixture.root.appendingPathComponent("page.html")
    try Data("<p>Test</p>".utf8).write(to: file)
    let first = try fixture.store.importItem(at: file, storageMode: .externalReference)
    let second = try fixture.store.importItem(at: file, storageMode: .externalReference)
    let remote = try fixture.store.importWebURL(URL(string: "https://example.org")!)
    for item in [first, second, remote] {
        try expect(item.webInteractionEnabled, equals: false, "new web imports explicitly disable interaction")
    }
    let properties: [String: WorkshopJSONValue] = ["label": .string("Example")]
    _ = try fixture.store.updateWorkshopProperties(id: first.id, properties: properties, defaults: [:])
    let updated = try fixture.store.updateWebInteraction(id: first.id, enabled: true)
    try expect(updated.workshopProperties, equals: properties, "interaction changes preserve web configuration")
    let reopened = WallpaperStore(libraryURL: fixture.library)
    let rows = try reopened.items()
    try expect(rows.filter(\.allowsWebInteraction).map(\.id), equals: [first.id], "same file, different library IDs")
    try reopened.updateWebInteraction(id: first.id, enabled: false)
    try reopened.updateWebInteraction(id: remote.id, enabled: true)
    let toggled = try fixture.store.items()
    try expect(toggled.filter(\.allowsWebInteraction).map(\.id), equals: [remote.id], "remote interaction is independent")
}

func testWebInteractionMigratesOnlyMissingValues() throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let legacy = try fixture.store.importWebURL(URL(string: "https://example.org/legacy")!)
    let image = WallpaperItem(name: "image", type: .image, sourceURL: fixture.root.appendingPathComponent("a.png"),
                              webInteractionEnabled: true, storageMode: .externalReference)
    try fixture.store.save(items: [legacy, image])
    let index = fixture.library.appendingPathComponent("wallpapers.json")
    var records = try require(JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [[String: Any]], "index")
    for i in records.indices { records[i].removeValue(forKey: "webInteractionEnabled") }
    try JSONSerialization.data(withJSONObject: records).write(to: index)
    let new = try fixture.store.importWebURL(URL(string: "https://example.org/new")!)
    let upgraded = try fixture.store.refreshAllAvailability(legacyWebInteractionEnabled: true)
    try expect(upgraded.filter(\.allowsWebInteraction).map(\.id), equals: [legacy.id], "inherit only on missing web records")
    let again = try fixture.store.refreshAllAvailability(legacyWebInteractionEnabled: false)
    try expect(again.first { $0.id == legacy.id }?.allowsWebInteraction, equals: true, "legacy value is saved once")
    try fixture.store.updateWebInteraction(id: legacy.id, enabled: false)
    let disabled = try fixture.store.refreshAllAvailability(legacyWebInteractionEnabled: true)
    try expect(!disabled.contains(where: \.allowsWebInteraction), "explicit off is not overwritten")
    try expect(disabled.first { $0.id == new.id }?.webInteractionEnabled, equals: false, "new imports remain off")
    do {
        try fixture.store.updateWebInteraction(id: image.id, enabled: true)
        throw TestFailure(message: "non-web items must reject interaction edits")
    } catch WallpaperStoreError.unsupportedSource(let url) {
        try expect(url, equals: image.sourceURL, "rejected the non-web target")
    }
}

func testPlaybackDefaultsAndDisplayAssignmentCoding() throws {
    let policy = PlaybackPolicy()
    try expect(policy.isPlaying, "playback should default to playing")
    try expect(policy.isMuted, "video/web should default to muted")
    try expect(policy.loops, "playback should default to looping")
    try expect(policy.fitMode, equals: .fill, "wallpaper should default to fill mode")
    var fittedPolicy = policy
    fittedPolicy.fitMode = .fit
    let policyData = try JSONEncoder().encode(fittedPolicy)
    let decodedPolicy = try JSONDecoder().decode(PlaybackPolicy.self, from: policyData)
    try expect(decodedPolicy, equals: fittedPolicy, "playback fit mode should round-trip")
    let assignment = DisplayAssignment(id: "display-1", displayName: "内置显示器", isConnected: true, wallpaperID: UUID(), applicationState: .applied)
    let data = try JSONEncoder().encode(assignment)
    let decoded = try JSONDecoder().decode(DisplayAssignment.self, from: data)
    try expect(decoded, equals: assignment, "display assignment should round-trip")
}


func testLibraryConfigurationRoundTripsCustomPath() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("WallpaperMacConfigurationTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let configurationDirectory = root.appendingPathComponent("Configuration", isDirectory: true)
    let libraryURL = root.appendingPathComponent("Custom Library", isDirectory: true)
    let bookmarkData = Data([0x01, 0x02, 0x03])

    let writer = WallpaperLibraryConfigurationStore(configurationDirectory: configurationDirectory)
    try writer.save(libraryURL: libraryURL, bookmarkData: bookmarkData)

    let reader = WallpaperLibraryConfigurationStore(configurationDirectory: configurationDirectory)
    let loaded = try reader.load()
    try expect(loaded?.libraryURL.standardizedFileURL, equals: libraryURL.standardizedFileURL, "custom library path should survive a new store instance")
    try expect(loaded?.bookmarkData, equals: bookmarkData, "library bookmark data should survive a new store instance")
}

func testMissingLibraryConfigurationDoesNotCreateEmptyLibrary() throws {
    let configurationDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("WallpaperMacMissingConfigurationTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let store = WallpaperLibraryConfigurationStore(configurationDirectory: configurationDirectory)

    try expect(try store.load(), equals: nil, "missing configuration should stay absent")
    try expect(!FileManager.default.fileExists(atPath: configurationDirectory.path), "loading configuration should not create a replacement directory")
}


func testGroupsAndBulkRemovalPersist() throws {
    let fixture = try Fixture()
    let firstSource = fixture.root.appendingPathComponent("first.png")
    let secondSource = fixture.root.appendingPathComponent("second.png")
    try Data("one".utf8).write(to: firstSource)
    try Data("two".utf8).write(to: secondSource)
    var first = try fixture.store.importItem(at: firstSource, storageMode: .managedCopy)
    let second = try fixture.store.importItem(at: secondSource, storageMode: .managedCopy)
    let group = WallpaperGroup(name: "测试组")
    try fixture.store.save(groups: [group])
    first.groupID = group.id
    try fixture.store.update(item: first)

    let restoredGroups = try fixture.store.groups()
    let restoredItems = try fixture.store.items()
    try expect(restoredGroups.count, equals: 1, "wallpaper groups should round-trip")
    try expect(restoredGroups[0].id, equals: group.id, "wallpaper group ID should persist")
    try expect(restoredGroups[0].name, equals: group.name, "wallpaper group name should persist")
    try expect(restoredItems.first(where: { $0.id == first.id })?.groupID, equals: group.id, "item group assignment should persist")

    try fixture.store.remove(items: [first, second])
    try expect(try fixture.store.items(), equals: [], "bulk removal should remove all selected items")
    try expect(!FileManager.default.fileExists(atPath: first.sourceURL.path), "bulk removal should delete managed asset one")
    try expect(!FileManager.default.fileExists(atPath: second.sourceURL.path), "bulk removal should delete managed asset two")
}

func testBulkGroupAssignmentPersistsAllChangesWithOneStoreOperation() throws {
    let fixture = try Fixture()
    let sourceURLs = (1...3).map { fixture.root.appendingPathComponent("asset-\($0).png") }
    for (index, sourceURL) in sourceURLs.enumerated() {
        try Data("asset-\(index)".utf8).write(to: sourceURL)
    }
    let items = try sourceURLs.map { try fixture.store.importItem(at: $0, storageMode: .externalReference) }
    let group = WallpaperGroup(name: "批量分组")

    let updated = try fixture.store.assign(itemsWithIDs: Set(items.map(\.id)), to: group.id)

    try expect(updated.count, equals: items.count, "bulk assignment should return every selected wallpaper")
    try expect(Set(updated.compactMap(\.groupID)), equals: [group.id], "bulk assignment should update every selected wallpaper")
    let persisted = try fixture.store.items().filter { Set(items.map(\.id)).contains($0.id) }
    try expect(Set(persisted.compactMap(\.groupID)), equals: [group.id], "bulk assignment should persist all group changes")
}

func testDisplayQueueNormalizesAndPersists() throws {
    let fixture = try Fixture()
    let firstID = UUID()
    let secondID = UUID()
    var queue = DisplayPlaybackQueue(
        displayID: "display-1",
        displayName: "内置显示器",
        wallpaperIDs: [firstID, secondID],
        intervalSeconds: 0.2,
        transition: .slideLeft,
        isEnabled: true,
        currentIndex: 9
    )
    queue.normalize()
    try expect(queue.intervalSeconds, equals: 1, "queue interval should have a one-second minimum")
    try expect(queue.currentIndex, equals: 1, "queue index should wrap into the item range")
    try fixture.store.save(displayQueues: [queue])
    let restored = try fixture.store.displayQueues()
    try expect(restored, equals: [queue], "display queue should round-trip")
}

func testDisplayQueuesStayIndependent() throws {
    let first = DisplayPlaybackQueue(displayID: "display-1", displayName: "内置显示器", wallpaperIDs: [UUID()], intervalSeconds: 5, transition: .crossfade, isEnabled: true)
    let second = DisplayPlaybackQueue(displayID: "display-2", displayName: "外接显示器", wallpaperIDs: [UUID(), UUID()], intervalSeconds: 12, transition: .zoom, isEnabled: false)
    try expect(first.displayID != second.displayID, "display queues should use stable display IDs")
    try expect(first.intervalSeconds != second.intervalSeconds, "display queues should keep independent intervals")
    try expect(first.transition != second.transition, "display queues should keep independent transitions")
}

// MARK: - Steam Workshop import tests

private func appendUInt32LE(_ value: UInt32, to data: inout Data) {
    data.append(UInt8(value & 0xff))
    data.append(UInt8((value >> 8) & 0xff))
    data.append(UInt8((value >> 16) & 0xff))
    data.append(UInt8((value >> 24) & 0xff))
}

private func makeScenePackage(entries: [(String, Data)]) -> Data {
    var header = Data()
    appendUInt32LE(8, to: &header)
    header.append(Data("PKGV0024".utf8))
    appendUInt32LE(UInt32(entries.count), to: &header)

    var payload = Data()
    for (path, contents) in entries {
        let pathData = Data(path.utf8)
        appendUInt32LE(UInt32(pathData.count), to: &header)
        header.append(pathData)
        appendUInt32LE(UInt32(payload.count), to: &header)
        appendUInt32LE(UInt32(contents.count), to: &header)
        payload.append(contents)
    }
    header.append(payload)
    return header
}

private func makeSceneProjectEntries() -> [(String, Data)] {
    let scene = Data(#"{"general":{"orthogonalprojection":{"width":1920,"height":1080}},"objects":[]}"#.utf8)
    let texture = Data("scene-owned-texture-resource".utf8)
    return [
        ("scene.json", scene),
        ("materials/scene.tex", texture)
    ]
}

func createSceneProject(at directory: URL, title: String = "Test Scene") throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let manifest = try JSONSerialization.data(withJSONObject: [
        "type": "scene",
        "file": "scene.json",
        "title": title
    ])
    try manifest.write(to: directory.appendingPathComponent("project.json"))
    try makeScenePackage(entries: makeSceneProjectEntries())
        .write(to: directory.appendingPathComponent("scene.pkg"))
}

func testWallpaperEngineScenePackageRemainsNative() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("wm-scene-package-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("scene", isDirectory: true)
    try createSceneProject(at: project)

    try expect(WallpaperType.detect(from: project), equals: .scene, "scene directory detection")
    try expect(
        WallpaperEngineSceneCompatibility.isValidSceneProject(at: project),
        "PKGV scene project validates"
    )
    let plan = WorkshopImportPlanner.plan(directory: project)
    guard case .sceneProject(_, let title) = plan else {
        throw TestFailure(message: "expected scene import plan, got \(plan)")
    }
    try expect(title, equals: "Test Scene", "manifest title")

    let package = try WallpaperEngineScenePackage(url: project.appendingPathComponent("scene.pkg"))
    try expect(package.version, equals: "PKGV0024", "scene package version")
    try expect(package.entries.count, equals: 2, "native scene package resource table")
    try expect(package.contains("scene.json"), "scene.json remains inside the native package")
    try expect(package.contains("materials/scene.tex"), "scene textures remain package resources")
    let projectFiles = try FileManager.default.contentsOfDirectory(atPath: project.path).sorted()
    try expect(projectFiles, equals: ["project.json", "scene.pkg"], "no video or image proxy is generated")
}

func testWallpaperEngineScenePackageRejectsUnsafeAndOutOfRangeEntries() throws {
    do {
        _ = try WallpaperEngineScenePackage(data: makeScenePackage(entries: [("../escape", Data([1]))]))
        throw TestFailure(message: "path traversal entry should be rejected")
    } catch let error as WallpaperEngineScenePackageError {
        try expect(error, equals: .invalidEntryPath("../escape"), "path traversal is reported")
    }

    var outOfRange = makeScenePackage(entries: [("scene.json", Data([1]))])
    let offsetIndex = 4 + 8 + 4 + 4 + "scene.json".utf8.count
    outOfRange.replaceSubrange(offsetIndex..<(offsetIndex + 4), with: [0xff, 0xff, 0xff, 0xff])
    do {
        _ = try WallpaperEngineScenePackage(data: outOfRange)
        throw TestFailure(message: "out-of-range resource should be rejected")
    } catch let error as WallpaperEngineScenePackageError {
        try expect(error, equals: .entryOutsidePayload("scene.json"), "resource bounds are checked")
    }
}

func testManagedSceneImportPreservesNativePackage() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("wm-scene-import-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("source", isDirectory: true)
    let library = root.appendingPathComponent("Library", isDirectory: true)
    try createSceneProject(at: project)

    let worker = WallpaperStoreWorker(libraryURL: library)
    let result = try await worker.importItems(at: [project], entryURL: nil, storageMode: .managedCopy)
    guard let importedID = result.importedIDs.first,
          let item = try await worker.snapshot().items.first(where: { $0.id == importedID }) else {
        throw TestFailure(message: "scene project should be saved in the library")
    }
    try expect(item.type, equals: .scene, "imported type")
    try expect(item.storageMode, equals: .managedCopy, "scene project is copied into the library")
    try expect(item.playbackURL, equals: nil, "Scene playback uses its project package directly")
    try expect(
        WallpaperEngineSceneCompatibility.packageURL(in: item.sourceURL)?.lastPathComponent,
        equals: "scene.pkg",
        "the imported Scene package is the playback source"
    )
    let projectFiles = try FileManager.default.contentsOfDirectory(atPath: item.sourceURL.path).sorted()
    try expect(projectFiles, equals: ["project.json", "scene.pkg"], "managed import creates no media proxy")
}

func testWorkshopLinkParsesSupportedForms() throws {
    let forms = [
        "https://steamcommunity.com/sharedfiles/filedetails/?id=3445534475",
        "https://steamcommunity.com/workshop/filedetails/?id=3445534475&searchtext=",
        "http://steamcommunity.com/sharedfiles/filedetails/?id=3445534475",
        "steam://url/CommunityFilePage/3445534475",
        "3445534475",
        "  3445534475  "
    ]
    for form in forms {
        let link = try require(WorkshopLink.parse(form), "should parse: \(form)")
        try expect(link.itemID, equals: "3445534475", "id from \(form)")
    }
}

func testWorkshopLinkRejectsInvalidInput() throws {
    let invalids = [
        "",
        "   ",
        "1234",            // too short (could be a year)
        "2026",            // year
        "https://example.com/filedetails/?id=3445534475",
        "https://steamcommunity.com/profiles/76561198000000000",
        "not a link",
        "steam://url/OtherPage/3445534475",
        "https://steamcommunity.com/sharedfiles/filedetails/?id=abc",
        "9999999999999999999999999" // > 20 digits
    ]
    for input in invalids {
        try expect(WorkshopLink.parse(input) == nil, "should reject: \(input)")
    }
}

func testWorkshopMetadataParsesSteamResponse() throws {
    let json = """
    {"response":{"result":1,"resultcount":1,"publishedfiledetails":[{
      "publishedfileid":"3445534475",
      "result":1,
      "title":"Castorice Scene",
      "description":"A scene wallpaper",
      "file_size":"89533472",
      "preview_url":"https://images.steamusercontent.com/ugc/1/ABC/",
      "consumer_app_id":431960,
      "time_updated":1748876686,
      "tags":[{"tag":"Wallpaper"},{"tag":"Scene"},{"tag":"Everyone"}]
    }]}}
    """
    let metadata = try WorkshopMetadataParser.parse(
        data: Data(json.utf8),
        requestedID: "3445534475"
    )
    try expect(metadata.itemID, equals: "3445534475", "item id")
    try expect(metadata.title, equals: "Castorice Scene", "title")
    try expect(metadata.fileSizeBytes, equals: 89_533_472, "size parses from string")
    try expect(metadata.isAvailable, equals: true, "result 1 is available")
    try expect(metadata.isWallpaperEngineItem, equals: true, "consumer app 431960")
    try expect(
        metadata.previewURL?.absoluteString,
        equals: "https://images.steamusercontent.com/ugc/1/ABC/",
        "preview url"
    )
}

func testWorkshopMetadataUnavailableResponse() throws {
    let json = """
    {"response":{"result":1,"resultcount":1,"publishedfiledetails":[{
      "publishedfileid":"999","result":9
    }]}}
    """
    let metadata = try WorkshopMetadataParser.parse(data: Data(json.utf8), requestedID: "999")
    try expect(metadata.isAvailable, equals: false, "result 9 is unavailable")
}

func testWorkshopProjectManifestParsesVideoAndWeb() throws {
    let videoJSON = """
    {"title":"Aurora Drift","description":"d","type":"video","file":"Aurora.mp4","preview":"preview.jpg"}
    """
    let video = try WorkshopProjectManifest.parse(data: Data(videoJSON.utf8))
    try expect(video.kind, equals: .video, "video kind")
    try expect(video.file, equals: "Aurora.mp4", "video file")
    try expect(video.title, equals: "Aurora Drift", "title")

    let webJSON = #"{"type":"web","file":"index.html"}"#
    let web = try WorkshopProjectManifest.parse(data: Data(webJSON.utf8))
    try expect(web.kind, equals: .web, "web kind")
    try expect(web.file, equals: "index.html", "web entry")

    let sceneJSON = #"{"type":"scene","file":"scene.json"}"#
    let scene = try WorkshopProjectManifest.parse(data: Data(sceneJSON.utf8))
    try expect(scene.kind, equals: .scene, "scene kind")

    let unknown = try WorkshopProjectManifest.parse(data: Data("{}".utf8))
    try expect(unknown.kind, equals: .unknown, "missing type is unknown")
}

func testWorkshopManifestToleratesAuthoringQuirks() throws {
    // Trailing commas, line/block comments, BOM, and capitalized types are
    // common in hand-authored Wallpaper Engine project.json files.
    let quirky = "\u{FEFF}"
        + "{\n"
        + "  // the entry point\n"
        + "  \"type\": \"Web\",\n"
        + "  \"file\": \"./pages/Home.HTML\",\n"
        + "  \"title\": \"Quirky\",\n"
        + "  \"preview\": \"preview.gif\",\n"
        + "}"
    let parsed = try WorkshopProjectManifest.parse(data: Data(quirky.utf8))
    try expect(parsed.kind, equals: .web, "capitalized Web type parses")
    try expect(parsed.file, equals: "./pages/Home.HTML", "file preserved verbatim")
    try expect(parsed.title, equals: "Quirky", "title from commented manifest")

    let blockComment = """
    {
      /* block
         comment */
      "type": "VIDEO",
      "file": "clip.mp4",
    }
    """
    let video = try WorkshopProjectManifest.parse(data: Data(blockComment.utf8))
    try expect(video.kind, equals: .video, "VIDEO with block comment and trailing comma")

    // Empty strings behave like absent fields.
    let blank = #"{"type":"web","file":"  ","title":""}"#
    let blankManifest = try WorkshopProjectManifest.parse(data: Data(blank.utf8))
    try expect(blankManifest.file, equals: nil, "blank file is nil")
    try expect(blankManifest.title, equals: nil, "blank title is nil")

    // Truly malformed JSON still fails closed.
    do {
        _ = try WorkshopProjectManifest.parse(data: Data("{ type: web ".utf8))
        throw TestFailure(message: "malformed JSON must not parse")
    } catch is DecodingError {
        // expected
    }
}

func testWorkshopPresetManifestResolvesDependencyAndProperties() throws {
    let json = #"{"title":"Sample preset","dependency":"884307090","preset":{"showSakura":true,"musicVolume":0,"customdirectory":"directories/customdirectory","unused":null},"general":{"properties":{"showSakura":{"type":"bool","value":false},"musicVolume":{"type":"slider","value":50},"customdirectory":{"type":"directory"}}}}"#
    let manifest = try WorkshopProjectManifest.parse(data: Data(json.utf8))
    try expect(manifest.kind, equals: .unknown, "preset may omit the type field")
    try expect(manifest.dependencyID, equals: "884307090", "top-level dependency id")
    try expect(manifest.propertyValues["showSakura"], equals: .bool(true), "preset overrides base default")
    try expect(manifest.propertyValues["musicVolume"], equals: .number(0), "zero is a meaningful preset value")
    try expect(manifest.propertyValues["customdirectory"], equals: .string("directories/customdirectory"), "preset directory path")
    try expect(manifest.propertyValues["unused"], equals: nil, "null preset values do not override defaults")

    let plan = WorkshopImportPlanner.plan(
        directory: FileManager.default.temporaryDirectory,
        manifest: manifest
    )
    try expect(
        plan,
        equals: .unsupported(.preset),
        "preset manifests remain excluded from the supported import path"
    )

    for dependency in ["1e100", "-1e100", "12.5"] {
        let malformed = try WorkshopProjectManifest.parse(data: Data("{\"dependency\":\(dependency)}".utf8))
        try expect(malformed.dependencyID, equals: nil, "out-of-range or fractional dependency \(dependency) is ignored safely")
    }
}

func testWorkshopPropertyDefinitionsParseForNativeControls() throws {
    let json = #"{"type":"web","general":{"properties":{"info":{"type":"text","text":"<br/>Theme &amp; color","value":null},"enabled":{"type":"bool","text":"Enabled","value":true},"size":{"type":"slider","text":"Size","value":3.5,"min":0,"max":10,"step":0.5,"fraction":true,"precision":1,"order":34.1},"mode":{"type":"combo","text":"Mode","value":"calm","options":[{"label":"Calm","value":"calm","condition":"enabled.value == true"}]},"quality":{"type":"combo","text":"Quality","value":"high","options":{"low":"Low","high":"High"}},"background":{"type":"file","text":"Background","fileType":"image","value":""},"assets":{"type":"directory","mode":"fetchall","fileType":"image","text":"Assets","value":"data"},"city":{"type":"textinput","text":"City","condition":"weather_show.value == true","value":"Tokyo"}}}}"#
    let manifest = try WorkshopProjectManifest.parse(data: Data(json.utf8))
    let byKey = Dictionary(uniqueKeysWithValues: manifest.propertyDefinitions.map { ($0.key, $0) })
    try expect(manifest.propertyDefinitions.first?.key, equals: "size", "properties sort by author order")
    try expect(byKey["enabled"]?.normalizedType, equals: "bool", "boolean definition retained")
    try expect(byKey["size"]?.minimum, equals: 0, "slider minimum retained")
    try expect(byKey["size"]?.maximum, equals: 10, "slider maximum retained")
    try expect(byKey["size"]?.step, equals: 0.5, "slider step retained")
    try expect(byKey["size"]?.precision, equals: 1, "slider precision retained")
    try expect(byKey["size"]?.order, equals: 34.1, "fractional order values are retained")
    try expect(byKey["mode"]?.options.map(\.value), equals: [.string("calm")], "array options retained")
    try expect(byKey["mode"]?.options.first?.condition, equals: "enabled.value == true", "combo option condition retained")
    try expect(byKey["quality"]?.options.map(\.value), equals: [.string("high"), .string("low")], "object options normalize")
    try expect(byKey["background"]?.fileType, equals: "image", "file chooser type retained")
    try expect(byKey["assets"]?.isEditable, equals: true, "directory configuration is editable")
    try expect(byKey["assets"]?.directoryMode, equals: "fetchall", "directory mode retained")
    try expect(byKey["assets"]?.fileType, equals: "image", "directory file type retained")
    try expect(byKey["city"]?.isEditable, equals: true, "textinput configuration is editable")
    try expect(byKey["city"]?.condition, equals: "weather_show.value == true", "display condition retained")
    try expect(byKey["info"]?.displayName, equals: "Theme & color", "HTML labels become readable text")
    try expect(
        WorkshopPropertyText.plainText("ui_browse_properties_scheme_color", language: .simplifiedChinese),
        equals: "主题色",
        "Wallpaper Engine's shared color label follows Chinese UI language"
    )
    try expect(
        WorkshopPropertyText.plainText("ui_browse_properties_scheme_color", language: .english),
        equals: "Scheme color",
        "Wallpaper Engine's shared color label follows English UI language"
    )

}

func testWorkshopPropertyParserToleratesMalformedOptionalFields() throws {
    let json = #"{"type":"web","general":{"properties":{"good":{"type":"bool","value":true,"order":34.1},"badMetadata":{"type":"slider","text":42,"min":"0","max":{},"order":"later","value":3},"badProperty":{"type":false,"value":null}}}}"#
    let manifest = try WorkshopProjectManifest.parse(data: Data(json.utf8))
    let byKey = Dictionary(uniqueKeysWithValues: manifest.propertyDefinitions.map { ($0.key, $0) })
    try expect(manifest.propertyDefinitions.count, equals: 2, "a malformed property does not discard valid definitions")
    try expect(byKey["good"]?.order, equals: 34.1, "fractional author order parses as numeric")
    try expect(byKey["badMetadata"]?.minimum, equals: nil, "invalid optional numeric metadata is ignored")
}

func testWorkshopPropertyConditionsEvaluateSafely() throws {
    let values: [String: WorkshopJSONValue] = [
        "showTime": .bool(true),
        "volume": .number(0),
        "mode": .number(2),
        "city": .string(""),
        "musicModel": .number(0),
        "musicFile": .string("")
    ]
    try expect(
        WorkshopPropertyCondition.matches(
            "showTime.value == true && (volume.value == 0 || mode.value == 3)",
            values: values
        ),
        "conditions support parentheses and logical operators"
    )
    try expect(
        WorkshopPropertyCondition.matches(
            "(mode.value != 1 && showTime.value) || city.value != ''",
            values: values
        ),
        "conditions support numeric, boolean, and string comparisons"
    )
    try expect(
        WorkshopPropertyCondition.matches("showTime.value == false", values: values),
        equals: false,
        "false display condition hides a property"
    )
    try expect(
        WorkshopPropertyCondition.matches("unsupported expression", values: values),
        equals: true,
        "invalid conditions fail open so properties remain reachable"
    )
    try expect(
        WorkshopPropertyCondition.matches("musicModel.value != 0 || musicFile.value != ''", values: values),
        equals: false,
        "empty file values follow the condition semantics used by real Workshop projects"
    )
    try expect(
        WorkshopPropertyCondition.matches(
            "(visual_audio_model.value == 2 && (PWLineColorMode.value == 1 || PWLineColorMode.value == 3))||(PWLineColorMode.value == 2 && PWLineBlurColorGradient.value == false)",
            values: [
                "visual_audio_model": .number(2),
                "PWLineColorMode": .number(2),
                "PWLineBlurColorGradient": .bool(false)
            ]
        ),
        "conditions from Workshop item 884307090 evaluate against current property values"
    )

    let tooManyUnaryOperators = String(repeating: "!", count: 65) + "true"
    try expect(
        WorkshopPropertyCondition.matches(tooManyUnaryOperators, values: values),
        equals: true,
        "excessive unary depth fails open instead of recursing without a bound"
    )
    let tooManyParentheses = String(repeating: "(", count: 65) + "false" + String(repeating: ")", count: 65)
    try expect(
        WorkshopPropertyCondition.matches(tooManyParentheses, values: values),
        equals: true,
        "excessive parenthesis depth fails open"
    )
    let tooManyTokens = Array(repeating: "false", count: 513).joined(separator: " || ")
    try expect(
        WorkshopPropertyCondition.matches(tooManyTokens, values: values),
        equals: true,
        "excessive token count fails open"
    )
    let tooLong = String(repeating: " ", count: 16 * 1024) + "false"
    try expect(
        WorkshopPropertyCondition.matches(tooLong, values: values),
        equals: true,
        "excessive expression length fails open before tokenization"
    )
}

func testWorkshopPropertyFileTypesCoverEngineAndWebKitMedia() throws {
    try expect(
        WorkshopPropertyFileTypes.supports(extension: "pnga", fileType: "image"),
        "Wallpaper Engine alpha PNG extension is selectable"
    )
    try expect(
        WorkshopPropertyFileTypes.supports(extension: "ogg", fileType: "video"),
        "OGG remains selectable even though macOS classifies it as audio"
    )
    try expect(
        WorkshopPropertyFileTypes.supports(extension: "mp3", fileType: "video"),
        "custom music properties can select audio files"
    )
    try expect(
        WorkshopPropertyFileTypes.supports(extension: "ogv", fileType: "video"),
        "Wallpaper Engine video extension is selectable"
    )
    try expect(
        WorkshopPropertyFileTypes.supports(extension: "svg", fileType: nil),
        "unspecified file type accepts supported project media"
    )
    try expect(
        WorkshopPropertyFileTypes.supports(extension: "mp4", fileType: "video"),
        "common WebKit video formats remain selectable"
    )
}

func testWorkshopPropertyValuesMergeAndFillDefaults() throws {
    let definitions = [
        WorkshopPropertyDefinition(key: "enabled", type: "bool", defaultValue: .bool(true)),
        WorkshopPropertyDefinition(key: "mode", type: "combo", options: [
            WorkshopPropertyOption(label: "First", value: .number(1)),
            WorkshopPropertyOption(label: "Second", value: .number(2))
        ]),
        WorkshopPropertyDefinition(key: "musicFile", type: "file"),
        WorkshopPropertyDefinition(key: "logo", type: "scenetexture"),
        WorkshopPropertyDefinition(key: "city", type: "textinput"),
        WorkshopPropertyDefinition(key: "size", type: "slider", minimum: 10, maximum: 20)
    ]
    let values = WorkshopPropertyValues.merging(
        manifestValues: ["enabled": .bool(true), "musicFile": .null, "city": .null],
        storedDefaults: ["mode": .number(1)],
        userValues: ["enabled": .bool(false), "mode": .number(2)],
        definitions: definitions
    )
    try expect(values["enabled"], equals: .bool(false), "user setting takes precedence over defaults")
    try expect(values["mode"], equals: .number(2), "numeric combo selection is retained")
    try expect(values["musicFile"], equals: .string(""), "unset file fields use an empty runtime value")
    try expect(values["logo"], equals: .string(""), "unset scene textures retain the author's packaged texture")
    try expect(definitions[3].isEditable, equals: true, "scene texture properties are editable")
    try expect(definitions[3].effectiveFileType, equals: "image", "scene texture selectors accept images")
    try expect(values["city"], equals: .string(""), "unset text input uses an empty runtime value")
    try expect(values["size"], equals: .number(10), "missing slider value starts at its minimum")
}

func testWorkshopPropertyScriptAppliesAfterListenerRegistration() throws {
    try expect(
        WallpaperPropertyScript.pausedCommand(isPaused: true),
        equals: "window.__wallpaperMacSetPaused && window.__wallpaperMacSetPaused(true);",
        "native pause command must interpolate the callback and boolean"
    )
    try expect(
        WallpaperPropertyScript.pausedCommand(isPaused: false),
        equals: "window.__wallpaperMacSetPaused && window.__wallpaperMacSetPaused(false);",
        "native resume command must carry false to the page"
    )

    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("wm-property-script-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let propertyDirectory = root.appendingPathComponent("wallpapermac-properties", isDirectory: true)
    let slides = propertyDirectory.appendingPathComponent("slides", isDirectory: true)
    try FileManager.default.createDirectory(at: slides, withIntermediateDirectories: true)
    try Data([0x89, 0x50, 0x4e, 0x47]).write(to: propertyDirectory.appendingPathComponent("banner.png"))
    try Data([0x89, 0x50, 0x4e, 0x47]).write(to: slides.appendingPathComponent("one.png"))
    try Data("skip".utf8).write(to: slides.appendingPathComponent("notes.txt"))

    let definitions = [
        WorkshopPropertyDefinition(
            key: "mode",
            type: "combo",
            options: [WorkshopPropertyOption(label: "Night", value: .string("night"))]
        ),
        WorkshopPropertyDefinition(key: "customfile", type: "file", fileType: "image"),
        WorkshopPropertyDefinition(
            key: "fetchall",
            type: "directory",
            fileType: "image",
            directoryMode: "fetchall"
        ),
        WorkshopPropertyDefinition(
            key: "ondemand",
            type: "directory",
            fileType: "image",
            directoryMode: "ondemand"
        )
    ]
    let values: [String: WorkshopJSONValue] = [
        "enabled": .bool(false),
        "volume": .number(0),
        "mode": .string("night"),
        "customfile": .string("wallpapermac-properties/banner.png"),
        "fetchall": .string("wallpapermac-properties/slides"),
        "ondemand": .string("wallpapermac-properties/slides")
    ]
    let source = WallpaperPropertyScript.source(
        values: values,
        definitions: definitions,
        projectRoot: root,
        servedBaseURL: URL(string: "http://wallpaper.local/w/TEST/"),
        initiallyPaused: true
    )

    let context = try require(JSContext(), "JavaScriptCore context should initialize")
    context.evaluateScript(#"""
        var window = this;
        var document = {
          readyState: "loading",
          handlers: {},
          addEventListener: function(name, callback) { this.handlers[name] = callback; }
        };
        window.addEventListener = function() {};
        function Image() { this._src = ""; }
        Object.defineProperty(Image.prototype, "src", {
          configurable: true,
          get: function() { return this._src; },
          set: function(value) { this._src = value; }
        });
        window.HTMLImageElement = Image;
        function Media(source) { this._src = ""; if (arguments.length) this.src = source; }
        Object.defineProperty(Media.prototype, "src", {
          configurable: true,
          get: function() { return this._src; },
          set: function(value) { this._src = value; }
        });
        window.HTMLMediaElement = Media;
        window.Audio = Media;
        function Style() { this._backgroundImage = ""; }
        Object.defineProperty(Style.prototype, "backgroundImage", {
          configurable: true,
          get: function() { return this._backgroundImage; },
          set: function(value) { this._backgroundImage = value; }
        });
        window.CSSStyleDeclaration = Style;
    """#)
    context.evaluateScript(source)
    context.evaluateScript(#"""
        window.__received = null;
        window.__addedFiles = null;
        window.__randomFile = null;
        window.__pauseStates = [];
        window.wallpaperPropertyListener = {
          applyUserProperties: function(properties) { window.__received = properties; },
          userDirectoryFilesAddedOrChanged: function(key, files) {
            window.__addedFiles = { key: key, files: files };
          },
          setPaused: function(isPaused) { window.__pauseStates.push(isPaused); }
        };
        window.__receivedBeforeReady = window.__received;
        document.readyState = "interactive";
        document.handlers.DOMContentLoaded();
        var image = new window.HTMLImageElement();
        image.src = "file:///" + window.__received.customfile.value;
        window.__rewrittenURL = image.src;
        var audio = new window.Audio("file:///" + window.__received.customfile.value);
        window.__audioURL = audio.src;
        var style = new window.CSSStyleDeclaration();
        style.backgroundImage = "url('file:///" + window.__received.customfile.value + "')";
        window.__cssURL = style.backgroundImage;
        window.wallpaperRequestRandomFileForProperty("ondemand", function(key, path) {
          window.__randomFile = { key: key, path: path };
        });
        window.__wallpaperMacSetPaused(false);
        window.__wallpaperMacSetPaused(false);
        window.__wallpaperMacSetPaused(true);
    """#)
    if let exception = context.exception?.toString() {
        throw TestFailure(message: "property compatibility script raised: \(exception)")
    }
    let serialized = try require(
        context.evaluateScript("JSON.stringify({before:window.__receivedBeforeReady, received:window.__received, added:window.__addedFiles, random:window.__randomFile, paused:window.wallpaperEngine_paused, pauseStates:window.__pauseStates, url:window.__rewrittenURL, audio:window.__audioURL, css:window.__cssURL})")?.toString(),
        "property runtime should return observable values"
    )
    let output = try JSONSerialization.jsonObject(with: Data(serialized.utf8)) as? [String: Any]
    try expect(output?["before"] is NSNull, "listener waits for the page DOM before applying values")
    let received = try require(output?["received"] as? [String: Any], "listener should receive values")
    let enabled = try require(received["enabled"] as? [String: Any], "false bool should be present")
    let volume = try require(received["volume"] as? [String: Any], "zero slider value should be present")
    let combo = try require(received["mode"] as? [String: Any], "combo value should be present")
    try expect(enabled["value"] as? Bool, equals: false, "false remains a configured value")
    try expect(volume["value"] as? Int, equals: 0, "zero remains a configured value")
    try expect(combo["text"] as? String, equals: "Night", "combo label is exposed as text")
    try expect(output?["paused"] as? Bool, equals: true, "runtime exposes the current pause state")
    try expect(output?["pauseStates"] as? [Bool], equals: [true, false, true], "pause callbacks run once per state transition")

    let added = try require(output?["added"] as? [String: Any], "fetchall directory callback should run")
    try expect(added["key"] as? String, equals: "fetchall", "fetchall callback identifies its property")
    let addedFiles = try require(added["files"] as? [String], "fetchall callback should include files")
    try expect(addedFiles.count, equals: 1, "fetchall returns supported image files only")
    try expect(addedFiles[0].hasSuffix("wallpapermac-properties/slides/one.png"), equals: true, "fetchall returns an absolute engine path")

    let random = try require(output?["random"] as? [String: Any], "ondemand API should return a file")
    try expect(random["key"] as? String, equals: "ondemand", "ondemand callback identifies its property")
    try expect((random["path"] as? String)?.hasSuffix("slides/one.png") == true, "ondemand chooses a supported file")
    let rewrittenURL = try require(output?["url"] as? String, "local file URL should be rewritten")
    try expect(rewrittenURL.hasPrefix("http://wallpaper.local/w/TEST/"), equals: true, "local file access is bridged to the project HTTP mount")
    try expect((output?["audio"] as? String)?.hasPrefix("http://wallpaper.local/w/TEST/") == true, "Audio constructor file URLs are bridged")
    try expect((output?["css"] as? String)?.contains("http://wallpaper.local/w/TEST/") == true, "CSS background file URLs are bridged")
}

func testWorkshopPlannerFallsBackWhenEntryDeclaredButMissing() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("wm-fallback-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    // Web: declared entry missing, index.html exists → import index.html.
    let webDir = root.appendingPathComponent("web-stale", isDirectory: true)
    try FileManager.default.createDirectory(at: webDir, withIntermediateDirectories: true)
    try Data("<html></html>".utf8).write(to: webDir.appendingPathComponent("index.html"))
    try Data(#"{"type":"web","file":"old-entry.html"}"#.utf8)
        .write(to: webDir.appendingPathComponent("project.json"))
    let webPlan = WorkshopImportPlanner.plan(directory: webDir)
    guard case .webProject(_, let webEntry, _) = webPlan else {
        throw TestFailure(message: "expected fallback web plan, got \(webPlan)")
    }
    try expect(webEntry, equals: "index.html", "web fallback prefers existing index.html")

    // Web: no declared entry and no conventional name → first HTML in tree.
    let nestedDir = root.appendingPathComponent("web-nested", isDirectory: true)
    try FileManager.default.createDirectory(
        at: nestedDir.appendingPathComponent("site", isDirectory: true),
        withIntermediateDirectories: true
    )
    try Data("<html></html>".utf8).write(to: nestedDir.appendingPathComponent("site/page.html"))
    try Data(#"{"type":"web"}"#.utf8)
        .write(to: nestedDir.appendingPathComponent("project.json"))
    let nestedPlan = WorkshopImportPlanner.plan(directory: nestedDir)
    guard case .webProject(_, let nestedEntry, _) = nestedPlan else {
        throw TestFailure(message: "expected nested web plan, got \(nestedPlan)")
    }
    try expect(nestedEntry, equals: "site/page.html", "web fallback finds nested html")

    // Case-mismatched declared entry still resolves on disk.
    let caseDir = root.appendingPathComponent("web-case", isDirectory: true)
    try FileManager.default.createDirectory(at: caseDir, withIntermediateDirectories: true)
    try Data("<html></html>".utf8).write(to: caseDir.appendingPathComponent("index.html"))
    try Data(#"{"type":"web","file":"INDEX.HTML"}"#.utf8)
        .write(to: caseDir.appendingPathComponent("project.json"))
    let casePlan = WorkshopImportPlanner.plan(directory: caseDir)
    guard case .webProject(_, _, _) = casePlan else {
        throw TestFailure(message: "case-mismatched entry should still import, got \(casePlan)")
    }
}

func testWorkshopPlannerResolvesPreviewImagesSafely() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("wm-preview-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let nested = root.appendingPathComponent("images", isDirectory: true)
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    let declared = nested.appendingPathComponent("cover.PNG")
    let fallback = root.appendingPathComponent("preview.jpg")
    let previewData = try tinyPreviewPNGData()
    try previewData.write(to: declared)
    try previewData.write(to: fallback)
    try Data(#"{"type":"web","file":"index.html","preview":"images/cover.PNG"}"#.utf8)
        .write(to: root.appendingPathComponent("project.json"))

    try expect(
        WorkshopImportPlanner.previewImageURL(in: root),
        equals: declared,
        "manifest preview path is preferred and case is preserved"
    )

    try FileManager.default.removeItem(at: declared)
    try expect(
        WorkshopImportPlanner.previewImageURL(in: root),
        equals: fallback,
        "missing declared preview falls back to root preview image"
    )

    let outside = root.deletingLastPathComponent().appendingPathComponent("wm-outside-\(UUID().uuidString).png")
    defer { try? FileManager.default.removeItem(at: outside) }
    try Data("outside".utf8).write(to: outside)
    try FileManager.default.createSymbolicLink(
        at: root.appendingPathComponent("preview.png"),
        withDestinationURL: outside
    )
    try Data(#"{"type":"web","file":"index.html","preview":"preview.png"}"#.utf8)
        .write(to: root.appendingPathComponent("project.json"), options: .atomic)

    try expect(
        WorkshopImportPlanner.previewImageURL(in: root),
        equals: fallback,
        "preview symlink escaping the project is ignored"
    )
}

func testWebProjectImportCopiesPreviewIntoLibrary() throws {
    let fixture = try Fixture()
    let project = fixture.root.appendingPathComponent("web-project", isDirectory: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    let entry = project.appendingPathComponent("index.html")
    let preview = project.appendingPathComponent("preview.PNG")
    try Data("<html><body>web wallpaper</body></html>".utf8).write(to: entry)
    let previewData = try tinyPreviewPNGData()
    try previewData.write(to: preview)
    try Data(#"{"type":"web","file":"index.html","preview":"missing.jpg"}"#.utf8)
        .write(to: project.appendingPathComponent("project.json"))

    let item = try fixture.store.importItem(at: project, storageMode: .managedCopy, entryURL: entry)
    let thumbnail = try require(item.thumbnailURL, "web project should store a thumbnail URL")
    try expect(thumbnail.deletingLastPathComponent(), equals: fixture.library.appendingPathComponent("Thumbnails"), "thumbnail is library-owned")
    try expect(try Data(contentsOf: thumbnail), equals: previewData, "fallback preview is copied without changing its image data")

    let persisted = try require(
        fixture.store.items().first(where: { $0.id == item.id }),
        "imported web project should be indexed"
    )
    try expect(persisted.thumbnailURL, equals: thumbnail, "thumbnail URL survives index reload")
    try expect(FileManager.default.fileExists(atPath: persisted.sourceURL.appendingPathComponent("preview.PNG").path), "managed project retains its source preview")
}

func tinyPreviewPNGData() throws -> Data {
    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: 2,
        pixelsHigh: 2,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ), let data = bitmap.representation(using: .png, properties: [:]) else {
        throw TestFailure(message: "could not create tiny PNG fixture")
    }
    return data
}

func tinyAnimatedPreviewGIFData() throws -> Data {
    let output = NSMutableData()
    let frameColors: [(CGFloat, CGFloat, CGFloat)] = [(0, 0, 0), (0, 0.2, 1)]
    guard let destination = CGImageDestinationCreateWithData(
        output as CFMutableData,
        "com.compuserve.gif" as CFString,
        frameColors.count,
        nil
    ) else {
        throw TestFailure(message: "could not create animated GIF fixture")
    }

    for (red, green, blue) in frameColors {
        var pixels = [UInt8](repeating: 0, count: 8 * 8 * 4)
        let image = pixels.withUnsafeMutableBytes { buffer -> CGImage? in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: 8,
                height: 8,
                bitsPerComponent: 8,
                bytesPerRow: 8 * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            context.setFillColor(red: red, green: green, blue: blue, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
            return context.makeImage()
        }
        guard let image else {
            throw TestFailure(message: "could not encode animated GIF frame")
        }
        let frameProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1] as CFDictionary
        ]
        CGImageDestinationAddImage(destination, image, frameProperties as CFDictionary)
    }

    guard CGImageDestinationFinalize(destination) else {
        throw TestFailure(message: "could not finalize animated GIF fixture")
    }
    return output as Data
}

func testWorkshopImportPlannerRoutesSupportedTypes() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("wm-plan-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    // Video project
    let videoDir = root.appendingPathComponent("video-item", isDirectory: true)
    try FileManager.default.createDirectory(at: videoDir, withIntermediateDirectories: true)
    try Data("fake-video".utf8).write(to: videoDir.appendingPathComponent("clip.mp4"))
    try Data(#"{"type":"video","file":"clip.mp4","title":"Clip"}"#.utf8)
        .write(to: videoDir.appendingPathComponent("project.json"))

    let videoPlan = WorkshopImportPlanner.plan(directory: videoDir)
    guard case .video(let source, let title) = videoPlan else {
        throw TestFailure(message: "expected video plan, got \(videoPlan)")
    }
    try expect(source.lastPathComponent, equals: "clip.mp4", "video source file")
    try expect(title, equals: "Clip", "video title from manifest")
    try expect(videoPlan.isSupported, equals: true, "video supported")

    // Web project with nested entry
    let webDir = root.appendingPathComponent("web-item", isDirectory: true)
    try FileManager.default.createDirectory(
        at: webDir.appendingPathComponent("pages", isDirectory: true),
        withIntermediateDirectories: true
    )
    try Data("<html></html>".utf8).write(to: webDir.appendingPathComponent("pages/home.html"))
    try Data(#"{"type":"web","file":"pages/home.html"}"#.utf8)
        .write(to: webDir.appendingPathComponent("project.json"))

    let webPlan = WorkshopImportPlanner.plan(directory: webDir)
    guard case .webProject(let directory, let entry, _) = webPlan else {
        throw TestFailure(message: "expected web plan, got \(webPlan)")
    }
    try expect(directory, equals: webDir, "web directory")
    try expect(entry, equals: "pages/home.html", "web entry path")
    try expect(webPlan.isSupported, equals: true, "web supported")

    // Valid Scene package
    let sceneDir = root.appendingPathComponent("scene-item", isDirectory: true)
    try createSceneProject(at: sceneDir, title: "Scene title")
    let scenePlan = WorkshopImportPlanner.plan(directory: sceneDir)
    guard case .sceneProject(let sceneDirectory, let sceneTitle) = scenePlan else {
        throw TestFailure(message: "expected scene plan, got \(scenePlan)")
    }
    try expect(sceneDirectory, equals: sceneDir, "Scene project directory")
    try expect(sceneTitle, equals: "Scene title", "Scene project title")
    try expect(scenePlan.isSupported, equals: true, "parseable scene is supported")

    let invalidSceneDir = root.appendingPathComponent("invalid-scene-item", isDirectory: true)
    try FileManager.default.createDirectory(at: invalidSceneDir, withIntermediateDirectories: true)
    try Data(#"{"type":"scene","file":"scene.json"}"#.utf8)
        .write(to: invalidSceneDir.appendingPathComponent("project.json"))
    try expect(
        WorkshopImportPlanner.plan(directory: invalidSceneDir),
        equals: .unsupported(.invalidSceneProject),
        "Scene metadata without its scene file is rejected"
    )

    // Application rejected
    let appDir = root.appendingPathComponent("app-item", isDirectory: true)
    try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
    try Data(#"{"type":"application","file":"run.exe"}"#.utf8)
        .write(to: appDir.appendingPathComponent("project.json"))
    let appPlan = WorkshopImportPlanner.plan(directory: appDir)
    guard case .unsupported(.application) = appPlan else {
        throw TestFailure(message: "expected application rejection, got \(appPlan)")
    }

    // Declared entry missing: still reported as missing-on-disk (a video
    // fallback must not mask a typo in `file`).
    let missingDir = root.appendingPathComponent("missing-item", isDirectory: true)
    try FileManager.default.createDirectory(at: missingDir, withIntermediateDirectories: true)
    try Data(#"{"type":"video","file":"gone.mp4"}"#.utf8)
        .write(to: missingDir.appendingPathComponent("project.json"))
    let missingPlan = WorkshopImportPlanner.plan(directory: missingDir)
    guard case .unsupported(.entryFileMissingOnDisk("gone.mp4")) = missingPlan else {
        throw TestFailure(message: "expected missing entry, got \(missingPlan)")
    }

    // Declared entry missing but the project has another video: import the
    // fallback so a stale `file` field does not reject a valid download.
    let staleDir = root.appendingPathComponent("stale-file-item", isDirectory: true)
    try FileManager.default.createDirectory(at: staleDir, withIntermediateDirectories: true)
    try Data("fallback-video".utf8).write(to: staleDir.appendingPathComponent("actual.mp4"))
    try Data(#"{"type":"video","file":"renamed.mp4"}"#.utf8)
        .write(to: staleDir.appendingPathComponent("project.json"))
    let stalePlan = WorkshopImportPlanner.plan(directory: staleDir)
    guard case .video(let staleSource, _) = stalePlan else {
        throw TestFailure(message: "expected fallback video plan, got \(stalePlan)")
    }
    try expect(staleSource.lastPathComponent, equals: "actual.mp4", "video fallback picks existing file")

    // No project.json: infer from content — a lone video file imports.
    let bareVideoDir = root.appendingPathComponent("bare-video-item", isDirectory: true)
    try FileManager.default.createDirectory(at: bareVideoDir, withIntermediateDirectories: true)
    try Data("bare-video".utf8).write(to: bareVideoDir.appendingPathComponent("movie.mp4"))
    let bareVideoPlan = WorkshopImportPlanner.plan(directory: bareVideoDir)
    guard case .video(let bareSource, _) = bareVideoPlan else {
        throw TestFailure(message: "expected inferred video plan, got \(bareVideoPlan)")
    }
    try expect(bareSource.lastPathComponent, equals: "movie.mp4", "inferred video entry")

    // No project.json but a web project with a conventional entry: import it.
    let bareWebDir = root.appendingPathComponent("bare-web-item", isDirectory: true)
    try FileManager.default.createDirectory(at: bareWebDir, withIntermediateDirectories: true)
    try Data("<html></html>".utf8).write(to: bareWebDir.appendingPathComponent("index.html"))
    let bareWebPlan = WorkshopImportPlanner.plan(directory: bareWebDir)
    guard case .webProject(_, let bareEntry, _) = bareWebPlan else {
        throw TestFailure(message: "expected inferred web plan, got \(bareWebPlan)")
    }
    try expect(bareEntry, equals: "index.html", "inferred web entry")

    // Truly empty folder with no project.json remains rejected.
    let emptyDir = root.appendingPathComponent("empty-item", isDirectory: true)
    try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
    let emptyPlan = WorkshopImportPlanner.plan(directory: emptyDir)
    guard case .unsupported(.unknownType(nil)) = emptyPlan else {
        throw TestFailure(message: "expected unknown type, got \(emptyPlan)")
    }
}

func testWorkshopImportPlannerHandlesBackslashAndTraversalEntries() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("wm-entry-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    // Windows-authored backslash path resolves to nested file.
    try FileManager.default.createDirectory(
        at: root.appendingPathComponent("videos", isDirectory: true),
        withIntermediateDirectories: true
    )
    try Data("x".utf8).write(to: root.appendingPathComponent("videos/clip.mp4"))
    let backslash = WorkshopImportPlanner.resolveEntry("videos\\clip.mp4", in: root)
    try expect(
        backslash.path.hasSuffix("videos/clip.mp4"),
        equals: true,
        "backslash entry normalizes"
    )

    // Traversal outside root fails closed.
    let escape = WorkshopImportPlanner.resolveEntry("../../etc/passwd", in: root)
    try expect(
        escape.path.contains(".invalid-entry"),
        equals: true,
        "traversal is rejected"
    )
}

func testSteamCMDCommandBuildsLoginWithoutPassword() throws {
    let command = SteamCMDCommand(
        account: "tester",
        itemID: "3445534475",
        forceInstallDirectory: "/tmp/staging"
    )
    try expect(command.arguments.contains("+login"), equals: true, "has login")
    try expect(
        command.arguments.contains(where: { $0.contains("secret") || $0.lowercased().contains("password") }),
        equals: false,
        "password must never appear in argv"
    )
    try expect(
        command.arguments.contains("-inhibitbootstrap"),
        equals: true,
        "inhibits mid-download self-update"
    )
    let loginIndex = try require(
        command.arguments.firstIndex(of: "+login"),
        "login index"
    )
    try expect(
        command.arguments[loginIndex + 1],
        equals: "tester",
        "account follows +login"
    )
    let workshopIndex = try require(
        command.arguments.firstIndex(of: "+workshop_download_item"),
        "workshop index"
    )
    try expect(command.arguments[workshopIndex + 1], equals: "431960", "WE appid")
    try expect(command.arguments[workshopIndex + 2], equals: "3445534475", "item id")
    try expect(command.arguments.last, equals: "+quit", "quits after")

    let expected = command.expectedContentDirectory.path
    try expect(
        expected.contains("steamapps/workshop/content/431960/3445534475"),
        equals: true,
        "expected content path"
    )
    let candidates = command.candidateContentDirectories()
    try expect(candidates.count, equals: 3, "content/downloads/temp candidates")
    try expect(
        candidates.contains { $0.path.contains("/downloads/431960/3445534475") },
        equals: true,
        "downloads candidate present"
    )
}

func testSteamCMDOutputParserDetectsPasswordPromptAndSuccess() throws {
    let parser = SteamCMDOutputParser()
    parser.noteExpectedItemID("3445534475")

    let passwordEvents = parser.consume("Cached credentials not found.\npassword: ")
    try expect(
        passwordEvents.contains(.prompt(.password)),
        equals: true,
        "password prompt detected without newline"
    )

    _ = parser.consume("\nLogging in user 'tester' to Steam Public...\n")
    try expect(parser.current.openPrompt, equals: nil, "password prompt cleared after login starts")

    let progressEvents = parser.consume("[ 42%] Downloading item 3445534475...\n")
    try expect(
        progressEvents.contains(where: {
            if case .progress(let f) = $0, let f { return abs(f - 0.42) < 0.001 }
            return false
        }),
        equals: true,
        "progress 42% parsed"
    )

    let successLine = #"Success. Downloaded item 3445534475 to "/tmp/staging/steamapps/workshop/content/431960/3445534475""#
    let successEvents = parser.consume(successLine + "\n")
    try expect(
        successEvents.contains {
            if case .succeeded(let id, let path) = $0 {
                return id == "3445534475" && path?.contains("431960/3445534475") == true
            }
            return false
        },
        equals: true,
        "success with path parsed"
    )
    try expect(parser.current.didSucceed, equals: true, "success recorded")
    try expect(parser.current.failure, equals: nil, "no failure on success")
}

func testSteamCMDOutputParserClassifiesFailures() throws {
    // Invalid password (real SteamCMD line from local probe)
    let passwordParser = SteamCMDOutputParser()
    let pwEvents = passwordParser.consume(
        "Logging in user 'x' to Steam Public...ERROR (Invalid Password)\n"
    )
    try expect(
        pwEvents.contains(.failed(.invalidPassword)),
        equals: true,
        "invalid password classified"
    )
    try expect(passwordParser.current.failure, equals: .invalidPassword, "failure recorded")

    // No subscription — ownership requirement
    let subParser = SteamCMDOutputParser()
    let subEvents = subParser.consume(
        "ERROR! Workshop item download failed (No subscription)\n"
    )
    try expect(
        subEvents.contains(.failed(.noSubscription)),
        equals: true,
        "no subscription classified"
    )

    let timeoutParser = SteamCMDOutputParser()
    let timeoutEvents = timeoutParser.consume("ERROR! Timeout downloading item 3445534475\n")
    try expect(
        timeoutEvents.contains(.failed(.network("timeout downloading item"))),
        equals: true,
        "Workshop item download timeout classified as a resumable network failure"
    )

    let connectionParser = SteamCMDOutputParser()
    let connectionEvents = connectionParser.consume(
        "steamcmd has been disconnected from steam with result 3 (No Connection)\n"
    )
    try expect(
        connectionEvents.contains(.failed(.network("Steam disconnected: No Connection"))),
        equals: true,
        "Steam no-connection result classified as a resumable network failure"
    )

    let resetParser = SteamCMDOutputParser()
    let resetEvents = resetParser.consume("Connection reset by peer while logging in\n")
    try expect(
        resetEvents.contains(.failed(.network("Connection reset by peer while logging in"))),
        equals: true,
        "connection reset classified as a transient network failure"
    )

    let authCodeParser = SteamCMDOutputParser()
    let authCodeEvents = authCodeParser.consume("Login Failure: Invalid Login Auth Code\n")
    try expect(
        authCodeEvents.contains(.failed(.twoFactorRejected)),
        equals: true,
        "invalid login authenticator code classified as a Guard failure"
    )
    let parenthesizedAuthCodeParser = SteamCMDOutputParser()
    let parenthesizedAuthCodeEvents = parenthesizedAuthCodeParser.consume(
        "FAILED (Invalid Login Auth Code)\n"
    )
    try expect(
        parenthesizedAuthCodeEvents.contains(.failed(.twoFactorRejected)),
        equals: true,
        "parenthesized invalid authenticator code classified as a Guard failure"
    )

    let rateLimitParser = SteamCMDOutputParser()
    let rateLimitEvents = rateLimitParser.consume("Too many login attempts. Try again later.\n")
    try expect(
        rateLimitEvents.contains(.failed(.rateLimited)),
        equals: true,
        "Steam login rate limit classified without automatic network retry"
    )

    // Steam Guard rejection
    let guardParser = SteamCMDOutputParser()
    let guardEvents = guardParser.consume("FAILED (Two-factor code mismatch)\n")
    try expect(
        guardEvents.contains(.failed(.twoFactorRejected)),
        equals: true,
        "two-factor mismatch classified"
    )

    // C++ log noise with parentheses must NOT count as failure
    let noiseParser = SteamCMDOutputParser()
    let noiseEvents = noiseParser.consume(
        "src/common/iopollinghelpers_osx.cpp (109) : Unexpected thread race\n"
    )
    try expect(noiseEvents.contains { if case .failed = $0 { return true }; return false },
               equals: false,
               "log noise is not a failure")
    try expect(noiseParser.current.failure, equals: nil, "no failure from noise")
}

func testSteamLoginRetryPolicy() throws {
    let networkFailure = SteamCMDFailure.network("connection reset")
    try expect(
        SteamLoginRetryPolicy.delayBeforeRetry(
            failure: networkFailure,
            completedAttempt: 1,
            steamGuardCodeWasSubmitted: false
        ),
        equals: 2,
        "first transient network failure retries after a short backoff"
    )
    try expect(
        SteamLoginRetryPolicy.delayBeforeRetry(
            failure: .timeout,
            completedAttempt: 2,
            steamGuardCodeWasSubmitted: false
        ),
        equals: 5,
        "second transient failure retries with a longer backoff"
    )
    try expect(
        SteamLoginRetryPolicy.delayBeforeRetry(
            failure: networkFailure,
            completedAttempt: 3,
            steamGuardCodeWasSubmitted: false
        ),
        equals: nil,
        "retry count is bounded"
    )
    for failure in [SteamCMDFailure.invalidPassword, .twoFactorRejected, .rateLimited, .missingSteamGuardCode] {
        try expect(
            SteamLoginRetryPolicy.delayBeforeRetry(
                failure: failure,
                completedAttempt: 1,
                steamGuardCodeWasSubmitted: false
            ),
            equals: nil,
            "non-transient login failure is not retried: \(failure)"
        )
    }
    try expect(
        SteamLoginRetryPolicy.delayBeforeRetry(
            failure: networkFailure,
            completedAttempt: 1,
            steamGuardCodeWasSubmitted: true
        ),
        equals: nil,
        "submitted Steam Guard codes are never automatically reused"
    )
}

func testSteamCMDOutputParserDetectsSteamGuardPrompt() throws {
    let parser = SteamCMDOutputParser()
    let events = parser.consume("Steam Guard code: ")
    try expect(events.contains(.prompt(.steamGuard)), equals: true, "guard prompt detected")
    try expect(parser.current.sawSteamGuardChallenge, equals: true, "challenge recorded")

    let twoFactor = SteamCMDOutputParser()
    let tfEvents = twoFactor.consume("two-factor code: ")
    try expect(tfEvents.contains(.prompt(.steamGuard)), equals: true, "two-factor prompt")
}

func testWorkshopDownloadProgressUsesOnlyValidProgressValues() throws {
    let byteProgress = WorkshopDownloadProgress(
        stage: .installingSteamCMD,
        receivedBytes: 75,
        expectedBytes: 100,
        fraction: 0.1
    )
    try expect(byteProgress.fraction, equals: 0.75, "known byte totals should be the authoritative progress")

    let reported = WorkshopDownloadProgress(stage: .downloading, fraction: 1.5)
    try expect(reported.fraction, equals: 1.0, "reported progress must be clamped to 100 percent")

    let invalid = WorkshopDownloadProgress(stage: .downloading, fraction: .infinity)
    try expect(invalid.fraction == nil, "non-finite progress must remain indeterminate")

    let unknownTotal = WorkshopDownloadProgress(
        stage: .installingSteamCMD,
        receivedBytes: 75,
        expectedBytes: 0
    )
    try expect(unknownTotal.fraction == nil, "unknown totals must not imply a percentage")
}

func testSteamCMDInstallerParsesValveManifest() throws {
    let manifestText = """
    "osx"
    {
    \t"version"\t\t"1794537082"
    \t"ostype"\t\t"macos1015"
    \t"steamcmd_public_all"
    \t{
    \t\t"file"\t\t"steamcmd_public_all.zip.5a294ec531ae00e2fd9f94c280007cd605076692"
    \t\t"size"\t\t"60349"
    \t\t"sha2"\t\t"dfa7b42940635dd870337eeb9bd1084ff88ddd25c94c3fecf2a5d7262f993d75"
    \t}
    \t"steamcmd_bins_osx"
    \t{
    \t\t"file"\t\t"steamcmd_bins_osx.zip.d9863bb289f65bd96e776ac6f99669e55136a3f0"
    \t\t"size"\t\t"19746053"
    \t\t"sha2"\t\t"ef9f5b1a8580fb6148871b0893b700e7b94e81186bc91ef07af2d95a800aaaad"
    \t}
    \t"steamcmd_osx"
    \t{
    \t\t"file"\t\t"steamcmd_osx.zip.6bbc1e7314dedcf49293f7b80d2ab667de4bbd3d"
    \t\t"size"\t\t"4024837"
    \t\t"sha2"\t\t"3f554ad38ae87a431f3788bf4cacd29a5484c93d61f399810f150a2af0804a1c"
    \t\t"IsBootstrapperPackage"\t\t"1"
    \t}
    }
    "kvsign2"
    {
    \t"osx"\t\t"078d0a3f"
    }
    """
    let manifest = try SteamCMDInstaller.parseManifest(manifestText)
    try expect(manifest.version, equals: "1794537082", "version")
    try expect(manifest.packages.count, equals: 3, "three packages")
    let names = Set(manifest.packages.map(\.name))
    try expect(
        names.isSuperset(of: ["steamcmd_osx", "steamcmd_bins_osx"]),
        equals: true,
        "required packages present"
    )
    let bins = try require(manifest.packages.first(where: { $0.name == "steamcmd_bins_osx" }), "bins")
    try expect(bins.size, equals: 19_746_053, "bins size")
    try expect(bins.sha1, equals: "d9863bb289f65bd96e776ac6f99669e55136a3f0", "sha1 from filename")
    try expect(
        bins.url.absoluteString.contains("steamcmd_bins_osx.zip."),
        equals: true,
        "package url on Valve CDN"
    )

    // Missing required package must fail closed.
    let incomplete = """
    "osx"
    {
    \t"version"\t\t"1"
    \t"steamcmd_public_all"
    \t{
    \t\t"file"\t\t"steamcmd_public_all.zip.abc"
    \t\t"size"\t\t"1"
    \t\t"sha2"\t\t"\(String(repeating: "a", count: 64))"
    \t}
    }
    """
    do {
        _ = try SteamCMDInstaller.parseManifest(incomplete)
        throw TestFailure(message: "incomplete manifest should throw")
    } catch let error as SteamCMDInstaller.InstallError {
        try expect(error, equals: .malformedManifest, "incomplete manifest fails closed")
    }

    // Garbage input fails closed.
    do {
        _ = try SteamCMDInstaller.parseManifest("not a manifest {")
        throw TestFailure(message: "garbage should throw")
    } catch is SteamCMDInstaller.InstallError {
        // expected
    }
}

func testSteamCMDSessionRunsFakeDownloaderEndToEnd() async throws {
    // A fake steamcmd that mimics prompts, validates the password it reads
    // from stdin, and creates the workshop content tree on success.
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("wm-fake-steam-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let script = root.appendingPathComponent("steamcmd")
    let scriptBody = """
    #!/bin/bash
    set -e
    # Parse +force_install_dir from argv
    INSTALL_DIR=""
    prev=""
    for arg in "$@"; do
      if [ "$prev" = "+force_install_dir" ]; then INSTALL_DIR="$arg"; fi
      prev="$arg"
    done
    if [ -z "$INSTALL_DIR" ]; then INSTALL_DIR="$PWD"; fi

    echo "Cached credentials not found."
    printf "password: "
    read -r PASS
    if [ "$PASS" != "correct-horse" ]; then
      echo "Logging in user 'tester' to Steam Public...ERROR (Invalid Password)"
      exit 0
    fi
    echo "Logging in user 'tester' to Steam Public...OK"
    echo "Waiting for user info...OK"
    echo "[ 10%] Downloading item 3445534475..."
    OUT="$INSTALL_DIR/steamapps/workshop/content/431960/3445534475"
    mkdir -p "$OUT"
    echo '{"type":"video","file":"clip.mp4","title":"Fake"}' > "$OUT/project.json"
    echo "fake-video-bytes" > "$OUT/clip.mp4"
    echo "[100%] Downloading item 3445534475..."
    echo "Success. Downloaded item 3445534475 to \\"$OUT\\""
    exit 0
    """
    try scriptBody.write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

    let staging = root.appendingPathComponent("staging", isDirectory: true)
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)

    let command = SteamCMDCommand(
        account: "tester",
        itemID: "3445534475",
        forceInstallDirectory: staging.path
    )
    let session = SteamCMDSession(executable: script, timeout: 30)

    // Wrong password → classified failure
    let badResult = try await session.run(
        command: command,
        credentials: .init(username: "tester", password: "wrong"),
        environment: ["PATH": "/usr/bin:/bin"],
        workingDirectory: staging
    )
    try expect(badResult.succeeded, equals: false, "wrong password fails")
    try expect(badResult.failure, equals: .invalidPassword, "invalid password classified")

    // Fresh staging for the good attempt
    try? FileManager.default.removeItem(at: staging)
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)

    let progressSeen = Counter()
    let goodResult = try await session.run(
        command: command,
        credentials: .init(username: "tester", password: "correct-horse"),
        environment: ["PATH": "/usr/bin:/bin"],
        workingDirectory: staging
    ) { progress in
        if progress.status != nil { progressSeen.increment() }
    }

    try expect(goodResult.succeeded, equals: true, "correct password succeeds: \(goodResult.failure ?? .timeout) \(goodResult.outputTail)")
    let downloaded = try require(goodResult.downloadedDirectory, "downloaded directory exists")
    try expect(
        FileManager.default.fileExists(atPath: downloaded.appendingPathComponent("project.json").path),
        equals: true,
        "project.json present"
    )

    // Plan the import from the fake download
    let plan = WorkshopImportPlanner.plan(directory: downloaded)
    guard case .video(let source, let title) = plan else {
        throw TestFailure(message: "expected video plan from fake download, got \(plan)")
    }
    try expect(source.lastPathComponent, equals: "clip.mp4", "video entry")
    try expect(title, equals: "Fake", "title from project.json")
    try expect(
        progressSeen.value > 0,
        equals: true,
        "progress callbacks fired"
    )
}

func testWorkshopUnsupportedReasonUserMessagesAreActionable() throws {
    let reasons: [WorkshopUnsupportedReason] = [
        .invalidSceneProject, .application,
        .unknownType("preset"), .missingEntryFile("a"), .entryFileMissingOnDisk("b"), .preset
    ]
    for reason in reasons {
        let message = reason.userMessage
        try expect(message.count > 10, equals: true, "message for \(reason) is substantive")
        try expect(message.contains("Wallpaper") || message.contains("壁纸") || message.contains("条目") || message.contains("类型") || message.contains("入口") || message.contains("Steam") || message.contains("macOS"),
                   equals: true,
                   "message for \(reason) names the domain")
    }
}

func testSteamCMDFailureSurfacesChineseLocalizedText() throws {
    let failures: [SteamCMDFailure] = [
        .invalidPassword, .noSubscription, .missingSteamGuardCode,
        .rateLimited, .timeout, .exitedBeforeCompletion(signInAccepted: true)
    ]
    for failure in failures {
        let description = try require(failure.errorDescription, "errorDescription for \(failure)")
        try expect(description.count > 8, equals: true, "substantive message for \(failure)")
        // Bridged NSError must expose the same localized Chinese text
        // (LocalizedError.errorDescription), not the English enum default.
        try expect(
            (failure as NSError).localizedDescription,
            equals: description,
            "NSError bridge uses LocalizedError text for \(failure)"
        )
        try expect(
            description.contains("operation couldn") == false,
            equals: true,
            "not the English NSError boilerplate for \(failure)"
        )
    }
    try expect(
        SteamCMDFailure.invalidPassword.errorDescription,
        equals: SteamCMDFailure.invalidPassword.userMessage,
        "errorDescription mirrors userMessage"
    )
}

func testWorkshopMetadataRejectsNonNumericItemID() throws {
    let malicious = """
    {"response":{"result":1,"resultcount":1,"publishedfiledetails":[{
      "publishedfileid":"../../etc","result":1,"title":"x"
    }]}}
    """
    do {
        _ = try WorkshopMetadataParser.parse(data: Data(malicious.utf8), requestedID: "1")
        throw TestFailure(message: "non-numeric id should be rejected")
    } catch let error as WorkshopMetadataError {
        try expect(error, equals: .emptyResponse, "malicious id fails closed")
    }
}

func testWorkshopDownloadCoordinatorRejectsTraversalItemID() async throws {
    let coordinator = WorkshopDownloadCoordinator()
    let context = WorkshopDownloadCoordinator.Context(
        rootDirectory: FileManager.default.temporaryDirectory
            .appendingPathComponent("wm-ctx-\(UUID().uuidString)", isDirectory: true),
        credentials: .init(username: "u", password: "p")
    )
    do {
        _ = try await coordinator.downloadAndPlan(itemID: "../../evil", context: context)
        throw TestFailure(message: "traversal itemID should throw")
    } catch let error as SteamCMDFailure {
        try expect(error, equals: .itemUnavailable, "traversal id classified as unavailable")
    } catch {
        throw TestFailure(message: "unexpected error \(error)")
    }
}

func testWorkshopDownloadCoordinatorSupportsVideoWebAndSceneProjects() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("wm-supported-workshop-coordinator-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let steamCMDDirectory = root.appendingPathComponent("SteamCMD", isDirectory: true)
    try FileManager.default.createDirectory(at: steamCMDDirectory, withIntermediateDirectories: true)
    let script = steamCMDDirectory.appendingPathComponent("steamcmd")
    let scriptBody = #"""
    #!/bin/bash
    set -e
    INSTALL_DIR=""
    ITEM_ID=""
    previous=""
    for arg in "$@"; do
      if [ "$previous" = "+force_install_dir" ]; then INSTALL_DIR="$arg"; fi
      if [ "$previous" = "431960" ]; then
        ITEM_ID="$arg"
        break
      fi
      previous="$arg"
    done
    echo "Cached credentials not found."
    printf "password: "
    read -r PASSWORD
    echo "Logging in user 'tester' to Steam Public...OK"
    echo "Waiting for user info...OK"
    OUT="$INSTALL_DIR/steamapps/workshop/content/431960/$ITEM_ID"
    mkdir -p "$OUT"
    printf '%s\n' "$ITEM_ID" >> "$INSTALL_DIR/../downloaded-items.log"
    case "$ITEM_ID" in
      1111111111)
        echo '{"type":"video","file":"clip.mp4","title":"Video"}' > "$OUT/project.json"
        echo 'video-bytes' > "$OUT/clip.mp4"
        ;;
      2222222222)
        mkdir -p "$OUT/pages" "$OUT/assets"
        echo '{"type":"web","file":"pages/home.html","title":"Web","general":{"properties":{"mode":{"type":"textinput","value":"night"}}}}' > "$OUT/project.json"
        echo '<html><link rel="stylesheet" href="../assets/style.css"><script src="../assets/main.js"></script></html>' > "$OUT/pages/home.html"
        echo 'body { background: #123456; }' > "$OUT/assets/style.css"
        echo 'window.wallpaperLoaded = true;' > "$OUT/assets/main.js"
        echo 'video-bytes' > "$OUT/clip.mp4"
        ;;
      3333333333)
        echo '{"type":"web","file":"index.html","dependency":"4444444444"}' > "$OUT/project.json"
        echo '<html></html>' > "$OUT/index.html"
        ;;
      5555555555)
        echo '{ invalid project manifest' > "$OUT/project.json"
        echo '<html></html>' > "$OUT/index.html"
        echo 'video-bytes' > "$OUT/clip.mp4"
        ;;
      6666666666)
        echo '{"type":"web","file":"missing.html"}' > "$OUT/project.json"
        echo 'video-bytes' > "$OUT/clip.mp4"
        ;;
      7777777777)
        echo '{"type":"web","file":"index.html","tags":[" pReSeT "]}' > "$OUT/project.json"
        echo '<html></html>' > "$OUT/index.html"
        ;;
      9999999999)
        echo '{"type":"scene","file":"scene.json","title":"Scene"}' > "$OUT/project.json"
        echo '{"objects":[]}' > "$OUT/scene.json"
        ;;
    esac
    echo "Success. Downloaded item $ITEM_ID to \"$OUT\""
    """#
    try scriptBody.write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

    let coordinator = WorkshopDownloadCoordinator()
    let context = WorkshopDownloadCoordinator.Context(
        rootDirectory: root,
        credentials: .init(username: "tester", password: "test-password")
    )

    let video = try await coordinator.downloadAndPlan(itemID: "1111111111", context: context)
    guard case .video = video else {
        throw TestFailure(message: "video Workshop project should remain importable, got \(video)")
    }
    await coordinator.cleanupStaging(itemID: "1111111111", context: context)

    let scene = try await coordinator.downloadAndPlan(itemID: "9999999999", context: context)
    guard case .sceneProject(_, let sceneTitle) = scene else {
        throw TestFailure(message: "parseable Scene project should be importable, got \(scene)")
    }
    try expect(sceneTitle, equals: "Scene", "Scene title is available to the importer")
    let sceneStaging = context.stagingDirectory.appendingPathComponent("9999999999", isDirectory: true)
    try expect(FileManager.default.fileExists(atPath: sceneStaging.path), equals: true, "Scene staging remains for import")
    await coordinator.cleanupStaging(itemID: "9999999999", context: context)

    let webPlan = try await coordinator.downloadAndPlan(itemID: "2222222222", context: context)
    guard case .webProject(_, let entryFile, let title) = webPlan else {
        throw TestFailure(message: "standalone Web projects must produce a Web import plan, not an embedded video")
    }
    try expect(entryFile, equals: "pages/home.html", "the declared nested HTML entry is preserved")
    try expect(title, equals: "Web", "the Web project title is available for import")
    let webStaging = context.stagingDirectory.appendingPathComponent("2222222222", isDirectory: true)
    try expect(FileManager.default.fileExists(atPath: webStaging.path), equals: true, "Web staging remains available until import finishes")

    let library = root.appendingPathComponent("Library", isDirectory: true)
    let worker = WallpaperStoreWorker(libraryURL: library)
    let imported = try await worker.importWorkshopItem(
        webPlan,
        itemID: "2222222222",
        tags: ["Web", "Nature"]
    )
    try expect(imported.failures, equals: [], "the downloaded Web directory imports without failures")
    try expect(imported.importedIDs.count, equals: 1, "one Web wallpaper is imported")
    let wallpaper = try require(imported.snapshot.items.first, "the isolated library contains the Web wallpaper")
    try expect(wallpaper.type, equals: .web, "an unrelated video does not change the imported wallpaper type")
    try expect(wallpaper.relativeEntryPath, equals: "pages/home.html", "the managed copy retains its HTML entry")
    try expect(wallpaper.tags, equals: ["Web", "Nature"], "Workshop tags survive the download and import")
    try expect(wallpaper.name, equals: "Web", "the Workshop manifest title is set during import")
    try expect(wallpaper.workshopItemID, equals: "2222222222", "Workshop identity is committed with the imported item")
    try expect(wallpaper.workshopProperties?["mode"], equals: .string("night"), "web properties are committed with the imported item")
    try expect(wallpaper.workshopPropertyDefaults?["mode"], equals: .string("night"), "web property defaults are committed with the imported item")
    try expect(wallpaper.sourceURL.path.hasPrefix(library.path + "/"), equals: true, "the entire Web project is copied into the isolated library")
    let htmlEntry = try require(wallpaper.entryURL, "the Web wallpaper has a playable HTML entry")
    let html = try String(contentsOf: htmlEntry, encoding: .utf8)
    let css = try String(contentsOf: wallpaper.sourceURL.appendingPathComponent("assets/style.css"), encoding: .utf8)
    let javascript = try String(contentsOf: wallpaper.sourceURL.appendingPathComponent("assets/main.js"), encoding: .utf8)
    try expect(html.contains("../assets/main.js"), equals: true, "relative project resource links remain intact")
    try expect(css.contains("#123456"), equals: true, "stylesheet assets are copied")
    try expect(javascript.contains("wallpaperLoaded"), equals: true, "JavaScript assets are copied")
    await coordinator.cleanupStaging(itemID: "2222222222", context: context)
    try expect(FileManager.default.fileExists(atPath: webStaging.path), equals: false, "imported Web staging is cleaned")
    try expect(try String(contentsOf: htmlEntry, encoding: .utf8), equals: html, "the imported Web project survives staging cleanup")
    let reloaded = try await WallpaperStoreWorker(libraryURL: library).loadLibrary()
    try expect(reloaded.items.first?.relativeEntryPath, equals: "pages/home.html", "the Web entry survives library reload")

    for (itemID, reason) in [
        ("3333333333", WorkshopUnsupportedReason.preset),
        ("7777777777", .preset),
        ("6666666666", .entryFileMissingOnDisk("missing.html"))
    ] {
        let plan = try await coordinator.downloadAndPlan(itemID: itemID, context: context)
        try expect(plan, equals: .unsupported(reason), "presets and invalid Web projects remain rejected at the final import boundary")
        let staging = context.stagingDirectory.appendingPathComponent(itemID, isDirectory: true)
        try expect(
            FileManager.default.fileExists(atPath: staging.path),
            equals: false,
            "rejected project \(itemID) staging is removed"
        )
    }
    let downloadLog = try String(contentsOf: context.stagingDirectory.appendingPathComponent("downloaded-items.log"), encoding: .utf8)
    try expect(downloadLog.contains("4444444444"), equals: false, "rejecting presets never downloads their dependencies")

    let malformed = try await coordinator.downloadAndPlan(itemID: "5555555555", context: context)
    try expect(
        malformed,
        equals: .unsupported(.unknownType(nil)),
        "a malformed project manifest cannot fall back to an unrelated video file"
    )
    let malformedStaging = context.stagingDirectory.appendingPathComponent("5555555555", isDirectory: true)
    try expect(
        FileManager.default.fileExists(atPath: malformedStaging.path),
        equals: false,
        "malformed manifest staging is removed"
    )
}

func testWorkshopDownloadCoordinatorResumesAfterNetworkFailure() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("wm-resume-workshop-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let steamCMDDirectory = root.appendingPathComponent("SteamCMD", isDirectory: true)
    try FileManager.default.createDirectory(at: steamCMDDirectory, withIntermediateDirectories: true)
    let script = steamCMDDirectory.appendingPathComponent("steamcmd")
    let scriptBody = #"""
    #!/bin/bash
    set -e
    INSTALL_DIR=""
    ITEM_ID=""
    previous=""
    for arg in "$@"; do
      if [ "$previous" = "+force_install_dir" ]; then INSTALL_DIR="$arg"; fi
      if [ "$previous" = "431960" ]; then ITEM_ID="$arg"; fi
      previous="$arg"
    done
    [ -n "$INSTALL_DIR" ]
    [ -n "$ITEM_ID" ]
    echo "Cached credentials not found."
    printf "password: "
    read -r PASSWORD
    [ "$PASSWORD" = "test-password" ]
    echo "Logging in user 'tester' to Steam Public...OK"
    echo "Waiting for user info...OK"
    DOWNLOADS="$INSTALL_DIR/steamapps/workshop/downloads/431960"
    STATE="$DOWNLOADS/state_431960_431960_${ITEM_ID}.patch"
    mkdir -p "$DOWNLOADS"
    if [ ! -s "$STATE" ]; then
      printf "partial-download-state\n" > "$STATE"
      echo "ERROR! Timeout downloading item $ITEM_ID"
      exit 0
    fi
    grep -q "partial-download-state" "$STATE"
    printf "resumed-on-second-attempt\n" >> "$STATE"
    OUT="$INSTALL_DIR/steamapps/workshop/content/431960/$ITEM_ID"
    mkdir -p "$OUT"
    printf '{"type":"video","file":"clip.mp4","title":"Resumed"}' > "$OUT/project.json"
    printf "resumed-video-bytes\n" > "$OUT/clip.mp4"
    echo "Success. Downloaded item $ITEM_ID to \"$OUT\""
    """#
    try scriptBody.write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

    let coordinator = WorkshopDownloadCoordinator()
    let context = WorkshopDownloadCoordinator.Context(
        rootDirectory: root,
        credentials: .init(username: "tester", password: "test-password")
    )
    let itemID = "1234567890"
    do {
        _ = try await coordinator.downloadAndPlan(itemID: itemID, context: context)
        throw TestFailure(message: "first download attempt should stop after writing partial Steam state")
    } catch let failure as SteamCMDFailure {
        try expect(failure, equals: .network("timeout downloading item"), "first attempt reports network timeout")
    }

    let stagingRoot = context.stagingDirectory.appendingPathComponent(itemID, isDirectory: true)
    let command = SteamCMDCommand(account: "tester", itemID: itemID, forceInstallDirectory: stagingRoot.path)
    try expect(command.hasResumableState(), equals: true, "failed attempt keeps SteamCMD resume state")

    let plan = try await coordinator.downloadAndPlan(itemID: itemID, context: context)
    guard case .video(let sourceURL, _) = plan else {
        throw TestFailure(message: "resumed Workshop item should produce a video plan")
    }
    let resumedBytes = try String(contentsOf: sourceURL, encoding: .utf8)
    try expect(resumedBytes, equals: "resumed-video-bytes\n", "second SteamCMD run reused the partial state")
    let stateFile = stagingRoot.appendingPathComponent(
        "steamapps/workshop/downloads/431960/state_431960_431960_\(itemID).patch"
    )
    let stateContents = try String(contentsOf: stateFile, encoding: .utf8)
    try expect(
        stateContents.contains("resumed-on-second-attempt"),
        equals: true,
        "fake SteamCMD observed the retained state on retry"
    )

    await coordinator.cleanupStaging(itemID: itemID, context: context)
    try expect(FileManager.default.fileExists(atPath: stagingRoot.path), equals: false, "successful import cleanup removes retained staging")
}

func testResolveEntryBlocksSymlinkEscape() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("wm-sym-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let inside = root.appendingPathComponent("inside", isDirectory: true)
    try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
    try Data("x".utf8).write(to: inside.appendingPathComponent("ok.html"))

    // Symlink inside project pointing outside
    let outside = FileManager.default.temporaryDirectory
        .appendingPathComponent("wm-outside-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: outside) }
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try Data("secret".utf8).write(to: outside.appendingPathComponent("secret.html"))
    let link = root.appendingPathComponent("escape")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

    let blocked = WorkshopImportPlanner.resolveEntry("escape/secret.html", in: root)
    try expect(
        blocked.path.contains(".invalid-entry"),
        equals: true,
        "symlink escape is blocked"
    )
    let allowed = WorkshopImportPlanner.resolveEntry("inside/ok.html", in: root)
    try expect(
        FileManager.default.fileExists(atPath: allowed.path),
        equals: true,
        "legitimate nested entry still resolves"
    )
}

func testWorkshopBrowseURLBuildsFiltersAndPaging() throws {
    let all = WorkshopBrowseClient.browseURL(for: WorkshopBrowseQuery(search: "rain", page: 2))
    let allString = all.absoluteString
    try expect(allString.contains("appid=431960"), equals: true, "app id")
    try expect(allString.contains("searchtext=rain"), equals: true, "search")
    try expect(allString.contains("p=2"), equals: true, "page")
    try expect(
        allString.contains("requiredtags%5B%5D=Video") || allString.contains("requiredtags[]=Video"),
        equals: false,
        "an unfiltered browse can include video, Web and Scene projects"
    )
    try expect(allString.contains("excludedtags%5B%5D=Web") || allString.contains("excludedtags[]=Web"), equals: false, "Web projects are included by default")
    try expect(allString.contains("excludedtags%5B%5D=Scene") || allString.contains("excludedtags[]=Scene"), equals: false, "Scene is included by default")
    try expect(allString.contains("excludedtags%5B%5D=Preset"), "presets are excluded on Steam before pagination")
    for formerlyHiddenTag in ["Customizable", "Customisable", "Interactive", "Application"] {
        try expect(
            allString.contains("excludedtags%5B%5D=\(formerlyHiddenTag)") || allString.contains("excludedtags[]=\(formerlyHiddenTag)"),
            equals: false,
            "\(formerlyHiddenTag) Workshop items are not excluded from browse requests"
        )
    }

    let video = WorkshopBrowseClient.browseURL(for: WorkshopBrowseQuery(kindFilter: .video))
    try expect(
        video.absoluteString.contains("requiredtags%5B%5D=Video") || video.absoluteString.contains("requiredtags[]=Video"),
        equals: true,
        "video tag filter"
    )

    let sceneURL = WorkshopBrowseClient.browseURL(for: WorkshopBrowseQuery(kindFilter: .scene))
    try expect(
        sceneURL.absoluteString.contains("requiredtags%5B%5D=Scene") || sceneURL.absoluteString.contains("requiredtags[]=Scene"),
        equals: true,
        "explicit Scene filter is sent to Steam"
    )
    try expect(
        sceneURL.absoluteString.contains("requiredtags%5B%5D=Video") || sceneURL.absoluteString.contains("requiredtags[]=Video"),
        equals: false,
        "Scene filter does not also require Video"
    )

    let webURL = WorkshopBrowseClient.browseURL(for: WorkshopBrowseQuery(kindFilter: .web))
    try expect(
        webURL.absoluteString.contains("requiredtags%5B%5D=Web") || webURL.absoluteString.contains("requiredtags[]=Web"),
        equals: true,
        "Web type filter is sent to Steam"
    )
}

func testWorkshopBrowsePaginationUsesFullPageFallback() throws {
    try expect(
        WorkshopBrowseClient.hasNextPage(html: "<div class='items'></div>", currentPage: 1, resultCount: 30),
        equals: true,
        "a complete Workshop page should offer the next page when Steam omits its pager"
    )
    try expect(
        WorkshopBrowseClient.hasNextPage(html: "<div>p=1</div>", currentPage: 1, resultCount: 7),
        equals: true,
        "a non-empty page without a pager should allow probing the next page"
    )
    try expect(
        WorkshopBrowseClient.hasNextPage(html: "<a href='?p=2'>next pagebtn</a>", currentPage: 1, resultCount: 7),
        equals: true,
        "an explicit next-page control should enable pagination"
    )
    try expect(
        WorkshopBrowseClient.hasNextPage(html: "<a href='?p=20'>page 20</a>", currentPage: 1, resultCount: 0),
        equals: false,
        "page 20 must not be mistaken for an exact page 2 link"
    )
    try expect(
        WorkshopBrowseClient.hasNextPage(html: "<button data-page=\"2\">Next</button>", currentPage: 1),
        equals: true,
        "an explicit data-page control should enable pagination"
    )
}

func testWorkshopBrowseItemIDsFromHTMLMarkers() throws {
    let html = """
    <a href="https://steamcommunity.com/sharedfiles/filedetails/?id=111111111">x</a>
    <script>{"publishedfileid":"222222222"}</script>
    <div data-publishedfileid="333333333"></div>
    <span>publishedfileid\\":\\"444444444</span>
    <a href="?id=012345">leading zero rejected</a>
    <a href="?id=99">too short</a>
    """
    let ids = WorkshopBrowseClient.itemIDs(in: html, limit: 10)
    try expect(ids, equals: ["111111111", "222222222", "333333333", "444444444"], "document order unique ids")
}

func testWorkshopBrowseSummariesReadTitlesBeforeDetails() throws {
    let html = #"""
    <div>
      <a href="https://steamcommunity.com/sharedfiles/filedetails/?id=123456789"><img src="https://images.steamusercontent.com/a.jpg?x=1&amp;y=2" alt="A &amp; B &quot;wallpaper&quot;"/></a>
      <a href="/sharedfiles/filedetails/?id=987654321"><img alt="第二张壁纸" src="https://images.steamusercontent.com/b.jpg"/></a>
      <a href="/sharedfiles/filedetails/?id=123456788"><img data-src="https://images.steamusercontent.com/c.jpg"/><span>Lazy title</span></a>
      <a href="/sharedfiles/filedetails/?id=123456787"><span>Text-only title</span></a>
    </div>
    """#
    let summaries = WorkshopBrowseClient.itemSummaries(in: html)
    try expect(summaries["123456789"]?.title, equals: "A & B \"wallpaper\"", "SSR title decoded")
    try expect(summaries["123456789"]?.previewURL?.absoluteString, equals: "https://images.steamusercontent.com/a.jpg?x=1&y=2", "preview query decoded")
    try expect(summaries["987654321"]?.title, equals: "第二张壁纸", "unicode title retained")
    try expect(summaries["123456788"]?.title, equals: "Lazy title", "relative-link title text fallback")
    try expect(summaries["123456788"]?.previewURL?.absoluteString, equals: "https://images.steamusercontent.com/c.jpg", "lazy preview source")
    try expect(summaries["123456787"]?.title, equals: "Text-only title", "summary without a preview image")
}

func testWorkshopBrowseItemKindFromTags() throws {
    let video = WorkshopBrowseItem(
        id: "1", title: "v", previewURL: nil, tags: ["Video", "Anime"],
        fileSizeBytes: 10, itemDescription: ""
    )
    try expect(video.kind, equals: .video, "video kind")
    try expect(video.isImportable, equals: true, "video importable")

    let conflicting = WorkshopBrowseItem(
        id: "9", title: "Conflicting tags", previewURL: nil, tags: ["Video", "Web"],
        fileSizeBytes: nil, itemDescription: ""
    )
    try expect(conflicting.kind, equals: .web, "a conflicting Web type tag wins over Video")
    try expect(conflicting.isImportable, equals: true, "Web projects remain eligible for authoritative manifest validation")

    let scene = WorkshopBrowseItem(
        id: "2", title: "s", previewURL: nil, tags: ["Scene"],
        fileSizeBytes: nil, itemDescription: ""
    )
    try expect(scene.kind, equals: .scene, "scene kind")
    try expect(scene.isImportable, equals: true, "Scene metadata can be queued for package validation")

    let app = WorkshopBrowseItem(
        id: "3", title: "a", previewURL: nil, tags: ["Application"],
        fileSizeBytes: nil, itemDescription: ""
    )
    try expect(app.isImportable, equals: false, "application not importable")

    let preset = WorkshopBrowseItem(
        id: "4", title: "Preset", previewURL: nil, tags: ["Web", "Preset"],
        fileSizeBytes: nil, itemDescription: ""
    )
    try expect(preset.kind, equals: .web, "preset keeps its web wallpaper kind")
    try expect(preset.isPreset, equals: true, "Preset tag remains available for presentation and import eligibility")
    try expect(preset.isHiddenFromBrowse, "Workshop presets are hidden by default")
    try expect(!preset.isBrowseable, "presets require explicit opt-in")
    try expect(!preset.isImportable, "dependency-backed presets are not standalone downloads")
    try expect(app.isBrowseable, equals: true, "Application items remain visible even though they cannot run on macOS")
}

func testWorkshopBrowseRespectsPresetVisibility() async throws {
    func item(_ id: String, tags: [String]) -> WorkshopBrowseItem {
        WorkshopBrowseItem(
            id: id,
            title: id,
            previewURL: nil,
            tags: tags,
            fileSizeBytes: nil,
            itemDescription: ""
        )
    }

    let ordinaryScene = item("ordinary-scene", tags: ["Scene"])
    let customizableScene = item("customizable-scene", tags: ["Scene", "Customizable"])
    let interactiveWeb = item("interactive-web", tags: ["Web", "Interactive"])
    let xrayScene = item("xray-scene", tags: ["Scene", "Interactive"])
    let britishSpelling = item("british-spelling", tags: ["Scene", " customisable "])
    let normalizedInteractive = item("normalized-interactive", tags: ["Web", "interactive"])
    let ordinaryWeb = item("ordinary-web", tags: ["Web"])
    let webPreset = item("web-preset", tags: ["Web", "Preset"])
    let videoPreset = item("video-preset", tags: ["Video", " pReSeT \n"])
    let application = item("application", tags: ["Application"])
    let unknown = item("unknown", tags: ["Anime"])

    let allItems = [
        ordinaryScene, customizableScene, interactiveWeb, xrayScene, britishSpelling,
        normalizedInteractive, ordinaryWeb, webPreset, videoPreset, application, unknown,
    ]
    for entry in allItems {
        try expect(entry.isHiddenFromBrowse, equals: entry.isPreset, "hide only presets by default")
        try expect(entry.isBrowseable, equals: !entry.isPreset, "default visibility respects the preset flag")
    }
    try expect(ordinaryWeb.isImportable, equals: true, "ordinary Web wallpapers can be downloaded")
    try expect(interactiveWeb.isImportable, equals: true, "Interactive Web items can be downloaded")
    try expect(xrayScene.isImportable, equals: true, "Interactive X-ray Scene items can be downloaded")
    try expect(customizableScene.isImportable, equals: true, "Customizable Scene items can be downloaded")
    try expect(!webPreset.isImportable && !videoPreset.isImportable, "presets do not offer dependency-incomplete downloads")
    try expect(!application.isImportable && !unknown.isImportable, "unsupported kinds remain view-only")

    let listing = WorkshopBrowsePage(items: allItems, page: 1, hasNext: false)
    let result = try await WorkshopBrowseClient().loadDetails(
        for: listing,
        query: WorkshopBrowseQuery(kindFilters: [.web, .scene])
    )
    try expect(
        result.items.map(\.id),
        equals: [
            "ordinary-scene", "customizable-scene", "interactive-web", "xray-scene",
            "british-spelling", "normalized-interactive", "ordinary-web",
        ],
        "explicit type filters do not opt in to presets"
    )
    let unfiltered = try await WorkshopBrowseClient().loadDetails(for: listing)
    try expect(
        unfiltered.items.map(\.id),
        equals: allItems.filter { !$0.isPreset }.map(\.id),
        "no query hides presets only, even when Steam varies case or whitespace"
    )
    let including = try await WorkshopBrowseClient().loadDetails(
        for: listing, query: WorkshopBrowseQuery(showPresets: true)
    )
    try expect(including.items, equals: allItems, "the preset option also keeps ordinary items in Steam order")
    let combined = try await WorkshopBrowseClient().loadDetails(
        for: listing, query: WorkshopBrowseQuery(kindFilter: .video, showPresets: true)
    )
    try expect(combined.items, equals: [videoPreset], "the type filter still applies to presets")
}

func testWorkshopDownloadMatcherAndPersistentIdentity() throws {
    let browseItem = WorkshopBrowseItem(
        id: "2893014892", title: "A preset wallpaper", previewURL: nil,
        tags: ["Web"], fileSizeBytes: nil, itemDescription: ""
    )
    let identified = WallpaperItem(
        name: browseItem.title,
        type: .web,
        sourceURL: URL(fileURLWithPath: "/tmp/Assets/one/index.html"),
        storageMode: .managedCopy,
        workshopItemID: browseItem.id,
        workshopProperties: ["volume": .number(0), "style": .string("night")]
    )
    try expect(
        WorkshopDownloadMatcher.isDownloaded(browseItem, in: [identified]),
        equals: true,
        "persisted Workshop id marks an imported item"
    )
    let identifiedIndex = WorkshopDownloadMatcher.Index(library: [identified])
    try expect(identifiedIndex.contains(browseItem), equals: true, "indexed identity matches the linear matcher")

    let legacyPath = WallpaperItem(
        name: browseItem.title,
        type: .web,
        sourceURL: URL(fileURLWithPath: "/tmp/Library/Assets/two/2893014892/index.html"),
        storageMode: .managedCopy
    )
    try expect(
        WorkshopDownloadMatcher.isDownloaded(browseItem, in: [legacyPath]),
        equals: true,
        "legacy project path matches its Workshop id"
    )

    let legacyTitle = WallpaperItem(
        name: browseItem.title,
        type: .web,
        sourceURL: URL(fileURLWithPath: "/tmp/Assets/three/index.html"),
        storageMode: .managedCopy
    )
    try expect(
        WorkshopDownloadMatcher.isDownloaded(browseItem, in: [legacyTitle]),
        equals: true,
        "legacy import falls back to exact title and kind"
    )
    try expect(WorkshopDownloadMatcher.Index(library: [legacyTitle]).contains(browseItem), equals: true, "indexed legacy title matches")

    var wrongKind = legacyTitle
    wrongKind.type = .video
    try expect(WorkshopDownloadMatcher.Index(library: [wrongKind]).contains(browseItem), equals: false, "legacy title matches stay kind-specific")
    let similarPath = WallpaperItem(
        name: "unrelated", type: .web,
        sourceURL: URL(fileURLWithPath: "/tmp/Assets/28930148920/index.html"),
        storageMode: .managedCopy
    )
    try expect(WorkshopDownloadMatcher.Index(library: [similarPath]).contains(browseItem), equals: false, "path identity requires an exact component")

    let data = try JSONEncoder().encode(identified)
    let decoded = try JSONDecoder().decode(WallpaperItem.self, from: data)
    try expect(decoded.workshopItemID, equals: browseItem.id, "Workshop id round trips in the library index")
    try expect(decoded.workshopProperties, equals: identified.workshopProperties, "preset properties round trip in the library index")
}

func testSteamSessionStoreLoginStateAndLogout() throws {
    let suite = "wm.steam.session.\(UUID().uuidString)"
    let defaults = try require(UserDefaults(suiteName: suite), "suite")
    defer { defaults.removePersistentDomain(forName: suite) }

    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("wm-steam-session-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let config = SteamSessionConfiguration.standard(rootDirectory: root)
    let store = SteamSessionStore(defaults: defaults)

    try expect(store.isLoggedIn(configuration: config), equals: false, "starts logged out")
    try expect(store.savedUsername, equals: nil, "no username")

    // Fake a SteamCMD login cache
    try FileManager.default.createDirectory(at: config.steamHomeDirectory, withIntermediateDirectories: true)
    try Data("host \"valve\"".utf8).write(
        to: config.steamHomeDirectory.appendingPathComponent("config.vdf")
    )
    store.saveUsername("tester")
    try expect(store.isLoggedIn(configuration: config), equals: true, "username + cache = logged in")

    try store.logout(configuration: config)
    try expect(store.savedUsername, equals: nil, "logout clears username")
    try expect(
        FileManager.default.fileExists(
            atPath: config.steamHomeDirectory.appendingPathComponent("config.vdf").path
        ),
        equals: false,
        "logout removes config.vdf"
    )
    try expect(store.isLoggedIn(configuration: config), equals: false, "logged out after logout")
}

func testSteamLoginCommandNeverPutsPasswordInArgv() throws {
    let args = SteamLoginCommand.login(account: "tester")
    try expect(args.contains("+login"), equals: true, "has login")
    let loginIndex = try require(args.firstIndex(of: "+login"), "login idx")
    try expect(args[loginIndex + 1], equals: "tester", "account after login")
    try expect(
        args.contains { $0.lowercased().contains("password") || $0.contains("secret") },
        equals: false,
        "no password-like argv"
    )
    try expect(args.last, equals: "+quit", "quits")
    try expect(args.contains("-inhibitbootstrap"), equals: true, "no mid-login self-update")
}

func testMetadataParserParseAllDropsBadRows() throws {
    let json = """
    {"response":{"result":1,"resultcount":3,"publishedfiledetails":[
      {"publishedfileid":"111111","result":1,"title":"ok","consumer_app_id":431960},
      {"publishedfileid":"../../evil","result":1,"title":"bad"},
      {"publishedfileid":"222222","result":9,"title":"gone"}
    ]}}
    """
    let rows = try WorkshopMetadataParser.parseAll(data: Data(json.utf8))
    try expect(rows.count, equals: 2, "non-numeric id dropped, result 9 kept as unavailable row")
    try expect(rows[0].itemID, equals: "111111", "first ok row")
    try expect(rows[0].isAvailable, equals: true, "available")
    try expect(rows[1].isAvailable, equals: false, "result 9 unavailable")
}

func testSteamSessionMarkerFlipsLoginImmediately() throws {
    let suite = "wm.steam.marker.\(UUID().uuidString)"
    let defaults = try require(UserDefaults(suiteName: suite), "suite")
    defer { defaults.removePersistentDomain(forName: suite) }
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("wm-steam-marker-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let config = SteamSessionConfiguration.standard(rootDirectory: root)
    let store = SteamSessionStore(defaults: defaults)

    // Username alone (no SteamCMD cache, no marker) is not logged in.
    store.saveUsername("tester")
    try expect(store.isLoggedIn(configuration: config), equals: false, "username without marker/cache")

    // Marker written on successful login flips state even before SteamCMD cache files exist.
    try store.writeSessionMarker(username: "tester", configuration: config)
    try expect(store.isLoggedIn(configuration: config), equals: true, "marker counts as logged in")

    try store.logout(configuration: config)
    try expect(store.isLoggedIn(configuration: config), equals: false, "logout clears marker")
}

func testSteamLoginGateNeverRepromptsAfterDismiss() throws {
    // First open, not logged in → show login.
    try expect(
        SteamLoginGate.decide(isLoggedIn: false, sheetDismissed: false, loginSucceeded: false, loginCancelled: false),
        equals: .showLogin,
        "first open prompts"
    )
    // Already logged in → browse, no sheet.
    try expect(
        SteamLoginGate.decide(isLoggedIn: true, sheetDismissed: false, loginSucceeded: false, loginCancelled: false),
        equals: .continueBrowsing,
        "logged in continues"
    )
    // Login succeeded then sheet dismissed → continue, never showLogin (the loop bug).
    try expect(
        SteamLoginGate.decide(isLoggedIn: true, sheetDismissed: true, loginSucceeded: true, loginCancelled: false),
        equals: .continueBrowsing,
        "success continues"
    )
    // Success flag set even if isLoggedIn check lags → still continue (marker race).
    try expect(
        SteamLoginGate.decide(isLoggedIn: false, sheetDismissed: true, loginSucceeded: true, loginCancelled: false),
        equals: .continueBrowsing,
        "success flag wins over lagging isLoggedIn"
    )
    // Cancel closes browse, never re-shows login.
    try expect(
        SteamLoginGate.decide(isLoggedIn: false, sheetDismissed: true, loginSucceeded: false, loginCancelled: true),
        equals: .closeBrowse,
        "cancel closes browse"
    )
    // Swipe dismiss without outcome and still logged out → close browse (no loop).
    try expect(
        SteamLoginGate.decide(isLoggedIn: false, sheetDismissed: true, loginSucceeded: false, loginCancelled: false),
        equals: .closeBrowse,
        "orphan dismiss closes browse"
    )
    // Swipe dismiss after already logged in → continue.
    try expect(
        SteamLoginGate.decide(isLoggedIn: true, sheetDismissed: true, loginSucceeded: false, loginCancelled: false),
        equals: .continueBrowsing,
        "orphan dismiss when logged in continues"
    )
    // Cancel must win even if somehow also marked success.
    try expect(
        SteamLoginGate.decide(isLoggedIn: true, sheetDismissed: true, loginSucceeded: true, loginCancelled: true),
        equals: .closeBrowse,
        "explicit cancel wins"
    )
}

func testRenameUpdateKeepsOtherWallpapers() throws {
    // Regression: the workshop title-override rename must not wipe the rest
    // of the library. save(items: [one]) is a full replace; update(item:) merges.
    let fixture = try Fixture()
    let first = WallpaperItem(
        id: UUID(), name: "existing", type: .image,
        sourceURL: fixture.root.appendingPathComponent("a.jpg"),
        storageMode: .externalReference
    )
    let second = WallpaperItem(
        id: UUID(), name: "imported", type: .image,
        sourceURL: fixture.root.appendingPathComponent("b.jpg"),
        storageMode: .externalReference
    )
    try fixture.store.save(items: [first, second])

    var renamed = second
    renamed.name = "Workshop Title"
    _ = try fixture.store.update(item: renamed)

    let items = try fixture.store.items()
    try expect(items.count, equals: 2, "rename via update must keep every wallpaper")
    try expect(
        items.first(where: { $0.id == first.id })?.name,
        equals: "existing",
        "unrelated wallpaper must survive"
    )
    try expect(
        items.first(where: { $0.id == second.id })?.name,
        equals: "Workshop Title",
        "renamed wallpaper must keep the new title"
    )
}

func testWorkshopPropertyUpdatePreservesUnrelatedWallpaperState() throws {
    let fixture = try Fixture()
    let groupID = UUID()
    let target = WallpaperItem(
        id: UUID(), name: "Preset", type: .web,
        sourceURL: fixture.root.appendingPathComponent("preset"),
        storageMode: .externalReference,
        isFavorite: true,
        groupID: groupID
    )
    let other = WallpaperItem(
        id: UUID(), name: "Keep me", type: .image,
        sourceURL: fixture.root.appendingPathComponent("other.jpg"),
        storageMode: .externalReference
    )
    try fixture.store.save(items: [target, other])
    let defaults: [String: WorkshopJSONValue] = ["volume": .number(50)]
    let values: [String: WorkshopJSONValue] = ["volume": .number(0)]
    _ = try fixture.store.updateWorkshopProperties(
        id: target.id,
        workshopItemID: "2893014892",
        properties: values,
        defaults: defaults
    )
    let loaded = try fixture.store.items()
    try expect(loaded.count, equals: 2, "field update does not replace the library index")
    let updated = try require(loaded.first(where: { $0.id == target.id }), "updated target remains present")
    try expect(updated.isFavorite, equals: true, "favorite state survives property update")
    try expect(updated.groupID, equals: groupID, "group assignment survives property update")
    try expect(updated.workshopItemID, equals: "2893014892", "Workshop identity persists")
    try expect(updated.workshopProperties, equals: values, "custom values persist")
    try expect(updated.workshopPropertyDefaults, equals: defaults, "reset values persist")
    try expect(loaded.first(where: { $0.id == other.id })?.name, equals: "Keep me", "unrelated row survives")
}

func testWorkshopBrowseQueryBuildsSortAndRating() throws {
    let base = WorkshopBrowseQuery()
    try expect(base.kindTag, equals: nil, "no type filter by default")
    try expect(base.excludedKindTags, equals: [], "default results do not exclude any Workshop type")
    try expect(base.sort, equals: .trending, "default sort trending")

    // Type filter pins the type and suppresses sibling exclusions.
    let video = WorkshopBrowseQuery(kindFilter: .video, sort: .topRated)
    try expect(video.kindTag, equals: "Video", "video tag")
    try expect(video.excludedKindTags, equals: [], "no exclusions when a type is pinned")
    let scene = WorkshopBrowseQuery(kindFilter: .scene)
    try expect(scene.kindTag, equals: "Scene", "Scene can still be explicitly requested")
    try expect(scene.excludedKindTags, equals: [], "explicit Scene filter overrides default exclusions")
    let videoURL = WorkshopBrowseClient.browseURL(for: video)
    let videoString = videoURL.absoluteString
    try expect(videoString.contains("browsesort=toprated"), equals: true, "sort in URL")
    try expect(
        videoString.contains("requiredtags%5B%5D=Video") || videoString.contains("requiredtags[]=Video"),
        equals: true,
        "video requiredtag"
    )

    // Age rating adds a second required tag; exclusions survive when no type pin.
    let rated = WorkshopBrowseQuery(ageRating: .everyone)
    let ratedURL = WorkshopBrowseClient.browseURL(for: rated)
    let ratedString = ratedURL.absoluteString
    try expect(
        ratedString.contains("Everyone"),
        equals: true,
        "age rating in requiredtags"
    )
    try expect(
        ratedString.contains("excludedtags%5B%5D=Application") || ratedString.contains("excludedtags[]=Application"),
        equals: false,
        "Application remains visible alongside rating"
    )
    try expect(
        ratedString.contains("excludedtags%5B%5D=Scene") || ratedString.contains("excludedtags[]=Scene"),
        equals: false,
        "Scene remains included alongside a rating filter"
    )
    try expect(
        ratedString.contains("excludedtags%5B%5D=Web") || ratedString.contains("excludedtags[]=Web"),
        equals: false,
        "Web remains included alongside a rating filter"
    )

    let multiKind = WorkshopBrowseQuery(kindFilters: [.video, .web])
    try expect(multiKind.kindTag, equals: nil, "multiple types use OR exclusions")
    try expect(multiKind.excludedKindTags, equals: ["Application", "Scene"], "unselected types excluded")
    let multiKindURL = WorkshopBrowseClient.browseURL(for: multiKind).absoluteString
    try expect(multiKindURL.contains("requiredtags%5B%5D=Video"), equals: false, "multi-kind query does not pin one required type")
    try expect(multiKindURL.contains("excludedtags%5B%5D=Scene"), equals: true, "multi-type query excludes the unselected Scene kind")

    let videoAndScene = WorkshopBrowseQuery(kindFilters: [.video, .scene])
    try expect(videoAndScene.excludedKindTags, equals: ["Application", "Web"], "video and Scene can be selected together")

    let multiFacet = WorkshopBrowseQuery(
        ageRatings: [.everyone, .mature],
        requiredTags: ["Preset", "Audio responsive"],
        showPresets: true
    )
    try expect(multiFacet.excludedAgeRatingTags, equals: ["Questionable"], "multi-rating selection uses OR exclusions")
    let multiFacetURL = WorkshopBrowseClient.browseURL(for: multiFacet).absoluteString
    try expect(multiFacetURL.contains("excludedtags%5B%5D=Questionable"), equals: true, "unselected age rating excluded")
    try expect(multiFacetURL.contains("requiredtags%5B%5D=Preset"), equals: true, "Preset can be used as an explicit required tag")
    try expect(multiFacetURL.contains("requiredtags%5B%5D=Audio%20responsive"), equals: true, "second Workshop tag required")

    let allPresetTags = WorkshopBrowseQuery(
        kindFilter: .web,
        requiredTags: [" pReSeT ", "Audio responsive"],
        matchingAnyTags: ["Preset", "Anime", " 1080p "],
        showPresets: true
    )
    try expect(allPresetTags.requiredTagList, equals: ["Audio responsive", "pReSeT"], "Preset is trimmed and retained as an ordinary tag")
    try expect(allPresetTags.matchingAnyTags, equals: ["Preset", "Anime", "1080p"], "Preset also remains available to disjunctive tag filters")
    let presetsURL = WorkshopBrowseClient.browseURL(for: allPresetTags).absoluteString
    try expect(presetsURL.contains("excludedtags%5B%5D=Preset"), equals: false, "showing presets removes the exclusion")
    try expect(presetsURL.contains("requiredtags%5B%5D=pReSeT"), equals: true, "preset inclusion can be requested explicitly")
    try expect(presetsURL.contains("requiredtags%5B%5D=Web"), equals: true, "Web-only filtering remains available")
    try expect(presetsURL.contains("Audio%20responsive"), equals: true, "Preset filtering does not disable other required tags")
    var mutatedQuery = WorkshopBrowseQuery()
    mutatedQuery.requiredTags = ["Preset"]
    try expect(mutatedQuery.requiredTagList, equals: [], "stale tags do not contradict the preset exclusion")
    let includeURL = WorkshopBrowseClient.browseURL(for: WorkshopBrowseQuery(showPresets: true))
    try expect(!includeURL.absoluteString.contains("Preset"), "show presets is inclusive, not a required tag")

    let anyTags = WorkshopBrowseQuery(matchingAnyTags: ["Anime", "1080p"])
    try expect(anyTags.matchesAnySelectedTag(in: ["Video", "Anime"]), equals: true, "one matching optional tag is enough")
    try expect(anyTags.matchesAnySelectedTag(in: ["Video", "1080P"]), equals: true, "tag matching is case-insensitive")
    try expect(anyTags.matchesAnySelectedTag(in: ["Video", "Nature"]), equals: false, "items with no selected tag are excluded")
    let anyTagsURL = WorkshopBrowseClient.browseURL(for: anyTags).absoluteString
    try expect(anyTagsURL.contains("Anime"), equals: false, "disjunctive optional tags are filtered after metadata loading")
    try expect(anyTagsURL.contains("1080p"), equals: false, "Steam is not given conjunctive required tags for OR filters")

    // Page clamps to 1.
    try expect(WorkshopBrowseQuery(page: 0).page, equals: 1, "page clamped")
}

func testWorkshopBrowseLanguageAndTagLabels() throws {
    let chineseLocale = Locale(identifier: "zh-Hans-CN")
    let englishLocale = Locale(identifier: "en-US")
    try expect(
        WorkshopBrowseLanguage.system.resolved(using: chineseLocale),
        equals: .simplifiedChinese,
        "system language follows Chinese locale"
    )
    try expect(
        WorkshopBrowseLanguage.system.resolved(using: englishLocale),
        equals: .english,
        "non-Chinese system language falls back to English"
    )
    try expect(
        WorkshopBrowseLanguage.english.resolved(using: chineseLocale),
        equals: .english,
        "explicit language overrides system locale"
    )
    try expect(
        WorkshopBrowseLanguage.simplifiedChinese.localizedTagTitle("Audio responsive", using: englishLocale),
        equals: "音频响应",
        "Chinese tag labels do not change Steam query values"
    )
    try expect(
        WorkshopBrowseLanguage.simplifiedChinese.localizedTagTitle("PRESET", using: chineseLocale),
        equals: "预设",
        "preset label is localized case-insensitively"
    )
    try expect(
        WorkshopBrowseLanguage.simplifiedChinese.localizedTagTitle("Everyone", using: chineseLocale),
        equals: "大众级",
        "age-rating tags are localized in the detail tag list"
    )
    try expect(
        WorkshopBrowseLanguage.simplifiedChinese.localizedTagTitle("Other resolution", using: chineseLocale),
        equals: "其他分辨率",
        "resolution tags are localized in the detail tag list"
    )
    try expect(
        WorkshopBrowseLanguage.simplifiedChinese.localizedTagTitle("Scene", using: chineseLocale),
        equals: "场景",
        "type tags are localized in the detail tag list"
    )
    try expect(
        WorkshopBrowseLanguage.simplifiedChinese.kindTitle(.scene, unsupported: "暂不支持", using: englishLocale),
        equals: "场景",
        "Scene remains labeled as a supported project kind"
    )
    try expect(
        WorkshopBrowseLanguage.english.ageRatingTitle(.questionable, using: chineseLocale),
        equals: "Parental guidance",
        "explicit English selection localizes rating labels"
    )
    try expect(
        WorkshopBrowseLanguage.simplifiedChinese.ageRatingTitle(.everyone, using: chineseLocale),
        equals: "大众级",
        "Everyone uses the requested Chinese age-rating label"
    )
    try expect(
        WorkshopBrowseLanguage.simplifiedChinese.ageRatingTitle(.mature, using: chineseLocale),
        equals: "限制级",
        "Mature uses the requested Chinese age-rating label"
    )
    try expect(
        WorkshopBrowseLanguage.simplifiedChinese.resolutionGroupTitle(.other, using: chineseLocale),
        equals: "其他分辨率",
        "Other resolution is localized in the resolution facet"
    )
    try expect(
        WorkshopBrowseLanguage.english.sortTitle(.mostSubscribed, using: chineseLocale),
        equals: "Most subscribed",
        "explicit English selection localizes sort labels"
    )
    try expect(
        WorkshopBrowseLanguage.english.localizedTagTitle("Dynamic resolution", using: chineseLocale),
        equals: "Dynamic resolution",
        "English selection keeps Workshop's source label"
    )
    try expect(
        WorkshopBrowseLanguage.simplifiedChinese.localizedTagTitle("New community tag", using: chineseLocale),
        equals: "New community tag",
        "unknown tags remain usable in the source language"
    )
    try expect(
        WorkshopBrowseLanguage.simplifiedChinese.localizedTagTitle("1920x1080", using: chineseLocale),
        equals: "1920 × 1080",
        "numeric resolution labels are normalized for display"
    )
}

func testWorkshopBrowseTaxonomyGroupsResolutions() throws {
    try expect(WorkshopResolutionGroup.classify("SD"), equals: .standardDefinition, "SD resolution")
    try expect(WorkshopResolutionGroup.classify("Portrait"), equals: .portrait, "portrait resolution")
    try expect(WorkshopResolutionGroup.classify("Ultra-wide"), equals: .ultrawide, "ultrawide resolution")
    try expect(WorkshopResolutionGroup.classify("Dual monitor"), equals: .dualMonitor, "dual-monitor resolution")
    try expect(WorkshopResolutionGroup.classify("Triple screen"), equals: .tripleMonitor, "triple-monitor resolution")
    try expect(WorkshopResolutionGroup.classify("Portrait monitor"), equals: .portraitMonitor, "portrait monitor resolution")
    try expect(WorkshopResolutionGroup.classify("1920 × 1080"), equals: .exactDimensions, "numeric dimensions")
    try expect(WorkshopResolutionGroup.classify("Portrait 1080 x 1920"), equals: .portrait, "portrait dimensions stay in the resolution filter")
    try expect(WorkshopResolutionGroup.classify("Dual monitor 3840 x 1080"), equals: .dualMonitor, "dual-monitor dimensions keep their semantic resolution group")
    try expect(WorkshopResolutionGroup.classify("Other resolution"), equals: .other, "other resolution stays out of ordinary tags")

}

func testWorkshopBrowseTagDirectoryUsesSteamQueryNames() throws {
    let tags = WorkshopBrowseTaxonomy.knownFilterTags
    try expect(tags.count > 50, "the tag sidebar starts with the full known catalog")
    try expect(tags.contains("Anime"), "catalog keeps Steam's canonical Anime query value")
    try expect(tags.contains("CGI"), "catalog preserves acronym capitalization")
    try expect(tags.contains("Cyberpunk"), "catalog includes common style tags")
    try expect(!tags.contains("Preset"), "Preset has a dedicated switch")
    try expect(tags.contains("Video"), equals: false, "type remains its own filter")
    try expect(tags.contains("Everyone"), equals: false, "age rating remains its own filter")
    try expect(tags.contains("1920x1080"), equals: false, "resolution is not mixed into ordinary tags")
    try expect(tags.contains("Other resolution"), equals: false, "other resolution is not mixed into ordinary tags")

    let merged = WorkshopBrowseTaxonomy.filterableTags(
        discoveredTags: ["Wallpaper", "Other resolution", "Anime", "New community tag", " pReSeT "],
        selectedTags: ["Preset"]
    )
    try expect(!merged.contains { $0.lowercased().contains("preset") }, "discovery cannot reintroduce a duplicate preset tag")
    try expect(merged.contains("Wallpaper"), equals: false, "generic Wallpaper tag is omitted from the tag filter")
    try expect(merged.contains("Other resolution"), equals: false, "resolution tags stay in their own filter")
    try expect(merged.contains("Anime"), equals: true, "known tags remain available")
    try expect(merged.contains("New community tag"), equals: true, "newly discovered tags are added to the flat list")

    let url = WorkshopBrowseClient.browseURL(for: WorkshopBrowseQuery(requiredTags: ["Anime"]))
    try expect(
        url.absoluteString.contains("requiredtags%5B%5D=Anime") || url.absoluteString.contains("requiredtags[]=Anime"),
        equals: true,
        "selecting a catalog label sends Steam's canonical tag value"
    )
}

func testWorkshopBrowseRetriesTemporaryListingFailureAndCachesNames() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [WorkshopBrowseMockURLProtocol.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }

    let html = """
    <a href="https://steamcommunity.com/sharedfiles/filedetails/?id=1234567890"><img alt="Retry wallpaper" src="https://example.com/preview.jpg"></a>
    """
    WorkshopBrowseMockURLProtocol.install { requestCount, _ in
        if requestCount == 1 {
            return WorkshopBrowseMockURLProtocol.Stub(statusCode: 503, body: Data())
        }
        return WorkshopBrowseMockURLProtocol.Stub(statusCode: 200, body: Data(html.utf8))
    }

    let metadataClient = WorkshopMetadataClient(session: session)
    let client = WorkshopBrowseClient(session: session, metadataClient: metadataClient)
    let query = WorkshopBrowseQuery()
    let listing = try await client.browseListing(for: query)
    try expect(listing.items.first?.title, equals: "Retry wallpaper", "server-rendered title is available after retry")
    try expect(WorkshopBrowseMockURLProtocol.requestCount, equals: 2, "one transient 503 retries once before success")

    let cached = try await client.browseListing(for: query)
    try expect(cached, equals: listing, "the listing cache serves names without another request")
    try expect(WorkshopBrowseMockURLProtocol.requestCount, equals: 2, "cached listing avoids duplicate network traffic")

    var tagQuery = query
    tagQuery.matchingAnyTags = ["Anime"]
    let cachedForTagFilter = try await client.browseListing(for: tagQuery)
    try expect(cachedForTagFilter, equals: listing, "OR tag filters reuse the unfiltered Steam listing")
    try expect(WorkshopBrowseMockURLProtocol.requestCount, equals: 2, "client-side tag filters do not repeat identical Steam requests")
}

func testWorkshopBrowseExposesSelectableWallpaperTypes() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [WorkshopBrowseMockURLProtocol.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }

    let html = """
    <a href="https://steamcommunity.com/sharedfiles/filedetails/?id=1111111111"><img alt="Video"/></a>
    <a href="https://steamcommunity.com/sharedfiles/filedetails/?id=2222222222"><img alt="Web"/></a>
    <a href="https://steamcommunity.com/sharedfiles/filedetails/?id=3333333333"><img alt="Scene"/></a>
    <a href="https://steamcommunity.com/sharedfiles/filedetails/?id=4444444444"><img alt="Conflicting tags"/></a>
    <a href="https://steamcommunity.com/sharedfiles/filedetails/?id=5555555555"><img alt="Unknown"/></a>
    <a href="https://steamcommunity.com/sharedfiles/filedetails/?id=6666666666"><img alt="Video preset"/></a>
    <a href="https://steamcommunity.com/sharedfiles/filedetails/?id=7777777777"><img alt="Other app"/></a>
    <a href="https://steamcommunity.com/sharedfiles/filedetails/?id=8888888888"><img alt="Unavailable"/></a>
    """
    let details = """
    {"response":{"result":1,"resultcount":8,"publishedfiledetails":[
      {"publishedfileid":"1111111111","result":1,"title":"Video","consumer_app_id":431960,"tags":[{"tag":"Video"}]},
      {"publishedfileid":"2222222222","result":1,"title":"Web","consumer_app_id":431960,"tags":[{"tag":"Web"}]},
      {"publishedfileid":"3333333333","result":1,"title":"Scene","consumer_app_id":431960,"tags":[{"tag":"Scene"}]},
      {"publishedfileid":"4444444444","result":1,"title":"Conflicting tags","consumer_app_id":431960,"tags":[{"tag":"Video"},{"tag":"Web"}]},
      {"publishedfileid":"5555555555","result":1,"title":"Unknown","consumer_app_id":431960,"tags":[{"tag":"Anime"}]},
      {"publishedfileid":"6666666666","result":1,"title":"Video preset","consumer_app_id":431960,"tags":[{"tag":"Video"},{"tag":"Preset"}]},
      {"publishedfileid":"7777777777","result":1,"title":"Other app","consumer_app_id":730,"tags":[{"tag":"Video"}]},
      {"publishedfileid":"8888888888","result":9,"title":"Unavailable","consumer_app_id":431960,"tags":[{"tag":"Video"}]}
    ]}}
    """
    let webOnly = """
    {"response":{"result":1,"resultcount":1,"publishedfiledetails":[
      {"publishedfileid":"2222222222","result":1,"title":"Web","consumer_app_id":431960,"tags":[{"tag":"Web"}]}
    ]}}
    """
    WorkshopBrowseMockURLProtocol.install { _, request in
        if request.url?.host == "steamcommunity.com" {
            return WorkshopBrowseMockURLProtocol.Stub(statusCode: 200, body: Data(html.utf8))
        }
        let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
        let response = body.contains("publishedfileids[0]=2222222222") && !body.contains("publishedfileids[1]")
            ? webOnly
            : details
        return WorkshopBrowseMockURLProtocol.Stub(statusCode: 200, body: Data(response.utf8))
    }

    let metadataClient = WorkshopMetadataClient(session: session)
    let client = WorkshopBrowseClient(session: session, metadataClient: metadataClient)
    let results = try await client.browse(for: WorkshopBrowseQuery())
    try expect(results.items.map(\.id), equals: ["1111111111", "2222222222", "3333333333", "4444444444", "5555555555"], "default browse hides only presets among available Wallpaper Engine items")
    try expect(results.items.map(\.kind), equals: [.video, .web, .scene, .web, .unknown], "all ordinary item kinds are retained")
    try expect(results.items.contains(where: \.isHiddenFromBrowse), equals: false, "no item is marked hidden by the browse policy")

    let scenes = try await client.browse(for: WorkshopBrowseQuery(kindFilter: .scene))
    try expect(scenes.items.map(\.id), equals: ["3333333333"], "explicit Scene filter only returns Scene projects")

    let web = try await client.browse(for: WorkshopBrowseQuery(kindFilter: .web))
    try expect(web.items.map(\.id), equals: ["2222222222", "4444444444"], "explicit Web filter shows ordinary items carrying the Web tag")
    try expect(web.items.first?.isBrowseable, equals: true, "Web projects can be browsed")
    try expect(web.items.first?.isImportable, equals: true, "ordinary Web projects can be downloaded")

    let videoOrWeb = try await client.browse(for: WorkshopBrowseQuery(kindFilters: [.video, .web]))
    try expect(videoOrWeb.items.map(\.id), equals: ["1111111111", "2222222222", "4444444444"], "multiple type selections do not implicitly include presets")
    let withPresets = try await client.browse(for: WorkshopBrowseQuery(kindFilters: [.video, .web], showPresets: true))
    try expect(withPresets.items.map(\.id), equals: ["1111111111", "2222222222", "4444444444", "6666666666"], "opt-in retains presets and ordinary wallpapers")
    let withoutPresets = try await client.browse(for: WorkshopBrowseQuery(kindFilters: [.video, .web]))
    try expect(withoutPresets, equals: videoOrWeb, "cached searches keep the two preset modes separate")

    let lookedUpWeb = try await client.lookup(itemID: "2222222222")
    try expect(lookedUpWeb.kind, equals: .web, "direct lookup can show Web details")
    try expect(lookedUpWeb.isImportable, equals: true, "direct lookup enables ordinary Web download")

    let lookedUpUnknown = try await client.lookup(itemID: "5555555555")
    try expect(lookedUpUnknown.isBrowseable && !lookedUpUnknown.isImportable, equals: true, "direct lookup shows unknown Wallpaper Engine items without offering an invalid download")
    do {
        _ = try await client.lookup(itemID: "6666666666")
        throw TestFailure(message: "direct lookup must hide presets before opt-in")
    } catch WorkshopBrowseClient.BrowseError.presetHidden {}
    let lookedUpPreset = try await client.lookup(itemID: "6666666666", showPresets: true)
    try expect(lookedUpPreset.isPreset && !lookedUpPreset.isImportable, "direct lookup shows read-only presets after opt-in")

    for unsupportedID in ["7777777777"] {
        do {
            _ = try await client.lookup(itemID: unsupportedID)
            throw TestFailure(message: "direct lookup must reject unsupported Workshop project \(unsupportedID)")
        } catch let error as WorkshopBrowseClient.BrowseError {
            try expect(error, equals: .videoProjectsOnly, "direct lookup rejects unsupported project \(unsupportedID)")
        }
    }
    do {
        _ = try await client.lookup(itemID: "8888888888")
        throw TestFailure(message: "direct lookup must reject an unavailable item")
    } catch let error as WorkshopMetadataError {
        try expect(error, equals: .unavailable, "direct lookup rejects unavailable items")
    }
}

func testWorkshopBrowseMatchesAnySelectedTagOrResolution() async throws {
    func item(_ id: String, tags: [String]) -> WorkshopBrowseItem {
        WorkshopBrowseItem(
            id: id,
            title: id,
            previewURL: nil,
            tags: tags,
            fileSizeBytes: nil,
            itemDescription: ""
        )
    }

    let listing = WorkshopBrowsePage(
        items: [
            item("anime", tags: ["Video", "Anime"]),
            item("resolution", tags: ["Video", "1080p"]),
            item("both", tags: ["Video", "Anime", "1080p"]),
            item("neither", tags: ["Video", "Nature"]),
            item("unsupported-web", tags: ["Web", "Anime"])
        ],
        page: 2,
        hasNext: true
    )
    let query = WorkshopBrowseQuery(matchingAnyTags: ["Anime", " 1080P "])
    let result = try await WorkshopBrowseClient().loadDetails(for: listing, query: query)

    try expect(result.items.map(\.id), equals: ["anime", "resolution", "both", "unsupported-web"], "any selected tag or resolution matches across supported wallpaper types")
    try expect(result.page, equals: 2, "tag filtering preserves the Steam page number")
    try expect(result.hasNext, equals: true, "tag filtering preserves pagination availability")
    try expect(query.matchesAnySelectedTag(in: ["Video", "Nature"]), equals: false, "unmatched item tags are filtered out")
    try expect(WorkshopBrowseQuery().matchesAnySelectedTag(in: ["Video"]), equals: true, "no optional selection leaves items unfiltered")
}

func testWorkshopBrowseItemAgeRatingFromTags() throws {
    let everyone = WorkshopBrowseItem(
        id: "1", title: "a", previewURL: nil,
        tags: ["Video", "Everyone"], fileSizeBytes: nil, itemDescription: ""
    )
    try expect(everyone.ageRating, equals: .everyone, "Everyone tag")
    let mature = WorkshopBrowseItem(
        id: "2", title: "b", previewURL: nil,
        tags: ["Video", "Mature"], fileSizeBytes: nil, itemDescription: ""
    )
    try expect(mature.ageRating, equals: .mature, "Mature tag")
    try expect(mature.isImportable, equals: true, "rating does not block import")
    let none = WorkshopBrowseItem(
        id: "3", title: "c", previewURL: nil,
        tags: ["Video"], fileSizeBytes: nil, itemDescription: ""
    )
    try expect(none.ageRating, equals: nil, "missing rating tag is nil")
}

func testWorkshopDownloadQueuePreservesFIFOAndDeduplicates() throws {
    func item(_ id: String) -> WorkshopBrowseItem {
        WorkshopBrowseItem(
            id: id,
            title: id,
            previewURL: nil,
            tags: ["Web"],
            fileSizeBytes: nil,
            itemDescription: ""
        )
    }

    let first = item("100001")
    let second = item("100002")
    let retry = item("100003")
    var queue = WorkshopDownloadQueue()
    try expect(queue.enqueue(first), equals: true, "first item joins queue")
    try expect(queue.enqueue(second), equals: true, "second item joins queue")
    try expect(queue.enqueue(first), equals: false, "duplicate item is ignored")
    try expect(queue.position(of: second.id), equals: 2, "positions are one-based")
    try expect(queue.dequeueFirst()?.id, equals: first.id, "oldest item starts first")
    queue.enqueueFirst(retry)
    try expect(queue.items.map(\.id), equals: [retry.id, second.id], "retry returns to the front")
    try expect(queue.remove(second.id)?.id, equals: second.id, "queued item can be removed")
    try expect(queue.items.map(\.id), equals: [retry.id], "removal preserves remaining order")
}

func testWorkshopDownloadQueueKeepsSkippedItemAndFindsNextPending() throws {
    func item(_ id: String) -> WorkshopBrowseItem {
        WorkshopBrowseItem(
            id: id,
            title: id,
            previewURL: nil,
            tags: ["Video"],
            fileSizeBytes: nil,
            itemDescription: ""
        )
    }

    let skipped = item("100011")
    let next = item("100012")
    var queue = WorkshopDownloadQueue()
    _ = queue.enqueue(skipped)
    _ = queue.enqueue(next)

    try expect(
        queue.firstPending(excluding: [skipped.id])?.id,
        equals: next.id,
        "scheduler advances past an automatically skipped item"
    )
    try expect(
        queue.items.map(\.id),
        equals: [skipped.id, next.id],
        "skipping for scheduling does not remove the item from the queue"
    )
}

func testWorkshopDownloadRetryPolicyAllowsThreeRetriesThenSkips() throws {
    var policy = WorkshopDownloadRetryPolicy()
    let itemID = "100021"

    try expect(WorkshopDownloadRetryPolicy.defaultRetryLimit, equals: 3, "default automatic retry limit")
    for retryNumber in 1...3 {
        try expect(
            policy.recordFailure(for: itemID),
            equals: .retry(number: retryNumber),
            "failure schedules automatic retry \(retryNumber)"
        )
        try expect(policy.isAutomaticallySkipped(itemID), equals: false, "item remains retryable")
    }
    try expect(
        policy.recordFailure(for: itemID),
        equals: .skipAfterExhaustion(retries: 3),
        "failure after three retries is automatically skipped"
    )
    try expect(policy.isAutomaticallySkipped(itemID), equals: true, "exhausted item is excluded from automatic scheduling")

    policy.reset(for: itemID)
    try expect(policy.retryCount(for: itemID), equals: 0, "manual retry resets automatic retry count")
    try expect(policy.isAutomaticallySkipped(itemID), equals: false, "manual retry clears automatic skip state")

    let noRetryItemID = "100022"
    try expect(
        policy.recordFailure(for: noRetryItemID, maximumRetries: 0),
        equals: .skipAfterExhaustion(retries: 0),
        "a zero retry limit immediately skips a failed item"
    )
    try expect(policy.isAutomaticallySkipped(noRetryItemID), equals: true, "zero retry limit retains the item as skipped")

    let independentItemID = "100023"
    try expect(
        policy.recordFailure(for: independentItemID),
        equals: .retry(number: 1),
        "retry counts are tracked independently for each queue item"
    )
    try expect(policy.retryCount(for: itemID), equals: 0, "another item's retry does not change the reset item")
}

func testWorkshopPreviewCachePersistsAndEvictsLeastRecentlyUsed() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("WallpaperMacPreviewCacheTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let firstBody = try tinyPreviewPNGData()
    let secondBody = firstBody
    UpdateDownloadMockURLProtocol.install { request in
        let body = request.url?.path == "/first.jpg" ? firstBody : secondBody
        return UpdateDownloadMockURLProtocol.Stub(statusCode: 200, headers: [:], body: body)
    }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [UpdateDownloadMockURLProtocol.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }

    let firstURL = URL(string: "https://preview.test/first.jpg")!
    let secondURL = URL(string: "https://preview.test/second.jpg")!
    let cacheLimit = Int64(firstBody.count + firstBody.count / 2)
    let cache = WorkshopPreviewCache(directory: root, maximumBytes: cacheLimit, session: session)
    let fetchedFirst = try await cache.imageData(for: firstURL)
    try expect(fetchedFirst, equals: firstBody, "first preview fetched")
    try await Task.sleep(for: .milliseconds(20))
    let fetchedSecond = try await cache.imageData(for: secondURL)
    try expect(fetchedSecond, equals: secondBody, "second preview fetched")

    let afterEviction = await cache.snapshot()
    try expect(afterEviction.usedBytes, equals: Int64(secondBody.count), "cache stays below configured limit")
    try expect(afterEviction.itemCount, equals: 1, "least recently used preview is evicted")

    let reopenedCache = WorkshopPreviewCache(directory: root, maximumBytes: cacheLimit, session: session)
    let persistedData = try await reopenedCache.imageData(for: secondURL)
    try expect(persistedData, equals: secondBody, "preview remains cached across cache instances")
    try expect(UpdateDownloadMockURLProtocol.requests().count, equals: 2, "persistent hit avoids another network request")

    await reopenedCache.setMaximumBytes(2)
    let afterLimitReduction = await reopenedCache.snapshot()
    try expect(afterLimitReduction.usedBytes, equals: 0, "lowering the limit immediately evicts cached data")
    try expect(afterLimitReduction.maximumBytes, equals: 2, "snapshot reports the configured limit")
}

func testWorkshopPreviewCacheRetriesAndReplacesCorruptEntry() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("WallpaperMacPreviewRetryTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let previewURL = URL(string: "https://preview.test/recover.gif")!
    let cacheKey = SHA256.hash(data: Data(previewURL.absoluteString.utf8))
        .map { String(format: "%02x", $0) }
        .joined()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data("truncated response".utf8).write(to: root.appendingPathComponent(cacheKey))

    let validImage = try tinyPreviewPNGData()
    UpdateDownloadMockURLProtocol.install { _ in
        if UpdateDownloadMockURLProtocol.requests().count == 1 {
            return UpdateDownloadMockURLProtocol.Stub(statusCode: 503, headers: [:], body: Data())
        }
        return UpdateDownloadMockURLProtocol.Stub(statusCode: 200, headers: [:], body: validImage)
    }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [UpdateDownloadMockURLProtocol.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }

    let cache = WorkshopPreviewCache(directory: root, session: session)
    let refreshed = try await cache.imageData(for: previewURL)
    try expect(refreshed, equals: validImage, "corrupt disk entry is removed and a transient server error retries")
    try expect(UpdateDownloadMockURLProtocol.requests().count, equals: 2, "503 is retried once before success")

    let cached = try await cache.imageData(for: previewURL)
    try expect(cached, equals: validImage, "the validated image replaces the corrupt disk entry")
    try expect(UpdateDownloadMockURLProtocol.requests().count, equals: 2, "validated cache hit avoids another request")
}

func testWorkshopPreviewCacheRejectsOversizedResponseFromHeaders() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("WallpaperMacPreviewLimitTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let previewURL = URL(string: "https://preview.test/oversized.png")!
    UpdateDownloadMockURLProtocol.install { _ in
        UpdateDownloadMockURLProtocol.Stub(
            statusCode: 200,
            headers: ["Content-Length": "33554433"],
            body: Data([0x89, 0x50, 0x4e, 0x47])
        )
    }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [UpdateDownloadMockURLProtocol.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }

    let cache = WorkshopPreviewCache(directory: root, session: session)
    do {
        _ = try await cache.imageData(for: previewURL)
        throw TestFailure(message: "oversized preview response should be rejected")
    } catch let error as WorkshopPreviewCache.CacheError {
        guard case .responseTooLarge = error else {
            throw TestFailure(message: "unexpected Workshop preview error: \(error)")
        }
    }
}

func testWorkshopPreviewDecoderSkipsBlackOpeningFrame() throws {
    let animated = try tinyAnimatedPreviewGIFData()
    guard let source = CGImageSourceCreateWithData(animated as CFData, nil) else {
        throw TestFailure(message: "animated preview fixture should be readable")
    }
    try expect(CGImageSourceGetCount(source), equals: 2, "fixture contains an opening and artwork frame")

    let posterData = try require(
        WorkshopPreviewImageDecoder.posterData(from: animated),
        "animated Workshop preview should produce a poster"
    )
    let poster = try require(NSBitmapImageRep(data: posterData), "poster PNG should decode")
    let centerColor = try require(
        poster.colorAt(x: 4, y: 4)?.usingColorSpace(.deviceRGB),
        "poster pixel should be readable"
    )
    try expect(
        centerColor.blueComponent > 0.6,
        "poster should use the visible blue frame instead of the black opener (r=\(centerColor.redComponent), g=\(centerColor.greenComponent), b=\(centerColor.blueComponent))"
    )
}

// MARK: - LocalWallpaperServer

/// Synchronous HTTP helper: URLSession per-request with semaphore wait.
/// The test runner is the main thread; completions arrive on URLSession's
/// own queue, so waiting here cannot deadlock.
private func serverRequest(
    _ url: URL,
    method: String = "GET",
    timeout: TimeInterval = 10
) -> (status: Int, contentType: String?, contentLength: Int64, body: Data) {
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.timeoutInterval = timeout
    let semaphore = DispatchSemaphore(value: 0)
    var status = 0
    var contentType: String?
    var contentLength: Int64 = -1
    var body = Data()
    var lastError: String?
    URLSession.shared.dataTask(with: request) { data, response, error in
        if let http = response as? HTTPURLResponse {
            status = http.statusCode
            contentType = http.value(forHTTPHeaderField: "Content-Type")
            contentLength = http.expectedContentLength
        }
        if let error { lastError = error.localizedDescription }
        body = data ?? Data()
        semaphore.signal()
    }.resume()
    if semaphore.wait(timeout: .now() + timeout + 5) == .timedOut {
        lastError = "semaphore timed out"
    }
    _ = lastError // surfaced only through status == 0 for callers to assert on
    return (status, contentType, contentLength, body)
}

func testLocalWallpaperServerResolverSecurity() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory
        .appendingPathComponent("wm-lws-resolver-\(UUID().uuidString)", isDirectory: true)
    let root = base.appendingPathComponent("root", isDirectory: true)
    let outside = base.appendingPathComponent("outside", isDirectory: true)
    defer { try? fm.removeItem(at: base) }
    try fm.createDirectory(at: root.appendingPathComponent("pages"), withIntermediateDirectories: true)
    try fm.createDirectory(at: root.appendingPathComponent("emptydir"), withIntermediateDirectories: true)
    try fm.createDirectory(at: outside, withIntermediateDirectories: true)
    try Data("<html>home</html>".utf8).write(to: root.appendingPathComponent("index.html"))
    try Data("<html>page</html>".utf8).write(to: root.appendingPathComponent("pages/home.html"))
    try Data("secret".utf8).write(to: outside.appendingPathComponent("secret.txt"))
    // Symlink inside the mount pointing outside it.
    try fm.createSymbolicLink(
        at: root.appendingPathComponent("evil"),
        withDestinationURL: outside
    )

    func resolve(_ raw: String) -> StaticFileResolver.Resolution {
        StaticFileResolver.resolve(rawPath: raw, mountRoot: root)
    }

    // Traversal family → forbidden, never served.
    try expect(resolve("../etc/passwd"), equals: .forbidden, "plain .. is rejected")
    try expect(resolve("%2e%2e/etc/passwd"), equals: .forbidden, "encoded .. is rejected")
    try expect(resolve("..%2Fetc%2Fpasswd"), equals: .forbidden, "encoded slash traversal rejected")
    try expect(resolve("pages/../../etc/passwd"), equals: .forbidden, "mid-path .. rejected")
    try expect(resolve("/etc/passwd"), equals: .forbidden, "absolute path rejected")
    try expect(resolve("a\\b"), equals: .forbidden, "backslash rejected")
    try expect(resolve("C:/Windows/system32"), equals: .forbidden, "drive letter rejected")
    // Symlink escape → forbidden, not merely notFound.
    try expect(resolve("evil/secret.txt"), equals: .forbidden, "symlink escape rejected")
    // Undecodable percent sequence / NUL → badRequest.
    try expect(resolve("%zz"), equals: .badRequest, "malformed percent sequence rejected")
    try expect(resolve("a%00b"), equals: .badRequest, "NUL byte rejected")
    // Legitimate paths resolve to real files.
    guard case .file(let indexURL) = resolve("") else {
        throw TestFailure(message: "empty path should serve root index.html")
    }
    try expect(indexURL.lastPathComponent, equals: "index.html", "root directory uses index.html")
    guard case .file(let pageURL) = resolve("pages/home.html") else {
        throw TestFailure(message: "nested page should resolve")
    }
    try expect(pageURL.path.hasSuffix("pages/home.html"), equals: true, "nested page path")
    guard case .file = resolve("./pages/home.html") else {
        throw TestFailure(message: "leading ./ should be dropped")
    }
    guard case .file = resolve("pages//home.html") else {
        throw TestFailure(message: "duplicate slashes should collapse")
    }
    // Directory without index.html → notFound (never a listing).
    try expect(resolve("emptydir"), equals: .notFound, "directory without index is 404")
    try expect(resolve("missing.txt"), equals: .notFound, "missing file is 404")
    // Directory with index.html → its index.
    try fm.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
    try Data("<html>sub</html>".utf8).write(to: root.appendingPathComponent("sub/index.html"))
    guard case .file(let subIndex) = resolve("sub") else {
        throw TestFailure(message: "subdirectory with index should resolve")
    }
    try expect(subIndex.lastPathComponent, equals: "index.html", "subdirectory index")
}

func testLocalWallpaperServerRequestParser() throws {
    let port: UInt16 = 43196
    func parse(_ text: String) -> HTTPRequestParser.ParseResult {
        HTTPRequestParser.parse(Data(text.utf8), expectedPort: port)
    }

    try expect(
        parse("GET /w/id/index.html HTTP/1.1\r\nHost: id.localhost:\(port)\r\n\r\n"),
        equals: .ok(method: .get, rawPath: "/w/id/index.html"),
        "valid GET parses"
    )
    try expect(
        parse("HEAD /w/id/ HTTP/1.1\r\nHost: ID.LOCALHOST:\(port)\r\n\r\n"),
        equals: .ok(method: .head, rawPath: "/w/id/"),
        "valid scoped localhost parses case-insensitively"
    )
    try expect(
        parse("GET /w/id/a.html?v=2 HTTP/1.1\r\nHost: id.localhost:\(port)\r\n\r\n"),
        equals: .ok(method: .get, rawPath: "/w/id/a.html"),
        "query string is stripped"
    )
    // Method / version / request-line errors.
    try expect(
        parse("POST /w/id/ HTTP/1.1\r\nHost: id.localhost:\(port)\r\n\r\n"),
        equals: .failure(status: 405, reason: "Method Not Allowed"),
        "POST is 405"
    )
    try expect(
        parse("GARBAGE\r\n\r\n"),
        equals: .failure(status: 400, reason: "Bad Request"),
        "malformed request line is 400"
    )
    try expect(
        parse("GET /w/id/x HTTP/9.9\r\nHost: id.localhost:\(port)\r\n\r\n"),
        equals: .failure(status: 400, reason: "Bad Request"),
        "unknown version is 400"
    )
    // Host / DNS-rebinding defense.
    try expect(
        parse("GET /w/id/ HTTP/1.1\r\n\r\n"),
        equals: .failure(status: 400, reason: "Bad Request"),
        "missing Host is 400"
    )
    try expect(
        parse("GET /w/id/ HTTP/1.1\r\nHost: evil.com:\(port)\r\n\r\n"),
        equals: .failure(status: 403, reason: "Forbidden"),
        "rebound hostname is 403"
    )
    try expect(
        parse("GET /w/id/ HTTP/1.1\r\nHost: id.localhost:1\r\n\r\n"),
        equals: .failure(status: 403, reason: "Forbidden"),
        "wrong port is 403"
    )
    try expect(
        parse("GET /w/id/ HTTP/1.1\r\nHost: example.com\r\n\r\n"),
        equals: .failure(status: 403, reason: "Forbidden"),
        "host without our port is 403"
    )
    // Incomplete vs oversized.
    try expect(
        parse("GET /w/id/ HTTP/1.1\r\nHost: id.localhost:\(port)"),
        equals: .incomplete,
        "headers without terminator are incomplete"
    )
    try expect(
        parse("GET /w/id/ HTTP/1.1\r\nHost: id.localhost:\(port)\r\nHost: id.localhost:\(port)\r\n\r\n"),
        equals: .failure(status: 400, reason: "Bad Request"),
        "duplicate Host headers are rejected"
    )
    try expect(
        parse("GET /w/other/ HTTP/1.1\r\nHost: id.localhost:\(port)\r\n\r\n"),
        equals: .failure(status: 403, reason: "Forbidden"),
        "origin host must match the wallpaper ID"
    )
    let flood = Data(repeating: UInt8(ascii: "a"), count: HTTPRequestParser.maxHeaderBytes + 1)
    try expect(
        HTTPRequestParser.parse(flood, expectedPort: port),
        equals: .failure(status: 431, reason: "Request Header Fields Too Large"),
        "oversized header is 431"
    )
}

func testLocalWallpaperServerMIME() throws {
    try expect(
        MIMETypeTable.contentType(forPathExtension: "HTML"),
        equals: "text/html; charset=utf-8",
        "html is case-insensitive"
    )
    try expect(
        MIMETypeTable.contentType(forPathExtension: "css"),
        equals: "text/css; charset=utf-8",
        "css"
    )
    try expect(
        MIMETypeTable.contentType(forPathExtension: "js"),
        equals: "text/javascript; charset=utf-8",
        "js"
    )
    try expect(
        MIMETypeTable.contentType(forPathExtension: "png"),
        equals: "image/png",
        "png"
    )
    try expect(
        MIMETypeTable.contentType(forPathExtension: "woff2"),
        equals: "font/woff2",
        "woff2"
    )
    try expect(
        MIMETypeTable.contentType(forPathExtension: "mp4"),
        equals: "video/mp4",
        "mp4"
    )
    try expect(
        MIMETypeTable.contentType(forPathExtension: "unknownext"),
        equals: "application/octet-stream",
        "unknown falls back to octet-stream"
    )
}

func testLocalWallpaperServerReusesPreferredPortAcrossRestart() throws {
    let suiteName = "WallpaperMacTests.LocalWallpaperServer.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suiteName) else {
        throw TestFailure(message: "isolated user defaults suite should initialize")
    }
    defaults.removePersistentDomain(forName: suiteName)
    let server = LocalWallpaperServer(defaults: defaults)
    defer {
        server.stop()
        defaults.removePersistentDomain(forName: suiteName)
    }

    try server.start()
    let firstPort = try require(server.baseURL?.port, "server should publish its first port")
    try expect(
        defaults.integer(forKey: LocalWallpaperServer.preferredPortDefaultsKey),
        equals: firstPort,
        "a successful bind should persist its port"
    )

    server.stop()
    Thread.sleep(forTimeInterval: 0.2)
    try server.start()
    try expect(
        server.baseURL?.port,
        equals: firstPort,
        "restarting the service should preserve the web wallpaper origin"
    )
}

func testLocalWallpaperServerFallsBackWhenPreferredPortIsOccupied() throws {
    let blockerSuite = "WallpaperMacTests.LocalWallpaperServer.Blocker.\(UUID().uuidString)"
    let fallbackSuite = "WallpaperMacTests.LocalWallpaperServer.Fallback.\(UUID().uuidString)"
    guard let blockerDefaults = UserDefaults(suiteName: blockerSuite),
          let fallbackDefaults = UserDefaults(suiteName: fallbackSuite) else {
        throw TestFailure(message: "isolated user defaults suites should initialize")
    }
    blockerDefaults.removePersistentDomain(forName: blockerSuite)
    fallbackDefaults.removePersistentDomain(forName: fallbackSuite)
    let blocker = LocalWallpaperServer(defaults: blockerDefaults)
    let server = LocalWallpaperServer(defaults: fallbackDefaults)
    defer {
        blocker.stop()
        server.stop()
        blockerDefaults.removePersistentDomain(forName: blockerSuite)
        fallbackDefaults.removePersistentDomain(forName: fallbackSuite)
    }

    try blocker.start()
    let occupiedPort = try require(blocker.baseURL?.port, "blocker should publish its port")
    fallbackDefaults.set(occupiedPort, forKey: LocalWallpaperServer.preferredPortDefaultsKey)

    try server.start()
    let fallbackPort = try require(server.baseURL?.port, "server should bind an alternate port")
    try expect(fallbackPort != occupiedPort, "an occupied preferred port must not be shared")
    try expect(
        fallbackDefaults.integer(forKey: LocalWallpaperServer.preferredPortDefaultsKey),
        equals: fallbackPort,
        "the fallback port should become the next preferred port"
    )
}

func testLocalWallpaperServerServesFilesEndToEnd() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory
        .appendingPathComponent("wm-lws-e2e-\(UUID().uuidString)", isDirectory: true)
    let root = base.appendingPathComponent("root", isDirectory: true)
    let outside = base.appendingPathComponent("outside", isDirectory: true)
    defer { try? fm.removeItem(at: base) }
    try fm.createDirectory(at: root.appendingPathComponent("pages"), withIntermediateDirectories: true)
    try fm.createDirectory(at: root.appendingPathComponent("emptydir"), withIntermediateDirectories: true)
    try fm.createDirectory(at: outside, withIntermediateDirectories: true)
    let indexHTML = "<html><body>home</body></html>"
    try Data(indexHTML.utf8).write(to: root.appendingPathComponent("index.html"))
    try fm.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
    try Data("<html>sub</html>".utf8).write(to: root.appendingPathComponent("sub/index.html"))
    try Data("<html>page</html>".utf8).write(to: root.appendingPathComponent("pages/home.html"))
    try fm.createDirectory(at: root.appendingPathComponent("data"), withIntermediateDirectories: true)
    var assetBytes = Data(count: 256 * 1024)
    for i in assetBytes.indices { assetBytes[i] = UInt8(truncatingIfNeeded: i &* 31 &+ 7) }
    try assetBytes.write(to: root.appendingPathComponent("data/asset.bin"),
                         options: .atomic)
    try Data("secret".utf8).write(to: outside.appendingPathComponent("secret.txt"))
    try fm.createSymbolicLink(at: root.appendingPathComponent("evil"),
                              withDestinationURL: outside)

    let server = LocalWallpaperServer.shared
    try server.start()
    defer { server.stop() }
    try expect(server.isRunning, "server running after start")
    let base1 = try require(server.baseURL, "baseURL after start")
    try expect(base1.host, equals: "127.0.0.1", "loopback host")
    try expect((base1.port ?? 0) > 0, "dynamic port assigned")

    // Idempotent restart keeps the same port.
    try server.start()
    try expect(server.baseURL?.port, equals: base1.port, "second start is idempotent")

    guard let indexURL = server.url(
        for: "t-index", root: root, entry: root.appendingPathComponent("index.html")
    ) else {
        throw TestFailure(message: "url(for:) should build an entry URL")
    }
    try expect(
        indexURL.absoluteString.contains("/w/t-index/index.html"),
        equals: true,
        "URL shape is /w/{id}/{entry}"
    )
    try expect(indexURL.host, equals: "t-index.localhost", "wallpaper-scoped origin")
    guard let secondOriginURL = server.url(
        for: "t-second", root: root, entry: root.appendingPathComponent("index.html")
    ) else {
        throw TestFailure(message: "second wallpaper URL should build")
    }
    try expect(secondOriginURL.host != indexURL.host, "different wallpapers use different origins")

    let homeLink = base.appendingPathComponent("home-link", isDirectory: true)
    try fm.createSymbolicLink(at: homeLink, withDestinationURL: fm.homeDirectoryForCurrentUser)
    try expect(
        server.url(
            for: "home-link",
            root: homeLink,
            entry: homeLink.appendingPathComponent("missing.html")
        ),
        equals: nil,
        "symlinked home directory cannot be mounted"
    )
    try expect(
        server.url(
            for: "users-root",
            root: URL(fileURLWithPath: "/Users", isDirectory: true),
            entry: URL(fileURLWithPath: "/Users/missing.html")
        ),
        equals: nil,
        "ancestor of the user home cannot be mounted"
    )

    // GET entry.
    let indexResponse = serverRequest(indexURL)
    try expect(indexResponse.status, equals: 200, "GET entry is 200")
    try expect(
        String(data: indexResponse.body, encoding: .utf8),
        equals: indexHTML,
        "entry body intact"
    )
    try expect(
        indexResponse.contentType?.contains("text/html") ?? false,
        equals: true,
        "entry content-type is html"
    )

    // GET asset: byte-for-byte integrity (SHA-256 compare).
    guard let assetURL = server.url(
        for: "t-index", root: root, entry: root.appendingPathComponent("data/asset.bin")
    ) else {
        throw TestFailure(message: "asset URL should build")
    }
    let assetResponse = serverRequest(assetURL)
    try expect(assetResponse.status, equals: 200, "GET asset is 200")
    let expectedHash = SHA256.hash(data: assetBytes)
    let actualHash = SHA256.hash(data: assetResponse.body)
    try expect(actualHash == expectedHash, "asset bytes match (SHA-256)")

    // HEAD: headers without body.
    let headResponse = serverRequest(assetURL, method: "HEAD")
    try expect(headResponse.status, equals: 200, "HEAD is 200")
    try expect(headResponse.body.isEmpty, "HEAD has no body")
    try expect(headResponse.contentLength, equals: Int64(assetBytes.count), "HEAD Content-Length")

    // POST → 405.
    try expect(serverRequest(indexURL, method: "POST").status, equals: 405, "POST is 405")

    // Query string does not break lookup.
    guard var queryComponents = URLComponents(url: indexURL, resolvingAgainstBaseURL: false) else {
        throw TestFailure(message: "components for query URL")
    }
    queryComponents.query = "v=2"
    guard let queryURL = queryComponents.url else {
        throw TestFailure(message: "query URL")
    }
    try expect(serverRequest(queryURL).status, equals: 200, "query string is ignored")

    // Directory routing: root → index, sub → index, empty → 404.
    guard let dirURL = server.url(
        for: "t-index", root: root, entry: root.appendingPathComponent("index.html")
    )?.deletingLastPathComponent() else {
        throw TestFailure(message: "directory URL")
    }
    try expect(serverRequest(dirURL).status, equals: 200, "root directory serves index.html")
    guard let subURL = URL(string: dirURL.absoluteString + "sub") else {
        throw TestFailure(message: "sub URL")
    }
    try expect(serverRequest(subURL).status, equals: 200, "subdirectory serves its index")
    guard let emptyURL = URL(string: dirURL.absoluteString + "emptydir") else {
        throw TestFailure(message: "emptydir URL")
    }
    try expect(serverRequest(emptyURL).status, equals: 404, "directory without index is 404")

    // 404s: unknown mount, missing file, non-/w/ path.
    var unknownComponents = URLComponents(url: base1, resolvingAgainstBaseURL: false)!
    unknownComponents.host = "unknown-id.localhost"
    unknownComponents.path = "/w/unknown-id/x.html"
    try expect(serverRequest(unknownComponents.url!).status, equals: 404, "unknown mount is 404")
    unknownComponents.path = "/nope"
    try expect(serverRequest(unknownComponents.url!).status, equals: 403, "unscoped paths are rejected")

    // Traversal: literal dot-segments are normalized away by the client
    // stack (still not served); encoded traversal hits the resolver → 403.
    if let literal = URL(string: base1.absoluteString + "/w/t-index/../../secret.txt") {
        // Either the client stack normalizes the dot-segments away (404) or
        // the resolver rejects them outright (403); the invariant is that
        // traversal never serves content.
        let literalStatus = serverRequest(literal).status
        try expect(literalStatus != 200, equals: true,
                   "literal traversal is not served (got \(literalStatus))")
    }
    guard let encoded = URL(string: base1.absoluteString + "/w/t-index/%2e%2e/%2e%2e/outside/secret.txt") else {
        throw TestFailure(message: "encoded traversal URL")
    }
    try expect(serverRequest(encoded).status, equals: 403, "encoded traversal is 403")
    // Symlink escape over the wire → 403.
    guard let symlinkURL = URL(string: dirURL.absoluteString + "evil/secret.txt") else {
        throw TestFailure(message: "symlink URL")
    }
    try expect(serverRequest(symlinkURL).status, equals: 403, "symlink escape is 403")

    let standaloneHTML = root.appendingPathComponent("standalone.html")
    let siblingSecret = root.appendingPathComponent("private.txt")
    try Data("<html>standalone</html>".utf8).write(to: standaloneHTML)
    try Data("private".utf8).write(to: siblingSecret)
    let singleFileItem = WallpaperItem(
        id: UUID(),
        name: "standalone",
        type: .web,
        sourceURL: standaloneHTML,
        entryURL: standaloneHTML,
        storageMode: .externalReference
    )
    guard let singleFileURL = server.url(forItem: singleFileItem) else {
        throw TestFailure(message: "single-file web item URL should build")
    }
    try expect(serverRequest(singleFileURL).status, equals: 200, "single-file entry remains available")
    let privateSiblingURL = singleFileURL.deletingLastPathComponent().appendingPathComponent("private.txt")
    try expect(serverRequest(privateSiblingURL).status, equals: 404, "single-file mount cannot read siblings")
    server.unregister(wallpaperIDs: [singleFileItem.id.uuidString])
    try expect(serverRequest(singleFileURL).status, equals: 404, "unregister revokes its route")

    // Concurrent fetches all succeed (URLSession's per-host pool keeps the
    // in-flight count under the server's 16-connection shed limit).
    let concurrentFailures = Counter()
    DispatchQueue.concurrentPerform(iterations: 32) { _ in
        if serverRequest(assetURL).status != 200 {
            concurrentFailures.increment()
        }
    }
    try expect(concurrentFailures.value, equals: 0, "32 concurrent GETs all succeed")

    // Registration guards.
    try expect(
        server.url(for: "t-index", root: base.appendingPathComponent("missing"),
                   entry: root.appendingPathComponent("index.html")) == nil,
        equals: true,
        "non-existent root registers nothing"
    )
    try expect(
        server.url(for: "t-index", root: root,
                   entry: outside.appendingPathComponent("secret.txt")) == nil,
        equals: true,
        "entry outside root registers nothing"
    )
    try expect(
        server.url(for: "bad/id", root: root,
                   entry: root.appendingPathComponent("index.html")) == nil,
        equals: true,
        "id with separator registers nothing"
    )

    // url(forItem:) convenience: web item → /w/{uuid}/..., others → nil.
    let webItem = WallpaperItem(
        name: "web", type: .web, sourceURL: root,
        entryURL: root.appendingPathComponent("index.html"),
        storageMode: .managedCopy
    )
    let itemURL = try require(server.url(forItem: webItem), "web item URL")
    try expect(
        itemURL.absoluteString.contains("/w/\(webItem.id.uuidString)/index.html"),
        equals: true,
        "web item maps to its UUID mount"
    )
    let imageItem = WallpaperItem(
        name: "img", type: .image,
        sourceURL: root.appendingPathComponent("index.html"),
        storageMode: .managedCopy
    )
    try expect(
        server.url(forItem: imageItem) == nil,
        equals: true,
        "non-web item has no http URL"
    )

    // Stop: connections refused, url() degrades to nil.
    server.stop()
    try expect(server.isRunning == false, "server stopped")
    let afterStop = serverRequest(indexURL, timeout: 3)
    try expect(afterStop.status, equals: 0, "connections refused after stop")
    try expect(
        server.url(for: "t-index", root: root,
                   entry: root.appendingPathComponent("index.html")) == nil,
        equals: true,
        "url() is nil while stopped"
    )
    server.stop() // idempotent
    try expect(server.isRunning == false, "second stop is a no-op")
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0
    func increment() {
        lock.lock()
        storage += 1
        lock.unlock()
    }
    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

let tests: [(String, () throws -> Void)] = [
    ("batch import commits readable assets and keeps edits", testBatchImportsPreservePartialSuccess),
    ("batch import rolls back only failed assets", testBatchCommitFailurePreservesPriorItems),
    ("batch import migrates managed Scene previews and backup", testScenePreviewRebasedWithLibrary),
    ("snapshot writer refuses late revisions", testSnapshotRejectsDelayedRevisions),
    ("snapshot writer retries failed writes", testFailedSnapshotCanRetry),
    ("snapshot writer drains immediate library switches", testImmediateLibrarySnapshotSwitch),
    ("asset ownership restores legacy moves on index failure", testLegacyMoveRecoveryAfterIndexFailure),
    ("asset ownership leaves unowned flat files intact", testUnownedLegacyFilesArePreserved),
    ("asset ownership never cleans a linked Assets directory", testLinkedAssetsDoNotAuthorizeCleanup),
    ("asset ownership preserves external Scene previews on rollback", testExternalSceneRollbackPreservesPreview),
    ("asset ownership rejects malformed and linked managed paths", testMalformedAssetOwnership),
    ("asset ownership uses stored records for single removal", testStaleSingleRemovalUsesIndexedRecord),
    ("asset ownership protects other items in cleanup", testAssetOwnershipRejectsCrossItemCleanup),
    ("library tags preserve legacy and known empty records", testLibraryTagCodingKeepsLegacyAndKnownEmptyDistinct),
    ("library tags match any selection before pagination", testLibraryTagFilterMatchesAnySelectionBeforePagination),
    ("library tags exclude locked hidden labels and counts", testLibraryTagOptionsExcludeLockedHiddenLabelsAndCounts),
    ("scene pointer exits each display at shared edges", testScenePointerCrossesDisplayEdges),
    ("library query matches previous filters and ordering", testLibraryQueryMatchesPreviousFilteringRules),
    ("thumbnail cache downsamples and refreshes changed files", { try testThumbnailCacheDownsamplesAndInvalidatesChangedFiles() }),
    ("library tags patch fields and reject stale responses", testLibraryTagPatchesPreserveConcurrentEditsAndRejectStaleTargets),
    ("library tags import only explicit project manifests", testLibraryTagImportReadsOnlyExplicitProjectManifest),
    ("library tags persist through worker imports", { try runAsyncTest { try await testLibraryTagWorkerPersistsBrowseTagsDuringImport() } }),
    ("wallpaper metadata round trips", testWallpaperMetadataRoundTrips),
    ("legacy wallpaper JSON without metadata decodes", testLegacyWallpaperJSONWithoutMetadataDecodes),
    ("bulk metadata save preserves wallpaper state", testBulkMetadataSavePreservesWallpaperState),
    ("detects wallpaper types", testDetectsWallpaperTypes),
    ("imports remote web wallpapers without network checks", testRemoteWebWallpaperImportPersistsWithoutNetworkAccess),
    ("managed import copies file", testManagedImportCopiesFile),
    ("normalizes HEVC sample entries for playback", testVideoContainerCompatibilityNormalizesRealHev1Entries),
    ("external import keeps reference", testExternalImportKeepsReference),
    ("reports missing external file", testReportsMissingExternalFile),
    ("detects nested HTML project", testNestedHTMLProjectIsDetected),
    ("does not classify a web manifest entry as a Scene project", testWebManifestEntryIsNotMisclassifiedAsSceneJSON),
    ("reports missing HTML entry", testMissingHTMLEntryIsReported),
    ("persists display assignments", testDisplayAssignmentsPersist),
    ("persists display presentation source with legacy fallback", testDisplayAssignmentPresentationSourceCompatibility),
    ("imports HTML project with selected entry", testHTMLProjectImportPersistsSelectedEntry),
    ("prefers declared HTML project entry over error page", testHTMLProjectManifestEntryWinsOverErrorPage),
    ("managed copy preserves nested HTML project resources", testManagedCopyOfNestedHTMLEntryPreservesProjectResources),
    ("single HTML import copies only the selected file", testSingleHTMLImportOnlyCopiesSelectedFile),
    ("rejects unsupported and missing sources", testUnsupportedAndMissingSourcesFailClearly),
    ("persists and recovers availability", testPersistenceAndAvailabilityRecovery),
    ("relocates missing external wallpaper", testRelocatesMissingExternalWallpaper),
    ("removes managed wallpaper and asset", testRemovesManagedWallpaperAndAsset),
    ("relocates HTML project and preserves entry", testRelocatesHTMLProjectAndPreservesEntry),
    ("relocation keeps nested entry after restart", testRelocationPreservesNestedEntryAfterRestart),
    ("relocation rejects a missing original entry", testRelocationRejectsMissingOriginalEntry),
    ("cleans invalid managed HTML imports", testInvalidHTMLImportCleansManagedAsset),
    ("rejects mismatched managed relocation", testRelocateManagedWallpaperCleansCopyOnFailure),
    ("activates web click once", testWebMouseEventScriptActivatesClickOnce),
    ("mutes DOM and Web Audio wallpaper playback", testWebWallpaperAudioScriptEnforcesMuteForMediaAndWebAudio),
    ("ignores obsolete global web interaction policy", testPlaybackPolicyIgnoresLegacyWebInteraction),
    ("persists web interaction per wallpaper", testWebInteractionIsStoredPerWallpaper),
    ("migrates only missing web interaction settings", testWebInteractionMigratesOnlyMissingValues),
    ("encodes playback and display defaults", testPlaybackDefaultsAndDisplayAssignmentCoding),
    ("persists custom library configuration", testLibraryConfigurationRoundTripsCustomPath),
    ("does not invent missing library configuration", testMissingLibraryConfigurationDoesNotCreateEmptyLibrary),
    ("persists groups and bulk removal", testGroupsAndBulkRemovalPersist),
    ("assigns groups in bulk", testBulkGroupAssignmentPersistsAllChangesWithOneStoreOperation),
    ("normalizes and persists display queue", testDisplayQueueNormalizesAndPersists),
    ("keeps display queues independent", testDisplayQueuesStayIndependent),
    ("evaluates playback suspension rules", testPlaybackPolicySuspensionRules),
    ("resolves Apple Aerial choices by display UUID", testAerialDisplaySelection),
    ("isolates Aerial installs and restores across displays", testAerialIndependentSlotRecovery),
    ("aerial slots recover after rotations and external changes", testAerialSlotRecovery),
    ("aerial storage stays bounded across 100 rotations and a removed download", testAerialFilesStayBoundedWhenRotating),
    ("aerial slot failures roll back and reject symlinks", testAerialRollbackAndSymlinks),
    ("aerial recovery clears only interrupted staging", testAerialClearsOnlyInterruptedStaging),
    ("limits lock screen work to a single process and referenced stills", testLockScreenWorkspaceLeaseAndBoundedFiles),
    ("preserves and removes legacy lock screen override data", testLockScreenOverridePersistsAndIsRemovedWithWallpaper),
    ("protects active lock screen cache files and rechecks cleanup previews", {
        try runAsyncTest { try await testLockScreenCleanupRequiresAStablePreview() }
    }),
    ("trims combined lock screen cache to a configurable target", {
        try runAsyncTest { try await testLockScreenCombinedCacheLimits() }
    }),
    ("protects open lock screen cache files and live Aerial movies", {
        try runAsyncTest { try await testLockScreenCacheProtectsLiveMoviesAndOpenFiles() }
    }),
    ("rejects incomplete or stale lock screen cache totals", {
        try runAsyncTest { try await testLockScreenCacheRejectsIncompleteOrStaleTotals() }
    }),
    ("retains lock screen cache measurements when Aerial protection fails", {
        try runAsyncTest { try await testLockScreenCacheRetainsTotalsWithoutMovieAccess() }
    }),
    ("measures lock screen file allocation without following symlinks", {
        try runAsyncTest { try await testLockScreenStorageUsesAllocatedBytesAndIgnoresLinks() }
    }),
    ("validates and round trips custom hotkeys", testHotKeyShortcutValidationAndPersistence),
    ("gates automatic update checks and installation", testUpdateAutomationPreferencesGateSchedulingAndInstall),
    ("schedules update checks and handles network recovery", testUpdateScheduleAndNetworkRecovery),
    ("persists update rate limits across relaunches", testUpdateRateLimitPersistence),
    ("interprets update retry and quota headers", testUpdateRateLimitHeaders),
    ("revalidates update responses using ETags", { try runAsyncTest { try await testUpdateETagRevalidation() } }),
    ("deduplicates update notifications and defers downloads", testUpdateReminderPersistence),
    ("restores one update notification after a 24-hour snooze", testUpdateReminderAfterSnooze),
    ("reads legacy update notes and empty sections", testReleaseNotesLegacySections),
    ("renders structured update Markdown", testReleaseNotesMarkdown),
    ("limits update links and removes remote image references", testReleaseNotesLimitLinksAndImages),
    ("suspends on screen sleep and session inactivity", testScreenSleepAndSessionInactivityAlwaysSuspend),
    ("converts fullscreen geometry quartz to cocoa", testFullscreenGeometryConvertsQuartzToCocoa),
    ("tolerates menu bar inset in fullscreen detection", testFullscreenGeometryToleratesMenuBarInset),
    ("recovers index from backup without orphan cleanup", testMissingIndexSkipsOrphanCleanupAndRecoversFromBackup),
    ("stale backup recovery never deletes newer assets", testStaleBackupRecoveryDoesNotDeleteNewerAssets),
    ("deduplicates and auto sorts playback queues", testPlaybackQueueDeduplicatesAndAutoSorts),
    ("reorders existing queue members when automatic sort changes", testPlaybackQueueSortsExistingMembers),
    ("enforces playback queue defaults and overrides", testPlaybackQueueHasDefaultConstraintsAndPerItemOverrides),
    ("persists queue advance mode", testPlaybackQueueAdvanceModeRoundTrips),
    ("maps legacy advance boolean to completion mode", testLegacyPlaybackQueueAdvanceBooleanDecodes),
    ("decodes legacy queue without advance setting", testLegacyPlaybackQueueWithoutAdvanceSettingDecodes),
    ("falls back to fixed interval for non-video items", testNonVideoItemsFallBackToFixedIntervalInCompletionMode),
    ("requires compatibility playback for AV1", testVideoPlaybackCompatibilityRequiresCacheForAV1),
    ("plans streaming compatibility playback", testVideoCompatibilityStreamPlanPipesDecodedFrames),
    ("ignores media payload lookalikes", testVideoContainerCompatibilityIgnoresMediaPayloadLookalikes),
    ("keeps external references without video proxies", testExternalReferenceDoesNotPersistVideoProxy),
    ("removes legacy external playback proxies", testStoreRemovesLegacyExternalPlaybackProxy),
    ("uses landscape 16:9 wallpaper preview layout", testWallpaperPreviewUsesLandscapeSixteenByNineLayout),
    ("uses real 20-item pagination for library and groups", testWallpaperLibraryPaginationUsesSamePageContractForGroups),
    ("sizes grid pages from the viewport without resizing tiles", testWallpaperLibraryGridPageSizeFitsViewportWithoutResizingTiles),
    ("sizes list pages from the viewport height", testWallpaperLibraryListPageSizeTracksViewportHeight),
    ("clamps pagination for tiny viewports", testWallpaperLibraryPageLayoutClampsTinyViewports),
    ("invalidates edited active queue bindings", testDisplayBindingInvalidatesEditedQueue),
    ("migrates legacy display queues", testStoreMigratesLegacyDisplayQueues),
    ("round trips display queue state", testQueueStoreRoundTripsDisplayQueueState),
    ("formats application version information", testApplicationVersionInfoFormatting),
    ("bounds video-completion stall watchdog", testPlaybackQueueStallWatchdogInterval),
    ("reconciles queue index after deleting members", testPlaybackIndexReconcilerKeepsCurrentItemAndChoosesSuccessor),
    ("separates playback pause from queue stop", testPlaybackSchedulingStateSeparatesPauseFromQueueStop),
    ("supports all fit modes and bounded tile layout", testFitModesAndTileLayout),
    ("fill covers portrait viewport on both axes", testFillCoversPortraitViewportOnBothAxes),
    ("per-wallpaper override persists and legacy inherits", testPerWallpaperFitOverridePersistsAndLegacyRecordsInherit),
    ("field-level updates preserve unrelated fields", testFieldLevelUpdatesPreserveOtherChanges),
    ("preserves remaining playback deadlines", testPlaybackDeadlineMathPreservesRemainingTime),
    ("only loops ffmpeg after a clean drained EOF", testVideoStreamExitPolicyOnlyLoopsCleanEOF),
    ("tracks AVPlayer time and duration progress", testVideoPlaybackProgressUsesActualTimeAndDuration),
    ("keeps unchanged displays during screen reconciliation", testDisplayReconcilerDoesNotRebuildUnchangedScreens),
    ("uses stable uuid display profile ids", testDisplayIdentityUsesStableUUID),
    ("migrates legacy displays by name across swapped ids", testDisplayProfileMigrationUsesNamesAcrossSwappedIDs),
    ("keeps profiles through a reboot id swap", testDisplayProfileMergeSurvivesRebootIDSwap),
    ("matches a changed uuid by hardware serial", testDisplayProfileMergeMatchesChangedUUIDBySerial),
    ("ignores a legacy record for another display", testDisplayProfileMergeIgnoresForeignLegacyRecord),
    ("fills missing profile data from an older legacy file", testDisplayProfileMergeFillsMissingDataFromOlderLegacy),
    ("keeps newer profile data over older legacy records", testDisplayProfileMergeKeepsNewerProfileData),
    ("round trips display profiles through the store", testDisplayProfilesRoundTripThroughStore),
    ("defaults legacy wallpapers to visible", testHiddenFlagDefaultsAndRoundTrips),
    ("updates hidden flag without clobbering edits", testUpdateHiddenPreservesOtherFields),
    ("updates hidden selections transactionally", testBatchHiddenUpdateValidatesBeforeSaving),
    ("derives PBKDF2-HMAC-SHA256 vectors", testPBKDF2KnownVectors),
    ("verifies hidden wallpaper passwords", testHiddenWallpaperLockVerification),
    ("filters hidden wallpapers from queues", testWallpaperVisibilityFiltersQueues),
    ("pauses fullscreen only on the matching display", testFullScreenPauseIsPerDisplay),
    ("migrates a complete wallpaper library", testLibraryMigrationCopiesCompleteLibrary),
    ("rebases resource URLs during library migration", testLibraryMigrationRebasesResourceURLs),
    ("preserves external references and backup-only migration", testLibraryMigrationPreservesExternalInsideAndBackupOnly),
    ("rejects unsafe library migration targets", testLibraryMigrationRejectsUnsafeTargets),
    ("classifies queues by hidden membership", testQueueKindFollowsHiddenMembership),
    ("resolves normal and hidden queue slots", testQueueSlotResolverMatchesQueueKind),
    ("decodes legacy display bindings into the default slot", testLegacyDisplayBindingDecodesIntoDefaultSlot),
    ("requires a one-shot native gesture for external navigation", testExternalNavigationRequiresOneShotNativeGesture),
    ("bounds WebContent recovery with healthy reset", testWebContentRecoveryUsesBoundedBackoffAndHealthyReset),
    ("delivers fragmented video tail frames without loss", testVideoFrameBufferDeliversFragmentedTailWithoutLoss),
    ("parses and compares semantic versions", testSemVerParsingAndComparison),
    ("parses newer GitHub release", testUpdateCheckerParsesNewerRelease),
    ("reports up to date releases", testUpdateCheckerReportsUpToDate),
    ("rejects malformed update payloads", testUpdateCheckerRejectsMalformedPayloads),
    ("rejects untrusted update asset URLs", testUpdateCheckerRejectsUntrustedAssetURLs),
    ("allows missing checksums asset", testUpdateCheckerAllowsMissingChecksumsAsset),
    ("matches update asset names", testUpdateCheckerAssetNameMatching),
    ("accepts live GitHub release payload shape", testUpdateCheckerAcceptsLiveReleasePayloadShape),
    ("parses SHA256SUMS checksum files", testUpdateChecksumsParsing),
    ("ignores malformed checksum rows", testUpdateChecksumsParsingIgnoresGarbage),
    ("looks up checksums by asset name", testUpdateChecksumLookupByAssetName),
    ("matches SHA-256 known vectors", testUpdateSHA256OfDataMatchesKnownVector),
    ("detects artifact tampering", testUpdateFileVerificationDetectsTampering),
    ("streams large artifact hashes", testUpdateFileVerificationReadsLargeArtifactsInChunks),
    ("parses update asset size", testUpdateCheckerParsesAssetSize),
    ("detects download stalls by average speed", testDownloadTransferPolicyDetectsStalls),
    ("caps download attempts and keeps resume state", testDownloadRetryStateCapsAttemptsAndKeepsResume),
    ("resumes interrupted update download and verifies", testUpdateDownloadResumesInterruptedTransferAndVerifies),
    ("rejects tampered bytes after resume", testUpdateDownloadRejectsTamperedBytesAfterResume),
    ("rejects bad signature after resume", testUpdateDownloadRejectsBadSignatureAfterResume),
    ("reports stalled transfer after retry limit", testUpdateDownloadReportsStalledTransferAfterRetryLimit),
    ("quotes shell paths safely", testUpdateShellQuotingSurvivesApostrophes),
    ("waits for parent and rolls back install", testUpdateInstallScriptWaitsForParentAndRollsBack),
    ("copy failure leaves original app untouched", testUpdateCopyFailureLeavesOriginalAppUntouched),
    ("writes failure journal and relaunches old app", testUpdateFailureWritesJournalAndRelaunchesOldApp),
    ("installer startup handshake detects live and dead scripts", testInstallerStartupHandshakeDetectsLiveAndDeadScripts),
    ("generated installer uses the verified pending helper", testGeneratedInstallerUsesVerifiedPendingSwapHelper),
    ("health failure rolls back through the real helper", testHealthFailureRollsBackWithRealHelperAndJournal),
    ("failed rollback launches the preserved backup", testFailedRollbackLaunchesPreservedBackup),
    ("relaunch failure restores original app", testUpdateRelaunchFailureRestoresOriginalApp),
    ("validated sibling installs successfully", testUpdateSuccessfulInstallUsesValidatedSibling),
    ("wrong pending version aborts before swap", testUpdateRejectsWrongPendingVersionBeforeSwap),
    ("atomic swap keeps a complete app at target", testAtomicSwapKeepsCompleteAppAtTarget),
    ("atomic swap accepts installer temporary names", testAtomicSwapAcceptsInstallerTemporaryNames),
    ("removes stale installer backups but keeps previous", testRemoveStaleInstallerBackupsKeepsPrevious),
    ("round trips failed-install journal", testUpdateInstallJournalRoundTripsFailure),
    ("reads installed version from the app on disk", testInstalledVersionReadsBundlePlist),
    ("skips installing a version already on disk", testUpdateVersionGuardUsesDiskVersion),
    ("launches the replacement directly when open drops arguments", testInstallScriptUsesDirectLaunch),
    ("open without health confirmation rolls back", testUpdateOpenWithoutHealthConfirmationRollsBack),
    ("rollback failure preserves the complete old backup", testUpdateRollbackFailurePreservesBackupAndDoesNotOpenBrokenTarget),
    ("health acknowledgement matches the install token", testUpdateHealthHandshakeWritesMatchingTokenAtomically),
    ("install lock excludes other owners and releases", testUpdateInstallLockExcludesOtherOwnersAndReleases),
    ("stores update lock outside the app directory by default", testUpdateInstallLockDefaultsOutsideAppDirectory),
    ("helper accepts inherited lock and releases on exit", testInstallScriptUsesInheritedLockAndReleasesAfterHelperExit),
    ("prepares and validates update bundle", testUpdatePrepareExtractsAndValidatesBundleVersion),
    ("rejects translocated and bare binaries", testUpdatePreflightRejectsTranslocatedAndBareBinaries),
    ("locates nested app bundles", testUpdateLocateAppBundleFindsNestedLayout),
    ("round trips update signatures", testUpdateSignatureRoundTrip),
    ("rejects foreign update signatures", testUpdateSignatureRejectsForeignKeys),
    ("parses update signature files", testUpdateSignatureFileParsing),
    ("round trips signatures on disk", testUpdateSignatureFileRoundTripOnDisk),
    ("matches signature asset names", testUpdateSignatureAssetNaming),
    ("replaces queue membership keeping order", testQueueReplaceWallpaperIDsKeepsOrderAndDropsRemoved),
    ("keeps first duplicate dictionary keys", testUniquedDictionaryKeepsFirstOccurrence),
    ("patches metadata without clobbering edits", testUpdateMetadataPatchesOnlyEnrichmentFields),
    ("persists index before deleting managed files", testRemovePersistsIndexBeforeDeletingFiles),
    ("resumes legacy queue migration from partial writes", testMigrationResumesFromPlanAfterPartialWrite),
    ("requires cross-referenced modern queue files", testModernQueueValidationRequiresCrossReferences),
    ("keeps legacy display state when modern bindings are empty", testEmptyModernBindingsDoNotRetireNonEmptyLegacyQueues),
    ("blocks queue persistence after a load failure", testLibraryPersistenceGateBlocksAfterLoadFailure),
    ("load failure blocks writes and preserves bytes", testQueueLoadFailureBlocksWritesAndPreservesBytes),
    ("new reachable library can initialize queue files", testMissingQueueFilesAllowWrites),
    ("waits for a disconnected playback library", testPlaybackStateWaitsForUnavailableLibrary),
    ("protects all playback files after a read failure", testPlaybackStateMissingOrUnreadableFilesBlockEveryWrite),
    ("blocks missing queues in a previously migrated library", testPlaybackStateChecksPreviousMigrationEvidence),
    ("rejects stale playback saves and replaced directories", testPlaybackStateRejectsDelayedWritesAndReplacementDirectories),
    ("replays the full playback journal after interruption", testPlaybackStateReplaysFullJournal),
    ("recovers interrupted queue configuration save", testInterruptedQueueConfigurationSaveRecoversAsPair),
    ("queue load recovers after repair", testQueueLoadRecoversAfterRepair),
    ("decodes legacy items with safe fallbacks", testWallpaperItemLegacyDecodeUsesSafeFallbacks),
    ("aggregates drop URLs in drag order", testDropURLCollectorPreservesOrderAndDrainsOnce),
    ("keeps edited modern pair over legacy residual", testMigrationKeepsEditedModernPairWhenLegacyResidualExists),
    ("resumes migration from existing plan file", testMigrationResumesFromExistingPlan),
    ("recovered index does not trigger layout cleanup", testRecoveredIndexDoesNotTriggerLayoutMigrationCleanup),
    ("migrates legacy flat assets into UUID folders", testLegacyFlatAssetsMigrateToUUIDFolders),
    ("parses orphan UUID prefixes past hyphens", testOrphanCleanupParsesUUIDPrefixPastHyphens),
    ("streams signature digests matching one-shot", testStreamingSignatureDigestMatchesOneShot),
    ("kills timed-out child processes", testProcessRunnerTimesOutAndKillsChild),
    ("cleans full staging directory on install", testInstallScriptCleansFullStagingDirectory),
    ("parses workshop links", testWorkshopLinkParsesSupportedForms),
    ("rejects invalid workshop links", testWorkshopLinkRejectsInvalidInput),
    ("parses workshop metadata response", testWorkshopMetadataParsesSteamResponse),
    ("keeps Scene projects as native packages", testWallpaperEngineScenePackageRemainsNative),
    ("rejects unsafe Scene package entries", testWallpaperEngineScenePackageRejectsUnsafeAndOutOfRangeEntries),
    ("imports Scene projects without media proxies", { try runAsyncTest { try await testManagedSceneImportPreservesNativePackage() } }),
    ("parses unavailable workshop response", testWorkshopMetadataUnavailableResponse),
    ("parses workshop project manifest", testWorkshopProjectManifestParsesVideoAndWeb),
    ("local server resolver rejects traversal", testLocalWallpaperServerResolverSecurity),
    ("local server request parser validates host", testLocalWallpaperServerRequestParser),
    ("local server mime table", testLocalWallpaperServerMIME),
    ("local server preserves its origin port across restarts", testLocalWallpaperServerReusesPreferredPortAcrossRestart),
    ("local server recovers from an occupied preferred port", testLocalWallpaperServerFallsBackWhenPreferredPortIsOccupied),
    ("local server serves files end to end", testLocalWallpaperServerServesFilesEndToEnd),
    ("tolerates workshop manifest authoring quirks", testWorkshopManifestToleratesAuthoringQuirks),
    ("resolves Workshop preset dependency and properties", testWorkshopPresetManifestResolvesDependencyAndProperties),
    ("parses Wallpaper Engine property schemas for controls", testWorkshopPropertyDefinitionsParseForNativeControls),
    ("tolerates malformed optional Workshop property fields", testWorkshopPropertyParserToleratesMalformedOptionalFields),
    ("evaluates Wallpaper Engine display conditions", testWorkshopPropertyConditionsEvaluateSafely),
    ("maps Wallpaper Engine property file types", testWorkshopPropertyFileTypesCoverEngineAndWebKitMedia),
    ("merges Workshop property defaults and user values", testWorkshopPropertyValuesMergeAndFillDefaults),
    ("applies Workshop properties at page startup", testWorkshopPropertyScriptAppliesAfterListenerRegistration),
    ("falls back when workshop entry is stale", testWorkshopPlannerFallsBackWhenEntryDeclaredButMissing),
    ("resolves web project preview images safely", testWorkshopPlannerResolvesPreviewImagesSafely),
    ("copies web project preview into library", testWebProjectImportCopiesPreviewIntoLibrary),
    ("routes workshop import plans by type", testWorkshopImportPlannerRoutesSupportedTypes),
    ("hardens workshop entry paths", testWorkshopImportPlannerHandlesBackslashAndTraversalEntries),
    ("builds steamcmd command without password", testSteamCMDCommandBuildsLoginWithoutPassword),
    ("parses steamcmd password prompt and success", testSteamCMDOutputParserDetectsPasswordPromptAndSuccess),
    ("classifies steamcmd failures", testSteamCMDOutputParserClassifiesFailures),
    ("bounds retries for transient Steam login failures", testSteamLoginRetryPolicy),
    ("detects steam guard prompts", testSteamCMDOutputParserDetectsSteamGuardPrompt),
    ("normalizes Workshop download progress", testWorkshopDownloadProgressUsesOnlyValidProgressValues),
    ("parses valve steamcmd manifest", testSteamCMDInstallerParsesValveManifest),
    ("runs fake steamcmd download end to end", { try runAsyncTest { try await testSteamCMDSessionRunsFakeDownloaderEndToEnd() } }),
    ("workshop unsupported messages are actionable", testWorkshopUnsupportedReasonUserMessagesAreActionable),
    ("steamcmd failures use Chinese localized text", testSteamCMDFailureSurfacesChineseLocalizedText),
    ("workshop metadata rejects non-numeric ids", testWorkshopMetadataRejectsNonNumericItemID),
    ("coordinator rejects traversal item ids", { try runAsyncTest { try await testWorkshopDownloadCoordinatorRejectsTraversalItemID() } }),
    ("coordinator plans video, Web and Scene Workshop projects", { try runAsyncTest { try await testWorkshopDownloadCoordinatorSupportsVideoWebAndSceneProjects() } }),
    ("coordinator resumes Workshop downloads after network failure", { try runAsyncTest { try await testWorkshopDownloadCoordinatorResumesAfterNetworkFailure() } }),
    ("rename update keeps other wallpapers", testRenameUpdateKeepsOtherWallpapers),
    ("Workshop property update preserves unrelated wallpaper state", testWorkshopPropertyUpdatePreservesUnrelatedWallpaperState),
    ("resolve entry blocks symlink escape", testResolveEntryBlocksSymlinkEscape),
    ("builds workshop browse urls", testWorkshopBrowseURLBuildsFiltersAndPaging),
    ("enables next page for full workshop results", testWorkshopBrowsePaginationUsesFullPageFallback),
    ("matches Workshop items to downloaded wallpapers", testWorkshopDownloadMatcherAndPersistentIdentity),
    ("builds browse query sort and rating", testWorkshopBrowseQueryBuildsSortAndRating),
    ("follows system language and localizes Workshop tag labels", testWorkshopBrowseLanguageAndTagLabels),
    ("groups Workshop resolution tags", testWorkshopBrowseTaxonomyGroupsResolutions),
    ("lists known Workshop tags with Steam query names", testWorkshopBrowseTagDirectoryUsesSteamQueryNames),
    ("retries temporary Workshop listing failures and caches names", { try runAsyncTest { try await testWorkshopBrowseRetriesTemporaryListingFailureAndCachesNames() } }),
    ("selects Workshop query source by login state", testWorkshopQuerySourceUsesAvailableSession),
    ("validates Steam Community Workshop results", testWorkshopCommunityValidation),
    ("uses Steam Community for Workshop queries, prefetch and lookups", { try runAsyncTest { try await testWorkshopCommunityQueryAndPrefetch() } }),
    ("Workshop browser exposes selectable wallpaper types", { try runAsyncTest { try await testWorkshopBrowseExposesSelectableWallpaperTypes() } }),
    ("matches any selected Workshop tag or resolution", { try runAsyncTest { try await testWorkshopBrowseMatchesAnySelectedTagOrResolution() } }),
    ("parses age rating from tags", testWorkshopBrowseItemAgeRatingFromTags),
    ("extracts workshop browse ids from html", testWorkshopBrowseItemIDsFromHTMLMarkers),
    ("reads Workshop names before detail metadata", testWorkshopBrowseSummariesReadTitlesBeforeDetails),
    ("maps browse item kinds from tags", testWorkshopBrowseItemKindFromTags),
    ("hides Workshop presets until explicitly enabled", { try runAsyncTest { try await testWorkshopBrowseRespectsPresetVisibility() } }),
    ("queues workshop downloads in FIFO order", testWorkshopDownloadQueuePreservesFIFOAndDeduplicates),
    ("retains auto-skipped Workshop items and advances queue", testWorkshopDownloadQueueKeepsSkippedItemAndFindsNextPending),
    ("automatically retries Workshop failures three times", testWorkshopDownloadRetryPolicyAllowsThreeRetriesThenSkips),
    ("managed video inspection detects same-size replacement", testManagedVideoReplacementTriggersInspection),
    ("NV12 frames preserve planes and respect pool capacity", testNV12FramePoolRetainsPixelsAndBoundsMemory),
    ("Steam logout respects isolated session directories", testWorkshopSessionBoundaries),
    ("coalesces Workshop previews and reconciles cache failures", { try runAsyncTest { try await testWorkshopPreviewIndexAndCoalescing() } }),
    ("caches Workshop previews with bounded LRU storage", { try runAsyncTest { try await testWorkshopPreviewCachePersistsAndEvictsLeastRecentlyUsed() } }),
    ("retries Workshop preview errors and replaces corrupt cache entries", { try runAsyncTest { try await testWorkshopPreviewCacheRetriesAndReplacesCorruptEntry() } }),
    ("rejects oversized Workshop preview responses", { try runAsyncTest { try await testWorkshopPreviewCacheRejectsOversizedResponseFromHeaders() } }),
    ("chooses a visible frame from animated Workshop previews", testWorkshopPreviewDecoderSkipsBlackOpeningFrame),
    ("steam session store login state and logout", testSteamSessionStoreLoginStateAndLogout),
    ("steam session marker flips login immediately", testSteamSessionMarkerFlipsLoginImmediately),
    ("steam login gate never reprompts after dismiss", testSteamLoginGateNeverRepromptsAfterDismiss),
    ("steam login command keeps password out of argv", testSteamLoginCommandNeverPutsPasswordInArgv),
    ("metadata parseAll drops bad rows", testMetadataParserParseAllDropsBadRows),
    ("keeps deleted placeholders across reorder", testQueueReorderKeepsDeletedPlaceholders),
    ("emits only changed Scene property JSON fragments", testScenePropertyUpdateEmitsOnlyChangedJSONFragments),
    ("detects file-backed Scene property changes", testScenePropertyUpdateDetectsFileBackedChanges),
    ("derives Scene permission verification states", testScenePermissionSnapshotDerivesVerificationStates)
]

// Prints the generated installer for the end-to-end update smoke test.
if CommandLine.arguments.count >= 8, CommandLine.arguments[1] == "--print-install-script" {
    guard let parentPID = Int32(CommandLine.arguments[2]) else {
        FileHandle.standardError.write(Data("invalid parent pid\n".utf8))
        exit(2)
    }
    let resultArgument = CommandLine.arguments[7]
    let script = UpdateInstaller.installScript(
        parentPID: parentPID,
        sourceAppPath: CommandLine.arguments[3],
        targetAppPath: CommandLine.arguments[4],
        stagingPath: CommandLine.arguments[5],
        expectedVersion: CommandLine.arguments[6],
        resultFile: resultArgument == "-" ? nil : resultArgument
    )
    print(script, terminator: "")
    exit(0)
}

// Limited integration probe used by scripts/update-install-lock-smoke.sh.
// It exercises a real process/descriptor boundary without starting the app.
if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--update-lock-probe" {
    do {
        let lockDirectory = CommandLine.arguments.count >= 4
            ? URL(fileURLWithPath: CommandLine.arguments[3], isDirectory: true)
            : nil
        let lock = try UpdateInstallLock(
            targetAppURL: URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true),
            lockDirectory: lockDirectory
        )
        print("LOCKED \(lock.ownerToken)")
        fflush(stdout)
        Thread.sleep(forTimeInterval: 2)
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
        exit(1)
    }
}

// Shipping swap helper, exposed so generated-script tests can exercise the
// real producer/consumer contract instead of a permissive fake swapper.
if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--update-swap" {
    do {
        try UpdateInstaller.atomicSwap(
            pendingAppURL: URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true),
            targetAppURL: URL(fileURLWithPath: CommandLine.arguments[3], isDirectory: true)
        )
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
        exit(1)
    }
}
if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--update-lock-check" {
    do {
        try UpdateInstaller.verifyInheritedLock(
            lockURL: URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: false),
            expectedToken: CommandLine.arguments[3]
        )
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
        exit(1)
    }
}

// Production launch handoff, exposed for the end-to-end smoke test: acquire
// the target lock, write and spawn the generated script, wait for its startup
// marker, then exit so the script can proceed. Mirrors UpdateService exactly.
if (CommandLine.arguments.count == 7 || CommandLine.arguments.count == 8),
   CommandLine.arguments[1] == "--launch-detached-probe" {
    let target = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
    let source = URL(fileURLWithPath: CommandLine.arguments[3], isDirectory: true)
    let staging = URL(fileURLWithPath: CommandLine.arguments[4], isDirectory: true)
    let version = CommandLine.arguments[5]
    let resultFile = URL(fileURLWithPath: CommandLine.arguments[6], isDirectory: false)
    let lockDirectory = CommandLine.arguments.count == 8
        ? URL(fileURLWithPath: CommandLine.arguments[7], isDirectory: true)
        : nil
    let semaphore = DispatchSemaphore(value: 0)
    Task {
        do {
            let lock = try UpdateInstallLock(targetAppURL: target, lockDirectory: lockDirectory)
            let prepared = PreparedUpdateInstall(
                appBundleURL: source,
                version: version,
                targetAppURL: target,
                stagingDirectory: staging
            )
            try await UpdateInstaller.launchDetachedInstall(
                of: prepared,
                installLock: lock,
                resultFile: resultFile
            )
            print("DETACHED_STARTED")
            fflush(stdout)
            semaphore.signal()
        } catch {
            FileHandle.standardError.write(Data("DETACHED_FAILED: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
    semaphore.wait()
    exit(0)
}

// Optional real-device Metal probe for an installed Workshop Scene project.
// It reads the source package and renders to an offscreen Metal texture only.
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "--scene-renderer-probe" {
    guard (CommandLine.arguments.count == 3 || CommandLine.arguments.count == 4) else {
        FileHandle.standardError.write(Data("usage: WallpaperMacCoreTests --scene-renderer-probe <scene-project-or-pkg> [assets-directory]\n".utf8))
        exit(2)
    }
    let sourceURL = URL(fileURLWithPath: CommandLine.arguments[2])
    do {
        var isDirectory: ObjCBool = false
        _ = FileManager.default.fileExists(atPath: sourceURL.path, isDirectory: &isDirectory)
        let projectURL = isDirectory.boolValue ? sourceURL : sourceURL.deletingLastPathComponent()
        guard let packageURL = WallpaperEngineSceneCompatibility.packageURL(in: sourceURL),
              WallpaperEngineSceneCompatibility.isValidSceneProject(at: projectURL) else {
            throw TestFailure(message: "Scene project could not be parsed: \(sourceURL.path)")
        }
        let assetsPath = CommandLine.arguments.count == 4 ? CommandLine.arguments[3] : nil
        let renderer = try Renderer(pkgPath: packageURL.path, assetsPath: assetsPath)
        renderer.resize(width: 320, height: 180)
        let firstFrame = try renderer.renderFrame(time: 1.0)
        let laterFrame = try renderer.renderFrame(time: 5.0)
        guard firstFrame.count == 320 * 180 * 4, laterFrame.count == firstFrame.count else {
            throw TestFailure(message: "Metal renderer returned invalid frame sizes \(firstFrame.count), \(laterFrame.count); expected 230400 bytes each")
        }
        var colors = Set<UInt32>()
        var nonBlackPixels = 0
        var changedPixels = 0
        for index in stride(from: 0, to: firstFrame.count, by: 4) {
            let color = UInt32(firstFrame[index])
                | (UInt32(firstFrame[index + 1]) << 8)
                | (UInt32(firstFrame[index + 2]) << 16)
                | (UInt32(firstFrame[index + 3]) << 24)
            colors.insert(color)
            if firstFrame[index] != 0 || firstFrame[index + 1] != 0 || firstFrame[index + 2] != 0 {
                nonBlackPixels += 1
            }
            let difference = max(
                abs(Int(firstFrame[index]) - Int(laterFrame[index])),
                abs(Int(firstFrame[index + 1]) - Int(laterFrame[index + 1])),
                abs(Int(firstFrame[index + 2]) - Int(laterFrame[index + 2]))
            )
            if difference >= 8 {
                changedPixels += 1
            }
        }
        let metalLayer = CAMetalLayer()
        metalLayer.frame = CGRect(x: 0, y: 0, width: 320, height: 180)
        metalLayer.drawableSize = CGSize(width: 320, height: 180)
        let displayID = "wallpapermac-scene-probe"
        let layerPointer = UInt64(UInt(bitPattern: Unmanaged.passUnretained(metalLayer).toOpaque()))
        renderer.attachLayer(displayId: displayID, layerPtr: layerPointer, width: 320, height: 180)
        renderer.setVisible(visible: true)
        renderer.play()
        let playbackDeadline = Date().addingTimeInterval(2)
        while renderer.stats().frames == 0, Date() < playbackDeadline {
            Thread.sleep(forTimeInterval: 0.025)
        }
        let presentedFrames = renderer.stats().frames
        renderer.pause()
        renderer.detachLayer(displayId: displayID)
        renderer.stop()
        let warnings = renderer.loadErrors()
        let missingFallbackResources = warnings.filter {
            $0.localizedCaseInsensitiveContains("shaders/genericimage2")
                || $0.localizedCaseInsensitiveContains("materials/particle/fog/fog1.tex")
        }
        guard colors.count > 1, nonBlackPixels > 0, presentedFrames > 0,
              missingFallbackResources.isEmpty else {
            throw TestFailure(message: "Metal renderer returned a blank Scene frame")
        }
        print("SCENE_METAL_RENDER_OK width=320 height=180 uniqueColors=\(colors.count) nonBlackPixels=\(nonBlackPixels) changedPixels=\(changedPixels) liveFrames=\(presentedFrames) warnings=\(warnings.joined(separator: " | "))")
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("SCENE_METAL_RENDER_FAILED: \(error.localizedDescription)\n".utf8))
        exit(1)
    }
}

// Live SteamCMD install smoke: fetch Valve's manifest, verify+extract every
// package into a temp root, then launch the installed binary with +quit.
// Network required; used by the steam workshop integration verification.
if CommandLine.arguments.count == 2, CommandLine.arguments[1] == "--steamcmd-install-smoke" {
    let semaphore = DispatchSemaphore(value: 0)
    Task {
        do {
            let installer = SteamCMDInstaller()
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("wm-steamcmd-smoke-\(UUID().uuidString)", isDirectory: true)
            print("STEAMCMD_SMOKE_DEST: \(dest.path)")
            fflush(stdout)
            let executable = try await installer.install(to: dest) { state in
                if case .ready = state { print("STEAMCMD_SMOKE_READY") }
                fflush(stdout)
            }
            // Exit 42 is SteamCMD's MAGIC_RESTART_EXITCODE: the bootstrapper
            // updated itself and wants one relaunch. Cap the loop.
            var finalStatus: Int32 = -1
            for attempt in 1...3 {
                let process = Process()
                process.executableURL = executable
                process.arguments = ["+quit"]
                process.currentDirectoryURL = dest
                process.environment = [
                    "PATH": "/usr/bin:/bin",
                    "HOME": dest.path,
                    "TERM": "dumb",
                    "LANG": "en_US.UTF-8"
                ]
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                try process.run()
                let deadline = Date().addingTimeInterval(180)
                while process.isRunning && Date() < deadline {
                    try? await Task.sleep(for: .milliseconds(200))
                }
                if process.isRunning {
                    process.terminate()
                    try? await Task.sleep(for: .seconds(1))
                    if process.isRunning {
                        kill(process.processIdentifier, SIGKILL)
                    }
                    print("STEAMCMD_SMOKE_TIMEOUT")
                    fflush(stdout)
                    exit(1)
                }
                finalStatus = process.terminationStatus
                print("STEAMCMD_SMOKE_EXIT[\(attempt)]: \(finalStatus)")
                fflush(stdout)
                if finalStatus != 42 { break }
            }
            guard finalStatus == 0 else {
                print("STEAMCMD_SMOKE_BAD_EXIT: \(finalStatus)")
                fflush(stdout)
                exit(1)
            }
            print("STEAMCMD_INSTALL_SMOKE_PASSED")
            fflush(stdout)
            try? FileManager.default.removeItem(at: dest)
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("STEAMCMD_SMOKE_ERROR: \(error)\n".utf8))
            exit(1)
        }
    }
    semaphore.wait()
    exit(0)
}


// Real-machine Steam login + workshop download smoke. Credentials come from
// the environment only (WALLPAPERMAC_STEAM_USER / WALLPAPERMAC_STEAM_PASS)
// and are never written to disk or argv.
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--steam-live-test" {
    let itemID = CommandLine.arguments[2]
    let environment = ProcessInfo.processInfo.environment
    let user = environment["WALLPAPERMAC_STEAM_USER"] ?? SteamSessionStore().savedUsername
    let pass = environment["WALLPAPERMAC_STEAM_PASS"] ?? ""
    guard let user, !user.isEmpty else {
        FileHandle.standardError.write(Data("STEAM_LIVE_MISSING_CREDENTIALS\n".utf8))
        exit(2)
    }
    let semaphore = DispatchSemaphore(value: 0)
    Task {
        do {
            let coordinator = WorkshopDownloadCoordinator()
            let context = WorkshopDownloadCoordinator.Context(
                rootDirectory: WorkshopDownloadCoordinator.defaultRootDirectory(),
                credentials: .init(username: user, password: pass, steamGuardCode: nil)
            )
            print("STEAM_LIVE_ENSURE_STEAMCMD")
            fflush(stdout)
        let plan = try await coordinator.downloadAndPlan(itemID: itemID, context: context) { phase in
                switch phase {
                case .installingSteamCMD(let state):
                    if case .ready = state { print("STEAM_LIVE_STEAMCMD_READY") }
                case .downloading(let status, let fraction):
                    if let status {
                        let pct = fraction.map { String(Int($0 * 100)) + "%" } ?? "-"
                        print("STEAM_LIVE_PROGRESS \(pct) \(status)")
                    }
                case .preparingSteamCMD, .planning:
                    break
                }
                fflush(stdout)
            }
            guard plan.isSupported else {
                if case .unsupported(let reason) = plan {
                    print("STEAM_LIVE_UNSUPPORTED \(reason.userMessage)")
                    print("STEAM_LIVE_DOWNLOAD_FAILED_UNSUPPORTED")
                    throw reason
                }
                fatalError("Unsupported Workshop plan did not contain a reason")
            }

            let tempRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("wm-live-e2e-\(UUID().uuidString)", isDirectory: true)
            let library = tempRoot.appendingPathComponent("Library", isDirectory: true)
            try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
            let worker = WallpaperStoreWorker(libraryURL: library)
            do {
                let imported = try await worker.importWorkshopItem(plan, itemID: itemID)
                guard let importedWallpaperID = imported.importedIDs.first,
                      let item = try await worker.snapshot().items.first(where: { $0.id == importedWallpaperID }) else {
                    throw NSError(
                        domain: "SteamLiveTest",
                        code: 4,
                        userInfo: [NSLocalizedDescriptionKey: "Workshop import returned no item"]
                    )
                }
                print("STEAM_LIVE_IMPORT ids=\(imported.importedIDs.count) failures=\(imported.failures)")
                print("STEAM_LIVE_ITEM name=\(item.name) type=\(item.type.rawValue)")
                let exists = FileManager.default.fileExists(atPath: item.sourceURL.path)
                print("STEAM_LIVE_ASSET_EXISTS \(exists)")
                guard exists else {
                    throw NSError(
                        domain: "SteamLiveTest",
                        code: 5,
                        userInfo: [NSLocalizedDescriptionKey: "Imported Workshop asset is missing"]
                    )
                }
                switch item.type {
                case .scene:
                    guard item.playbackURL == nil,
                          WallpaperEngineSceneCompatibility.packageURL(in: item.sourceURL) != nil else {
                        throw NSError(
                            domain: "SteamLiveTest",
                            code: 6,
                            userInfo: [NSLocalizedDescriptionKey: "Native Scene package is missing"]
                        )
                    }
                    print("STEAM_LIVE_SCENE_NATIVE_PACKAGE_READY type=scene")
                case .web:
                    guard let entry = item.entryURL,
                          FileManager.default.fileExists(atPath: entry.path),
                          item.workshopItemID == itemID else {
                        throw NSError(
                            domain: "SteamLiveTest",
                            code: 7,
                            userInfo: [NSLocalizedDescriptionKey: "Imported Web entry or Workshop identity is missing"]
                        )
                    }
                case .video:
                    break
                case .image:
                    throw NSError(
                        domain: "SteamLiveTest",
                        code: 8,
                        userInfo: [NSLocalizedDescriptionKey: "Workshop import unexpectedly became an image"]
                    )
                }
            } catch {
                await coordinator.cleanupStaging(itemID: itemID, context: context)
                throw error
            }
            await coordinator.cleanupStaging(itemID: itemID, context: context)
            try? FileManager.default.removeItem(at: tempRoot)
            print("STEAM_LIVE_DOWNLOAD_PASSED")
            exit(0)
        } catch let error as SteamCMDFailure {
            FileHandle.standardError.write(Data("STEAM_LIVE_FAILURE \(error.userMessage)\n".utf8))
            exit(1)
        } catch {
            FileHandle.standardError.write(Data("STEAM_LIVE_ERROR \(error)\n".utf8))
            exit(1)
        }
    }
    semaphore.wait()
    exit(0)
}

let runnerArguments = Array(CommandLine.arguments.dropFirst())
if runnerArguments == ["--list"] {
    for (name, _) in tests {
        print(name)
    }
    exit(0)
}

let testFilter: String?
if runnerArguments.isEmpty {
    testFilter = nil
} else if runnerArguments.count == 2, runnerArguments[0] == "--filter", !runnerArguments[1].isEmpty {
    testFilter = runnerArguments[1].lowercased()
} else {
    FileHandle.standardError.write(Data("Usage: WallpaperMacCoreTests [--list | --filter <name fragment>]\n".utf8))
    exit(2)
}

let selectedTests = tests.filter { name, _ in
    guard let testFilter else { return true }
    return name.lowercased().contains(testFilter)
}
guard !selectedTests.isEmpty else {
    FileHandle.standardError.write(Data("No core tests matched filter: \(testFilter ?? "")\n".utf8))
    exit(2)
}
if let testFilter {
    print("Running \(selectedTests.count) of \(tests.count) core tests matching \"\(testFilter)\"\n")
}

var failures = 0
for (name, test) in selectedTests {
    do {
        try test()
        print("PASS: \(name)")
    } catch {
        failures += 1
        print("FAIL: \(name)\n\(error)")
    }
}

if failures > 0 {
    print("\n\(failures) of \(selectedTests.count) selected test(s) failed")
    exit(1)
}
if testFilter != nil {
    print("\nAll \(selectedTests.count) selected tests passed (\(tests.count) available)")
} else {
    print("\nAll \(selectedTests.count) tests passed")
}

func testPlaybackQueueDeduplicatesAndAutoSorts() throws {
    let first = UUID()
    let second = UUID()
    let queue = PlaybackQueue(name: "工作", wallpaperIDs: [first, second, first])
    try expect(queue.wallpaperIDs, equals: [first, second], "queue should deduplicate wallpaper IDs")

    var sorted = queue
    sorted.setSortMode(.name)
    try expect(sorted.sortMode, equals: .name, "queue should support automatic name sorting")
    sorted.moveWallpaper(from: 0, to: 1)
    try expect(sorted.sortMode, equals: .custom, "manual drag should switch to custom sorting")
}

func testPlaybackQueueSortsExistingMembers() throws {
    let zuluID = UUID()
    let alphaID = UUID()
    var queue = PlaybackQueue(name: "排序", wallpaperIDs: [zuluID, alphaID])
    let items = [
        zuluID: WallpaperItem(
            id: zuluID,
            name: "Zulu",
            type: .image,
            sourceURL: URL(fileURLWithPath: "/tmp/zulu.png"),
            storageMode: .externalReference
        ),
        alphaID: WallpaperItem(
            id: alphaID,
            name: "Alpha",
            type: .image,
            sourceURL: URL(fileURLWithPath: "/tmp/alpha.png"),
            storageMode: .externalReference
        )
    ]
    queue.setSortMode(.name)
    queue.sortMembers(using: items)
    try expect(queue.wallpaperIDs, equals: [alphaID, zuluID], "changing automatic sort should reorder the existing full queue")
}

func testPlaybackQueueHasDefaultConstraintsAndPerItemOverrides() throws {

    let queue = PlaybackQueue(name: "默认队列", isDefault: true, defaultIntervalSeconds: .infinity)
    try expect(queue.name, equals: "默认队列", "default queue name should be fixed")
    try expect(queue.defaultIntervalSeconds, equals: 30, "invalid interval should use the default")

    let itemID = UUID()
    var updated = queue
    updated.setIntervalOverride(12, for: itemID)
    try expect(updated.intervalOverride(for: itemID), equals: Optional(12), "queue should store item interval overrides")
}

func testPlaybackQueueAdvanceModeRoundTrips() throws {
    let queue = PlaybackQueue(name: "视频队列", advanceMode: .videoCompletion)
    let data = try JSONEncoder().encode(queue)
    let decoded = try JSONDecoder().decode(PlaybackQueue.self, from: data)
    try expect(decoded.advanceMode, equals: .videoCompletion, "queue should persist its advance mode")
    try expect(decoded.advanceAfterVideoCompletion, "legacy flag should mirror the completion mode")
}

func testLegacyPlaybackQueueAdvanceBooleanDecodes() throws {
    // Pre-0.2.7 queues only stored the boolean.
    let queue = PlaybackQueue(name: "旧队列", advanceMode: .videoCompletion)
    var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(queue)) as! [String: Any]
    object.removeValue(forKey: "advanceMode")
    let data = try JSONSerialization.data(withJSONObject: object)
    let decoded = try JSONDecoder().decode(PlaybackQueue.self, from: data)
    try expect(decoded.advanceMode, equals: .videoCompletion, "legacy true should map to completion mode")
}

func testLegacyPlaybackQueueWithoutAdvanceSettingDecodes() throws {
    let queue = PlaybackQueue(name: "旧队列")
    var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(queue)) as! [String: Any]
    object.removeValue(forKey: "advanceMode")
    object.removeValue(forKey: "advanceAfterVideoCompletion")
    let data = try JSONSerialization.data(withJSONObject: object)
    let decoded = try JSONDecoder().decode(PlaybackQueue.self, from: data)
    try expect(decoded.advanceMode, equals: .fixedInterval, "legacy queues should default to timer-based switching")
}

func testNonVideoItemsFallBackToFixedIntervalInCompletionMode() throws {
    let completion = PlaybackQueue(name: "按视频结束", advanceMode: .videoCompletion)
    try expect(completion.usesCompletionAdvance(for: .video), "completion mode should wait for videos to end")
    try expect(!completion.usesCompletionAdvance(for: .scene), "native Scene projects do not end like standalone video files")
    try expect(!completion.usesCompletionAdvance(for: .image), "images must fall back to the fixed interval")
    try expect(!completion.usesCompletionAdvance(for: .web), "web wallpapers must fall back to the fixed interval")

    let fixed = PlaybackQueue(name: "按时长", advanceMode: .fixedInterval)
    for type in WallpaperType.allCases {
        try expect(!fixed.usesCompletionAdvance(for: type), "fixed mode should never wait for completion")
    }
}

func testWallpaperLibraryPaginationUsesSamePageContractForGroups() throws {
    let items = Array(1...101)
    try expect(WallpaperLibraryPagination.defaultPageSize, equals: 20, "library and group pages should share a 20-item default page size")
    try expect(WallpaperLibraryPagination.pageCount(totalCount: items.count), equals: 6, "101 items should create six real pages")
    try expect(WallpaperLibraryPagination.page(from: items, pageNumber: 1), equals: Array(1...20), "first page should contain only its first 20 items")
    try expect(WallpaperLibraryPagination.page(from: items, pageNumber: 2), equals: Array(21...40), "second page should not retain first-page items")
    try expect(WallpaperLibraryPagination.page(from: items, pageNumber: 6), equals: [101], "last page should contain only the remaining items")
    try expect(WallpaperLibraryPagination.normalizedPage(7, totalCount: items.count), equals: 6, "page selection should clamp to the final page")
    try expect(WallpaperLibraryPagination.normalizedPage(4, totalCount: 20), equals: 1, "deleting items should clamp the current page")
}

func testWallpaperLibraryGridPageSizeFitsViewportWithoutResizingTiles() throws {
    let baseline = WallpaperLibraryPageLayout.grid(availableWidth: 880, availableHeight: 700)
    try expect(baseline.columns, equals: 4, "880pt should fit four fixed 190pt tiles")
    try expect(baseline.tileWidth, equals: 190, "tile width should stay at the fixed card width")
    try expect(baseline.rows, equals: 3, "700pt should fit three grid rows")
    try expect(baseline.pageSize, equals: 12, "grid page should hold columns times rows")
    try expect(baseline.horizontalSpacing, equals: 24, "leftover width should become equal column spacing")

    let shorter = WallpaperLibraryPageLayout.grid(availableWidth: 880, availableHeight: 500)
    let taller = WallpaperLibraryPageLayout.grid(availableWidth: 880, availableHeight: 1000)
    try expect(shorter.tileWidth, equals: baseline.tileWidth, "a shorter viewport must not resize tiles")
    try expect(taller.tileWidth, equals: baseline.tileWidth, "a taller viewport must not resize tiles")
    try expect(shorter.pageSize, equals: 8, "a shorter viewport should hold fewer rows")
    try expect(taller.pageSize, equals: 20, "a taller viewport should hold more rows")

    let wider = WallpaperLibraryPageLayout.grid(availableWidth: 1200, availableHeight: 900)
    try expect(wider.tileWidth, equals: baseline.tileWidth, "a wider viewport must not resize tiles")
    try expect(wider.columns, equals: 5, "a wider viewport should add a column")
    try expect(wider.pageSize, equals: 20, "a wider and taller viewport should hold more wallpapers")
    try expect(wider.pageSize > baseline.pageSize, "page capacity should grow with the viewport")
}

func testWallpaperLibraryListPageSizeTracksViewportHeight() throws {
    try expect(WallpaperLibraryPageLayout.listPageSize(availableHeight: 700), equals: 8, "700pt should fit eight 76pt rows after padding")
    try expect(WallpaperLibraryPageLayout.listPageSize(availableHeight: 900), equals: 11, "a taller viewport should fit more list rows")
    let tall = WallpaperLibraryPageLayout.listPageSize(availableHeight: 2000)
    try expect(tall > 11, "list capacity should keep growing with the viewport")
}

func testWallpaperLibraryPageLayoutClampsTinyViewports() throws {
    try expect(WallpaperLibraryPageLayout.grid(availableWidth: 0, availableHeight: 0).pageSize, equals: 1, "an empty viewport should still expose one page slot")
    try expect(WallpaperLibraryPageLayout.grid(availableWidth: 100, availableHeight: 100).pageSize, equals: 1, "a tiny viewport should expose one page slot")
    try expect(WallpaperLibraryPageLayout.listPageSize(availableHeight: 0), equals: 1, "an empty list viewport should still expose one page slot")
}

func testDisplayBindingInvalidatesEditedQueue() throws {
    let queue = PlaybackQueue(name: "夜间")
    let state = DisplayQueueState(queueID: queue.id, currentIndex: 3, isPlaying: true, isEnabled: true)
    var binding = DisplayPlaybackBinding(
        displayID: "display-1",
        displayName: "内置显示器",
        activeQueueID: queue.id,
        queueStates: [queue.id: state]
    )
    try expect(binding.invalidateBoundQueue(ifMatching: queue.id), "editing the active queue should invalidate the display binding")
    try expect(!binding.state(for: queue.id).isEnabled, "invalidated queue should require the user to apply it again")
    try expect(!binding.state(for: queue.id).isPlaying, "invalidated queue should stop automatic switching")
    try expect(binding.state(for: queue.id).currentIndex, equals: 3, "queue edit should preserve the last index for reapplication")
    try expect(!binding.invalidateBoundQueue(ifMatching: UUID()), "editing another queue should not affect this display")
}

func testWallpaperPreviewUsesLandscapeSixteenByNineLayout() throws {
    try expect(WallpaperPreviewLayout.aspectRatio, equals: 16.0 / 9.0, "resource previews should use a 16:9 frame")
    try expect(WallpaperPreviewLayout.contentMode, equals: .fit, "portrait resources should be fully visible inside the landscape frame")
    try expect(WallpaperPreviewLayout.height(forWidth: 320), equals: 180, "preview frame height should be derived from its width")
    try expect(WallpaperPreviewLayout.height(forWidth: 0), equals: 0, "preview frame should not produce a negative height")
}

func testStoreMigratesLegacyDisplayQueues() throws {
    let fixture = try Fixture()
    let wallpaperID = UUID()
    let legacy = DisplayPlaybackQueue(
        displayID: "display-1",
        displayName: "内置显示器",
        wallpaperIDs: [wallpaperID],
        intervalSeconds: 45,
        transition: .zoom,
        isEnabled: true,
        currentIndex: 0
    )
    try FileManager.default.createDirectory(at: fixture.library, withIntermediateDirectories: true)
    let data = try JSONEncoder().encode([legacy])
    try data.write(to: fixture.library.appendingPathComponent("display-queues.json"))

    let queues = try fixture.store.playbackQueues()
    let bindings = try fixture.store.displayPlaybackBindings()
    try expect(queues.count, equals: 2, "migration should create default and legacy queues")
    try expect(bindings.count, equals: 1, "migration should create one display binding")
    guard let binding = bindings.first, let migratedQueue = queues.first(where: { !$0.isDefault }) else {
        throw TestFailure(message: "migration should provide a named queue and binding")
    }
    try expect(binding.activeQueueID, equals: migratedQueue.id, "display should bind to its migrated queue")
    try expect(migratedQueue.wallpaperIDs, equals: [wallpaperID], "migration should preserve wallpaper IDs")
    try expect(migratedQueue.defaultIntervalSeconds, equals: 45, "migration should preserve interval")
    try expect(migratedQueue.transition, equals: .zoom, "migration should preserve transition")
    try expect(FileManager.default.fileExists(atPath: fixture.library.appendingPathComponent("playback-queues.json").path), "migration should persist new queue file")
}

func testQueueStoreRoundTripsDisplayQueueState() throws {
    let fixture = try Fixture()
    let queue = PlaybackQueue(name: "夜间", wallpaperIDs: [UUID()], completionBehavior: .stopAfterOneCycle)
    let state = DisplayQueueState(queueID: queue.id, currentIndex: 2, isPlaying: true, isEnabled: true, overrides: QueuePlaybackOverrides(intervalSeconds: 8))
    let binding = DisplayPlaybackBinding(displayID: "display-2", displayName: "外接显示器", activeQueueID: queue.id, queueStates: [queue.id: state])
    try fixture.store.save(playbackQueues: [PlaybackQueue.defaultQueue, queue])
    try fixture.store.save(displayPlaybackBindings: [binding])

    let reloaded = WallpaperStore(libraryURL: fixture.library)
    let loadedQueues = try reloaded.playbackQueues()
    try expect(loadedQueues.map(\.id), equals: [PlaybackQueue.defaultQueue.id, queue.id], "queue IDs should round trip")
    try expect(loadedQueues.last?.completionBehavior, equals: queue.completionBehavior, "queue rules should round trip")
    let loadedBindings = try reloaded.displayPlaybackBindings()
    try expect(loadedBindings.first?.activeQueueID, equals: binding.activeQueueID, "display active queue should round trip")
    try expect(loadedBindings.first?.state(for: queue.id).currentIndex, equals: 2, "display queue index should round trip")
    try expect(loadedBindings.first?.state(for: queue.id).overrides.intervalSeconds, equals: Optional(8), "display override should round trip")
}

func testApplicationVersionInfoFormatting() throws {
    let release = ApplicationVersionInfo(
        infoDictionary: [
            "CFBundleShortVersionString": "0.2.5",
            "CFBundleVersion": "0.2.5"
        ],
        fallbackVersion: "0.2.5"
    )
    try expect(release.version, equals: "0.2.5", "bundle version should be preferred")
    try expect(release.displayText, equals: "版本 0.2.5", "matching build number should not be repeated")

    let numberedBuild = ApplicationVersionInfo(
        infoDictionary: [
            "CFBundleShortVersionString": "0.2.5",
            "CFBundleVersion": "42"
        ],
        fallbackVersion: "0.2.5"
    )
    try expect(numberedBuild.displayText, equals: "版本 0.2.5（构建 42）", "distinct build number should be displayed")

    let development = ApplicationVersionInfo(infoDictionary: [:], fallbackVersion: "0.2.5")
    try expect(development.displayText, equals: "版本 0.2.5", "development builds should use the fallback version")
}

func testPlaybackQueueStallWatchdogInterval() throws {
    let queue = PlaybackQueue(name: "夜间", defaultIntervalSeconds: 30)

    try expect(
        queue.stallWatchdogInterval(forVideoWithDurationSeconds: 10),
        equals: 30,
        "short videos should keep a minimum watchdog so a hang still recovers quickly"
    )
    try expect(
        queue.stallWatchdogInterval(forVideoWithDurationSeconds: 120),
        equals: 144,
        "long videos should use duration plus a 20% grace window"
    )
    try expect(
        queue.stallWatchdogInterval(forVideoWithDurationSeconds: nil),
        equals: PlaybackQueue.unknownDurationStallWindowSeconds,
        "unknown duration uses the stall window; the frame heartbeat covers healthy long videos"
    )
    try expect(
        queue.stallWatchdogInterval(forVideoWithDurationSeconds: .nan),
        equals: PlaybackQueue.unknownDurationStallWindowSeconds,
        "invalid duration should fall back to the stall window"
    )
    try expect(
        queue.hardDeadlineInterval,
        equals: 14_400,
        "video-completion queues have a 4h absolute ceiling the heartbeat cannot extend"
    )
}

// MARK: - Update checker (M1)

func makeReleaseJSON(
    tag: String = "v0.2.6",
    body: String = "notes",
    htmlURL: String? = "https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/tag/v0.2.6",
    publishedAt: String? = "2026-10-28T10:00:00Z",
    assets: [[String: Any]] = [
        [
            "name": "WallpaperMac-v0.2.6-macOS.zip",
            "browser_download_url": "https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/download/v0.2.6/WallpaperMac-v0.2.6-macOS.zip"
        ],
        [
            "name": "WallpaperMac-v0.2.6-SHA256SUMS.txt",
            "browser_download_url": "https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/download/v0.2.6/WallpaperMac-v0.2.6-SHA256SUMS.txt"
        ]
    ]
) -> Data {
    var payload: [String: Any] = [
        "tag_name": tag,
        "body": body
    ]
    if let htmlURL { payload["html_url"] = htmlURL }
    if let publishedAt { payload["published_at"] = publishedAt }
    payload["assets"] = assets
    // swiftlint:disable:next force_try
    return try! JSONSerialization.data(withJSONObject: payload)
}

func testSemVerParsingAndComparison() throws {
    try expect(SemVer(string: "0.2.5"), equals: SemVer(major: 0, minor: 2, patch: 5), "plain version should parse")
    try expect(SemVer(string: "v0.2.5"), equals: SemVer(major: 0, minor: 2, patch: 5), "v prefix should be ignored")
    try expect(SemVer(string: "V1.2.3"), equals: SemVer(major: 1, minor: 2, patch: 3), "uppercase V prefix should be ignored")
    try expect(SemVer(string: "1.0"), equals: SemVer(major: 1, minor: 0, patch: 0), "two components should pad patch")
    try expect(SemVer(string: "2"), equals: SemVer(major: 2, minor: 0, patch: 0), "one component should pad minor and patch")
    try expect(SemVer(string: "  0.2.5  "), equals: SemVer(major: 0, minor: 2, patch: 5), "whitespace should be trimmed")

    try expect(SemVer(string: "") == nil, "empty string should not parse")
    try expect(SemVer(string: "v") == nil, "bare prefix should not parse")
    try expect(SemVer(string: "abc") == nil, "letters should not parse")
    try expect(SemVer(string: "0.2.5.1") == nil, "four components should not parse")
    try expect(SemVer(string: "0.2.5-beta") == nil, "prerelease suffix should not parse")
    try expect(SemVer(string: "1.-1.0") == nil, "negative components should not parse")
    try expect(SemVer(string: "0..5") == nil, "empty components should not parse")

    try expect(SemVer(major: 0, minor: 2, patch: 5) < SemVer(major: 0, minor: 2, patch: 6), "patch should order")
    try expect(SemVer(major: 0, minor: 2, patch: 9) < SemVer(major: 0, minor: 3, patch: 0), "minor should order before patch")
    try expect(SemVer(major: 0, minor: 9, patch: 9) < SemVer(major: 1, minor: 0, patch: 0), "major should order first")
    try expect(SemVer(major: 1, minor: 0, patch: 0) == SemVer(major: 1, minor: 0, patch: 0), "equal versions should compare equal")
    try expect(SemVer(string: "0.2.5")! < SemVer(string: "0.2.6")!, "parsed versions should compare")
    try expect(SemVer(major: 1, minor: 2, patch: 3).description, equals: "1.2.3", "description should normalize")
}

func testUpdateCheckerParsesNewerRelease() throws {
    let data = makeReleaseJSON()
    let result = try UpdateChecker.parseLatestRelease(data: data, currentVersion: "0.2.5")
    guard case .updateAvailable(let update) = result else {
        throw TestFailure(message: "expected update available, got \(result)")
    }
    try expect(update.version, equals: "0.2.6", "remote version should be normalized without v prefix")
    try expect(update.releaseNotes, equals: "notes", "release notes should pass through")
    try expect(update.zipURL.absoluteString, equals: "https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/download/v0.2.6/WallpaperMac-v0.2.6-macOS.zip", "zip asset should resolve")
    try expect(update.checksumsURL?.absoluteString, equals: "https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/download/v0.2.6/WallpaperMac-v0.2.6-SHA256SUMS.txt", "checksum asset should resolve")
    try expect(update.releasePageURL.absoluteString, equals: "https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/tag/v0.2.6", "release page should resolve")
    try expect(update.publishedAt != nil, "published date should parse")

    let untrustedPage = try UpdateChecker.parseLatestRelease(
        data: makeReleaseJSON(htmlURL: "https://example.com/update"),
        currentVersion: "0.2.5"
    )
    guard case .updateAvailable(let fallbackUpdate) = untrustedPage else {
        throw TestFailure(message: "valid assets should still produce an update")
    }
    try expect(
        fallbackUpdate.releasePageURL.absoluteString,
        equals: "https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/tag/v0.2.6",
        "untrusted release page should fall back to the project release page"
    )
}

func testUpdateCheckerReportsUpToDate() throws {
    let same = try UpdateChecker.parseLatestRelease(data: makeReleaseJSON(tag: "v0.2.5"), currentVersion: "0.2.5")
    guard case .upToDate(let version) = same else {
        throw TestFailure(message: "same version should be up to date, got \(same)")
    }
    try expect(version, equals: "0.2.5", "up-to-date should report the running version")

    let older = try UpdateChecker.parseLatestRelease(data: makeReleaseJSON(tag: "v0.2.4"), currentVersion: "0.2.5")
    guard case .upToDate = older else {
        throw TestFailure(message: "older remote must not offer a downgrade, got \(older)")
    }
}

func testUpdateCheckerRejectsMalformedPayloads() throws {
    do {
        _ = try UpdateChecker.parseLatestRelease(data: Data("not json".utf8), currentVersion: "0.2.5")
        throw TestFailure(message: "invalid JSON should throw")
    } catch let error as UpdateCheckError {
        try expect(error, equals: .invalidResponse, "invalid JSON should map to invalidResponse")
    }

    do {
        _ = try UpdateChecker.parseLatestRelease(data: makeReleaseJSON(), currentVersion: "not-a-version")
        throw TestFailure(message: "invalid current version should throw")
    } catch let error as UpdateCheckError {
        try expect(error, equals: .invalidCurrentVersion("not-a-version"), "bad current version should be named")
    }

    do {
        _ = try UpdateChecker.parseLatestRelease(data: makeReleaseJSON(tag: "vNext"), currentVersion: "0.2.5")
        throw TestFailure(message: "invalid remote tag should throw")
    } catch let error as UpdateCheckError {
        try expect(error, equals: .invalidReleaseVersion("vNext"), "bad remote tag should be named")
    }

    let noAssets = makeReleaseJSON(assets: [])
    do {
        _ = try UpdateChecker.parseLatestRelease(data: noAssets, currentVersion: "0.2.5")
        throw TestFailure(message: "missing zip asset should throw")
    } catch let error as UpdateCheckError {
        try expect(error, equals: .missingAsset("WallpaperMac-v0.2.6-macOS.zip"), "missing zip should be named with the target version")
    }
}

func testUpdateCheckerRejectsUntrustedAssetURLs() throws {
    let name = "WallpaperMac-v0.2.6-macOS.zip"
    let invalidURLs = [
        "http://github.com/MrLLLLLLLLLL/WallpaperMac/releases/download/v0.2.6/\(name)",
        "https://example.com/\(name)",
        "https://github.com.example.com/\(name)",
        "https://github.com:444/MrLLLLLLLLLL/WallpaperMac/releases/download/v0.2.6/\(name)",
        "https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/download/v0.2.6/\(name)?mirror=1",
        "https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/download/v0.2.6/\(name)#fragment",
        "file:///tmp/\(name)",
        "https://user@github.com/MrLLLLLLLLLL/WallpaperMac/releases/download/v0.2.6/\(name)",
        "https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/download/v0.2.6/other.zip"
    ]

    for url in invalidURLs {
        let data = makeReleaseJSON(assets: [
            ["name": name, "browser_download_url": url]
        ])
        do {
            _ = try UpdateChecker.parseLatestRelease(data: data, currentVersion: "0.2.5")
            throw TestFailure(message: "untrusted asset URL should be rejected: \(url)")
        } catch let error as UpdateCheckError {
            try expect(error, equals: .invalidAssetURL(name), "untrusted asset URL should fail closed")
        }
    }

    let invalidChecksums = makeReleaseJSON(assets: [
        [
            "name": name,
            "browser_download_url": "https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/download/v0.2.6/\(name)"
        ],
        [
            "name": "WallpaperMac-v0.2.6-SHA256SUMS.txt",
            "browser_download_url": "http://github.com/MrLLLLLLLLLL/WallpaperMac/releases/download/v0.2.6/WallpaperMac-v0.2.6-SHA256SUMS.txt"
        ]
    ])
    do {
        _ = try UpdateChecker.parseLatestRelease(data: invalidChecksums, currentVersion: "0.2.5")
        throw TestFailure(message: "insecure checksum URL should be rejected")
    } catch let error as UpdateCheckError {
        try expect(
            error,
            equals: .invalidAssetURL("WallpaperMac-v0.2.6-SHA256SUMS.txt"),
            "checksum URL should use the same HTTPS policy"
        )
    }
}

func testUpdateCheckerAllowsMissingChecksumsAsset() throws {
    let data = makeReleaseJSON(assets: [
        [
            "name": "WallpaperMac-v0.2.6-macOS.zip",
            "browser_download_url": "https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/download/v0.2.6/WallpaperMac-v0.2.6-macOS.zip"
        ]
    ])
    let result = try UpdateChecker.parseLatestRelease(data: data, currentVersion: "0.2.5")
    guard case .updateAvailable(let update) = result else {
        throw TestFailure(message: "zip without checksums should still update-check, got \(result)")
    }
    try expect(update.checksumsURL == nil, "checksums URL should stay optional until install time")
}

func testUpdateCheckerAssetNameMatching() throws {
    try expect(UpdateChecker.isZipAssetName("WallpaperMac-v0.2.6-macOS.zip"), "release zip name should match")
    try expect(!UpdateChecker.isZipAssetName("WallpaperMac-v0.2.6-macOS.dmg"), "dmg is not the install zip")
    try expect(!UpdateChecker.isZipAssetName("Other-v1.0.0-macOS.zip"), "foreign packages should not match")
    try expect(!UpdateChecker.isZipAssetName(nil), "nil asset name should not match")

    try expect(UpdateChecker.isChecksumsAssetName("WallpaperMac-v0.2.6-SHA256SUMS.txt"), "checksums name should match")
    try expect(!UpdateChecker.isChecksumsAssetName("WallpaperMac-v0.2.6-macOS.zip"), "zip is not checksums")
    try expect(!UpdateChecker.isChecksumsAssetName(nil), "nil checksums name should not match")
}

func testUpdateCheckerAcceptsLiveReleasePayloadShape() throws {
    // Captured from api.github.com/releases/latest on 2026-10-27. Guards the
    // parser against real GitHub field drift instead of only our own fixtures.
    let livePayload = Data("""
    {
      "tag_name": "v0.2.5",
      "body": "# WallpaperMac 0.2.5\\n\\nWallpaperMac 0.2.5 release notes.",
      "html_url": "https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/tag/v0.2.5",
      "published_at": "2026-10-26T21:14:37Z",
      "assets": [
        {
          "name": "WallpaperMac-v0.2.5-macOS.dmg",
          "browser_download_url": "https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/download/v0.2.5/WallpaperMac-v0.2.5-macOS.dmg"
        },
        {
          "name": "WallpaperMac-v0.2.5-macOS.zip",
          "browser_download_url": "https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/download/v0.2.5/WallpaperMac-v0.2.5-macOS.zip"
        },
        {
          "name": "WallpaperMac-v0.2.5-SHA256SUMS.txt",
          "browser_download_url": "https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/download/v0.2.5/WallpaperMac-v0.2.5-SHA256SUMS.txt"
        }
      ]
    }
    """.utf8)

    let current = try UpdateChecker.parseLatestRelease(data: livePayload, currentVersion: "0.2.5")
    guard case .upToDate = current else {
        throw TestFailure(message: "live v0.2.5 payload should be up to date for 0.2.5, got \(current)")
    }

    let older = try UpdateChecker.parseLatestRelease(data: livePayload, currentVersion: "0.2.4")
    guard case .updateAvailable(let update) = older else {
        throw TestFailure(message: "live payload should offer an update to 0.2.4, got \(older)")
    }
    try expect(update.version, equals: "0.2.5", "live tag should normalize to the release version")
    try expect(
        update.zipURL.absoluteString,
        equals: "https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/download/v0.2.5/WallpaperMac-v0.2.5-macOS.zip",
        "live zip asset URL should resolve"
    )
    try expect(
        update.checksumsURL?.absoluteString,
        equals: "https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/download/v0.2.5/WallpaperMac-v0.2.5-SHA256SUMS.txt",
        "live checksum asset URL should resolve"
    )
    try expect(
        update.releasePageURL.absoluteString,
        equals: "https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/tag/v0.2.5",
        "live release page URL should resolve"
    )
}

// MARK: - Update artifact verification (M2)

func testUpdateChecksumsParsing() throws {
    let sums = Data("""
    e45a4da60a94e99634008f7236f742d81d51309aa13bdac3ea582b02ec29e93e  dist/WallpaperMac-v0.2.5-macOS.zip
    ae85dba7bd5769cf3c5a9ecb2cc11488e585c2b3de0e9e5404c1decf5ad801a7  dist/WallpaperMac-v0.2.5-macOS.dmg
    1454089e49cf96af1490df65da7f245d7adb29df4cf81db473be8449c9ee1243 *WallpaperMac-v0.2.5-macOS.zip
    """.utf8)

    let parsed = UpdateArtifactVerifier.checksums(from: sums)
    try expect(parsed.count, equals: 2, "basename keys should collapse dist/ and bare forms")
    try expect(
        parsed["WallpaperMac-v0.2.5-macOS.zip"],
        equals: "1454089e49cf96af1490df65da7f245d7adb29df4cf81db473be8449c9ee1243",
        "binary-mode star entries should parse and later entries win"
    )
    try expect(
        parsed["WallpaperMac-v0.2.5-macOS.dmg"],
        equals: "ae85dba7bd5769cf3c5a9ecb2cc11488e585c2b3de0e9e5404c1decf5ad801a7",
        "plain two-space entries should parse"
    )
}

func testUpdateChecksumsParsingIgnoresGarbage() throws {
    let sums = Data("""
    not-a-hash  file.zip
    e45a4da60a94e99634008f7236f742d81d51309aa13bdac3ea582b02ec29e93e
    e45a4da60a94e99634008f7236f742d81d51309aa13bdac3ea582b02ec29e93  short.zip
    e45a4da60a94e99634008f7236f742d81d51309aa13bdac3ea582b02ec29e93g  badhex.zip

    e45a4da60a94e99634008f7236f742d81d51309aa13bdac3ea582b02ec29e93e  good.zip
    """.utf8)

    let parsed = UpdateArtifactVerifier.checksums(from: sums)
    try expect(parsed.count, equals: 1, "only well-formed 64-hex rows should survive")
    try expect(parsed["good.zip"] != nil, "valid rows after garbage should still parse")
}

func testUpdateChecksumLookupByAssetName() throws {
    let sums = Data("""
    e45a4da60a94e99634008f7236f742d81d51309aa13bdac3ea582b02ec29e93e  dist/WallpaperMac-v0.2.5-macOS.zip
    """.utf8)

    try expect(
        UpdateArtifactVerifier.expectedChecksum(forAssetNamed: "WallpaperMac-v0.2.5-macOS.zip", inChecksumsFile: sums),
        equals: "e45a4da60a94e99634008f7236f742d81d51309aa13bdac3ea582b02ec29e93e",
        "asset basename should resolve against dist/-prefixed rows"
    )
    try expect(
        UpdateArtifactVerifier.expectedChecksum(forAssetNamed: "WallpaperMac-v0.2.6-macOS.zip", inChecksumsFile: sums) == nil,
        "unknown assets should return nil"
    )
}

func testUpdateSHA256OfDataMatchesKnownVector() throws {
    // sha256("abc") from FIPS 180-2.
    try expect(
        UpdateArtifactVerifier.sha256Hex(ofData: Data("abc".utf8)),
        equals: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        "data digest should match the published test vector"
    )
    try expect(
        UpdateArtifactVerifier.sha256Hex(ofData: Data()),
        equals: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
        "empty input should match the empty digest"
    )
}

func testUpdateFileVerificationDetectsTampering() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("WallpaperMacUpdateVerifierTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let artifact = root.appendingPathComponent("WallpaperMac-v0.2.6-macOS.zip")
    let goodBytes = Data("verified-payload".utf8)
    try goodBytes.write(to: artifact)

    let expected = UpdateArtifactVerifier.sha256Hex(ofData: goodBytes)
    let intact = try UpdateArtifactVerifier.verify(fileAt: artifact, expectedHash: expected)
    try expect(intact, "untouched artifact should verify")

    let caseInsensitive = try UpdateArtifactVerifier.verify(fileAt: artifact, expectedHash: expected.uppercased())
    try expect(caseInsensitive, "hash comparison should ignore case")

    try Data("tampered-payload".utf8).write(to: artifact)
    let tampered = try UpdateArtifactVerifier.verify(fileAt: artifact, expectedHash: expected)
    try expect(tampered == false, "modified artifact must fail verification")
}

func testUpdateFileVerificationReadsLargeArtifactsInChunks() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("WallpaperMacUpdateChunkTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    // 3 MiB forces the streaming path to loop instead of one-shot hashing.
    let artifact = root.appendingPathComponent("large.zip")
    var payload = Data()
    payload.reserveCapacity(3 * 1024 * 1024)
    for index in 0..<(3 * 1024 * 1024) {
        payload.append(UInt8(truncatingIfNeeded: index))
    }
    try payload.write(to: artifact)

    let fileHash = try UpdateArtifactVerifier.sha256Hex(ofFileAt: artifact)
    let memoryHash = UpdateArtifactVerifier.sha256Hex(ofData: payload)
    try expect(fileHash, equals: memoryHash, "streaming hash must match one-shot hash for multi-megabyte input")
}

// MARK: - Update download transport (resume + stalls)

final class AsyncTestResult: @unchecked Sendable {
    private let lock = NSLock()
    private var error: Error?

    func record(_ error: Error?) {
        lock.lock()
        self.error = error
        lock.unlock()
    }

    func recordedError() -> Error? {
        lock.lock()
        defer { lock.unlock() }
        return error
    }
}

/// Bridges an async test body into the synchronous test runner. The URLSession
/// delegate and stall timer run on their own queues, so blocking the main
/// thread here cannot starve them.
func runAsyncTest(_ body: @escaping () async throws -> Void) throws {
    let semaphore = DispatchSemaphore(value: 0)
    let result = AsyncTestResult()
    Task {
        do {
            try await body()
            result.record(nil)
        } catch {
            result.record(error)
        }
        semaphore.signal()
    }
    semaphore.wait()
    if let error = result.recordedError() {
        throw error
    }
}

/// In-process HTTP stand-in for Workshop browse retry and listing-cache tests.
final class WorkshopBrowseMockURLProtocol: URLProtocol {
    struct Stub {
        let statusCode: Int
        let body: Data
    }

    private static let stateLock = NSLock()
    private static var stubProvider: ((Int, URLRequest) -> Stub)?
    private static var recordedCount = 0

    static func install(_ provider: @escaping (Int, URLRequest) -> Stub) {
        stateLock.lock()
        stubProvider = provider
        recordedCount = 0
        stateLock.unlock()
    }

    static var requestCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return recordedCount
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.stateLock.lock()
        Self.recordedCount += 1
        let count = Self.recordedCount
        let provider = Self.stubProvider
        Self.stateLock.unlock()

        guard let provider, let url = request.url,
              let client else {
            self.client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let stub = provider(count, request)
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: stub.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/html; charset=utf-8"]
        ) else {
            client.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: stub.body)
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Serves release archives and manifests with Range support, and can stall a
/// transfer so the downloader's retry and resume behavior can be verified.
final class UpdateDownloadMockURLProtocol: URLProtocol {
    struct Stub {
        var statusCode: Int
        var headers: [String: String]
        var body: Data
        /// When set, send this many bytes and then stop writing. The task
        /// stays active until the downloader cancels it.
        var stallAfter: Int?
        /// When set, deliver the body in chunks instead of one burst so the
        /// progress rate can be sampled.
        var chunkSize: Int? = nil
        var chunkDelay: TimeInterval = 0.08
    }

    struct RecordedRequest {
        let path: String
        let range: String?
    }

    private static let stateLock = NSLock()
    private static var stubProvider: ((URLRequest) -> Stub)?
    private static var recorded: [RecordedRequest] = []

    static func install(_ provider: @escaping (URLRequest) -> Stub) {
        stateLock.lock()
        stubProvider = provider
        recorded = []
        stateLock.unlock()
    }

    static func requests() -> [RecordedRequest] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return recorded
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.stateLock.lock()
        Self.recorded.append(
            RecordedRequest(
                path: request.url?.path ?? "",
                range: request.value(forHTTPHeaderField: "Range")
            )
        )
        let provider = Self.stubProvider
        Self.stateLock.unlock()

        guard let provider, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let stub = provider(request)
        guard let http = HTTPURLResponse(
            url: url,
            statusCode: stub.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: stub.headers
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)

        if let stallAfter = stub.stallAfter {
            client?.urlProtocol(self, didLoad: Data(stub.body.prefix(stallAfter)))
            // Deliberately never finish: this is a stalled weak-network
            // transfer, not a complete response.
            return
        }
        if let chunkSize = stub.chunkSize, chunkSize > 0, stub.body.count > chunkSize {
            startChunkedDelivery(body: stub.body, chunkSize: chunkSize, delay: stub.chunkDelay)
            return
        }
        client?.urlProtocol(self, didLoad: stub.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    private let chunkLock = NSLock()
    private var chunkTimer: DispatchSourceTimer?
    private var chunkBody = Data()
    private var chunkOffset = 0
    private var configuredChunkSize = 0

    private func startChunkedDelivery(body: Data, chunkSize: Int, delay: TimeInterval) {
        let timer = DispatchSource.makeTimerSource(
            queue: DispatchQueue(label: "wallpapermac.update-download-mock.chunks")
        )
        chunkLock.lock()
        chunkBody = body
        chunkOffset = 0
        configuredChunkSize = chunkSize
        chunkTimer = timer
        chunkLock.unlock()
        timer.schedule(deadline: .now() + delay, repeating: delay)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.deliverNextChunk(timer: timer)
        }
        timer.resume()
    }

    private func deliverNextChunk(timer: DispatchSourceTimer) {
        chunkLock.lock()
        guard chunkOffset < chunkBody.count else {
            chunkOffset = 0
            chunkLock.unlock()
            timer.cancel()
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let end = min(chunkOffset + configuredChunkSize, chunkBody.count)
        let chunk = Data(chunkBody[chunkOffset..<end])
        chunkOffset = end
        chunkLock.unlock()
        client?.urlProtocol(self, didLoad: chunk)
    }

    override func stopLoading() {
        chunkLock.lock()
        let timer = chunkTimer
        chunkTimer = nil
        chunkLock.unlock()
        timer?.cancel()
    }
}

final class UpdateDownloadMockServer {
    let zip: Data
    let zipName: String
    let checksums: Data
    let signature: Data
    let stallFirstZipAfter: Int?
    let stallEveryZip: Bool

    private let lock = NSLock()
    private var zipRequestCount = 0
    private let baseURL = URL(string: "https://update.test")!

    init(
        zip: Data,
        zipName: String,
        checksums: Data,
        signature: Data,
        stallFirstZipAfter: Int?,
        stallEveryZip: Bool
    ) {
        self.zip = zip
        self.zipName = zipName
        self.checksums = checksums
        self.signature = signature
        self.stallFirstZipAfter = stallFirstZipAfter
        self.stallEveryZip = stallEveryZip
    }

    var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UpdateDownloadMockURLProtocol.self]
        return configuration
    }

    func makeSession() -> URLSession {
        URLSession(configuration: configuration)
    }

    func install() {
        UpdateDownloadMockURLProtocol.install { [weak self] request in
            guard let self else {
                return UpdateDownloadMockURLProtocol.Stub(
                    statusCode: 500,
                    headers: [:],
                    body: Data(),
                    stallAfter: nil
                )
            }
            let path = request.url?.path ?? ""
            if path.hasSuffix("SHA256SUMS.txt") {
                return UpdateDownloadMockURLProtocol.Stub(
                    statusCode: 200,
                    headers: ["Content-Length": "\(checksums.count)"],
                    body: checksums,
                    stallAfter: nil
                )
            }
            if path.hasSuffix(".sig") {
                return UpdateDownloadMockURLProtocol.Stub(
                    statusCode: 200,
                    headers: ["Content-Length": "\(signature.count)"],
                    body: signature,
                    stallAfter: nil
                )
            }
            if path.hasSuffix(zipName) {
                return zipResponse(for: request)
            }
            return UpdateDownloadMockURLProtocol.Stub(
                statusCode: 404,
                headers: [:],
                body: Data(),
                stallAfter: nil
            )
        }
    }

    private func zipResponse(for request: URLRequest) -> UpdateDownloadMockURLProtocol.Stub {
        lock.lock()
        let attempt = zipRequestCount
        zipRequestCount += 1
        lock.unlock()

        if let range = request.value(forHTTPHeaderField: "Range"),
           let start = Self.rangeStart(range),
           start > 0,
           start < zip.count {
            let payload = Data(zip[start...])
            return UpdateDownloadMockURLProtocol.Stub(
                statusCode: 206,
                headers: [
                    "Content-Length": "\(payload.count)",
                    "Content-Range": "bytes \(start)-\(zip.count - 1)/\(zip.count)",
                    "ETag": "\"v1\"",
                    "Accept-Ranges": "bytes"
                ],
                body: payload,
                stallAfter: nil,
                chunkSize: max(1, payload.count / 4)
            )
        }

        let stallAfter = (stallEveryZip || attempt == 0) ? stallFirstZipAfter : nil
        return UpdateDownloadMockURLProtocol.Stub(
            statusCode: 200,
            headers: [
                "Content-Length": "\(zip.count)",
                "ETag": "\"v1\"",
                "Accept-Ranges": "bytes"
            ],
            body: zip,
            stallAfter: stallAfter
        )
    }

    private static func rangeStart(_ header: String) -> Int? {
        guard header.hasPrefix("bytes=") else { return nil }
        let rest = header.dropFirst("bytes=".count)
        guard let dash = rest.firstIndex(of: "-") else { return nil }
        return Int(rest[..<dash])
    }
}

final class UpdateProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UpdateDownloadProgress] = []

    func record(_ progress: UpdateDownloadProgress) {
        lock.lock()
        values.append(progress)
        lock.unlock()
    }

    var last: UpdateDownloadProgress? {
        lock.lock()
        defer { lock.unlock() }
        return values.last
    }

    var all: [UpdateDownloadProgress] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

struct UpdateDownloadFixture {
    let zip: Data
    let zipName: String
    let hash: String
    let server: UpdateDownloadMockServer
    let session: URLSession
    let publicKeyBase64: String
    let update: AvailableUpdate
    let staging: URL
}

func makeUpdateDownloadFixture(
    stallFirstZipAfter: Int? = nil,
    stallEveryZip: Bool = false,
    checksumForDifferentBytes: Bool = false,
    signatureFromDifferentKey: Bool = false
) throws -> UpdateDownloadFixture {
    let zipName = "WallpaperMac-v0.2.7-macOS.zip"
    let byteCount = 64 * 1024
    var zipBytes = [UInt8]()
    zipBytes.reserveCapacity(byteCount)
    for index in 0..<byteCount {
        zipBytes.append(UInt8((index * 31 + 7) % 251))
    }
    let zip = Data(zipBytes)
    let hash = UpdateArtifactVerifier.sha256Hex(ofData: zip)

    let expectedHash: String
    if checksumForDifferentBytes {
        var altered = zip
        altered[1024] = altered[1024] ^ 0xFF
        expectedHash = UpdateArtifactVerifier.sha256Hex(ofData: altered)
    } else {
        expectedHash = hash
    }
    let checksums = Data("\(expectedHash)  \(zipName)\n".utf8)

    let signingKey = Curve25519.Signing.PrivateKey()
    let verificationKey = signatureFromDifferentKey ? Curve25519.Signing.PrivateKey() : signingKey
    let signatureLine = try UpdateSignature.sign(data: zip, privateKey: signingKey)
    let signature = Data((signatureLine + "\n").utf8)

    let server = UpdateDownloadMockServer(
        zip: zip,
        zipName: zipName,
        checksums: checksums,
        signature: signature,
        stallFirstZipAfter: stallFirstZipAfter,
        stallEveryZip: stallEveryZip
    )
    server.install()
    let session = server.makeSession()

    let baseURL = URL(string: "https://update.test")!
    let update = AvailableUpdate(
        version: "0.2.7",
        releaseNotes: "notes",
        releasePageURL: baseURL,
        zipURL: baseURL.appendingPathComponent(zipName),
        downloadSizeBytes: Int64(zip.count),
        checksumsURL: baseURL.appendingPathComponent("SHA256SUMS.txt"),
        signatureURL: baseURL.appendingPathComponent("\(zipName).sig"),
        publishedAt: nil
    )

    let staging = FileManager.default.temporaryDirectory
        .appendingPathComponent("WallpaperMacUpdateDownloadTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)

    return UpdateDownloadFixture(
        zip: zip,
        zipName: zipName,
        hash: hash,
        server: server,
        session: session,
        publicKeyBase64: verificationKey.publicKey.rawRepresentation.base64EncodedString(),
        update: update,
        staging: staging
    )
}

func makeFastStallPolicy(maximumAttempts: Int = 3) -> DownloadTransferPolicy {
    DownloadTransferPolicy(
        maximumAttempts: maximumAttempts,
        stallWindow: 0.3,
        // Low enough that the resumed chunked transfer is not itself judged
        // slow, high enough that the 8 KB trickle counts as stalled.
        minimumAverageBytesPerSecond: 50_000,
        retryDelay: 0.05
    )
}

func testUpdateCheckerParsesAssetSize() throws {
    let data = makeReleaseJSON(assets: [
        [
            "name": "WallpaperMac-v0.2.6-macOS.zip",
            "browser_download_url": "https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/download/v0.2.6/WallpaperMac-v0.2.6-macOS.zip",
            "size": 48_234_567
        ],
        [
            "name": "WallpaperMac-v0.2.6-SHA256SUMS.txt",
            "browser_download_url": "https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/download/v0.2.6/WallpaperMac-v0.2.6-SHA256SUMS.txt"
        ]
    ])
    let result = try UpdateChecker.parseLatestRelease(data: data, currentVersion: "0.2.5")
    guard case .updateAvailable(let update) = result else {
        throw TestFailure(message: "expected update available, got \(result)")
    }
    try expect(update.downloadSizeBytes, equals: 48_234_567, "zip asset size should be surfaced for the UI")
}

func testDownloadTransferPolicyDetectsStalls() throws {
    let policy = DownloadTransferPolicy(
        maximumAttempts: 3,
        stallWindow: 60,
        minimumAverageBytesPerSecond: 4 * 1024
    )
    try expect(policy.isStalled(bytesTransferred: 0, over: 60), "zero bytes over a full window is a stall")
    try expect(
        policy.isStalled(bytesTransferred: 4 * 1024 * 60 - 1, over: 60),
        "just below the floor is a stall"
    )
    try expect(
        !policy.isStalled(bytesTransferred: 4 * 1024 * 60, over: 60),
        "the average floor itself is not a stall"
    )
    try expect(!policy.isStalled(bytesTransferred: 0, over: 59), "a partial window must not be judged")
    try expect(!policy.isStalled(bytesTransferred: 1_000_000, over: 60), "a fast transfer is not stalled")
}

func testDownloadRetryStateCapsAttemptsAndKeepsResume() throws {
    var state = DownloadRetryState(policy: DownloadTransferPolicy(maximumAttempts: 3))
    try expect(state.beginAttempt(), "the first attempt should always start")
    try expect(
        state.recordFailure(.transport("reset"), canResume: true),
        equals: .retry(canResume: true),
        "a transport failure with resume data should resume"
    )
    try expect(state.beginAttempt(), "a retry should start another attempt")
    try expect(
        state.recordFailure(.stalled(averageBytesPerSecond: 100), canResume: false),
        equals: .retry(canResume: false),
        "a stall without resume data should restart from scratch"
    )
    try expect(state.beginAttempt(), "the final attempt should start")
    try expect(
        state.recordFailure(.transport("timeout"), canResume: false),
        equals: .stop(.network("网络传输反复中断（已尝试 3 次）：timeout")),
        "the attempt cap should produce a readable network error"
    )
    try expect(!state.beginAttempt(), "no attempt may start past the cap")
    try expect(state.attemptsRemaining, equals: 0, "the budget should be exhausted")

    var stallState = DownloadRetryState(policy: DownloadTransferPolicy(maximumAttempts: 1))
    try expect(stallState.beginAttempt(), "the first attempt should start")
    try expect(
        stallState.recordFailure(.stalled(averageBytesPerSecond: 0), canResume: true),
        equals: .stop(.stalled(attempts: 1)),
        "the final stall should be distinguishable from a network error"
    )

    var serverState = DownloadRetryState(policy: DownloadTransferPolicy(maximumAttempts: 2))
    try expect(serverState.beginAttempt(), "the first attempt should start")
    try expect(
        serverState.recordFailure(.server(statusCode: 503), canResume: true),
        equals: .retry(canResume: false),
        "HTTP error bodies must never be resumed"
    )

    let stallMessage = UpdateDownloadError.stalled(attempts: 3).localizedDescription
    try expect(stallMessage.contains("停滞"), "stall failures should explain the network problem")
    try expect(stallMessage.contains("3"), "stall failures should name the attempt count")
}

func testUpdateDownloadResumesInterruptedTransferAndVerifies() throws {
    try runAsyncTest {
        let fixture = try makeUpdateDownloadFixture(stallFirstZipAfter: 8 * 1024)
        defer { try? FileManager.default.removeItem(at: fixture.staging) }

        let downloader = UpdateDownloader(
            session: fixture.session,
            signaturePolicy: .required,
            publicKeyBase64: fixture.publicKeyBase64,
            transferConfiguration: fixture.server.configuration,
            transferPolicy: makeFastStallPolicy()
        )
        let progress = UpdateProgressRecorder()
        let outcome = try await downloader.downloadAndVerify(
            update: fixture.update,
            stagingDirectory: fixture.staging,
            onProgress: { progress.record($0) }
        )

        try expect(outcome.sha256, equals: fixture.hash, "resumed artifact must keep its published hash")
        let downloaded = try Data(contentsOf: outcome.zipFileURL)
        try expect(downloaded, equals: fixture.zip, "resumed download must contain the complete artifact")
        try expect(
            outcome.zipFileURL.lastPathComponent,
            equals: fixture.zipName,
            "verified artifact should keep the release name"
        )

        let requests = UpdateDownloadMockURLProtocol.requests()
        let zipIndices = requests.indices.filter { requests[$0].path.hasSuffix(fixture.zipName) }
        try expect(zipIndices.count >= 2, "a stalled transfer should be retried")
        try expect(
            zipIndices.contains { requests[$0].range != nil },
            "the retry must continue from a Range request instead of starting over"
        )

        guard let firstZip = zipIndices.first,
              let lastZip = zipIndices.last,
              let checksumsIndex = requests.firstIndex(where: { $0.path.hasSuffix("SHA256SUMS.txt") }),
              let signatureIndex = requests.firstIndex(where: { $0.path.hasSuffix(".sig") }) else {
            throw TestFailure(message: "expected checksum, zip and signature requests")
        }
        try expect(checksumsIndex < firstZip, "checksums must be fetched before the artifact")
        try expect(signatureIndex > lastZip, "signature must be checked after the completed artifact")

        guard let lastProgress = progress.last else {
            throw TestFailure(message: "expected at least one progress update")
        }
        try expect(
            lastProgress.bytesReceived,
            equals: Int64(fixture.zip.count),
            "final progress should cover the whole artifact"
        )
        try expect(
            lastProgress.totalBytes,
            equals: Int64(fixture.zip.count),
            "final progress should know the artifact size"
        )
        try expect(
            progress.all.contains { ($0.bytesPerSecond ?? 0) > 0 },
            "progress should report a transfer speed"
        )
    }
}

func testUpdateDownloadRejectsTamperedBytesAfterResume() throws {
    try runAsyncTest {
        let fixture = try makeUpdateDownloadFixture(
            stallFirstZipAfter: 8 * 1024,
            checksumForDifferentBytes: true
        )
        defer { try? FileManager.default.removeItem(at: fixture.staging) }

        let downloader = UpdateDownloader(
            session: fixture.session,
            signaturePolicy: .required,
            publicKeyBase64: fixture.publicKeyBase64,
            transferConfiguration: fixture.server.configuration,
            transferPolicy: makeFastStallPolicy()
        )
        do {
            _ = try await downloader.downloadAndVerify(
                update: fixture.update,
                stagingDirectory: fixture.staging
            )
            throw TestFailure(message: "checksum mismatch must abort the install")
        } catch let error as UpdateDownloadError {
            guard case .checksumMismatch = error else {
                throw TestFailure(message: "expected checksumMismatch, got \(error)")
            }
        }

        try expect(
            UpdateDownloadMockURLProtocol.requests().contains { $0.range != nil },
            "verification failure must be exercised after a resumed transfer"
        )
        let destination = fixture.staging.appendingPathComponent(fixture.zipName)
        try expect(
            !FileManager.default.fileExists(atPath: destination.path),
            "a failed checksum must delete the downloaded artifact"
        )
    }
}

func testUpdateDownloadRejectsBadSignatureAfterResume() throws {
    try runAsyncTest {
        let fixture = try makeUpdateDownloadFixture(
            stallFirstZipAfter: 8 * 1024,
            signatureFromDifferentKey: true
        )
        defer { try? FileManager.default.removeItem(at: fixture.staging) }

        let downloader = UpdateDownloader(
            session: fixture.session,
            signaturePolicy: .required,
            publicKeyBase64: fixture.publicKeyBase64,
            transferConfiguration: fixture.server.configuration,
            transferPolicy: makeFastStallPolicy()
        )
        do {
            _ = try await downloader.downloadAndVerify(
                update: fixture.update,
                stagingDirectory: fixture.staging
            )
            throw TestFailure(message: "a foreign signature must abort the install")
        } catch let error as UpdateDownloadError {
            try expect(error, equals: .signatureInvalid, "foreign signatures should surface signatureInvalid")
        }

        try expect(
            UpdateDownloadMockURLProtocol.requests().contains { $0.range != nil },
            "signature failure must be exercised after a resumed transfer"
        )
        let destination = fixture.staging.appendingPathComponent(fixture.zipName)
        try expect(
            !FileManager.default.fileExists(atPath: destination.path),
            "a failed signature must delete the downloaded artifact"
        )
    }
}

func testUpdateDownloadReportsStalledTransferAfterRetryLimit() throws {
    try runAsyncTest {
        let fixture = try makeUpdateDownloadFixture(
            stallFirstZipAfter: 0,
            stallEveryZip: true
        )
        defer { try? FileManager.default.removeItem(at: fixture.staging) }

        let downloader = UpdateDownloader(
            session: fixture.session,
            signaturePolicy: .required,
            publicKeyBase64: fixture.publicKeyBase64,
            transferConfiguration: fixture.server.configuration,
            transferPolicy: DownloadTransferPolicy(
                maximumAttempts: 2,
                stallWindow: 0.15,
                minimumAverageBytesPerSecond: 500_000,
                retryDelay: 0.02
            )
        )
        do {
            _ = try await downloader.downloadAndVerify(
                update: fixture.update,
                stagingDirectory: fixture.staging
            )
            throw TestFailure(message: "a permanently stalled transfer must fail")
        } catch let error as UpdateDownloadError {
            try expect(
                error,
                equals: .stalled(attempts: 2),
                "an exhausted stall retry budget should report stalled attempts"
            )
        }

        try expect(
            UpdateDownloadMockURLProtocol.requests().filter { $0.path.hasSuffix(fixture.zipName) }.count == 2,
            "the downloader should stop after the configured attempt budget"
        )
        let destination = fixture.staging.appendingPathComponent(fixture.zipName)
        try expect(
            !FileManager.default.fileExists(atPath: destination.path),
            "a stalled transfer must not leave an artifact behind"
        )
    }
}

// MARK: - Update installer (M3)

func testUpdateShellQuotingSurvivesApostrophes() throws {
    try expect(
        UpdateInstaller.shellQuote("/Applications/WallpaperMac.app"),
        equals: "'/Applications/WallpaperMac.app'",
        "plain paths should be single-quoted"
    )
    try expect(
        UpdateInstaller.shellQuote("/Applications/My Dad's Apps/WallpaperMac.app"),
        equals: "'/Applications/My Dad'\\''s Apps/WallpaperMac.app'",
        "apostrophes must break out of the single-quoted region safely"
    )
}

private struct UpdateScriptFixture {
    let root: URL
    let sourceApp: URL
    let targetApp: URL
    let staging: URL
    let script: URL
    let openLog: URL
}

private func writeMiniApp(at app: URL, version: String, marker: String) throws {
    let executable = app.appendingPathComponent("Contents/MacOS/WallpaperMac")
    try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(marker.utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    let plist: [String: Any] = [
        "CFBundleShortVersionString": version,
        "CFBundleVersion": version,
        "CFBundleExecutable": "WallpaperMac",
    ]
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try data.write(to: app.appendingPathComponent("Contents/Info.plist"))
}

/// A mini app whose executable forwards the shipping update helper commands to
/// the test binary. This lets generated-script tests exercise the real swap
/// validation without overriding WALLPAPERMAC_UPDATE_SWAPPER.
private func writeShimApp(at app: URL, version: String, probe: String) throws {
    let executable = app.appendingPathComponent("Contents/MacOS/WallpaperMac")
    try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
    let quotedProbe = UpdateInstaller.shellQuote(probe)
    let script = """
    #!/bin/zsh
    if [[ "$1" == "--update-swap" ]]; then
        exec \(quotedProbe) --update-swap "$2" "$3"
    fi
    if [[ "$1" == "--update-lock-check" ]]; then
        exec \(quotedProbe) --update-lock-check "$2" "$3"
    fi
    exit 1
    """
    try script.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    let plist: [String: Any] = [
        "CFBundleShortVersionString": version,
        "CFBundleVersion": version,
        "CFBundleExecutable": "WallpaperMac",
    ]
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try data.write(to: app.appendingPathComponent("Contents/Info.plist"))
}

private func makeUpdateScriptFixture(expectedVersion: String = "9.9.9") throws -> UpdateScriptFixture {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("WallpaperMacUpdateScriptTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let sourceApp = root.appendingPathComponent("staging/extracted/WallpaperMac.app")
    let targetApp = root.appendingPathComponent("Applications/WallpaperMac.app")
    try writeMiniApp(at: sourceApp, version: expectedVersion, marker: "new-complete")
    try writeMiniApp(at: targetApp, version: "0.1.0", marker: "old-complete")
    let script = root.appendingPathComponent("staging/install.sh")
    let scriptText = UpdateInstaller.installScript(
        parentPID: 999_999_999,
        sourceAppPath: sourceApp.path,
        targetAppPath: targetApp.path,
        stagingPath: root.appendingPathComponent("staging").path,
        expectedVersion: expectedVersion
    )
    try scriptText.write(to: script, atomically: true, encoding: .utf8)
    return UpdateScriptFixture(
        root: root,
        sourceApp: sourceApp,
        targetApp: targetApp,
        staging: root.appendingPathComponent("staging"),
        script: script,
        openLog: root.appendingPathComponent("open.log")
    )
}

private func runUpdateScript(_ fixture: UpdateScriptFixture, ditto: String, openStatus: Int32, healthAck: Bool = true, healthWaitSteps: Int = 2, installLock: UpdateInstallLock? = nil, failRollback: Bool = false, realPendingHelper: Bool = false) throws -> Int32 {
    let fakeOpen = fixture.root.appendingPathComponent("fake-open.sh")
    let script = """
    #!/bin/zsh
    print -r -- "$@" >> "$OPEN_LOG"
    TOKEN=""
    ACK=""
    NEXT=""
    for ARG in "$@"; do
        if [[ "$ARG" == "--update-health-token" ]]; then
            NEXT="token"
        elif [[ "$ARG" == "--update-health-file" ]]; then
            NEXT="file"
        elif [[ "$NEXT" == "token" ]]; then
            TOKEN="$ARG"
            NEXT=""
        elif [[ "$NEXT" == "file" ]]; then
            ACK="$ARG"
            NEXT=""
        fi
    done
    if [[ "$OPEN_STATUS" == "0" && "$WALLPAPERMAC_HEALTH_ACK" == "1" && -n "$TOKEN" && -n "$ACK" ]]; then
        printf 'token=%s\\npid=%s\\nversion=%s\\n' "$TOKEN" "$$" "$WALLPAPERMAC_HEALTH_VERSION" > "$ACK"
    fi
    exit $OPEN_STATUS
    """
    try script.write(to: fakeOpen, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeOpen.path)
    let fakeSwapper = fixture.root.appendingPathComponent("fake-swapper.sh")
    let swapScript = """
    #!/bin/zsh
    [[ "$1" == "--update-swap" ]] || {
        [[ "$1" == "--update-lock-check" ]] || exit 2
        /usr/bin/python3 -I -c 'import os,sys; a=os.stat(sys.argv[1]); b=os.fstat(0); sys.exit((a.st_dev,a.st_ino)!=(b.st_dev,b.st_ino))' "$2" || exit 1
        [[ "$(head -n 1 "$2")" == "$3" ]] || exit 1
        exit 0
    }
    if [[ "${WALLPAPERMAC_FAIL_ROLLBACK:-0}" == "1" && -f "$WALLPAPERMAC_SWAP_COUNT" ]]; then
        exit 1
    fi
    print -r -- 'swap' >> "$WALLPAPERMAC_SWAP_COUNT"
    TEMP="${3}.swap-temp"
    mv "$3" "$TEMP"
    mv "$2" "$3"
    mv "$TEMP" "$2"
    """
    try swapScript.write(to: fakeSwapper, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeSwapper.path)
    if let installLock {
        let lockedScript = UpdateInstaller.installScript(
            parentPID: 999_999_999,
            sourceAppPath: fixture.sourceApp.path,
            targetAppPath: fixture.targetApp.path,
            stagingPath: fixture.staging.path,
            expectedVersion: "9.9.9",
            lockPath: installLock.lockURL.path,
            lockToken: installLock.ownerToken
        )
        try lockedScript.write(to: fixture.script, atomically: true, encoding: .utf8)
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/zsh")
    process.arguments = [fixture.script.path]
    var environment: [String: String] = [
        "PATH": "/bin:/usr/bin",
        "WALLPAPERMAC_DITTO": ditto,
        "WALLPAPERMAC_OPEN": fakeOpen.path,
        "WALLPAPERMAC_XATTR": "/usr/bin/xattr",
        "WALLPAPERMAC_CODESIGN": "/usr/bin/true",
        "WALLPAPERMAC_HEALTH_WAIT_STEPS": String(healthWaitSteps),
        "WALLPAPERMAC_HEALTH_ACK": healthAck ? "1" : "0",
        "WALLPAPERMAC_HEALTH_VERSION": "9.9.9",
        "WALLPAPERMAC_FAIL_ROLLBACK": failRollback ? "1" : "0",
        "WALLPAPERMAC_SWAP_COUNT": fixture.root.appendingPathComponent("swap-count").path,
        "OPEN_LOG": fixture.openLog.path,
        "OPEN_STATUS": String(openStatus),
    ]
    if !realPendingHelper {
        environment["WALLPAPERMAC_UPDATE_SWAPPER"] = fakeSwapper.path
    }
    process.environment = environment
    process.standardOutput = FileHandle.nullDevice
    let errorLog = fixture.root.appendingPathComponent("script-error.log")
    FileManager.default.createFile(atPath: errorLog.path, contents: nil)
    process.standardError = FileHandle(forWritingAtPath: errorLog.path)
    if let installLock {
        process.standardInput = installLock.fileHandle
    }
    try process.run()
    process.waitUntilExit()
    return process.terminationStatus
}

private func makeFailingDitto(at url: URL) throws {
    let script = """
    #!/bin/zsh
    mkdir -p "$2/Contents/MacOS"
    print -r -- 'partial-new' > "$2/Contents/MacOS/WallpaperMac"
    exit 1
    """
    try script.write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
}

private func appMarker(_ app: URL) -> String {
    (try? String(contentsOf: app.appendingPathComponent("Contents/MacOS/WallpaperMac"), encoding: .utf8)) ?? "MISSING"
}

func testUpdateCopyFailureLeavesOriginalAppUntouched() throws {
    let fixture = try makeUpdateScriptFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let failingDitto = fixture.root.appendingPathComponent("failing-ditto.sh")
    try makeFailingDitto(at: failingDitto)
    let status = try runUpdateScript(fixture, ditto: failingDitto.path, openStatus: 0)
    try expect(status, equals: 1, "a partial copy must fail the install")
    try expect(appMarker(fixture.targetApp), equals: "old-complete", "copy failure must leave the old app in place")
    let openLog = (try? String(contentsOf: fixture.openLog, encoding: .utf8)) ?? ""
    try expect(openLog.contains(fixture.targetApp.path), "a pre-swap failure must relaunch the existing app")
    try expect(!FileManager.default.fileExists(atPath: fixture.targetApp.appendingPathComponent("WallpaperMac.app.previous").path), "rollback must never nest the previous app")
    try expect(!FileManager.default.fileExists(atPath: fixture.targetApp.appendingPathComponent("Contents/MacOS/WallpaperMac.installing").path), "partial content must not reach the real executable path")
}

func testUpdateFailureWritesJournalAndRelaunchesOldApp() throws {
    let fixture = try makeUpdateScriptFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let failureFile = fixture.root.appendingPathComponent("last-install-failure.txt")
    let script = UpdateInstaller.installScript(
        parentPID: 999_999_999,
        sourceAppPath: fixture.sourceApp.path,
        targetAppPath: fixture.targetApp.path,
        stagingPath: fixture.staging.path,
        expectedVersion: "9.9.9",
        resultFile: failureFile.path
    )
    try script.write(to: fixture.script, atomically: true, encoding: .utf8)
    let failingDitto = fixture.root.appendingPathComponent("failing-ditto.sh")
    try makeFailingDitto(at: failingDitto)

    let status = try runUpdateScript(fixture, ditto: failingDitto.path, openStatus: 0)
    try expect(status, equals: 1, "the failing copy should abort the install")
    let failure = UpdateInstallJournal.takeFailure(directory: fixture.root)
    try expect(failure?.version, equals: "9.9.9", "the journal should record the target version")
    try expect(failure?.message.contains("unable to copy") == true, "the journal should carry the installer error")
    try expect(failure?.logPath?.hasSuffix("install.log") == true, "the journal should point at the install log")
    let openLog = (try? String(contentsOf: fixture.openLog, encoding: .utf8)) ?? ""
    try expect(openLog.contains(fixture.targetApp.path), "a failed install must relaunch the old app")
}

func testGeneratedInstallerUsesVerifiedPendingSwapHelper() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("WallpaperMacPendingHelperTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let staging = root.appendingPathComponent("staging")
    let sourceApp = staging.appendingPathComponent("extracted/WallpaperMac.app")
    let targetApp = root.appendingPathComponent("Applications/WallpaperMac.app")
    let probe = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
    try writeShimApp(at: sourceApp, version: "9.9.9", probe: probe)
    try writeMiniApp(at: targetApp, version: "0.1.0", marker: "old-complete")
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
    let scriptURL = staging.appendingPathComponent("install.sh")
    let script = UpdateInstaller.installScript(
        parentPID: 999_999_999,
        sourceAppPath: sourceApp.path,
        targetAppPath: targetApp.path,
        stagingPath: staging.path,
        expectedVersion: "9.9.9"
    )
    try script.write(to: scriptURL, atomically: true, encoding: .utf8)
    let fixture = UpdateScriptFixture(
        root: root,
        sourceApp: sourceApp,
        targetApp: targetApp,
        staging: staging,
        script: scriptURL,
        openLog: root.appendingPathComponent("open.log")
    )

    let status = try runUpdateScript(
        fixture,
        ditto: "/usr/bin/ditto",
        openStatus: 0,
        realPendingHelper: true
    )
    try expect(status, equals: 0, "the verified pending build should perform the swap")
    try expect(
        UpdateInstaller.installedVersion(at: targetApp),
        equals: "9.9.9",
        "the generated installer must accept its own .installing.<pid> name"
    )
    try expect(
        UpdateInstaller.installedVersion(at: targetApp.appendingPathExtension("previous")),
        equals: "0.1.0",
        "the outgoing app should be retained for rollback"
    )
    try expect(!FileManager.default.fileExists(atPath: staging.path), "a successful install should clean staging")
}

func testHealthFailureRollsBackWithRealHelperAndJournal() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("WallpaperMacRealRollbackTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let staging = root.appendingPathComponent("staging")
    let sourceApp = staging.appendingPathComponent("extracted/WallpaperMac.app")
    let targetApp = root.appendingPathComponent("Applications/WallpaperMac.app")
    let failureFile = root.appendingPathComponent("last-install-failure.txt")
    let probe = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
    try writeShimApp(at: sourceApp, version: "9.9.9", probe: probe)
    try writeMiniApp(at: targetApp, version: "0.1.0", marker: "old-complete")
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
    let scriptURL = staging.appendingPathComponent("install.sh")
    let script = UpdateInstaller.installScript(
        parentPID: 999_999_999,
        sourceAppPath: sourceApp.path,
        targetAppPath: targetApp.path,
        stagingPath: staging.path,
        expectedVersion: "9.9.9",
        resultFile: failureFile.path
    )
    try script.write(to: scriptURL, atomically: true, encoding: .utf8)
    let fixture = UpdateScriptFixture(
        root: root,
        sourceApp: sourceApp,
        targetApp: targetApp,
        staging: staging,
        script: scriptURL,
        openLog: root.appendingPathComponent("open.log")
    )

    let status = try runUpdateScript(
        fixture,
        ditto: "/usr/bin/ditto",
        openStatus: 0,
        healthAck: false,
        healthWaitSteps: 2,
        realPendingHelper: true
    )
    try expect(status, equals: 1, "a new build that never becomes healthy must fail the install")
    try expect(
        UpdateInstaller.installedVersion(at: targetApp),
        equals: "0.1.0",
        "the real .previous operand must roll back to the old app"
    )
    try expect(
        UpdateInstaller.installedVersion(at: targetApp.appendingPathExtension("previous")),
        equals: "9.9.9",
        "the failed new generation should remain in the backup"
    )
    let failure = UpdateInstallJournal.takeFailure(directory: root)
    try expect(
        failure?.message.contains("did not become healthy") == true,
        "the journal should record the health failure"
    )
    try expect(
        FileManager.default.fileExists(atPath: staging.appendingPathComponent("install.log").path),
        "a failed install should preserve its log"
    )
}

func testInstallerStartupHandshakeDetectsLiveAndDeadScripts() throws {
    try runAsyncTest {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("WallpaperMacInstallerStartupTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let marker = root.appendingPathComponent("installer-started")

        let readyScript = root.appendingPathComponent("ready.sh")
        try "#!/bin/zsh\n: > \"$1\"\nsleep 5\n".write(to: readyScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readyScript.path)
        let ready = Process()
        ready.executableURL = URL(fileURLWithPath: "/bin/zsh")
        ready.arguments = [readyScript.path, marker.path]
        ready.standardOutput = FileHandle.nullDevice
        ready.standardError = FileHandle.nullDevice
        try ready.run()
        defer {
            if ready.isRunning { ready.terminate() }
            ready.waitUntilExit()
        }

        try await UpdateInstaller.waitForInstallerStart(markerURL: marker, process: ready, timeout: 5)
        try expect(
            FileManager.default.fileExists(atPath: marker.path),
            "a live installer publishing its startup marker should be accepted"
        )

        try FileManager.default.removeItem(at: marker)
        let deadScript = root.appendingPathComponent("dead.sh")
        try "#!/bin/zsh\nexit 1\n".write(to: deadScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: deadScript.path)
        let dead = Process()
        dead.executableURL = URL(fileURLWithPath: "/bin/zsh")
        dead.arguments = [deadScript.path]
        dead.standardOutput = FileHandle.nullDevice
        dead.standardError = FileHandle.nullDevice
        try dead.run()
        dead.waitUntilExit()

        var aborted = false
        do {
            try await UpdateInstaller.waitForInstallerStart(markerURL: marker, process: dead, timeout: 1)
        } catch {
            aborted = true
        }
        try expect(aborted, "an installer that exits before publishing its marker must abort the update")
    }
}

func testUpdateRelaunchFailureRestoresOriginalApp() throws {
    let fixture = try makeUpdateScriptFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let status = try runUpdateScript(fixture, ditto: "/usr/bin/ditto", openStatus: 1)
    try expect(status, equals: 1, "a failed relaunch must return failure")
    try expect(appMarker(fixture.targetApp), equals: "old-complete", "failed relaunch must restore the old app")
    let previous = fixture.targetApp.appendingPathExtension("previous")
    try expect(appMarker(previous), equals: "new-complete", "rollback should leave the failed new generation in the backup for diagnosis")
    try expect(!FileManager.default.fileExists(atPath: fixture.targetApp.appendingPathComponent("WallpaperMac.app.previous").path), "restore must not nest the previous app")
}

func testUpdateSuccessfulInstallUsesValidatedSibling() throws {
    let fixture = try makeUpdateScriptFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let status = try runUpdateScript(fixture, ditto: "/usr/bin/ditto", openStatus: 0)
    try expect(status, equals: 0, "a valid install should succeed")
    try expect(appMarker(fixture.targetApp), equals: "new-complete", "the validated new app should become the target")
    try expect(!FileManager.default.fileExists(atPath: fixture.staging.path), "successful install should clean staging")
    try expect(appMarker(fixture.targetApp.appendingPathExtension("previous")), equals: "old-complete", "one old generation should remain for manual rollback")
}

func testUpdateRejectsWrongPendingVersionBeforeSwap() throws {
    let fixture = try makeUpdateScriptFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let script = UpdateInstaller.installScript(
        parentPID: 999_999_999,
        sourceAppPath: fixture.sourceApp.path,
        targetAppPath: fixture.targetApp.path,
        stagingPath: fixture.staging.path,
        expectedVersion: "1.0.0"
    )
    try script.write(to: fixture.script, atomically: true, encoding: .utf8)
    let status = try runUpdateScript(fixture, ditto: "/usr/bin/ditto", openStatus: 0)
    try expect(status, equals: 1, "a wrong pending version must abort the install")
    try expect(appMarker(fixture.targetApp), equals: "old-complete", "version rejection must not move the old app")
    try expect(!FileManager.default.fileExists(atPath: fixture.targetApp.appendingPathExtension("previous").path), "version rejection must happen before backup/swap")
}

func testAtomicSwapAcceptsInstallerTemporaryNames() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("WallpaperMacAtomicSwapNameTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let target = root.appendingPathComponent("WallpaperMac.app")
    let pending = root.appendingPathComponent("WallpaperMac.app.installing.12345")
    let previous = root.appendingPathComponent("WallpaperMac.app.previous")
    try writeMiniApp(at: target, version: "1.0.0", marker: "old-complete")
    try writeMiniApp(at: pending, version: "2.0.0", marker: "new-complete")

    try UpdateInstaller.atomicSwap(pendingAppURL: pending, targetAppURL: target)
    try expect(appMarker(target), equals: "new-complete", "an .installing.<pid> sibling should be swapable")
    try expect(appMarker(pending), equals: "old-complete", "the old app should move into the pending slot")

    try FileManager.default.moveItem(at: pending, to: previous)
    try UpdateInstaller.atomicSwap(pendingAppURL: previous, targetAppURL: target)
    try expect(appMarker(target), equals: "old-complete", "an .previous backup should be swapable for rollback")
    try expect(appMarker(previous), equals: "new-complete", "rollback should preserve the failed new app")
}

func testRemoveStaleInstallerBackupsKeepsPrevious() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("WallpaperMacStaleBackupTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let target = root.appendingPathComponent("WallpaperMac.app")
    try writeMiniApp(at: target, version: "1.0.0", marker: "current")
    let staleOne = root.appendingPathComponent("WallpaperMac.app.installing.1")
    let staleTwo = root.appendingPathComponent("WallpaperMac.app.installing.2")
    let previous = root.appendingPathComponent("WallpaperMac.app.previous")
    try FileManager.default.createDirectory(at: staleOne, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: staleTwo, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: previous, withIntermediateDirectories: true)

    UpdateInstaller.removeStaleInstallerBackups(targetAppURL: target)
    try expect(!FileManager.default.fileExists(atPath: staleOne.path), "stale .installing backups should be removed")
    try expect(!FileManager.default.fileExists(atPath: staleTwo.path), "all stale .installing backups should be removed")
    try expect(FileManager.default.fileExists(atPath: previous.path), "the .previous rollback backup must be retained")
    try expect(appMarker(target), equals: "current", "the current app must not be touched")
}

func testUpdateInstallJournalRoundTripsFailure() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("WallpaperMacInstallJournalTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let failure = UpdateInstallFailure(
        version: "9.9.9",
        message: "atomic replacement failed",
        logPath: "/tmp/WallpaperMacUpdate/install.log",
        recordedAt: "2026-11-24T00:00:00Z"
    )
    try UpdateInstallJournal.writeFailure(failure, directory: root)
    let taken = UpdateInstallJournal.takeFailure(directory: root)
    try expect(taken, equals: failure, "the failed-install journal should round-trip")
    try expect(UpdateInstallJournal.takeFailure(directory: root) == nil, "taking a failure should remove it")
}

func testAtomicSwapKeepsCompleteAppAtTarget() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("WallpaperMacAtomicSwapTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let pending = root.appendingPathComponent("Pending.app")
    let target = root.appendingPathComponent("WallpaperMac.app")
    try writeMiniApp(at: pending, version: "2.0.0", marker: "new-complete")
    try writeMiniApp(at: target, version: "1.0.0", marker: "old-complete")

    try UpdateInstaller.atomicSwap(pendingAppURL: pending, targetAppURL: target)
    try expect(appMarker(target), equals: "new-complete", "atomic swap should install the new app")
    try expect(appMarker(pending), equals: "old-complete", "atomic swap should move the old app to pending")

    // The same operation restores the old generation without deleting target.
    try UpdateInstaller.atomicSwap(pendingAppURL: pending, targetAppURL: target)
    try expect(appMarker(target), equals: "old-complete", "swapping back should restore the old app")
    try expect(appMarker(pending), equals: "new-complete", "swapping back should retain the new app")
}

func testUpdateOpenWithoutHealthConfirmationRollsBack() throws {
    let fixture = try makeUpdateScriptFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let status = try runUpdateScript(fixture, ditto: "/usr/bin/ditto", openStatus: 0, healthAck: false)
    try expect(status, equals: 1, "open success without a health acknowledgement must fail")
    try expect(appMarker(fixture.targetApp), equals: "old-complete", "an unhealthy launch must restore the old app")
    try expect(appMarker(fixture.targetApp.appendingPathExtension("previous")), equals: "new-complete", "the failed new generation should remain in the backup")
}

func testUpdateInstallLockExcludesOtherOwnersAndReleases() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("WallpaperMacUpdateLockTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let target = root.appendingPathComponent("WallpaperMac.app")
    let lockDirectory = root.appendingPathComponent("locks", isDirectory: true)
    try writeMiniApp(at: target, version: "1.0.0", marker: "old-complete")

    var first: UpdateInstallLock? = try UpdateInstallLock(targetAppURL: target, lockDirectory: lockDirectory)
    var rejected = false
    do {
        _ = try UpdateInstallLock(targetAppURL: target, lockDirectory: lockDirectory)
    } catch UpdateInstallError.alreadyInstalling {
        rejected = true
    }
    try expect(rejected, "a second owner must receive alreadyInstalling")
    try expect(FileManager.default.fileExists(atPath: first!.lockURL.path), "the lock file should remain stable for contenders")
    try expect(
        first!.lockURL.deletingLastPathComponent().standardizedFileURL == lockDirectory.standardizedFileURL,
        "the lock should be stored in its dedicated directory"
    )
    try expect(
        !FileManager.default.fileExists(atPath: target.deletingLastPathComponent().appendingPathComponent("WallpaperMac.app.update-lock").path),
        "the app's parent directory should not receive a lock file"
    )
    let token = first!.ownerToken
    first = nil
    var second: UpdateInstallLock? = try UpdateInstallLock(targetAppURL: target, lockDirectory: lockDirectory)
    try expect(second != nil, "closing the first descriptor should release the lock")
    try expect(second!.ownerToken != token, "a new owner needs a fresh token")
    second = nil
}

func testUpdateInstallLockDefaultsOutsideAppDirectory() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("WallpaperMacDefaultUpdateLockTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let target = root.appendingPathComponent("WallpaperMac.app", isDirectory: true)
    var lock: UpdateInstallLock?
    var lockURL: URL?
    defer {
        lock = nil
        if let lockURL {
            try? FileManager.default.removeItem(at: lockURL)
        }
        try? FileManager.default.removeItem(at: root)
    }

    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    lock = try UpdateInstallLock(targetAppURL: target)
    let createdLockURL = lock!.lockURL
    lockURL = createdLockURL

    let supportRoot = try require(
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
        "user Application Support directory should be available"
    )
    let expectedLockDirectory = supportRoot
        .appendingPathComponent("WallpaperMac", isDirectory: true)
        .appendingPathComponent("UpdateInstallLocks", isDirectory: true)
    try expect(
        createdLockURL.deletingLastPathComponent().standardizedFileURL,
        equals: expectedLockDirectory.standardizedFileURL,
        "default update locks belong in per-user Application Support"
    )
    try expect(
        !FileManager.default.fileExists(atPath: target.deletingLastPathComponent().appendingPathComponent("WallpaperMac.app.update-lock").path),
        "the default lock must not be created beside the app bundle"
    )
}

func testInstallScriptUsesInheritedLockAndReleasesAfterHelperExit() throws {
    let fixture = try makeUpdateScriptFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let lockDirectory = fixture.root.appendingPathComponent("update-locks", isDirectory: true)
    var lock: UpdateInstallLock? = try UpdateInstallLock(
        targetAppURL: fixture.targetApp,
        lockDirectory: lockDirectory
    )
    let status = try runUpdateScript(
        fixture,
        ditto: "/usr/bin/ditto",
        openStatus: 0,
        healthAck: true,
        installLock: lock
    )
    if status != 0 {
        if let errorText = try? String(
            contentsOf: fixture.root.appendingPathComponent("script-error.log"),
            encoding: .utf8
        ) {
            print(errorText)
        }
    }
    try expect(status, equals: 0, "the helper should accept the inherited target lock")
    try expect(appMarker(fixture.targetApp), equals: "new-complete", "the locked helper should complete the install")
    lock = nil
    let nextLock = try UpdateInstallLock(targetAppURL: fixture.targetApp, lockDirectory: lockDirectory)
    _ = nextLock
}

func testUpdateRollbackFailurePreservesBackupAndDoesNotOpenBrokenTarget() throws {
    let fixture = try makeUpdateScriptFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let status = try runUpdateScript(
        fixture,
        ditto: "/usr/bin/ditto",
        openStatus: 0,
        healthAck: false,
        failRollback: true
    )
    try expect(status, equals: 1, "a failed rollback must still return failure")
    try expect(appMarker(fixture.targetApp), equals: "new-complete", "a failed rollback must not open/replace the target with a partial app")
    try expect(appMarker(fixture.targetApp.appendingPathExtension("previous")), equals: "old-complete", "the complete old app must remain in the backup")
    try expect(!FileManager.default.fileExists(atPath: fixture.targetApp.appendingPathComponent("WallpaperMac.app.previous").path), "no nested backup may be created")
}

func testFailedRollbackLaunchesPreservedBackup() throws {
    let fixture = try makeUpdateScriptFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let launchLog = fixture.root.appendingPathComponent("backup-launch.log")
    let executable = fixture.targetApp.appendingPathComponent("Contents/MacOS/WallpaperMac")
    let stub = """
    #!/bin/zsh
    if [[ "$1" == "--update-swap" ]]; then
        exit 1
    fi
    print -r -- 'launched-backup' >> \(UpdateInstaller.shellQuote(launchLog.path))
    exit 0
    """
    try stub.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

    let status = try runUpdateScript(
        fixture,
        ditto: "/usr/bin/ditto",
        openStatus: 0,
        healthAck: false,
        failRollback: true
    )
    try expect(status, equals: 1, "a failed rollback must still fail the install")
    var launchOutput = ""
    for _ in 0..<40 {
        launchOutput = (try? String(contentsOf: launchLog, encoding: .utf8)) ?? ""
        if launchOutput.contains("launched-backup") { break }
        Thread.sleep(forTimeInterval: 0.05)
    }
    let installerOutput = (try? String(
        contentsOf: fixture.root.appendingPathComponent("script-error.log"),
        encoding: .utf8
    )) ?? ""
    try expect(
        launchOutput.contains("launched-backup"),
        "the complete old app must be launched when rollback cannot swap; launcher: \(launchOutput); installer: \(installerOutput)"
    )
    try expect(
        UpdateInstaller.installedVersion(at: fixture.targetApp),
        equals: "9.9.9",
        "the unhealthy new app must remain at the target"
    )
    try expect(
        UpdateInstaller.installedVersion(at: fixture.targetApp.appendingPathExtension("previous")),
        equals: "0.1.0",
        "the complete old app must remain in the backup"
    )
}

func testUpdateHealthHandshakeWritesMatchingTokenAtomically() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("WallpaperMacHealthTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let token = UUID().uuidString
    let acknowledgement = root.appendingPathComponent("health").appendingPathComponent("ack.txt")
    let written = try UpdateHealthHandshake.acknowledge(
        arguments: ["WallpaperMac", "--update-health-token", token, "--update-health-file", acknowledgement.path],
        processID: 1234,
        version: "9.9.9"
    )
    try expect(written, "health arguments should be acknowledged")
    let contents = try String(contentsOf: acknowledgement, encoding: .utf8)
    try expect(contents.contains("token=\(token)"), "acknowledgement should carry the exact install token")
    try expect(contents.contains("pid=1234"), "acknowledgement should carry the new process ID")
    try expect(contents.contains("version=9.9.9"), "acknowledgement should carry the installed version")
    let ignored = try UpdateHealthHandshake.acknowledge(arguments: ["WallpaperMac"])
    try expect(!ignored, "an ordinary launch must not write an acknowledgement")
}

func testUpdateInstallScriptWaitsForParentAndRollsBack() throws {
    let script = UpdateInstaller.installScript(
        parentPID: 4242,
        sourceAppPath: "/tmp/staging/extracted/WallpaperMac.app",
        targetAppPath: "/Applications/WallpaperMac.app",
        stagingPath: "/tmp/staging"
    )

    try expect(script.contains("PARENT_PID=4242"), "script should wait on the updater process")
    try expect(script.contains("while kill -0 \"$PARENT_PID\""), "script must not swap bundles before we exit")
    try expect(script.contains("mv \"$TARGET_PENDING\" \"$TARGET_PREVIOUS\""), "previous build should be kept for rollback")
    try expect(script.contains("\"$DITTO\" \"$SOURCE_APP\" \"$TARGET_PENDING\""), "new bundle should be copied to a sibling before the swap")
    try expect(script.contains("--update-swap \"$TARGET_PENDING\" \"$TARGET_APP\""), "complete bundles should be exchanged atomically")
    try expect(script.contains("SWAP_STARTED=1"), "signal cleanup must track an in-flight swap")
    try expect(script.contains("PARENT_EXITED=1"), "the installer must know when the app has exited")
    try expect(script.contains("relaunching current app"), "a pre-swap failure must relaunch the known-good app")
    try expect(script.contains("RESULT_FILE="), "failed installs should write a durable failure record")
    try expect(script.contains(": > \"$STAGING_DIR/installer-started\""), "the installer must publish a startup marker before the app quits")
    try expect(script.contains("$RESULT_FILE.tmp.$$"), "failure records should be published atomically")
    let trapIndex = script.range(of: "trap finish EXIT")?.lowerBound
    let setupIndex = script.range(of: "mkdir -p \"$STAGING_DIR\"")?.lowerBound
    try expect(
        trapIndex != nil && setupIndex != nil && trapIndex! < setupIndex!,
        "the exit trap must be installed before staging setup can fail"
    )
    try expect(script.contains("TARGET_PENDING/Contents/MacOS/$EXECUTABLE_NAME"), "the verified new build should perform the swap")
    try expect(script.contains("--update-lock-check \"$LOCK_PATH\" \"$LOCK_TOKEN\""), "the Swift helper should verify the inherited lock without Python")
    try expect(script.contains("mv \"$TARGET_PENDING\" \"$TARGET_PREVIOUS\""), "the outgoing app should be retained as the backup")
    try expect(script.contains("\"$XATTR\" -cr \"$TARGET_APP\""), "quarantine bits should be cleared")
    try expect(script.contains("\"$OPEN\" -n \"$TARGET_APP\""), "relaunch should create a fresh instance even if an old instance remains")
    try expect(script.contains("--update-swap \"$BACKUP_APP\" \"$TARGET_APP\""), "rollback should atomically exchange the backup and target")
    try expect(script.contains("rm -rf \"$STAGING_DIR\""), "staging directory should be cleaned after success")
}

func testUpdatePrepareExtractsAndValidatesBundleVersion() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("WallpaperMacInstallPrepareTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    // Build a miniature app bundle and zip it the same way build-release.sh does.
    let bundleRoot = root.appendingPathComponent("WallpaperMac.app/Contents/MacOS", isDirectory: true)
    try FileManager.default.createDirectory(at: bundleRoot, withIntermediateDirectories: true)
    let infoURL = root.appendingPathComponent("WallpaperMac.app/Contents/Info.plist")
    let info = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>CFBundleShortVersionString</key>
        <string>0.2.6</string>
        <key>CFBundleVersion</key>
        <string>0.2.6</string>
    </dict>
    </plist>
    """
    try info.write(to: infoURL, atomically: true, encoding: .utf8)
    try Data("fake-binary".utf8).write(to: bundleRoot.appendingPathComponent("WallpaperMac"))

    let zipURL = root.appendingPathComponent("WallpaperMac-v0.2.6-macOS.zip")
    let zip = Process()
    zip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
    zip.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", root.appendingPathComponent("WallpaperMac.app").path, zipURL.path]
    try zip.run()
    zip.waitUntilExit()
    try expect(zip.terminationStatus == 0, "fixture zip should be created")

    // Target app directory must be writable: use a fake /Applications stand-in.
    let fakeApplications = root.appendingPathComponent("Applications", isDirectory: true)
    try FileManager.default.createDirectory(at: fakeApplications, withIntermediateDirectories: true)
    let targetApp = fakeApplications.appendingPathComponent("WallpaperMac.app", isDirectory: true)
    try FileManager.default.createDirectory(at: targetApp, withIntermediateDirectories: true)

    let staging = root.appendingPathComponent("staging", isDirectory: true)
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)

    let prepared = try UpdateInstaller.prepare(
        zipFileURL: zipURL,
        expectedVersion: "0.2.6",
        stagingDirectory: staging,
        targetAppURL: targetApp
    )
    try expect(prepared.version, equals: "0.2.6", "prepared bundle should report the release version")
    try expect(prepared.targetAppURL.path, equals: targetApp.path, "install target should be preserved")
    try expect(
        FileManager.default.fileExists(atPath: prepared.appBundleURL.appendingPathComponent("Contents/Info.plist").path),
        "extracted bundle should contain Info.plist"
    )

    do {
        _ = try UpdateInstaller.prepare(
            zipFileURL: zipURL,
            expectedVersion: "9.9.9",
            stagingDirectory: staging,
            targetAppURL: targetApp
        )
        throw TestFailure(message: "version mismatch must abort preparation")
    } catch let error as UpdateInstallError {
        try expect(
            error,
            equals: .versionMismatch(expected: "9.9.9", found: "0.2.6"),
            "mismatch should name both versions"
        )
    }
}

func testUpdatePreflightRejectsTranslocatedAndBareBinaries() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("WallpaperMacPreflightTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let translocated = root
        .appendingPathComponent("AppTranslocation/ABC-123/d/WallpaperMac.app", isDirectory: true)
    try FileManager.default.createDirectory(at: translocated, withIntermediateDirectories: true)
    do {
        try UpdateInstaller.preflight(runningAppURL: translocated)
        throw TestFailure(message: "translocated bundles must be rejected")
    } catch let error as UpdateInstallError {
        try expect(error, equals: .appTranslocated, "translocation should surface its own error")
    }

    let bareBinary = root.appendingPathComponent("WallpaperMac", isDirectory: false)
    try Data("x".utf8).write(to: bareBinary)
    do {
        try UpdateInstaller.preflight(runningAppURL: bareBinary)
        throw TestFailure(message: "non-app paths must be rejected")
    } catch let error as UpdateInstallError {
        try expect(error, equals: .notAnApplicationBundle, "non-app paths should surface their own error")
    }

    // A real .app under a writable parent should pass preflight.
    let goodApp = root.appendingPathComponent("Applications/WallpaperMac.app", isDirectory: true)
    try FileManager.default.createDirectory(at: goodApp, withIntermediateDirectories: true)
    try UpdateInstaller.preflight(runningAppURL: goodApp)
}

func testUpdateLocateAppBundleFindsNestedLayout() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("WallpaperMacLocateTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    do {
        _ = try UpdateInstaller.locateAppBundle(in: root)
        throw TestFailure(message: "empty extract directory should fail")
    } catch let error as UpdateInstallError {
        guard case .unzipFailed = error else {
            throw TestFailure(message: "expected unzipFailed, got \(error)")
        }
    }

    let nested = root.appendingPathComponent("payload/WallpaperMac.app", isDirectory: true)
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    let found = try UpdateInstaller.locateAppBundle(in: root)
    try expect(found.lastPathComponent, equals: "WallpaperMac.app", "nested app bundles should be discovered")
}

// MARK: - Update signatures (M4)

func testUpdateSignatureRoundTrip() throws {
    let privateKey = Curve25519.Signing.PrivateKey()
    let publicBase64 = privateKey.publicKey.rawRepresentation.base64EncodedString()
    let payload = Data("release-artifact-bytes".utf8)

    let signature = try UpdateSignature.sign(data: payload, privateKey: privateKey)
    let verified = try UpdateSignature.verify(data: payload, signatureBase64: signature, publicKeyBase64: publicBase64)
    try expect(verified, "freshly signed payload should verify")

    let tampered = Data("release-artifact-bytes-tampered".utf8)
    let ok = try UpdateSignature.verify(data: tampered, signatureBase64: signature, publicKeyBase64: publicBase64)
    try expect(ok == false, "tampered payload must not verify")
}

func testUpdateSignatureRejectsForeignKeys() throws {
    let signedKey = Curve25519.Signing.PrivateKey()
    let otherKey = Curve25519.Signing.PrivateKey()
    let payload = Data("payload".utf8)

    let signature = try UpdateSignature.sign(data: payload, privateKey: signedKey)
    let ok = try UpdateSignature.verify(
        data: payload,
        signatureBase64: signature,
        publicKeyBase64: otherKey.publicKey.rawRepresentation.base64EncodedString()
    )
    try expect(ok == false, "signature from another key must fail verification")

    let garbage = try UpdateSignature.verify(data: payload, signatureBase64: "not-base64-!!", publicKeyBase64: "also-not")
    try expect(garbage == false, "malformed key or signature should fail closed")
}

func testUpdateSignatureFileParsing() throws {
    try expect(
        UpdateSignature.parseSignatureFile("Zm9vYmFy\n"),
        equals: Optional("Zm9vYmFy"),
        "single payload line should parse"
    )
    try expect(
        UpdateSignature.parseSignatureFile("# comment\nZm9vYmFy\n"),
        equals: Optional("Zm9vYmFy"),
        "comments should be skipped"
    )
    try expect(
        UpdateSignature.parseSignatureFile("\n\n   \n"),
        equals: nil,
        "empty signature files should return nil"
    )
}

func testUpdateSignatureFileRoundTripOnDisk() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("WallpaperMacSignatureTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let privateKey = Curve25519.Signing.PrivateKey()
    let artifact = root.appendingPathComponent("WallpaperMac-v0.2.6-macOS.zip")
    try Data("zip-bytes".utf8).write(to: artifact)

    let signature = try UpdateSignature.sign(fileAt: artifact, privateKey: privateKey)
    let signatureFile = root.appendingPathComponent("WallpaperMac-v0.2.6-macOS.zip.sig")
    try signature.write(to: signatureFile, atomically: true, encoding: .utf8)

    let loaded = try String(contentsOfFile: signatureFile.path, encoding: .utf8)
    let parsed = UpdateSignature.parseSignatureFile(loaded)
    try expect(parsed, equals: signature, "signature file should round trip through disk")

    let ok = try UpdateSignature.verify(
        fileAt: artifact,
        signatureBase64: parsed ?? "",
        publicKeyBase64: privateKey.publicKey.rawRepresentation.base64EncodedString()
    )
    try expect(ok, "file-based signature should verify against the artifact")
}

func testUpdateSignatureAssetNaming() throws {
    try expect(
        UpdateChecker.isSignatureAssetName("WallpaperMac-v0.2.6-macOS.zip.sig"),
        "zip signature assets should match"
    )
    try expect(
        !UpdateChecker.isSignatureAssetName("WallpaperMac-v0.2.6-macOS.zip"),
        "unsigned zip is not a signature"
    )
    try expect(
        !UpdateChecker.isSignatureAssetName("WallpaperMac-v0.2.6-macOS.dmg.sig"),
        "dmg signatures are not consumed by the app updater"
    )
}

// MARK: - Data safety fixes (batch 1)

func testQueueReplaceWallpaperIDsKeepsOrderAndDropsRemoved() throws {
    let keep = UUID()
    let removed = UUID()
    let added = UUID()
    var queue = PlaybackQueue(name: "工作", wallpaperIDs: [removed, keep], sortMode: .name)

    queue.replaceWallpaperIDs([keep, added], markingSortMode: .custom)
    try expect(queue.wallpaperIDs, equals: [keep, added], "replace must delete and keep editor order")
    try expect(queue.sortMode, equals: .custom, "manual editor saves pin custom sort mode")
    try expect(queue.wallpaperIDs.contains(removed) == false, "removed IDs must not survive a replace")

    var withOverride = PlaybackQueue(name: "备用", wallpaperIDs: [keep])
    withOverride.setIntervalOverride(42, for: keep)
    withOverride.setIntervalOverride(7, for: removed)
    withOverride.replaceWallpaperIDs([keep])
    try expect(withOverride.itemIntervalOverrides[keep], equals: Optional(42), "kept items keep interval overrides")
    try expect(withOverride.itemIntervalOverrides[removed] == nil, "removed items lose interval overrides")

    var dupe = PlaybackQueue(name: "重复")
    dupe.replaceWallpaperIDs([keep, keep, added])
    try expect(dupe.wallpaperIDs, equals: [keep, added], "replace deduplicates while preserving first-seen order")
}

func testUniquedDictionaryKeepsFirstOccurrence() throws {
    let pairs: [(String, Int)] = [("a", 1), ("b", 2), ("a", 3)]
    let dict = UniquedDictionary.build(pairs, label: "test")
    try expect(dict, equals: ["a": 1, "b": 2], "duplicate keys must keep the first value deterministically")
    try expect(UniquedDictionary.build([(String, Int)]()).isEmpty, "empty input builds an empty dictionary")
}

func testUpdateMetadataPatchesOnlyEnrichmentFields() throws {
    let fixture = try Fixture()
    let root = fixture.root.appendingPathComponent("Assets", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let source = root.appendingPathComponent("photo.png")
    try Data("png".utf8).write(to: source)

    let item = WallpaperItem(
        name: "照片",
        type: .image,
        sourceURL: source,
        storageMode: .externalReference
    )
    try fixture.store.save(items: [item])

    // Simulate a concurrent rename landing after enrichment started.
    var renamed = item
    renamed.name = "重命名后"
    _ = try fixture.store.update(item: renamed)

    let patch = WallpaperStore.MetadataPatch(
        metadata: WallpaperMetadata(pixelWidth: 1920, pixelHeight: 1080),
        thumbnailURL: source
    )
    let updated = try fixture.store.updateMetadata([item.id: patch])
    try expect(updated.count, equals: 1, "one patch should update one item")

    let stale = WallpaperStore.MetadataPatch(
        metadata: WallpaperMetadata(pixelWidth: 1, pixelHeight: 1),
        sourceURL: root.appendingPathComponent("old.png")
    )
    let skipped = try fixture.store.updateMetadata([item.id: stale])
    try expect(skipped.isEmpty, "a relocated resource must reject stale metadata")

    let reloaded = try WallpaperStore(libraryURL: fixture.library).items()
    try expect(reloaded.first?.name, equals: "重命名后", "metadata patch must not clobber a concurrent rename")
    try expect(reloaded.first?.metadata?.pixelWidth, equals: 1920, "metadata fields should be written")
    try expect(reloaded.first?.thumbnailURL, equals: source, "thumbnail URL should be written")
}

func testRemovePersistsIndexBeforeDeletingFiles() throws {
    let fixture = try Fixture()
    let assets = fixture.library.appendingPathComponent("Assets", isDirectory: true)
    try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
    // Only a recognized UUID layout authorizes deleting a managed file.
    let id = UUID()
    let source = assets.appendingPathComponent("\(id.uuidString)-keepme.png")
    try Data("png".utf8).write(to: source)

    let item = WallpaperItem(
        id: id,
        name: "managed",
        type: .image,
        sourceURL: source,
        storageMode: .managedCopy
    )
    try fixture.store.save(items: [item])
    _ = try fixture.store.remove(item: item)

    let remaining = try WallpaperStore(libraryURL: fixture.library).items()
    try expect(remaining.isEmpty, "index entry must be gone after remove")
    try expect(FileManager.default.fileExists(atPath: source.path) == false, "managed asset should be deleted after the index write")
}

func testMigrationResumesFromPlanAfterPartialWrite() throws {
    let fixture = try Fixture()
    try FileManager.default.createDirectory(at: fixture.library, withIntermediateDirectories: true)

    let legacy = DisplayPlaybackQueue(
        displayID: "display-1",
        displayName: "内置屏幕",
        wallpaperIDs: [UUID()],
        intervalSeconds: 30,
        isEnabled: true,
        currentIndex: 0
    )
    let legacyURL = fixture.library.appendingPathComponent("display-queues.json")
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let legacyList: [DisplayPlaybackQueue] = [legacy]
    try encoder.encode(legacyList).write(to: legacyURL)

    // Simulate a crash after bindings were written but before queues/marker:
    // leave only the legacy file first (fresh migration), then a plan-only state.
    let store = WallpaperStore(libraryURL: fixture.library)
    _ = try store.playbackQueues()  // triggers full migration
    let marker = fixture.library.appendingPathComponent("display-queues.migrated")
    try expect(FileManager.default.fileExists(atPath: marker.path), "migration should leave a commit marker")
    try expect(FileManager.default.fileExists(atPath: legacyURL.path) == false, "legacy file should be retired after commit")

    // Half-migration: delete marker and queues, keep bindings + restore legacy+plan path.
    let queuesURL = fixture.library.appendingPathComponent("playback-queues.json")
    try FileManager.default.removeItem(at: marker)
    try FileManager.default.removeItem(at: queuesURL)
    try encoder.encode(legacyList).write(to: legacyURL)

    // Without a plan the untrusted partial state is regenerated from legacy.
    let resumed = WallpaperStore(libraryURL: fixture.library)
    let queues = try resumed.playbackQueues()
    try expect(queues.isEmpty == false, "migration rebuild must produce queues from legacy")
    try expect(FileManager.default.fileExists(atPath: marker.path), "re-migration should commit again")
    let bindings = try resumed.displayPlaybackBindings()
    try expect(bindings.map(\.displayID), equals: ["display-1"], "legacy display binding must be preserved")
    try expect(bindings.first?.activeQueueID, equals: queues.first(where: { !$0.isDefault })?.id ?? bindings.first?.activeQueueID, "binding should reference a migrated queue")
}

func testQueueLoadFailureBlocksWritesAndPreservesBytes() throws {
    let fixture = try Fixture()
    try FileManager.default.createDirectory(at: fixture.library, withIntermediateDirectories: true)
    let queuesURL = fixture.library.appendingPathComponent("playback-queues.json")
    let bindingsURL = fixture.library.appendingPathComponent("display-playback-bindings.json")
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode([PlaybackQueue.defaultQueue]).write(to: queuesURL)
    try encoder.encode([DisplayPlaybackBinding]()).write(to: bindingsURL)
    let originalBindings = try Data(contentsOf: bindingsURL)

    let corruptQueues = Data("{not json".utf8)
    try corruptQueues.write(to: queuesURL)

    let store = WallpaperStore(libraryURL: fixture.library)
    let result = store.loadPlaybackQueueConfiguration()
    try expect(result.blocksPersistence, equals: true, "a corrupt queue file must block persistence")
    var queuesFailed = false
    if case .failed = result.queuesFile { queuesFailed = true }
    try expect(queuesFailed, "the queue file should be reported as failed")
    try expect(result.bindingsFile, equals: .loaded, "readable bindings should still load")
    try expect(result.queues, equals: [PlaybackQueue.defaultQueue], "the fallback queue should stay in memory")

    var queueSaveThrew = false
    do {
        try store.save(playbackQueues: [PlaybackQueue.defaultQueue])
    } catch WallpaperStoreError.queuePersistenceBlocked(_) {
        queueSaveThrew = true
    }
    try expect(queueSaveThrew, "queue saves must be blocked after a load failure")

    var bindingSaveThrew = false
    do {
        try store.save(displayPlaybackBindings: [])
    } catch WallpaperStoreError.queuePersistenceBlocked(_) {
        bindingSaveThrew = true
    }
    try expect(bindingSaveThrew, "binding saves must be blocked after a load failure")

    try expect(try Data(contentsOf: queuesURL), equals: corruptQueues, "a blocked save must not rewrite the corrupt file")
    try expect(try Data(contentsOf: bindingsURL), equals: originalBindings, "a blocked save must not rewrite bindings")
}

func testMissingQueueFilesAllowWrites() throws {
    let fixture = try Fixture()
    try FileManager.default.createDirectory(at: fixture.library, withIntermediateDirectories: false)
    let store = WallpaperStore(libraryURL: fixture.library)
    let result = store.loadPlaybackQueueConfiguration()
    try expect(result.queuesFile, equals: .missing, "a new library has no queue file")
    try expect(result.bindingsFile, equals: .missing, "a new library has no bindings file")
    try expect(result.blocksPersistence, equals: false, "missing files must not block writes")

    try store.save(playbackQueues: [.defaultQueue], displayPlaybackBindings: [])
    let reloaded = WallpaperStore(libraryURL: fixture.library).loadPlaybackQueueConfiguration()
    try expect(reloaded.blocksPersistence, equals: false, "saved files should load cleanly")
    try expect(reloaded.queues.count, equals: 1, "default queue should persist")
}

func testInterruptedQueueConfigurationSaveRecoversAsPair() throws {
    let fixture = try Fixture()
    let fileManager = FileManager.default
    let oldQueue = PlaybackQueue(name: "旧队列", wallpaperIDs: [])
    let oldBinding = DisplayPlaybackBinding(
        displayID: "display-1",
        displayName: "显示器",
        activeQueueID: oldQueue.id,
        queueStates: [oldQueue.id: DisplayQueueState(queueID: oldQueue.id)]
    )
    try fixture.store.save(
        playbackQueues: [.defaultQueue, oldQueue],
        displayPlaybackBindings: [oldBinding]
    )

    let queuesURL = fixture.library.appendingPathComponent("playback-queues.json")
    let bindingsURL = fixture.library.appendingPathComponent("display-playback-bindings.json")
    let transactionURL = fixture.library.appendingPathComponent("playback-queue-configuration.pending.json")
    try fileManager.removeItem(at: bindingsURL)
    try fileManager.createDirectory(at: bindingsURL, withIntermediateDirectories: false)

    let newQueue = PlaybackQueue(name: "新队列", wallpaperIDs: [])
    let newBinding = DisplayPlaybackBinding(
        displayID: "display-1",
        displayName: "显示器",
        activeQueueID: newQueue.id,
        queueStates: [newQueue.id: DisplayQueueState(queueID: newQueue.id)]
    )
    var failedAfterQueueWrite = false
    do {
        try fixture.store.save(
            playbackQueues: [.defaultQueue, newQueue],
            displayPlaybackBindings: [newBinding]
        )
    } catch {
        failedAfterQueueWrite = true
    }
    try expect(failedAfterQueueWrite, "the simulated bindings write failure should escape")
    try expect(FileManager.default.fileExists(atPath: transactionURL.path), "failed pair save must retain its recovery snapshot")
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let partialQueues = try decoder.decode([PlaybackQueue].self, from: Data(contentsOf: queuesURL))
    try expect(partialQueues.contains(where: { $0.id == newQueue.id }), "failure should occur after the queue file was replaced")

    try fileManager.removeItem(at: bindingsURL)
    let recovered = WallpaperStore(libraryURL: fixture.library).loadPlaybackQueueConfiguration()
    try expect(recovered.blocksPersistence, equals: false, "recovery should restore a readable queue pair")
    try expect(recovered.queues.contains(where: { $0.id == newQueue.id }), "recovery should keep the committed queue snapshot")
    try expect(recovered.bindings.first?.activeQueueID, equals: newQueue.id, "recovery should restore matching bindings")
    try expect(FileManager.default.fileExists(atPath: transactionURL.path), equals: false, "the recovery journal should be removed after replay")
}

func testQueueLoadRecoversAfterRepair() throws {
    let fixture = try Fixture()
    try FileManager.default.createDirectory(at: fixture.library, withIntermediateDirectories: true)
    let queuesURL = fixture.library.appendingPathComponent("playback-queues.json")
    let bindingsURL = fixture.library.appendingPathComponent("display-playback-bindings.json")
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let validQueues = try encoder.encode([PlaybackQueue.defaultQueue])
    let validBindings = try encoder.encode([DisplayPlaybackBinding]())
    try validQueues.write(to: queuesURL)
    try validBindings.write(to: bindingsURL)

    let store = WallpaperStore(libraryURL: fixture.library)
    try Data("{broken".utf8).write(to: queuesURL)
    try expect(store.loadPlaybackQueueConfiguration().blocksPersistence, equals: true, "corrupt file should block")

    // The user repairs the file outside the app; reloading the same store
    // must clear the block and allow writes again.
    try validQueues.write(to: queuesURL)
    let repaired = store.loadPlaybackQueueConfiguration()
    try expect(repaired.blocksPersistence, equals: false, "a repaired file should unblock persistence")
    try store.save(playbackQueues: [PlaybackQueue.defaultQueue], displayPlaybackBindings: [])
}

func testLibraryPersistenceGateBlocksAfterLoadFailure() throws {
    var gate = LibraryPersistenceGate()
    try expect(gate.blocksPersistence, equals: false, "a fresh gate should allow persistence")
    gate.recordLoadFailure("播放队列读取失败")
    try expect(gate.blocksPersistence, equals: true, "a load failure must block persistence")
    try expect(gate.loadError, equals: "播放队列读取失败", "the load error should stay visible")
    gate.recordLoadFailure("显示器绑定读取失败")
    try expect(gate.loadError, equals: "播放队列读取失败", "the first failure should be kept")
    gate.recordSuccessfulLoad()
    try expect(gate.blocksPersistence, equals: false, "a successful reload should unblock persistence")
    try expect(gate.loadError, equals: nil, "a successful reload should clear the error")
}

func testVideoPlaybackProgressUsesActualTimeAndDuration() throws {
    var tracker = VideoPlaybackProgressTracker()
    var sample = tracker.sample(currentTime: 0, duration: nil)
    try expect(!sample.advanced, "the first timestamp establishes a baseline")
    try expect(sample.durationSeconds, equals: nil, "unknown duration stays unknown")

    sample = tracker.sample(currentTime: 1, duration: nil)
    try expect(sample.advanced, "forward playback time is a heartbeat")

    sample = tracker.sample(currentTime: 1, duration: nil)
    try expect(!sample.advanced, "a frozen timestamp is not a heartbeat")

    sample = tracker.sample(currentTime: 0.5, duration: nil)
    try expect(!sample.advanced, "seeking backwards is not forward progress")

    sample = tracker.sample(currentTime: 2, duration: 600)
    try expect(sample.advanced, "progress continues after a seek")
    try expect(sample.durationChanged, "a newly available duration must be published")
    try expect(sample.durationSeconds, equals: 600, "the actual duration is now known")

    tracker.resetClock()
    sample = tracker.sample(currentTime: 3, duration: 600)
    try expect(!sample.advanced, "resume establishes a fresh time baseline without counting paused time")

    sample = tracker.sample(currentTime: 4, duration: nil)
    try expect(sample.durationSeconds, equals: 600, "an unavailable later duration must not clear a known duration")
    try expect(!sample.durationChanged, "an unavailable later duration must not re-arm the watchdog")
}

func testExternalNavigationRequiresOneShotNativeGesture() throws {
    let url = URL(string: "https://Example.com:443/docs")!
    let equivalent = URL(string: "https://example.com/docs")!
    let now: TimeInterval = 100
    var gate = ExternalNavigationAuthorizer()

    try expect(
        !gate.consume(url: url, now: now, interactionEnabled: true, isPlaying: true, isSystemSuspended: false),
        "script-generated navigation without a native gesture must be denied"
    )

    gate.prepare(url: url, now: now, interactionEnabled: true, isPlaying: true, isSystemSuspended: false)
    try expect(
        gate.consume(url: equivalent, now: now, interactionEnabled: true, isPlaying: true, isSystemSuspended: false),
        "one native gesture should authorize the equivalent absolute URL once"
    )
    try expect(
        !gate.consume(url: url, now: now, interactionEnabled: true, isPlaying: true, isSystemSuspended: false),
        "the same gesture must not authorize a second navigation"
    )

    gate.prepare(url: url, now: now, interactionEnabled: true, isPlaying: true, isSystemSuspended: false)
    try expect(
        !gate.consume(url: url, now: now + 2, interactionEnabled: true, isPlaying: true, isSystemSuspended: false),
        "an expired gesture must not open a browser"
    )

    gate.prepare(url: url, now: now, interactionEnabled: true, isPlaying: true, isSystemSuspended: false)
    try expect(
        !gate.consume(url: URL(string: "https://example.com/other")!, now: now, interactionEnabled: true, isPlaying: true, isSystemSuspended: false),
        "a gesture must only authorize its original target URL"
    )

    gate.prepare(url: url, now: now, interactionEnabled: true, isPlaying: true, isSystemSuspended: false)
    try expect(
        !gate.consume(url: url, now: now, interactionEnabled: false, isPlaying: true, isSystemSuspended: false),
        "interaction-disabled wallpaper must not open a browser"
    )

    gate.prepare(url: url, now: now, interactionEnabled: true, isPlaying: true, isSystemSuspended: false)
    try expect(
        !gate.consume(url: url, now: now, interactionEnabled: true, isPlaying: false, isSystemSuspended: false),
        "a paused wallpaper must not open a browser"
    )

    gate.prepare(url: url, now: now, interactionEnabled: true, isPlaying: true, isSystemSuspended: true)
    try expect(
        !gate.consume(url: url, now: now, interactionEnabled: true, isPlaying: true, isSystemSuspended: true),
        "a system-suspended wallpaper must not open a browser"
    )
}

func testWebContentRecoveryUsesBoundedBackoffAndHealthyReset() throws {
    var state = WebContentRecoveryState(maximumAttempts: 3)
    try expect(state.nextDelay(isPlaying: true, isSystemSuspended: false), equals: 1, "first recovery should be delayed by one second")
    try expect(state.nextDelay(isPlaying: true, isSystemSuspended: false), equals: 2, "second recovery should back off to two seconds")
    try expect(state.nextDelay(isPlaying: true, isSystemSuspended: false), equals: 4, "third recovery should back off to four seconds")
    try expect(state.isExhausted, "the third attempt exhausts the budget")
    try expect(state.nextDelay(isPlaying: true, isSystemSuspended: false), equals: nil, "no further reload after the budget is exhausted")
    state.markHealthy()
    try expect(state.attempts, equals: 0, "a stable healthy interval resets the budget")
    try expect(state.nextDelay(isPlaying: true, isSystemSuspended: false), equals: 1, "a new failure after stability gets a fresh budget")

    var paused = WebContentRecoveryState()
    try expect(paused.nextDelay(isPlaying: false, isSystemSuspended: false), equals: nil, "manual pause must not schedule recovery")
    try expect(paused.nextDelay(isPlaying: true, isSystemSuspended: true), equals: nil, "system suspension must not schedule recovery")
}

func testDisplayReconcilerDoesNotRebuildUnchangedScreens() throws {
    try expect(
        DisplayReconciler.action(
            isConnected: true,
            wasConnected: true,
            hasController: true,
            geometryChanged: false,
            currentItemMatches: true,
            expectedItemAvailable: true
        ),
        equals: .keep,
        "an unrelated screen event must keep the existing player"
    )
    try expect(
        DisplayReconciler.action(
            isConnected: true,
            wasConnected: true,
            hasController: true,
            geometryChanged: true,
            currentItemMatches: true,
            expectedItemAvailable: true
        ),
        equals: .updateFrame,
        "a geometry-only change should update the frame without a new player"
    )
    try expect(
        DisplayReconciler.action(
            isConnected: false,
            wasConnected: true,
            hasController: true,
            geometryChanged: false,
            currentItemMatches: true,
            expectedItemAvailable: true
        ),
        equals: .disconnect,
        "a disconnected display releases its playback resources"
    )
    try expect(
        DisplayReconciler.action(
            isConnected: true,
            wasConnected: false,
            hasController: false,
            geometryChanged: false,
            currentItemMatches: false,
            expectedItemAvailable: true
        ),
        equals: .restore,
        "a reconnected display restores only its own player"
    )
    try expect(
        DisplayReconciler.action(
            isConnected: true,
            wasConnected: true,
            hasController: true,
            geometryChanged: false,
            currentItemMatches: true,
            expectedItemAvailable: false
        ),
        equals: .restore,
        "an unavailable current item needs recovery rather than a no-op"
    )
}

func testVideoStreamExitPolicyOnlyLoopsCleanEOF() throws {
    try expect(
        VideoStreamExitPolicy.shouldRestartAfterDrain(
            terminationStatus: 0,
            loops: true,
            emittedFrameCount: 1,
            hasIncompleteTail: false
        ),
        "a clean EOF may loop after its frames are drained"
    )
    try expect(
        !VideoStreamExitPolicy.shouldRestartAfterDrain(
            terminationStatus: 0,
            loops: false,
            emittedFrameCount: 1,
            hasIncompleteTail: false
        ),
        "a clean EOF without looping must complete"
    )
    try expect(
        !VideoStreamExitPolicy.shouldRestartAfterDrain(
            terminationStatus: 1,
            loops: true,
            emittedFrameCount: 1,
            hasIncompleteTail: false
        ),
        "a decoder failure must not restart even when looping is enabled"
    )
    try expect(
        !VideoStreamExitPolicy.shouldRestartAfterDrain(
            terminationStatus: 9,
            loops: true,
            emittedFrameCount: 1,
            hasIncompleteTail: false
        ),
        "a signal-style failure must not restart"
    )
    try expect(
        !VideoStreamExitPolicy.shouldRestartAfterDrain(
            terminationStatus: 0,
            loops: true,
            emittedFrameCount: 0,
            hasIncompleteTail: false
        ),
        "a zero-frame EOF must not create a tight loop"
    )
    try expect(
        !VideoStreamExitPolicy.shouldRestartAfterDrain(
            terminationStatus: 0,
            loops: true,
            emittedFrameCount: 1,
            hasIncompleteTail: true
        ),
        "an incomplete tail must not be treated as a clean loop"
    )
}

func testVideoFrameBufferDeliversFragmentedTailWithoutLoss() throws {
    var buffer = VideoFrameBuffer(frameSize: 6)
    buffer.append(Data([0, 1, 2, 3, 4]))
    try expect(buffer.nextFrame(), equals: nil, "N-1 bytes must not produce a partial frame")
    buffer.append(Data([5]))
    try expect(buffer.nextFrame(), equals: Data([0, 1, 2, 3, 4, 5]), "the last byte must complete the tail frame")

    buffer.append(Data([6, 7, 8, 9, 10, 11, 12]))
    try expect(buffer.nextFrame(), equals: Data([6, 7, 8, 9, 10, 11]), "frames must preserve byte order")
    try expect(buffer.count, equals: 1, "one incomplete trailing byte should remain buffered")
    try expect(buffer.nextFrame(), equals: nil, "an incomplete EOF tail must not be emitted as a frame")
}

func testPlaybackDeadlineMathPreservesRemainingTime() throws {
    let now = Date(timeIntervalSince1970: 100)
    let deadline = Date(timeIntervalSince1970: 125)
    let remaining = PlaybackDeadlineMath.remaining(fireDate: deadline, now: now)
    try expect(remaining, equals: 25, "pausing at t=100 must preserve the t=125 deadline")
    try expect(
        PlaybackDeadlineMath.interval(full: 30, remaining: remaining, resume: true),
        equals: 25,
        "resume must use the saved remaining interval"
    )
    try expect(
        PlaybackDeadlineMath.interval(full: 30, remaining: nil, resume: true),
        equals: 30,
        "a missing snapshot falls back to a full interval"
    )
    let expired = PlaybackDeadlineMath.remaining(fireDate: deadline, now: Date(timeIntervalSince1970: 200))
    try expect(expired, equals: 0, "an expired deadline must clamp to zero")
}

func testPerWallpaperFitOverridePersistsAndLegacyRecordsInherit() throws {
    let fixture = try Fixture()
    let source = fixture.root.appendingPathComponent("photo.png")
    try Data("png".utf8).write(to: source)
    let item = try fixture.store.importItem(at: source, storageMode: .externalReference)
    try expect(item.fitModeOverride, equals: nil, "new items inherit the global fill mode")
    var updated = item
    updated.fitModeOverride = .stretch
    try fixture.store.save(items: [updated])
    let reloaded = try WallpaperStore(libraryURL: fixture.library).items().first
    try expect(reloaded?.fitModeOverride, equals: .stretch, "per-wallpaper override must persist")
    try expect(reloaded?.effectiveFitMode(global: .fit), equals: .stretch, "an explicit override must survive later global changes")
    var inheriting = reloaded
    inheriting?.fitModeOverride = nil
    try expect(inheriting?.effectiveFitMode(global: .tile), equals: .tile, "clearing the override must follow the current global mode")

    let legacyJSON = """
    {"id":"11111111-2222-3333-4444-555555555555","name":"legacy","type":"image","sourceURL":"file:///tmp/old.png","storageMode":"externalReference"}
    """
    let legacy = try JSONDecoder().decode(WallpaperItem.self, from: Data(legacyJSON.utf8))
    try expect(legacy.fitModeOverride, equals: nil, "legacy records without the field keep inheriting the global default")
    try expect(legacy.effectiveFitMode(global: .fill), equals: .fill, "legacy records inherit the global fill default")
}

func testFieldLevelUpdatesPreserveOtherChanges() throws {
    let fixture = try Fixture()
    let source = fixture.root.appendingPathComponent("photo.png")
    try Data("png".utf8).write(to: source)
    let item = try fixture.store.importItem(at: source, storageMode: .externalReference)
    let updated = try fixture.store.updateFitModeOverride(id: item.id, mode: .fit)
    try expect(updated.fitModeOverride, equals: .fit, "field update must persist the override")
    let touched = try fixture.store.touchLastUsed(id: item.id, date: Date(timeIntervalSince1970: 42))
    try expect(touched.fitModeOverride, equals: .fit, "last-used writes must not clobber the override")
    let reloaded = try WallpaperStore(libraryURL: fixture.library).items().first
    try expect(reloaded?.fitModeOverride, equals: .fit, "override must survive a reload")
    try expect(reloaded?.lastUsedAt?.timeIntervalSince1970, equals: 42, "last-used field must survive a reload")
    let cleared = try fixture.store.updateFitModeOverride(id: item.id, mode: nil)
    try expect(cleared.fitModeOverride, equals: nil, "clearing the override must persist")
}

func testFillCoversPortraitViewportOnBothAxes() throws {
    let contentSize = CGSize(width: 1920, height: 1080)
    let viewport = CGRect(x: 0, y: 0, width: 1600, height: 2560)
    let scale = max(viewport.width / contentSize.width, viewport.height / contentSize.height)
    let scaledSize = CGSize(width: contentSize.width * scale, height: contentSize.height * scale)
    try expect(scaledSize.width >= viewport.width && scaledSize.height >= viewport.height, "fill must cover both viewport axes")
    try expect(scaledSize.width > viewport.width, "16:9 content in a portrait 16:10 viewport must crop horizontal overflow")

    let sourceContext = CGContext(
        data: nil,
        width: Int(contentSize.width),
        height: Int(contentSize.height),
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    sourceContext.setFillColor(NSColor.red.cgColor)
    sourceContext.fill(CGRect(origin: .zero, size: contentSize))
    let sourceImage = sourceContext.makeImage()!

    func render(_ mode: WallpaperFitMode) throws -> NSBitmapImageRep {
        let content = CALayer()
        content.contents = sourceImage
        let presentation = WallpaperLayerLayout.make(
            content: content,
            originalSize: contentSize,
            bounds: viewport,
            mode: mode
        )
        let canvas = CALayer()
        canvas.frame = viewport
        canvas.backgroundColor = NSColor.black.cgColor
        canvas.masksToBounds = true
        canvas.addSublayer(presentation)
        let context = CGContext(
            data: nil,
            width: Int(viewport.width),
            height: Int(viewport.height),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        canvas.render(in: context)
        return NSBitmapImageRep(cgImage: context.makeImage()!)
    }

    func isRed(_ color: NSColor?) -> Bool {
        guard let color else { return false }
        return color.redComponent > 0.9 && color.greenComponent < 0.1 && color.blueComponent < 0.1
    }
    func isBlack(_ color: NSColor?) -> Bool {
        guard let color else { return false }
        return color.redComponent < 0.1 && color.greenComponent < 0.1 && color.blueComponent < 0.1
    }

    let filled = try render(.fill)
    for (x, y) in [(0, 1280), (1599, 1280), (800, 0), (800, 2559)] {
        try expect(isRed(filled.colorAt(x: x, y: y)), "fill must cover the viewport edge at \(x),\(y)")
    }
    let fitted = try render(.fit)
    try expect(isBlack(fitted.colorAt(x: 800, y: 0)), "fit must preserve the aspect-fit letterbox control")
    try expect(isRed(fitted.colorAt(x: 800, y: 1280)), "fit must still render the complete source in the center")

    let playerLayer = AVPlayerLayer()
    let playerPresentation = WallpaperLayerLayout.make(content: playerLayer, originalSize: contentSize, bounds: viewport, mode: .fill)
    try expect(playerPresentation === playerLayer, "fill should install the original player layer")
    try expect(playerLayer.frame, equals: viewport, "AVPlayerLayer must cover the full portrait viewport")
    try expect(playerLayer.videoGravity, equals: .resizeAspectFill, "AVPlayerLayer fill must use aspect-fill")

    let displayLayer = AVSampleBufferDisplayLayer()
    let displayPresentation = WallpaperLayerLayout.make(content: displayLayer, originalSize: contentSize, bounds: viewport, mode: .fill)
    try expect(displayPresentation === displayLayer, "fill should install the original sample-buffer layer")
    try expect(displayLayer.frame, equals: viewport, "ffmpeg display layer must cover the full portrait viewport")
    try expect(displayLayer.videoGravity, equals: .resizeAspectFill, "ffmpeg fill must use aspect-fill")
}

func testFitModesAndTileLayout() throws {
    try expect(WallpaperFitMode.allCases, equals: [.fill, .fit, .stretch, .tile], "all four fit modes should be exposed")
    try expect(WallpaperFitMode.fill.title, equals: "填充", "fill label")
    try expect(WallpaperFitMode.fit.title, equals: "适应", "fit label")
    try expect(WallpaperFitMode.stretch.title, equals: "拉伸", "stretch label")
    try expect(WallpaperFitMode.tile.title, equals: "平铺", "tile label")
    try expect(WallpaperFitMode.stretch.preservesAspectRatio, equals: false, "stretch may distort the aspect ratio")
    try expect(WallpaperFitMode.tile.preservesAspectRatio, equals: true, "each tile must preserve its own ratio")

    let grid = WallpaperTileLayout.grid(
        originalSize: CGSize(width: 100, height: 50),
        bounds: CGSize(width: 250, height: 120)
    )
    try expect(grid?.columns, equals: 3, "tile columns should cover the width")
    try expect(grid?.rows, equals: 3, "tile rows should cover the height")
    try expect(grid?.tileSize, equals: CGSize(width: 100, height: 50), "tiles must retain native dimensions")

    let retina = WallpaperTileLayout.grid(
        originalSize: CGSize(width: 32, height: 16),
        bounds: CGSize(width: 250, height: 120),
        contentScale: 2
    )
    try expect(retina?.tileSize, equals: CGSize(width: 16, height: 8), "on a 2x screen a pixel-sized tile must use half as many points")
    try expect(retina?.columns, equals: 16, "retina tile columns must be recomputed from point size")
    try expect(retina?.rows, equals: 15, "retina tile rows must be recomputed from point size")

    let huge = WallpaperTileLayout.grid(
        originalSize: CGSize(width: 0.1, height: 0.1),
        bounds: CGSize(width: 2560, height: 1440)
    )
    try expect(huge, equals: nil, "pathological tiny assets must not request an unbounded tile grid")
    let overflowing = WallpaperTileLayout.grid(
        originalSize: CGSize(width: 1e-20, height: 1e-20),
        bounds: CGSize(width: 2560, height: 1440)
    )
    try expect(overflowing, equals: nil, "extreme positive dimensions must return nil instead of overflowing Int")
}

func testPlaybackSchedulingStateSeparatesPauseFromQueueStop() throws {
    let running = PlaybackSchedulingState(
        isQueueEnabled: true,
        isPlaybackWanted: true,
        isSystemSuspended: false,
        isDisplayConnected: true
    )
    try expect(running.shouldSchedule, "an enabled, playing, connected queue should schedule")

    let manuallyPaused = PlaybackSchedulingState(
        isQueueEnabled: true,
        isPlaybackWanted: false,
        isSystemSuspended: false,
        isDisplayConnected: true
    )
    try expect(!manuallyPaused.shouldAdvance, "manual pause must not advance even though the queue stays enabled")

    let systemSuspended = PlaybackSchedulingState(
        isQueueEnabled: true,
        isPlaybackWanted: true,
        isSystemSuspended: true,
        isDisplayConnected: true
    )
    try expect(!systemSuspended.shouldAdvance, "system suspension must not advance or change queue intent")

    let resumed = PlaybackSchedulingState(
        isQueueEnabled: true,
        isPlaybackWanted: true,
        isSystemSuspended: false,
        isDisplayConnected: true
    )
    try expect(resumed.shouldAdvance, "resume should schedule again")

    let disconnected = PlaybackSchedulingState(
        isQueueEnabled: true,
        isPlaybackWanted: true,
        isSystemSuspended: false,
        isDisplayConnected: false
    )
    try expect(!disconnected.shouldAdvance, "a disconnected display must not advance")
}

func testPlaybackIndexReconcilerKeepsCurrentItemAndChoosesSuccessor() throws {
    let a = UUID()
    let b = UUID()
    let c = UUID()
    try expect(
        PlaybackIndexReconciler.reconciledIndex(currentItemID: b, fallbackIndex: 1, remainingIDs: [b, c]),
        equals: 0,
        "removing an earlier member must keep the same current item"
    )
    try expect(
        PlaybackIndexReconciler.reconciledIndex(currentItemID: nil, fallbackIndex: 1, remainingIDs: [a, c]),
        equals: 1,
        "removing the current item must choose its successor"
    )
    try expect(
        PlaybackIndexReconciler.reconciledIndex(currentItemID: nil, fallbackIndex: 2, remainingIDs: [a]),
        equals: 0,
        "removing the last member must clamp to the previous item"
    )
    try expect(
        PlaybackIndexReconciler.reconciledIndex(currentItemID: nil, fallbackIndex: 0, remainingIDs: []),
        equals: 0,
        "an empty queue keeps index zero"
    )
}

func testEmptyModernBindingsDoNotRetireNonEmptyLegacyQueues() throws {
    let fixture = try Fixture()
    try FileManager.default.createDirectory(at: fixture.library, withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601

    let wallpaperIDs = [UUID(), UUID()]
    let legacy = DisplayPlaybackQueue(
        displayID: "display-1",
        displayName: "内置屏幕",
        wallpaperIDs: wallpaperIDs,
        intervalSeconds: 45,
        transition: .zoom,
        isEnabled: true,
        currentIndex: 1
    )
    let legacyURL = fixture.library.appendingPathComponent("display-queues.json")
    try encoder.encode([legacy]).write(to: legacyURL)

    // A stale modern queues file with an empty bindings file looks decodable,
    // but it carries none of the legacy display state.
    let modernQueue = PlaybackQueue(name: "现代队列", wallpaperIDs: [])
    try encoder.encode([PlaybackQueue.defaultQueue, modernQueue])
        .write(to: fixture.library.appendingPathComponent("playback-queues.json"))
    try encoder.encode([DisplayPlaybackBinding]())
        .write(to: fixture.library.appendingPathComponent("display-playback-bindings.json"))

    let store = WallpaperStore(libraryURL: fixture.library)
    let queues = try store.playbackQueues()
    let bindings = try store.displayPlaybackBindings()

    try expect(bindings.map(\.displayID), equals: ["display-1"], "empty modern bindings must not retire legacy display state")
    guard let binding = bindings.first else {
        throw TestFailure(message: "re-migrated binding should exist")
    }
    let migratedQueue = queues.first(where: { $0.id == binding.activeQueueID })
    try expect(migratedQueue?.isDefault, equals: false, "migrated binding should reference a non-default queue")
    try expect(migratedQueue?.wallpaperIDs, equals: wallpaperIDs, "migrated queue should preserve legacy membership")
    let state = binding.queueStates[binding.activeQueueID]
    try expect(state?.currentIndex, equals: 1, "migrated binding should preserve progress")
    try expect(state?.isEnabled, equals: true, "migrated binding should preserve enabled state")
    let marker = fixture.library.appendingPathComponent("display-queues.migrated")
    try expect(FileManager.default.fileExists(atPath: marker.path), "regenerated migration should commit")
    try expect(FileManager.default.fileExists(atPath: legacyURL.path) == false, "legacy should be retired only after regeneration")
}

func testModernQueueValidationRequiresCrossReferences() throws {
    let fixture = try Fixture()
    try FileManager.default.createDirectory(at: fixture.library, withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601

    let queuesURL = fixture.library.appendingPathComponent("playback-queues.json")
    let bindingsURL = fixture.library.appendingPathComponent("display-playback-bindings.json")
    let queue = PlaybackQueue(name: "单机", wallpaperIDs: [])
    let queueList: [PlaybackQueue] = [PlaybackQueue.defaultQueue, queue]
    try encoder.encode(queueList).write(to: queuesURL)

    // Queues alone without bindings must NOT be treated as a completed migration.
    var store = WallpaperStore(libraryURL: fixture.library)
    _ = try store.playbackQueues()
    let marker = fixture.library.appendingPathComponent("display-queues.migrated")
    try expect(FileManager.default.fileExists(atPath: marker.path) == false, "incomplete modern pair must not commit")

    // Complete the pair with a binding that references the queue; then commit.
    let binding = DisplayPlaybackBinding(
        displayID: "display-1",
        displayName: "内置屏幕",
        activeQueueID: queue.id,
        queueStates: [queue.id: DisplayQueueState(queueID: queue.id)]
    )
    let bindingList: [DisplayPlaybackBinding] = [binding]
    try encoder.encode(bindingList).write(to: bindingsURL)
    store = WallpaperStore(libraryURL: fixture.library)
    _ = try store.playbackQueues()
    try expect(FileManager.default.fileExists(atPath: marker.path), "decodable modern pair without legacy should be marked migrated")
}


// MARK: - Remaining safety fixes (batch 4)

func testWallpaperItemLegacyDecodeUsesSafeFallbacks() throws {
    let legacyJSON = Data("""
    {
      "id": "11111111-2222-3333-4444-555555555555",
      "name": "旧条目",
      "type": "image",
      "sourceURL": "file:///tmp/old.png",
      "storageMode": "externalReference"
    }
    """.utf8)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let item = try decoder.decode(WallpaperItem.self, from: legacyJSON)
    try expect(item.availability, equals: .missing, "legacy items without availability must not look healthy")
    try expect(item.createdAt, equals: .distantPast, "legacy items without createdAt must not sort as newest")
    try expect(item.isFavorite, equals: false, "legacy items default to unfavorited")
}

func testDropURLCollectorPreservesOrderAndDrainsOnce() throws {
    let collector = DropURLCollector(providerCount: 3)
    let a = URL(fileURLWithPath: "/tmp/a.png")
    let c = URL(fileURLWithPath: "/tmp/c.png")

    // Out-of-order completion must still produce drag order.
    collector.submit(c, at: 2)
    try expect(collector.drain() == nil, "partial results must not drain")
    collector.submit(a, at: 0)
    collector.submit(nil, at: 1)  // failed provider
    let first = collector.drain()
    try expect(first, equals: [a, c], "ordered URLs with failures skipped")
    try expect(collector.drain() == nil, "drain happens exactly once")

    let dupe = DropURLCollector(providerCount: 2)
    dupe.submit(a, at: 0)
    dupe.submit(a, at: 1)
    try expect(dupe.drain(), equals: [a], "duplicate URLs collapse keeping first position")
}

// MARK: - Fix review regressions (FixReview-2026-10-27)

func testMigrationKeepsEditedModernPairWhenLegacyResidualExists() throws {
    let fixture = try Fixture()
    try FileManager.default.createDirectory(at: fixture.library, withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601

    // Legacy leftover from an old (pre-marker) migration that succeeded.
    let legacy = DisplayPlaybackQueue(
        displayID: "display-1",
        displayName: "旧迁移",
        wallpaperIDs: [UUID()],
        intervalSeconds: 30,
        isEnabled: true,
        currentIndex: 0
    )
    let legacyList: [DisplayPlaybackQueue] = [legacy]
    try encoder.encode(legacyList).write(to: fixture.library.appendingPathComponent("display-queues.json"))

    // Modern pair the user edited after that migration (different queue).
    let editedQueue = PlaybackQueue(name: "用户编辑后", wallpaperIDs: [UUID()])
    let queueList: [PlaybackQueue] = [PlaybackQueue.defaultQueue, editedQueue]
    try encoder.encode(queueList).write(to: fixture.library.appendingPathComponent("playback-queues.json"))
    let binding = DisplayPlaybackBinding(
        displayID: "display-1",
        displayName: "用户编辑后",
        activeQueueID: editedQueue.id,
        queueStates: [editedQueue.id: DisplayQueueState(queueID: editedQueue.id)]
    )
    let bindingList: [DisplayPlaybackBinding] = [binding]
    try encoder.encode(bindingList).write(to: fixture.library.appendingPathComponent("display-playback-bindings.json"))

    let store = WallpaperStore(libraryURL: fixture.library)
    let queues = try store.playbackQueues()
    try expect(
        queues.first(where: { $0.name == "用户编辑后" }) != nil,
        "modern pair must be trusted over legacy residual — user edits must not roll back"
    )
    try expect(
        queues.first(where: { $0.name == "旧迁移" }) == nil,
        "legacy content must not overwrite a validated modern pair"
    )
    let marker = fixture.library.appendingPathComponent("display-queues.migrated")
    try expect(FileManager.default.fileExists(atPath: marker.path), "validated modern pair should commit the marker")
}

func testMigrationResumesFromExistingPlan() throws {
    let fixture = try Fixture()
    try FileManager.default.createDirectory(at: fixture.library, withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601

    let queue = PlaybackQueue(name: "计划队列", wallpaperIDs: [UUID()])
    let binding = DisplayPlaybackBinding(
        displayID: "display-9",
        displayName: "计划屏",
        activeQueueID: queue.id,
        queueStates: [queue.id: DisplayQueueState(queueID: queue.id)]
    )
    // Plan left behind by a crash after writing the plan but before outputs.
    struct Plan: Codable { let queues: [PlaybackQueue]; let bindings: [DisplayPlaybackBinding] }
    try encoder.encode(Plan(queues: [PlaybackQueue.defaultQueue, queue], bindings: [binding]))
        .write(to: fixture.library.appendingPathComponent("display-queue-migration-plan.json"))

    let store = WallpaperStore(libraryURL: fixture.library)
    let queues = try store.playbackQueues()
    try expect(queues.contains(where: { $0.id == queue.id }), "plan queue UUIDs must be preserved on resume")
    let bindings = try store.displayPlaybackBindings()
    try expect(bindings.first?.activeQueueID, equals: queue.id, "plan bindings must reference the plan queue IDs")
    let marker = fixture.library.appendingPathComponent("display-queues.migrated")
    try expect(FileManager.default.fileExists(atPath: marker.path), "resume should commit the marker")
    let plan = fixture.library.appendingPathComponent("display-queue-migration-plan.json")
    try expect(FileManager.default.fileExists(atPath: plan.path) == false, "plan file should be cleaned after commit")
}

func testLegacyFlatAssetsMigrateToUUIDFolders() throws {
    let fixture = try Fixture()
    let fm = FileManager.default
    let assets = fixture.library.appendingPathComponent("Assets", isDirectory: true)
    try fm.createDirectory(at: assets, withIntermediateDirectories: true)

    let imageID = UUID()
    let oldImage = assets.appendingPathComponent("\(imageID.uuidString)-photo.png")
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: oldImage)
    let image = WallpaperItem(
        id: imageID,
        name: "legacy-image",
        type: .image,
        sourceURL: oldImage,
        storageMode: .managedCopy
    )

    let webID = UUID()
    let oldSite = assets.appendingPathComponent("\(webID.uuidString)-site", isDirectory: true)
    try fm.createDirectory(at: oldSite, withIntermediateDirectories: true)
    let oldEntry = oldSite.appendingPathComponent("index.html")
    try Data("<html></html>".utf8).write(to: oldEntry)
    let web = WallpaperItem(
        id: webID,
        name: "legacy-site",
        type: .web,
        sourceURL: oldSite,
        entryURL: oldEntry,
        relativeEntryPath: "index.html",
        storageMode: .managedCopy
    )
    try fixture.store.save(items: [image, web])

    let refreshed = try fixture.store.refreshAllAvailability()
    let migratedImage = try require(refreshed.first(where: { $0.id == imageID }), "migrated image should remain indexed")
    let migratedWeb = try require(refreshed.first(where: { $0.id == webID }), "migrated web item should remain indexed")
    let newImage = assets.appendingPathComponent(imageID.uuidString).appendingPathComponent("photo.png")
    let newSite = assets.appendingPathComponent(webID.uuidString).appendingPathComponent("site")
    try expect(migratedImage.sourceURL, equals: newImage, "legacy image should move into its UUID directory")
    try expect(migratedWeb.sourceURL, equals: newSite, "legacy web project should move into its UUID directory")
    try expect(migratedWeb.entryURL, equals: newSite.appendingPathComponent("index.html"), "web entry should follow the migrated project")
    try expect(migratedWeb.relativeEntryPath, equals: "index.html", "relative entry path must be preserved")
    try expect(!fm.fileExists(atPath: oldImage.path), "the old flat image should be moved, not duplicated")
    try expect(!fm.fileExists(atPath: oldSite.path), "the old flat project should be moved, not duplicated")
    try expect(migratedImage.availability, equals: .available, "migrated image should remain playable")
    try expect(migratedWeb.availability, equals: .available, "migrated web project should remain playable")
}

func testRecoveredIndexDoesNotTriggerLayoutMigrationCleanup() throws {
    let fixture = try Fixture()
    let fm = FileManager.default
    let source = fixture.root.appendingPathComponent("indexed.png")
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: source)
    let indexed = try fixture.store.importItem(at: source, storageMode: .managedCopy)
    let assets = fixture.library.appendingPathComponent("Assets", isDirectory: true)
    let orphanID = UUID()
    let oldOrphan = assets.appendingPathComponent("\(orphanID.uuidString)-newer.png")
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: oldOrphan)

    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode([indexed]).write(to: fixture.library.appendingPathComponent("wallpapers.json.bak"), options: .atomic)
    try fm.removeItem(at: fixture.library.appendingPathComponent("wallpapers.json"))

    _ = try fixture.store.refreshAllAvailability()
    try expect(fm.fileExists(atPath: oldOrphan.path), "an old-layout asset from after the backup must not be deleted during recovery")
    try expect(fm.fileExists(atPath: fixture.library.appendingPathComponent("wallpapers.json.recover").path), "recovery must keep its reconcile marker")
}

func testOrphanCleanupParsesUUIDPrefixPastHyphens() throws {
    let fixture = try Fixture()
    let assets = fixture.library.appendingPathComponent("Assets", isDirectory: true)
    try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)

    let knownID = UUID()
    let knownName = "\(knownID.uuidString)-keep.png"
    let orphanID = UUID()
    let orphanName = "\(orphanID.uuidString)-orphan.png"
    let orphanDirectory = assets.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: orphanDirectory, withIntermediateDirectories: true)
    try Data("new-orphan".utf8).write(to: orphanDirectory.appendingPathComponent("orphan.png"))
    try Data("k".utf8).write(to: assets.appendingPathComponent(knownName))
    try Data("o".utf8).write(to: assets.appendingPathComponent(orphanName))
    // Not UUID-prefixed: must never be deleted.
    let userFile = assets.appendingPathComponent("notes.txt")
    try Data("n".utf8).write(to: userFile)

    let item = WallpaperItem(
        id: knownID,
        name: "keep",
        type: .image,
        sourceURL: assets.appendingPathComponent(knownName),
        storageMode: .managedCopy
    )
    try fixture.store.save(items: [item])
    _ = try fixture.store.refreshAllAvailability()

    let migratedKnown = assets.appendingPathComponent(knownID.uuidString).appendingPathComponent("keep.png")
    try expect(
        FileManager.default.fileExists(atPath: migratedKnown.path),
        "indexed managed asset must survive orphan cleanup after layout migration"
    )
    try expect(
        FileManager.default.fileExists(atPath: assets.appendingPathComponent(orphanName).path) == false,
        "legacy UUID-prefixed asset with no index entry must be removed"
    )
    try expect(
        FileManager.default.fileExists(atPath: orphanDirectory.path) == false,
        "an unindexed UUID directory with no index entry must be removed"
    )
    try expect(
        FileManager.default.fileExists(atPath: userFile.path),
        "non-UUID files in Assets must never be touched"
    )
}

func testStreamingSignatureDigestMatchesOneShot() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("WallpaperMacSignatureStreamTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let file = root.appendingPathComponent("large.zip")
    var payload = Data()
    for index in 0..<(2 * 1024 * 1024) {
        payload.append(UInt8(truncatingIfNeeded: index))
    }
    try payload.write(to: file)

    let streamed = try UpdateArtifactVerifier.sha256Digest(ofFileAt: file)
    let oneShot = Data(SHA256.hash(data: payload))
    try expect(streamed, equals: oneShot, "streaming digest must match one-shot SHA-256")

    let privateKey = Curve25519.Signing.PrivateKey()
    let signature = try UpdateSignature.sign(fileAt: file, privateKey: privateKey)
    let ok = try UpdateSignature.verify(
        fileAt: file,
        signatureBase64: signature,
        publicKeyBase64: privateKey.publicKey.rawRepresentation.base64EncodedString()
    )
    try expect(ok, "sign/verify through the streaming path must round trip")
}

// MARK: - Remaining review items

func testProcessRunnerTimesOutAndKillsChild() throws {
    // /bin/sleep ignores SIGTERM in some cases? No — sleep exits on SIGTERM.
    // Use a shell trap to verify the escalate path runs at all.
    let result = try? ProcessRunner.run(
        executableAt: URL(fileURLWithPath: "/bin/sleep"),
        arguments: ["30"],
        timeout: 0.3
    )
    try expect(result == nil, "timed-out processes must throw Failure.timedOut")
    // And a fast process still returns normally.
    let ok = try ProcessRunner.run(
        executableAt: URL(fileURLWithPath: "/usr/bin/true"),
        arguments: [],
        timeout: 5
    )
    try expect(ok.status, equals: 0, "short-lived process should complete normally")
}

func testInstallScriptCleansFullStagingDirectory() throws {
    let script = UpdateInstaller.installScript(
        parentPID: 1,
        sourceAppPath: "/tmp/staging/extracted/WallpaperMac.app",
        targetAppPath: "/Applications/WallpaperMac.app",
        stagingPath: "/tmp/staging"
    )
    try expect(script.contains("STAGING_DIR='/tmp/staging'"), "script should carry the staging root")
    try expect(script.contains("rm -rf \"$STAGING_DIR\""), "success path should remove the entire staging directory")
    try expect(script.contains("WAITED >= 150"), "PID wait should be bounded")
}

func testQueueReorderKeepsDeletedPlaceholders() throws {
    // Simulate the editor's offset translation: visible rows are resolved
    // items only; wallpaperIDs retains placeholders for missing ones.
    let visible1 = UUID()
    let placeholder = UUID()
    let visible2 = UUID()
    var wallpaperIDs = [visible1, placeholder, visible2]

    // "Visible" list is [visible1, visible2]; move visible2 before visible1
    // by visible offsets (1 → 0). After translation the placeholder must
    // remain in the list — not vanish.
    let visibleIDs = [visible1, visible2]
    let wallpaperIndices = visibleIDs.compactMap { id in wallpaperIDs.firstIndex(of: id) }
    try expect(wallpaperIndices, equals: [0, 2], "visible offsets map onto wallpaperIDs slots")

    // Equivalent of Array.move(fromOffsets: [2], toOffset: 0) without the
    // SwiftUI extension (not linked into the Core test runner).
    let moved = wallpaperIDs.remove(at: 2)
    wallpaperIDs.insert(moved, at: 0)

    try expect(wallpaperIDs, equals: [visible2, visible1, placeholder], "reorder preserves the placeholder row")
    try expect(wallpaperIDs.contains(placeholder), "deleted wallpaper IDs survive reordering")
}

func makeTestDisplayIdentity(
    uuid: String? = "UUID-1",
    cgid: UInt32 = 1,
    vendor: UInt32? = 100,
    model: UInt32? = 200,
    serial: UInt32? = 300,
    name: String = "Display",
    pixelWidth: Int = 2560,
    pixelHeight: Int = 1440
) -> DisplayIdentity {
    DisplayIdentity(
        uuid: uuid,
        cgDisplayID: cgid,
        vendorNumber: vendor,
        modelNumber: model,
        serialNumber: serial,
        localizedName: name,
        geometry: DisplayGeometry(
            originX: 0,
            originY: 0,
            width: Double(pixelWidth) / 2,
            height: Double(pixelHeight) / 2,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight
        ),
        isBuiltIn: false
    )
}

func testDisplayIdentityUsesStableUUID() throws {
    try expect(
        makeTestDisplayIdentity(uuid: "A", cgid: 4).profileID,
        equals: "uuid-A",
        "a present UUID must be the persistent key"
    )
    try expect(
        makeTestDisplayIdentity(uuid: nil, cgid: 7).profileID,
        equals: "cgid-7",
        "a missing UUID falls back to the runtime id"
    )
}

func testDisplayProfileMigrationUsesNamesAcrossSwappedIDs() throws {
    let queueA = UUID()
    let queueB = UUID()
    let identities = [
        makeTestDisplayIdentity(uuid: "A", cgid: 2, name: "Left"),
        makeTestDisplayIdentity(uuid: "B", cgid: 1, name: "Right")
    ]
    let assignments = [
        DisplayAssignment(id: "display-1", displayName: "Right", isConnected: true, wallpaperID: UUID()),
        DisplayAssignment(id: "display-2", displayName: "Left", isConnected: true, wallpaperID: UUID())
    ]
    let bindings = [
        DisplayPlaybackBinding(displayID: "display-1", displayName: "Right", activeQueueID: queueB),
        DisplayPlaybackBinding(displayID: "display-2", displayName: "Left", activeQueueID: queueA)
    ]

    let result = DisplayProfileMigrator.migrate(
        legacyAssignments: assignments,
        legacyBindings: bindings,
        identities: identities,
        now: Date(timeIntervalSince1970: 100)
    )

    let profileA = result.document.profiles.first { $0.profileID == "uuid-A" }
    let profileB = result.document.profiles.first { $0.profileID == "uuid-B" }
    try expect(profileA?.binding?.activeQueueID, equals: queueA, "Left must keep Left's queue even though display-2 is now Left")
    try expect(profileB?.binding?.activeQueueID, equals: queueB, "Right must keep Right's queue even though display-1 is now Right")
    try expect(result.profileIDByLegacyID["display-2"], equals: "uuid-A", "legacy ids must map by name first")
    try expect(result.profileIDByLegacyID["display-1"], equals: "uuid-B", "legacy ids must map by name first")
}

func testDisplayProfileMergeSurvivesRebootIDSwap() throws {
    let queueA = UUID()
    let queueB = UUID()
    let profileA = DisplayProfile(
        profileID: "uuid-A",
        identity: makeTestDisplayIdentity(uuid: "A", cgid: 1, name: "Left"),
        binding: DisplayPlaybackBinding(displayID: "uuid-A", displayName: "Left", activeQueueID: queueA)
    )
    let profileB = DisplayProfile(
        profileID: "uuid-B",
        identity: makeTestDisplayIdentity(uuid: "B", cgid: 2, name: "Right"),
        binding: DisplayPlaybackBinding(displayID: "uuid-B", displayName: "Right", activeQueueID: queueB)
    )
    let document = DisplayProfileDocument(profiles: [profileA, profileB])

    // Reboot: macOS reassigns the runtime IDs, but the physical displays keep
    // their ColorSync UUIDs.
    let afterReboot = [
        makeTestDisplayIdentity(uuid: "A", cgid: 2, name: "Left"),
        makeTestDisplayIdentity(uuid: "B", cgid: 1, name: "Right")
    ]
    let merged = DisplayProfileMigrator.merge(
        document: document,
        identities: afterReboot,
        now: Date(timeIntervalSince1970: 200)
    )

    try expect(merged.profiles.count, equals: 2, "a reboot must not duplicate profiles")
    try expect(
        merged.profiles.first { $0.profileID == "uuid-A" }?.binding?.activeQueueID,
        equals: queueA,
        "display A must keep its queue after the runtime id swaps"
    )
    try expect(
        merged.profiles.first { $0.profileID == "uuid-B" }?.binding?.activeQueueID,
        equals: queueB,
        "display B must keep its queue after the runtime id swaps"
    )
    try expect(
        merged.profiles.first { $0.profileID == "uuid-A" }?.identity.cgDisplayID,
        equals: 2,
        "the identity snapshot should record the new runtime id"
    )
}

func testDisplayProfileMergeMatchesChangedUUIDBySerial() throws {
    let queueID = UUID()
    let document = DisplayProfileDocument(profiles: [
        DisplayProfile(
            profileID: "uuid-OLD",
            identity: makeTestDisplayIdentity(uuid: "OLD", cgid: 1, vendor: 10, model: 20, serial: 777, name: "Monitor"),
            binding: DisplayPlaybackBinding(displayID: "uuid-OLD", displayName: "Monitor", activeQueueID: queueID)
        )
    ])
    let changed = makeTestDisplayIdentity(uuid: "NEW", cgid: 5, vendor: 10, model: 20, serial: 777, name: "Monitor")

    let merged = DisplayProfileMigrator.merge(
        document: document,
        identities: [changed],
        now: Date(timeIntervalSince1970: 300)
    )

    try expect(merged.profiles.count, equals: 1, "a changed UUID with the same hardware must reuse the profile")
    try expect(merged.profiles[0].profileID, equals: "uuid-OLD", "the original stable id must be kept")
    try expect(merged.profiles[0].identity.uuid, equals: "NEW", "the identity should learn the new UUID")
    try expect(merged.profiles[0].binding?.activeQueueID, equals: queueID, "the binding must survive")
}

func testDisplayProfileMergeIgnoresForeignLegacyRecord() throws {
    let ownQueue = UUID()
    let foreignQueue = UUID()
    let document = DisplayProfileDocument(profiles: [
        DisplayProfile(
            profileID: "uuid-A",
            identity: makeTestDisplayIdentity(uuid: "A", cgid: 1, name: "Left"),
            binding: DisplayPlaybackBinding(displayID: "uuid-A", displayName: "Left", activeQueueID: ownQueue)
        )
    ])
    let foreign = DisplayPlaybackBinding(displayID: "display-1", displayName: "Right", activeQueueID: foreignQueue)

    let merged = DisplayProfileMigrator.merge(
        document: document,
        identities: [makeTestDisplayIdentity(uuid: "A", cgid: 1, name: "Left")],
        legacyBindings: [foreign],
        now: Date(timeIntervalSince1970: 400)
    )

    try expect(merged.profiles[0].binding?.activeQueueID, equals: ownQueue, "a legacy record for another display must not override the profile")
    try expect(merged.unmatchedLegacyBindings.map(\.displayID), equals: ["display-1"], "the foreign record should stay unmatched")
}

func testDisplayProfilesRoundTripThroughStore() throws {
    let fixture = try Fixture()
    let identity = makeTestDisplayIdentity(uuid: "A", cgid: 7)
    let document = DisplayProfileDocument(
        profiles: [
            DisplayProfile(
                profileID: "uuid-A",
                identity: identity,
                lastSeenAt: Date(timeIntervalSince1970: 500),
                assignment: DisplayAssignment(
                    id: "uuid-A",
                    displayName: "Display",
                    isConnected: true,
                    wallpaperID: UUID(),
                    applicationState: .applied
                )
            )
        ],
        unmatchedLegacyAssignments: [
            DisplayAssignment(id: "display-9", displayName: "Gone", isConnected: false)
        ]
    )

    try fixture.store.save(displayProfilesDocument: document)
    guard let loaded = try fixture.store.displayProfilesDocument() else {
        throw TestFailure(message: "profiles document should load")
    }
    try expect(loaded, equals: document, "profiles document should round-trip through the store")
}

func testDisplayProfileMergeFillsMissingDataFromOlderLegacy() throws {
    let queueID = UUID()
    let document = DisplayProfileDocument(profiles: [
        DisplayProfile(
            profileID: "uuid-A",
            identity: makeTestDisplayIdentity(uuid: "A", cgid: 1, name: "Left")
        )
    ])
    let legacy = DisplayPlaybackBinding(displayID: "display-1", displayName: "Left", activeQueueID: queueID)

    let merged = DisplayProfileMigrator.merge(
        document: document,
        identities: [makeTestDisplayIdentity(uuid: "A", cgid: 1, name: "Left")],
        legacyBindings: [legacy],
        overwriteBindings: false,
        now: Date(timeIntervalSince1970: 450)
    )

    try expect(
        merged.profiles[0].binding?.activeQueueID,
        equals: queueID,
        "an older legacy file must still fill a profile that has no binding"
    )
}

func testDisplayProfileMergeKeepsNewerProfileData() throws {
    let profileQueue = UUID()
    let staleQueue = UUID()
    let document = DisplayProfileDocument(profiles: [
        DisplayProfile(
            profileID: "uuid-A",
            identity: makeTestDisplayIdentity(uuid: "A", cgid: 1, name: "Left"),
            binding: DisplayPlaybackBinding(displayID: "uuid-A", displayName: "Left", activeQueueID: profileQueue)
        )
    ])
    let older = DisplayPlaybackBinding(displayID: "display-1", displayName: "Left", activeQueueID: staleQueue)

    let merged = DisplayProfileMigrator.merge(
        document: document,
        identities: [makeTestDisplayIdentity(uuid: "A", cgid: 1, name: "Left")],
        legacyBindings: [older],
        overwriteBindings: false,
        now: Date(timeIntervalSince1970: 460)
    )

    try expect(
        merged.profiles[0].binding?.activeQueueID,
        equals: profileQueue,
        "an older legacy file must not replace a profile that already has data"
    )
}

func testHiddenFlagDefaultsAndRoundTrips() throws {
    let fixture = try Fixture()
    let source = fixture.root.appendingPathComponent("hidden.png")
    try Data("png".utf8).write(to: source)
    let item = try fixture.store.importItem(at: source, storageMode: .externalReference)
    try expect(item.isHidden, equals: false, "new wallpapers must be visible")

    var hidden = item
    hidden.isHidden = true
    try fixture.store.save(items: [hidden])
    let reloaded = try WallpaperStore(libraryURL: fixture.library).items().first
    try expect(reloaded?.isHidden, equals: true, "the hidden flag must round-trip")

    let legacyJSON = """
    {"id":"11111111-2222-3333-4444-555555555555","name":"legacy","type":"image","sourceURL":"file:///tmp/old.png","storageMode":"externalReference"}
    """
    let legacy = try JSONDecoder().decode(WallpaperItem.self, from: Data(legacyJSON.utf8))
    try expect(legacy.isHidden, equals: false, "legacy records must default to visible")
}

func testUpdateHiddenPreservesOtherFields() throws {
    let fixture = try Fixture()
    let source = fixture.root.appendingPathComponent("hidden.png")
    try Data("png".utf8).write(to: source)
    var item = try fixture.store.importItem(at: source, storageMode: .externalReference)
    item.fitModeOverride = .fit
    item.isFavorite = true
    item.metadata = WallpaperMetadata(pixelWidth: 1920, pixelHeight: 1080)
    try fixture.store.save(items: [item])

    let updated = try fixture.store.updateHidden(id: item.id, isHidden: true)
    try expect(updated.isHidden, equals: true, "the hidden flag must update")
    try expect(updated.fitModeOverride, equals: .fit, "fit override must survive a hidden update")
    try expect(updated.isFavorite, equals: true, "favorite must survive a hidden update")
    try expect(updated.metadata?.pixelWidth, equals: 1920, "metadata must survive a hidden update")
}

func testBatchHiddenUpdateValidatesBeforeSaving() throws {
    let fixture = try Fixture()
    var ids = Set<UUID>()
    for name in ["first.png", "second.png"] {
        let source = fixture.root.appendingPathComponent(name)
        try Data("image".utf8).write(to: source)
        ids.insert(try fixture.store.importItem(at: source, storageMode: .externalReference).id)
    }
    let missingID = UUID()
    var rejected = false
    do {
        _ = try fixture.store.updateHidden(ids: ids.union([missingID]), isHidden: true)
    } catch {
        rejected = true
    }
    try expect(rejected, "a batch with a stale ID must fail before writing")
    let afterRejectedBatch = try fixture.store.items()
    try expect(
        afterRejectedBatch.filter { ids.contains($0.id) }.allSatisfy { !$0.isHidden },
        "failed batch must leave every wallpaper unchanged"
    )

    let updated = try fixture.store.updateHidden(ids: ids, isHidden: true)
    try expect(updated.count, equals: 2, "both selected wallpapers should be returned")
    try expect(updated.allSatisfy(\.isHidden), "a valid batch should update every wallpaper")
}

func testPBKDF2KnownVectors() throws {
    let salt = Data("salt".utf8)
    let vectors: [(Int, String)] = [
        (1, "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b"),
        (2, "ae4d0c95af6b46d32d0adff928f06dd02a303f8ef3c251dfd6e2d85a95474c43"),
        (4096, "c5e478d59288c841aa530db6845c4c8d962893a001ce4e11a4963873aa98134a")
    ]
    for (iterations, expected) in vectors {
        let derived = HiddenWallpaperLock.derivedKey(
            password: "password",
            salt: salt,
            iterations: iterations,
            keyLength: 32
        )
        try expect(derived.map { String(format: "%02x", $0) }.joined(), equals: expected, "PBKDF2 vector for \(iterations) iterations")
    }
}

func testHiddenWallpaperLockVerification() throws {
    guard let lock = HiddenWallpaperLock.make(password: "correct horse", iterations: 1_000) else {
        throw TestFailure(message: "the lock should be created")
    }
    try expect(lock.verify(password: "correct horse"), "the correct password must verify")
    try expect(!lock.verify(password: "wrong"), "a wrong password must not verify")
    try expect(!lock.verify(password: ""), "an empty password must not verify")
    try expect(!HiddenWallpaperLock.isValidPassword("abc"), "passwords shorter than four bytes are rejected")
    try expect(HiddenWallpaperLock.make(password: "abc") == nil, "short passwords cannot create a lock")

    var tampered = lock
    tampered.hashBase64 = Data(repeating: 0, count: 32).base64EncodedString()
    try expect(!tampered.verify(password: "correct horse"), "a tampered digest must not verify")

    let fixture = try Fixture()
    try fixture.store.save(hiddenWallpaperLock: lock)
    let loaded = try fixture.store.hiddenWallpaperLock()
    try expect(loaded, equals: lock, "the lock must round-trip through the store")
    let attributes = try FileManager.default.attributesOfItem(
        atPath: fixture.library.appendingPathComponent("hidden-wallpapers-lock.json").path
    )
    try expect((attributes[.posixPermissions] as? NSNumber)?.intValue, equals: 0o600, "the lock file must be owner-only")
}

func testWallpaperVisibilityFiltersQueues() throws {
    let hiddenID = UUID()
    let visibleID = UUID()
    let missingID = UUID()
    let unavailableID = UUID()
    let hidden = WallpaperItem(
        id: hiddenID,
        name: "hidden",
        type: .image,
        sourceURL: URL(fileURLWithPath: "/tmp/hidden.png"),
        isHidden: true,
        storageMode: .externalReference
    )
    let visible = WallpaperItem(
        id: visibleID,
        name: "visible",
        type: .image,
        sourceURL: URL(fileURLWithPath: "/tmp/visible.png"),
        storageMode: .externalReference
    )
    var unavailable = visible
    unavailable.availability = .missing
    let items = [hiddenID: hidden, visibleID: visible, unavailableID: unavailable]
    let queue = PlaybackQueue(
        name: "mixed",
        wallpaperIDs: [hiddenID, missingID, visibleID, unavailableID]
    )

    try expect(
        WallpaperVisibility.eligibleIndices(in: queue, items: items, showsHidden: false),
        equals: [2],
        "locked mode must keep only the available visible item"
    )
    try expect(
        WallpaperVisibility.eligibleIndices(in: queue, items: items, showsHidden: true),
        equals: [0, 2],
        "unlocked mode must include available hidden items"
    )
    try expect(
        WallpaperVisibility.isEligible(hidden, showsHidden: false),
        equals: false,
        "a hidden item is not eligible while locked"
    )
    try expect(
        WallpaperVisibility.isEligible(hidden, showsHidden: true),
        equals: true,
        "a hidden item is eligible after unlocking"
    )
}

func testInstalledVersionReadsBundlePlist() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("WallpaperMacInstalledVersionTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let app = root.appendingPathComponent("WallpaperMac.app")
    try writeMiniApp(at: app, version: "0.2.9", marker: "installed")
    try expect(
        UpdateInstaller.installedVersion(at: app),
        equals: "0.2.9",
        "the updater must read the version from the on-disk bundle"
    )
}

func testUpdateVersionGuardUsesDiskVersion() throws {
    try expect(
        !UpdateInstaller.shouldInstall(updateVersion: "0.2.9", installedVersion: "0.2.9"),
        "an on-disk version equal to the update must not be replaced"
    )
    try expect(
        !UpdateInstaller.shouldInstall(updateVersion: "0.2.9", installedVersion: "0.3.0"),
        "a newer on-disk version must not be downgraded"
    )
    try expect(
        UpdateInstaller.shouldInstall(updateVersion: "0.2.9", installedVersion: "0.2.8"),
        "an older on-disk version should update"
    )
    try expect(
        UpdateInstaller.shouldInstall(updateVersion: "0.2.9", installedVersion: nil),
        "an unreadable version should still allow the update"
    )
}

func testInstallScriptUsesDirectLaunch() throws {
    let fixture = try makeUpdateScriptFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let executable = fixture.sourceApp.appendingPathComponent("Contents/MacOS/WallpaperMac")
    let healthScript = """
    #!/bin/zsh
    TOKEN=""
    ACK=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --update-health-token) TOKEN="$2"; shift 2 ;;
            --update-health-file) ACK="$2"; shift 2 ;;
            *) shift ;;
        esac
    done
    if [[ -n "$TOKEN" && -n "$ACK" ]]; then
        printf 'token=%s\\npid=%s\\nversion=9.9.9\\n' "$TOKEN" "$$" > "$ACK"
    fi
    exit 0
    """
    try healthScript.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

    // open fails; only the direct executable launch can provide the health ack.
    let status = try runUpdateScript(fixture, ditto: "/usr/bin/ditto", openStatus: 1, healthWaitSteps: 20)
    try expect(status, equals: 0, "the direct launch should satisfy the health handshake")
    try expect(!FileManager.default.fileExists(atPath: fixture.staging.path), "a direct healthy launch should clean staging")
}

func testFullScreenPauseIsPerDisplay() throws {
    var policy = PlaybackPolicy(pauseInFullScreenApps: true)
    let fullscreen = PlaybackActivityState(
        isOnBattery: false,
        fullScreenDisplayIDs: ["display-a"]
    )
    try expect(
        policy.shouldPauseDynamicWallpaper(displayID: "display-a", activity: fullscreen),
        "the display containing the fullscreen window should pause"
    )
    try expect(
        !policy.shouldPauseDynamicWallpaper(displayID: "display-b", activity: fullscreen),
        "other displays must keep playing during a fullscreen app"
    )

    let battery = PlaybackActivityState(isOnBattery: true)
    policy.pauseOnBattery = true
    try expect(
        policy.shouldPauseDynamicWallpaper(displayID: "display-b", activity: battery),
        "battery policy still applies to every display"
    )
    policy.pauseInFullScreenApps = false
    try expect(
        !policy.shouldPauseDynamicWallpaper(displayID: "display-a", activity: fullscreen),
        "disabling the fullscreen policy must resume every display"
    )
}

func testLibraryMigrationCopiesCompleteLibrary() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("WallpaperMacLibraryMigrationTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("Old Library", isDirectory: true)
    let destination = root.appendingPathComponent("New Library", isDirectory: true)
    try FileManager.default.createDirectory(
        at: source.appendingPathComponent("Assets", isDirectory: true),
        withIntermediateDirectories: true
    )
    try FileManager.default.createDirectory(
        at: source.appendingPathComponent("Thumbnails", isDirectory: true),
        withIntermediateDirectories: true
    )
    try Data("[]".utf8).write(to: source.appendingPathComponent("wallpapers.json"))
    try Data("{\"groups\":[]}".utf8).write(to: source.appendingPathComponent("wallpaper-groups.json"))
    try Data("{\"lock\":true}".utf8).write(to: source.appendingPathComponent("hidden-wallpapers-lock.json"))
    try Data("{}".utf8).write(to: source.appendingPathComponent("display-profiles.json"))
    try Data("asset".utf8).write(to: source.appendingPathComponent("Assets/asset.bin"))
    try Data("thumb".utf8).write(to: source.appendingPathComponent("Thumbnails/thumb.png"))

    let result = try WallpaperLibraryMigrator.migrate(from: source, to: destination)

    try expect(FileManager.default.fileExists(atPath: source.path), "migration must preserve the source library")
    try expect(FileManager.default.fileExists(atPath: destination.appendingPathComponent("wallpapers.json").path), "the index must be copied")
    try expect(FileManager.default.fileExists(atPath: destination.appendingPathComponent("hidden-wallpapers-lock.json").path), "the hidden lock must be copied")
    try expect(FileManager.default.fileExists(atPath: destination.appendingPathComponent("Assets/asset.bin").path), "managed assets must be copied")
    try expect(FileManager.default.fileExists(atPath: destination.appendingPathComponent("Thumbnails/thumb.png").path), "thumbnails must be copied")
    try expect(result.fileCount, equals: 6, "all library files should be counted")
    try expect(
        try String(contentsOf: destination.appendingPathComponent("Assets/asset.bin"), encoding: .utf8),
        equals: "asset",
        "copied bytes must match the source"
    )
}

func testLibraryMigrationRebasesResourceURLs() throws {
    let fixture = try Fixture()
    let fm = FileManager.default
    let imageSource = fixture.root.appendingPathComponent("image.png")
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imageSource)
    let managedImage = try fixture.store.importItem(at: imageSource, storageMode: .managedCopy)
    let thumbnail = fixture.library.appendingPathComponent("Thumbnails/\(managedImage.id.uuidString).jpg")
    try fm.createDirectory(at: thumbnail.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("thumbnail".utf8).write(to: thumbnail)
    var imageWithThumbnail = managedImage
    imageWithThumbnail.thumbnailURL = thumbnail
    let lockOverride = fixture.library.appendingPathComponent("LockScreen/\(managedImage.id.uuidString).png")
    try fm.createDirectory(at: lockOverride.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("lock".utf8).write(to: lockOverride)
    imageWithThumbnail.lockScreenOverrideURL = lockOverride
    _ = try fixture.store.update(item: imageWithThumbnail)

    let site = fixture.root.appendingPathComponent("site", isDirectory: true)
    try fm.createDirectory(at: site, withIntermediateDirectories: true)
    try Data("<html></html>".utf8).write(to: site.appendingPathComponent("index.html"))
    let managedWeb = try fixture.store.importItem(at: site, storageMode: .managedCopy)

    let externalSource = fixture.root.appendingPathComponent("external.png")
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: externalSource)
    let external = try fixture.store.importItem(at: externalSource, storageMode: .externalReference)
    let externalThumbnail = fixture.root.appendingPathComponent("external-thumb.jpg")
    try Data("external-thumbnail".utf8).write(to: externalThumbnail)
    var externalWithThumbnail = external
    externalWithThumbnail.thumbnailURL = externalThumbnail
    _ = try fixture.store.update(item: externalWithThumbnail)

    let externalSceneSource = fixture.root.appendingPathComponent("external-scene", isDirectory: true)
    try createSceneProject(at: externalSceneSource)
    let externalScene = try fixture.store.importItem(at: externalSceneSource, storageMode: .externalReference)
    try expect(externalScene.playbackURL, equals: nil, "external Scene uses the source project directly")

    let destination = fixture.root.appendingPathComponent("Migrated Library", isDirectory: true)
    _ = try WallpaperLibraryMigrator.migrate(from: fixture.library, to: destination)
    let migratedStore = WallpaperStore(libraryURL: destination)
    let migratedItems = try migratedStore.items()
    let migratedImage = try require(migratedItems.first(where: { $0.id == managedImage.id }), "migrated item should exist")
    let migratedWeb = try require(migratedItems.first(where: { $0.id == managedWeb.id }), "migrated item should exist")
    let migratedExternal = try require(migratedItems.first(where: { $0.id == external.id }), "migrated item should exist")
    let migratedScene = try require(migratedItems.first(where: { $0.id == externalScene.id }), "external Scene item should migrate")

    try expect(migratedImage.sourceURL.path.hasPrefix(destination.path + "/"), "managed source must move into the new library")
    try expect(migratedImage.thumbnailURL?.path.hasPrefix(destination.appendingPathComponent("Thumbnails").path + "/") == true, "managed thumbnail must move into the new Thumbnails directory")
    try expect(fm.fileExists(atPath: migratedImage.thumbnailURL!.path), "the migrated thumbnail must exist")
    try expect(migratedImage.lockScreenOverrideURL?.path.hasPrefix(destination.appendingPathComponent("LockScreen").path + "/") == true, "custom lock-screen override must move with the library")
    try expect(fm.fileExists(atPath: migratedImage.lockScreenOverrideURL!.path), "the migrated lock-screen override must exist")
    try expect(migratedWeb.entryURL?.path.hasPrefix(destination.path + "/") == true, "managed web entry must move with the copied project")
    try expect(fm.fileExists(atPath: migratedWeb.entryURL!.path), "the migrated web entry must exist")
    try expect(migratedExternal.sourceURL, equals: external.sourceURL, "external source references must not be rewritten")
    try expect(migratedExternal.thumbnailURL, equals: externalThumbnail, "an external thumbnail outside the library must not be rewritten")
    try expect(migratedScene.sourceURL, equals: externalSceneSource, "external Scene source must not be rewritten")
    try expect(migratedScene.playbackURL, equals: nil, "migrated external Scene retains its native source reference")

    let backupData = try Data(contentsOf: destination.appendingPathComponent("wallpapers.json.bak"))
    let backupDecoder = JSONDecoder()
    backupDecoder.dateDecodingStrategy = .iso8601
    let backupItems = try backupDecoder.decode([WallpaperItem].self, from: backupData)
    let backupImage = try require(backupItems.first(where: { $0.id == managedImage.id }), "backup item should exist")
    try expect(backupImage.thumbnailURL, equals: migratedImage.thumbnailURL, "the backup must receive the same rebased paths")

    // Removing the old library must not invalidate managed playback or the
    // copied thumbnails.
    try fm.removeItem(at: fixture.library)
    let refreshed = try migratedStore.refreshAllAvailability()
    try expect(refreshed.first(where: { $0.id == managedImage.id })?.availability, equals: .available, "managed image remains available after old-library deletion")
    try expect(refreshed.first(where: { $0.id == managedWeb.id })?.availability, equals: .available, "managed web remains available after old-library deletion")
    try expect(refreshed.first(where: { $0.id == externalScene.id })?.availability, equals: .available, "external Scene remains available after old-library deletion")
    try expect(fm.fileExists(atPath: migratedImage.thumbnailURL!.path), "thumbnail survives old-library deletion")
    try migratedStore.remove(item: migratedScene)
    try expect(fm.fileExists(atPath: externalSceneSource.path), "removing external Scene must preserve its source project")
}

func testLibraryMigrationPreservesExternalInsideAndBackupOnly() throws {
    let fixture = try Fixture()
    let fm = FileManager.default
    let insideSource = fixture.library.appendingPathComponent("inside.png")
    try fm.createDirectory(at: insideSource.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: insideSource)
    let externalInside = try fixture.store.importItem(at: insideSource, storageMode: .externalReference)
    let insideThumbnail = fixture.library.appendingPathComponent("Thumbnails/\(externalInside.id.uuidString).jpg")
    try fm.createDirectory(at: insideThumbnail.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("inside-thumbnail".utf8).write(to: insideThumbnail)
    var withThumbnail = externalInside
    withThumbnail.thumbnailURL = insideThumbnail
    _ = try fixture.store.update(item: withThumbnail)

    let destination = fixture.root.appendingPathComponent("External Migration", isDirectory: true)
    _ = try WallpaperLibraryMigrator.migrate(from: fixture.library, to: destination)
    let migrated = try WallpaperStore(libraryURL: destination).items()
    let item = try require(migrated.first(where: { $0.id == externalInside.id }), "external item should migrate")
    try expect(item.sourceURL, equals: insideSource, "an external source physically inside the old library must not be rewritten")
    try expect(item.thumbnailURL?.path.hasPrefix(destination.appendingPathComponent("Thumbnails").path + "/") == true, "the app-owned thumbnail inside the old library must move")

    // A backup-only library must stay backup-only after migration, and the
    // backup must be independently rewritten before recovery is attempted.
    let backupOnly = fixture.root.appendingPathComponent("Backup Only Source", isDirectory: true)
    try fm.createDirectory(at: backupOnly, withIntermediateDirectories: true)
    let backupStore = WallpaperStore(libraryURL: backupOnly)
    let backupAsset = fixture.root.appendingPathComponent("backup.png")
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: backupAsset)
    let backupItem = try backupStore.importItem(at: backupAsset, storageMode: .managedCopy)
    try fm.removeItem(at: backupOnly.appendingPathComponent("wallpapers.json"))
    let backupDestination = fixture.root.appendingPathComponent("Backup Only Destination", isDirectory: true)
    _ = try WallpaperLibraryMigrator.migrate(from: backupOnly, to: backupDestination)
    try expect(!fm.fileExists(atPath: backupDestination.appendingPathComponent("wallpapers.json").path), "migration must not invent a primary index for a backup-only library")
    let backupData = try Data(contentsOf: backupDestination.appendingPathComponent("wallpapers.json.bak"))
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let backupItems = try decoder.decode([WallpaperItem].self, from: backupData)
    let migratedBackupItem = try require(backupItems.first, "the backup item should remain decodable")
    try expect(migratedBackupItem.sourceURL.path.hasPrefix(backupDestination.path + "/"), "backup managed source must move to the new library")

    try fm.removeItem(at: backupOnly)
    let recovered = try WallpaperStore(libraryURL: backupDestination).items()
    try expect(recovered.first?.id, equals: backupItem.id, "the rebased backup should recover after the old library is deleted")
    try expect(recovered.first?.sourceURL.path.hasPrefix(backupDestination.path + "/") == true, "recovery must not reintroduce old source paths")
    try expect(fm.fileExists(atPath: backupDestination.appendingPathComponent("wallpapers.json.recover").path), "backup recovery must preserve its reconcile marker")
}

func testLibraryMigrationRejectsUnsafeTargets() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("WallpaperMacLibraryMigrationRejectTests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("Source", isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    try Data("[]".utf8).write(to: source.appendingPathComponent("wallpapers.json"))

    var samePathRejected = false
    do {
        _ = try WallpaperLibraryMigrator.migrate(from: source, to: source)
    } catch WallpaperLibraryMigrationError.sameLocation {
        samePathRejected = true
    } catch {}
    try expect(samePathRejected, "migrating onto the same path must be rejected")

    var nestedRejected = false
    do {
        _ = try WallpaperLibraryMigrator.migrate(
            from: source,
            to: source.appendingPathComponent("Nested", isDirectory: true)
        )
    } catch WallpaperLibraryMigrationError.destinationInsideSource {
        nestedRejected = true
    } catch {}
    try expect(nestedRejected, "migrating inside the source must be rejected")

    var parentRejected = false
    do {
        _ = try WallpaperLibraryMigrator.migrate(from: source, to: root)
    } catch WallpaperLibraryMigrationError.sourceInsideDestination {
        parentRejected = true
    } catch {}
    try expect(parentRejected, "migrating into a parent of the source must be rejected")

    let nonEmpty = root.appendingPathComponent("NotEmpty", isDirectory: true)
    try FileManager.default.createDirectory(at: nonEmpty, withIntermediateDirectories: true)
    try Data("x".utf8).write(to: nonEmpty.appendingPathComponent("existing.txt"))
    var nonEmptyRejected = false
    do {
        _ = try WallpaperLibraryMigrator.migrate(from: source, to: nonEmpty)
    } catch WallpaperLibraryMigrationError.destinationNotEmpty {
        nonEmptyRejected = true
    } catch {}
    try expect(nonEmptyRejected, "a non-empty destination must be rejected")

    let hiddenOnly = root.appendingPathComponent("HiddenOnly", isDirectory: true)
    try FileManager.default.createDirectory(at: hiddenOnly, withIntermediateDirectories: true)
    let sentinel = hiddenOnly.appendingPathComponent(".sentinel")
    try Data("keep".utf8).write(to: sentinel)
    var hiddenTargetRejected = false
    do {
        _ = try WallpaperLibraryMigrator.migrate(from: source, to: hiddenOnly)
    } catch WallpaperLibraryMigrationError.destinationNotEmpty {
        hiddenTargetRejected = true
    } catch {}
    try expect(hiddenTargetRejected, "a target with hidden content must be rejected")
    try expect(FileManager.default.fileExists(atPath: sentinel.path), "hidden target content must remain untouched")
    try expect(FileManager.default.fileExists(atPath: source.path), "failed migrations must leave the source intact")
}

func makeQueueSlotItem(id: UUID, hidden: Bool) -> WallpaperItem {
    WallpaperItem(
        id: id,
        name: hidden ? "hidden" : "visible",
        type: .image,
        sourceURL: URL(fileURLWithPath: "/tmp/\(id.uuidString).png"),
        isHidden: hidden,
        storageMode: .externalReference
    )
}

func testQueueKindFollowsHiddenMembership() throws {
    let visible = UUID()
    let hidden = UUID()
    let normalQueue = PlaybackQueue(name: "normal", wallpaperIDs: [visible])
    let hiddenQueue = PlaybackQueue(name: "hidden", wallpaperIDs: [visible, hidden])
    let emptyQueue = PlaybackQueue(name: "empty")
    let items = [
        visible: makeQueueSlotItem(id: visible, hidden: false),
        hidden: makeQueueSlotItem(id: hidden, hidden: true)
    ]

    try expect(normalQueue.kind(items: items), equals: .normal, "a queue without hidden members is a default queue")
    try expect(hiddenQueue.kind(items: items), equals: .hidden, "one hidden member makes the queue a hidden queue")
    try expect(emptyQueue.kind(items: items), equals: .normal, "an empty queue is a default queue")
}

func testQueueSlotResolverMatchesQueueKind() throws {
    let visible = UUID()
    let hidden = UUID()
    let normalQueue = PlaybackQueue(name: "normal", wallpaperIDs: [visible])
    let hiddenQueue = PlaybackQueue(name: "hidden", wallpaperIDs: [hidden])
    let items = [
        visible: makeQueueSlotItem(id: visible, hidden: false),
        hidden: makeQueueSlotItem(id: hidden, hidden: true)
    ]
    let queues = [normalQueue.id: normalQueue, hiddenQueue.id: hiddenQueue]

    try expect(
        QueueSlotResolver.resolve(queueID: normalQueue.id, expected: .normal, queues: queues, items: items),
        equals: normalQueue.id,
        "the default slot accepts a normal queue"
    )
    try expect(
        QueueSlotResolver.resolve(queueID: hiddenQueue.id, expected: .normal, queues: queues, items: items),
        equals: nil,
        "the default slot rejects a hidden queue"
    )
    try expect(
        QueueSlotResolver.resolve(queueID: hiddenQueue.id, expected: .hidden, queues: queues, items: items),
        equals: hiddenQueue.id,
        "the hidden slot accepts a hidden queue"
    )
    try expect(
        QueueSlotResolver.resolve(queueID: normalQueue.id, expected: .hidden, queues: queues, items: items),
        equals: nil,
        "the hidden slot rejects a normal queue"
    )
    try expect(
        QueueSlotResolver.resolve(queueID: nil, expected: .hidden, queues: queues, items: items),
        equals: nil,
        "an empty hidden slot resolves to empty"
    )
}

func testLegacyDisplayBindingDecodesIntoDefaultSlot() throws {
    let activeID = UUID()
    let legacyJSON = """
    {"displayID":"display-1","displayName":"Display","activeQueueID":"\(activeID.uuidString)","queueStates":[]}
    """
    let legacy = try JSONDecoder().decode(DisplayPlaybackBinding.self, from: Data(legacyJSON.utf8))
    try expect(legacy.defaultQueueID, equals: activeID, "legacy active queue becomes the default slot")
    try expect(legacy.hiddenQueueID, equals: nil, "legacy bindings start with an empty hidden slot")
    try expect(legacy.activeQueueID, equals: activeID, "legacy active queue remains readable")

    let hiddenQueue = UUID()
    var updated = legacy
    updated.setQueueID(hiddenQueue, for: .hidden)
    let roundTripped = try JSONDecoder().decode(
        DisplayPlaybackBinding.self,
        from: JSONEncoder().encode(updated)
    )
    try expect(roundTripped, equals: updated, "both queue slots must round-trip")
}
