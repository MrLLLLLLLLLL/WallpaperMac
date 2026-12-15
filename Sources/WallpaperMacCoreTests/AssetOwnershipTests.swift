import Foundation
import WallpaperMacCore

private func writeAssetIndex(_ items: [WallpaperItem], _ fixture: Fixture) throws {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try FileManager.default.createDirectory(at: fixture.library, withIntermediateDirectories: true)
    try encoder.encode(items).write(to: fixture.library.appendingPathComponent("wallpapers.json"))
}

func testExternalSceneRollbackPreservesPreview() throws {
    let fixture = try Fixture()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: fixture.root) }
    let project = fixture.root.appendingPathComponent("Scene")
    try createSceneProject(at: project)
    let preview = project.appendingPathComponent("preview.png")
    let original = try tinyPreviewPNGData()
    try original.write(to: preview)
    try expect(WorkshopImportPlanner.previewImageURL(in: project)?.path, equals: preview.resolvingSymlinksInPath().path, "fixture preview")
    try fm.createDirectory(at: fixture.library.appendingPathComponent("wallpapers.json"), withIntermediateDirectories: true)
    for mode in [StorageMode.externalReference, .managedCopy] {
        var failed = false
        do { _ = try fixture.store.importItem(at: project, storageMode: mode) }
        catch { failed = true }
        try expect(failed, "unreadable index must abort the import")
        try expect(try Data(contentsOf: preview), equals: original, "rollback must not delete source artwork")
        try expect(try fm.contentsOfDirectory(atPath: fixture.library.appendingPathComponent("Assets").path).isEmpty, equals: true, "no partial managed project")
    }
}

func testMalformedAssetOwnership() throws {
    let fixture = try Fixture()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: fixture.root) }
    let assets = fixture.library.appendingPathComponent("Assets")
    let outside = fixture.library.appendingPathComponent("Assets-other")
    try fm.createDirectory(at: outside, withIntermediateDirectories: true)
    let data = Data([10, 20, 30])
    let source = outside.appendingPathComponent("photo.png")
    try data.write(to: source)
    let item = WallpaperItem(name: "bad", type: .image, sourceURL: source, storageMode: .managedCopy)
    try writeAssetIndex([item], fixture)
    _ = try fixture.store.refreshAllAvailability()
    try expect(try Data(contentsOf: source), equals: data, "refresh must not move a foreign source")
    _ = try fixture.store.remove(item: item)
    try expect(try Data(contentsOf: source), equals: data, "removal must not delete a foreign source")
    try fm.createDirectory(at: assets, withIntermediateDirectories: true)
    let link = assets.appendingPathComponent(item.id.uuidString)
    try fm.createSymbolicLink(at: link, withDestinationURL: outside)
    var redirected = item
    redirected.sourceURL = link.appendingPathComponent("photo.png")
    try writeAssetIndex([redirected], fixture)
    _ = try fixture.store.remove(items: [redirected])
    try expect(try Data(contentsOf: source), equals: data, "parent links must not authorize deletion")
    redirected.sourceURL = link.appendingPathComponent("new.png")
    try writeAssetIndex([redirected], fixture)
    var failed = false
    do { _ = try fixture.store.relocate(item: redirected, to: source) } catch { failed = true }
    try expect(failed && !fm.fileExists(atPath: redirected.sourceURL.path), "relocation cannot write through a linked parent")
}

func testStaleSingleRemovalUsesIndexedRecord() throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let source = fixture.root.appendingPathComponent("photo.png")
    let data = Data([42])
    try data.write(to: source)
    let item = try fixture.store.importItem(at: source, storageMode: .managedCopy)
    var stale = item
    stale.sourceURL = source
    let removed = try fixture.store.remove(item: stale)
    try expect(removed.sourceURL, equals: item.sourceURL, "removal must use the persisted record")
    try expect(try Data(contentsOf: source), equals: data, "original retained")
    try expect(!FileManager.default.fileExists(atPath: item.sourceURL.path), "owned copy removed")
}

