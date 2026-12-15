import Foundation
import WallpaperMacCore

func testBatchImportsPreservePartialSuccess() throws {
    let f = try Fixture()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: f.root) }
    let source = f.root.appendingPathComponent("same.png")
    let bytes = try tinyPreviewPNGData()
    try bytes.write(to: source)
    var old = try f.store.importItem(at: source, storageMode: .externalReference)
    old.name = "edited"
    _ = try f.store.update(item: old)
    var urls = Array(repeating: source, count: 100)
    urls.insert(f.root.appendingPathComponent("missing.png"), at: 1)
    urls.insert(f.root.appendingPathComponent("missing2.png"), at: 50)
    try runAsyncTest {
        let worker = WallpaperStoreWorker(libraryURL: f.library)
        let result = try await worker.importItems(at: urls, entryURL: nil, storageMode: .managedCopy)
        try expect(result.importedIDs.count, equals: 100, "batch successful count")
        try expect(Set(result.importedIDs).count, equals: 100, "each repeated source has its own asset")
        try expect(result.failures.map { $0.components(separatedBy: "：")[0] }, equals: ["missing.png", "missing2.png"], "failure order")
        let items = result.snapshot.items
        try expect(items.first(where: { $0.id == old.id })?.name, equals: "edited", "keep existing edit")
        for item in items {
            try expect(try Data(contentsOf: item.sourceURL), equals: bytes, "all committed resources readable")
        }
        let index = try Data(contentsOf: f.library.appendingPathComponent("wallpapers.json"))
        try expect(try Data(contentsOf: f.library.appendingPathComponent("wallpapers.json.bak")), equals: index, "latest complete backup")
        try expect(try f.store.items().count, equals: 101, "restart after batch")
    }
}

func testBatchCommitFailurePreservesPriorItems() throws {
    let f = try Fixture()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: f.root) }
    let source = f.root.appendingPathComponent("photo.png")
    try tinyPreviewPNGData().write(to: source)
    let old = try f.store.importItem(at: source, storageMode: .managedCopy)
    let indexURL = f.library.appendingPathComponent("wallpapers.json")
    let index = try Data(contentsOf: indexURL)
    try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: f.library.path)
    defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: f.library.path) }
    try runAsyncTest {
        let worker = WallpaperStoreWorker(libraryURL: f.library)
        let result = try await worker.importItems(at: [source, source, source], entryURL: nil, storageMode: .managedCopy)
        try expect(result.importedIDs.isEmpty && result.failures.count == 3, "do not count uncommitted items")
        try expect(try Data(contentsOf: indexURL), equals: index, "prior snapshot preserved")
        let assets = try fm.contentsOfDirectory(atPath: f.library.appendingPathComponent("Assets").path)
        try expect(assets, equals: [old.id.uuidString], "uncommitted resources removed")
    }
}

func testScenePreviewRebasedWithLibrary() throws {
    let f = try Fixture()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: f.root) }
    let source = f.root.appendingPathComponent("Scene")
    try createSceneProject(at: source)
    let bytes = try tinyPreviewPNGData()
    try bytes.write(to: source.appendingPathComponent("preview.png"))
    let owned = try f.store.importItem(at: source, storageMode: .managedCopy)
    let external = try f.store.importItem(at: source, storageMode: .externalReference)
    let target = f.root.appendingPathComponent("moved")
    _ = try WallpaperLibraryMigrator.migrate(from: f.library, to: target)
    try fm.removeItem(at: f.library)
    let store = WallpaperStore(libraryURL: target)
    for pass in 0...1 {
        if pass == 1 { try fm.removeItem(at: target.appendingPathComponent("wallpapers.json")) }
        let items = try store.items()
        guard let preview = items.first(where: { $0.id == owned.id })?.thumbnailURL else {
            throw TestFailure(message: "missing internal preview")
        }
        try expect(try Data(contentsOf: preview), equals: bytes, "managed preview survives old library removal")
        try expect(items.first(where: { $0.id == external.id })?.thumbnailURL, equals: external.thumbnailURL, "keep external preview")
    }
}