func testAssetOwnershipRejectsCrossItemCleanup() throws {
    let fixture = try Fixture()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: fixture.root) }
    let original = fixture.root.appendingPathComponent("image.png")
    try Data([17]).write(to: original)
    let owner = try fixture.store.importItem(at: original, storageMode: .managedCopy)
    let thumbnail = fixture.library.appendingPathComponent("Thumbnails/\(owner.id).jpg")
    let cover = fixture.library.appendingPathComponent("LockScreen/\(owner.id).png")
    for url in [thumbnail, cover] {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([71]).write(to: url)
    }
    var invalid = WallpaperItem(name: "wrong owner", type: .image, sourceURL: owner.sourceURL, storageMode: .managedCopy)
    invalid.thumbnailURL = thumbnail
    invalid.lockScreenOverrideURL = cover
    try writeAssetIndex([owner, invalid], fixture)
    _ = try fixture.store.remove(items: [invalid])
    for url in [thumbnail, cover, owner.sourceURL] {
        try expect(fm.fileExists(atPath: url.path), "wrong owner removed \(url.lastPathComponent)")
    }
}

func testLegacyMoveRecoveryAfterIndexFailure() throws {
    let fixture = try Fixture()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: fixture.root) }
    let id = UUID()
    let assets = fixture.library.appendingPathComponent("Assets")
    let directory = assets.appendingPathComponent(id.uuidString)
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    let old = assets.appendingPathComponent("\(id)-photo.png")
    let target = directory.appendingPathComponent("photo.png")
    let orphan = assets.appendingPathComponent("\(UUID())-unused.png")
    let data = Data([31, 32])
    try data.write(to: old)
    try data.write(to: orphan)
    let item = WallpaperItem(id: id, name: "old", type: .image, sourceURL: old, storageMode: .managedCopy)
    try writeAssetIndex([item], fixture)
    // Asset moves are allowed, but the parent of the atomic JSON write is read-only.
    var failed = false
    do {
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: fixture.library.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.library.path) }
        do { _ = try fixture.store.refreshAllAvailability() } catch { failed = true }
    }
    try expect(failed, "failed index commit must propagate")
    try expect(try Data(contentsOf: old), equals: data, "failed index write must roll back the asset")
    try expect(fm.fileExists(atPath: orphan.path), "cleanup must not run on failed migration")
    // Simulate interruption after a successful move, before saving the new path.
    try fm.moveItem(at: old, to: target)
    for _ in 0..<2 {
        let refreshed = try WallpaperStore(libraryURL: fixture.library).refreshAllAvailability()
        try expect(refreshed.first?.sourceURL, equals: target, "restart must replay an interrupted move")
        try expect(try Data(contentsOf: target), equals: data, "bytes survived recovery")
    }
}

func testUnownedLegacyFilesArePreserved() throws {
    let f = try Fixture()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: f.root) }
    let folder = f.library.appendingPathComponent("Assets")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let source = folder.appendingPathComponent("keepme.png")
    try Data([42]).write(to: source)
    let item = WallpaperItem(name: "ambiguous", type: .image, sourceURL: source, storageMode: .managedCopy)
    try writeAssetIndex([item], f)
    _ = try f.store.refreshAllAvailability()
    _ = try f.store.remove(item: item)
    try expect(try Data(contentsOf: source), equals: Data([42]), "non-UUID flat names do not confer ownership")
}

func testLinkedAssetsDoNotAuthorizeCleanup() throws {
    let f = try Fixture()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: f.root) }
    let external = f.root.appendingPathComponent("external")
    try fm.createDirectory(at: external, withIntermediateDirectories: true)
    let source = external.appendingPathComponent("\(UUID())-orphan.png")
    try Data([11]).write(to: source)
    try writeAssetIndex([WallpaperItem(name: "valid", type: .image, sourceURL: source, storageMode: .externalReference)], f)
    try fm.createSymbolicLink(at: f.library.appendingPathComponent("Assets"), withDestinationURL: external)
    _ = try f.store.refreshAllAvailability()
    try expect(try Data(contentsOf: source), equals: Data([11]), "orphan cleanup follows no linked Assets root")
}
