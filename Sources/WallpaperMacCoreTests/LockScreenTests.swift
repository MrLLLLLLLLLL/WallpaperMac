import Foundation
import Darwin
import WallpaperMacCore

func testLockScreenStorageUsesAllocatedBytesAndIgnoresLinks() async throws {
    let root = try Fixture().root
    defer { try? FileManager.default.removeItem(at: root) }
    let fm = FileManager.default
    let cache = LockScreenStorage.systemImageCache(under: root)
    let app = LockScreenStorage.appFiles(under: root)
    let nested = app.appendingPathComponent("Display")
    try expect(try await LockScreenStorage.measure(at: cache), equals: .missing, "missing system directory")
    try fm.createDirectory(at: cache, withIntermediateDirectories: true)
    try expect(try await LockScreenStorage.measure(at: cache),
               equals: .measured(allocatedBytes: 0, fileCount: 0), "empty differs from missing")
    try fm.createDirectory(at: nested, withIntermediateDirectories: true)
    let regular = cache.appendingPathComponent("wallpaper.bmp")
    try Data(repeating: 42, count: 8_195).write(to: regular)
    let sparse = cache.appendingPathComponent("sparse.bmp")
    try Data().write(to: sparse)
    let file = try FileHandle(forWritingTo: sparse)
    try file.truncate(atOffset: 32 * 1_048_576)
    try file.close()
    let appFile = nested.appendingPathComponent("still.png")
    try Data(repeating: 17, count: 32_000).write(to: appFile)
    try fm.createSymbolicLink(at: cache.appendingPathComponent("external.png"), withDestinationURL: appFile)
    let folderLink = cache.appendingPathComponent("external-directory")
    try fm.createSymbolicLink(at: folderLink, withDestinationURL: app)
    try fm.createSymbolicLink(at: cache.appendingPathComponent("cycle"), withDestinationURL: cache)
    try expect(try await LockScreenStorage.measure(at: folderLink), equals: .unavailable, "do not follow a linked root")
    try expect(try await LockScreenStorage.measure(at: regular), equals: .unavailable, "root must be a directory")
    guard case let .measured(cacheBytes, 2) = try await LockScreenStorage.measure(at: cache),
          case let .measured(appBytes, 1) = try await LockScreenStorage.measure(at: app) else {
        throw TestFailure(message: "cache and app files must be counted independently and links ignored")
    }
    try expect(cacheBytes >= 8_195 && cacheBytes < 32 * 1_048_576, "count allocation, not sparse logical size")
    try expect(appBytes >= 32_000, "recursive app measurement includes generated files")

    let moved = root.appendingPathComponent("MovedCache", isDirectory: true)
    try fm.moveItem(at: cache, to: moved)
    try expect(try await LockScreenStorage.measure(at: cache), equals: .missing, "refresh detects a moved directory")
    try fm.createSymbolicLink(at: cache, withDestinationURL: moved)
    try expect(try await LockScreenStorage.measure(at: cache), equals: .unavailable, "refresh rejects replacement symlinks")
    try fm.removeItem(at: cache)
    try fm.moveItem(at: moved, to: cache)
    try expect(try await LockScreenStorage.measure(at: cache),
               equals: .measured(allocatedBytes: cacheBytes, fileCount: 2), "refresh detects a restored directory")

    let cancelled = await withTaskGroup(of: Bool.self) { group in
        group.cancelAll()
        group.addTask {
            do {
                _ = try await LockScreenStorage.measure(at: cache)
                return false
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }
        return await group.next() ?? false
    }
    try expect(cancelled, "cancelling the UI task must cancel its worker")
}

func testAerialSlotRecovery() throws {
    let root = try Fixture().root.resolvingSymlinksInPath()
    defer { try? FileManager.default.removeItem(at: root) }
    let videos = root.appendingPathComponent("Videos")
    let backups = root.appendingPathComponent("Backups")
    let store = AerialSlotStore(videos: videos, backups: backups)
    let movie = root.appendingPathComponent("loop.mov")
    let first = videos.appendingPathComponent("\(UUID()).mov")
    let second = videos.appendingPathComponent("\(UUID()).mov")
    let unrelated = videos.appendingPathComponent("personal.mov")
    try FileManager.default.createDirectory(at: videos, withIntermediateDirectories: true)
    try Data("loop".utf8).write(to: movie)
    try Data("other".utf8).write(to: unrelated)
    do {
        try store.install(movie)
        throw TestFailure(message: "missing Apple downloads must be reported")
    } catch AerialSlotStore.Failure.noDownload {}
    try Data("first".utf8).write(to: first)
    try Data("second".utf8).write(to: second)
    func setTag(_ tag: String, _ url: URL, _ value: String) throws {
        let data = Data(value.utf8)
        let code = data.withUnsafeBytes { setxattr(url.path, tag, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }
        try expect(code == 0, "could not set the test download attribute")
    }
    func getTag(_ tag: String, _ url: URL) -> String? {
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = getxattr(url.path, tag, &buffer, buffer.count, 0, XATTR_NOFOLLOW)
        return count < 0 ? nil : String(bytes: buffer.prefix(count), encoding: .utf8)
    }
    try setTag("SourceURL", first, "sample:first")
    try setTag("SourceURL", second, "sample:second")
    try setTag("LastETag", first, "a")
    try store.install(movie)
    try expect(try Data(contentsOf: first), equals: Data("loop".utf8), "first slot installed")
    try expect(try Data(contentsOf: second), equals: Data("loop".utf8), "second slot installed")
    try expect(try Data(contentsOf: unrelated), equals: Data("other".utf8), "ignore unrelated movies")
    try expect(getTag("SourceURL", first), equals: "sample:first", "keep first slot's own download URL")
    try expect(getTag("SourceURL", second), equals: "sample:second", "keep second slot's own download URL")
    try expect(getTag("LastETag", first), equals: "a", "keep ETag so macOS doesn't re-download")
    try Data("replacement".utf8).write(to: movie)
    try store.install(movie)
    try expect(try Data(contentsOf: second), equals: Data("replacement".utf8), "rotation replaces only our installed video")
    let afterCrash = AerialSlotStore(videos: videos, backups: backups)
    try expect(try afterCrash.restore(), equals: 2, "recovery uses the backup files alone")
    try expect(try Data(contentsOf: first), equals: Data("first".utf8), "first original preserved across rotations")
    try expect(try Data(contentsOf: second), equals: Data("second".utf8), "second original preserved")
    try expect(try afterCrash.restore(), equals: 0, "repeated restore is harmless")

    try store.install(movie)
    try Data("external".utf8).write(to: first, options: .atomic)
    do {
        try store.restore()
        throw TestFailure(message: "must report a changed slot")
    } catch AerialSlotStore.Failure.changed {}
    try expect(try Data(contentsOf: first), equals: Data("external".utf8), "new system download must win")
    try expect(try Data(contentsOf: second), equals: Data("second".utf8), "one conflict must not block other restores")
    for _ in 0..<5 {
        do { try store.install(movie); throw TestFailure(message: "do not re-adopt the external replacement") }
        catch AerialSlotStore.Failure.changed {}
        do { try store.restore(); throw TestFailure(message: "do not overwrite the external replacement") }
        catch AerialSlotStore.Failure.changed {}
    }
    try expect(try FileManager.default.contentsOfDirectory(atPath: backups.path), equals: [first.lastPathComponent],
               "repeated conflicts keep exactly one original, not a stream of .saved files")
}

func testAerialFilesStayBoundedWhenRotating() throws {
    let root = try Fixture().root.resolvingSymlinksInPath()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: root) }
    let videos = root.appendingPathComponent("Videos")
    let backups = root.appendingPathComponent("Backups")
    let movie = root.appendingPathComponent("source.mov")
    let store = AerialSlotStore(videos: videos, backups: backups)
    try fm.createDirectory(at: videos, withIntermediateDirectories: true)
    let names = (0..<3).map { _ in "\(UUID()).mov" }.sorted()
    for name in names { try Data(name.utf8).write(to: videos.appendingPathComponent(name)) }
    for index in 0..<100 {
        let bytes = Data(repeating: UInt8(index), count: 16_384)
        try bytes.write(to: movie, options: .atomic)
        try store.install(movie)
        try expect(try fm.contentsOfDirectory(atPath: videos.path).sorted(), equals: names, "fixed slot count")
        try expect(try fm.contentsOfDirectory(atPath: backups.path).sorted(), equals: names, "one original per slot, no scratch files")
        for name in names {
            try expect(try Data(contentsOf: videos.appendingPathComponent(name)), equals: bytes, "latest source is installed")
            try expect(try Data(contentsOf: backups.appendingPathComponent(name)), equals: Data(name.utf8), "no backup churn")
        }
    }
    let removed = videos.appendingPathComponent(names[0])
    try fm.removeItem(at: removed)
    do {
        try store.install(movie)
        throw TestFailure(message: "must detect a removed Aerial before installing another rotation")
    } catch AerialSlotStore.Failure.changed {}
    do {
        try store.restore()
        throw TestFailure(message: "must report the missing download")
    } catch AerialSlotStore.Failure.changed {}
    try expect(!fm.fileExists(atPath: removed.path), "don't recreate an externally removed download")
    try expect(try fm.contentsOfDirectory(atPath: backups.path), equals: [names[0]], "retain only the unresolved backup")
    for name in names.dropFirst() {
        try expect(try Data(contentsOf: videos.appendingPathComponent(name)), equals: Data(name.utf8), "restore remaining originals")
    }
}

func testAerialClearsOnlyInterruptedStaging() throws {
    let root = try Fixture().root.resolvingSymlinksInPath()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: root) }
    let videos = root.appendingPathComponent("Videos")
    let backups = root.appendingPathComponent("Backups")
    let store = AerialSlotStore(videos: videos, backups: backups)
    try fm.createDirectory(at: videos, withIntermediateDirectories: true)
    try fm.createDirectory(at: backups, withIntermediateDirectories: true)
    let uuid = UUID().uuidString
    let slot = videos.appendingPathComponent("\(uuid).mov")
    let original = backups.appendingPathComponent(slot.lastPathComponent)
    try Data("original".utf8).write(to: slot)
    try fm.copyItem(at: slot, to: original)
    var info = stat()
    try expect(lstat(slot.path, &info) == 0, "stat fixture Aerial")
    let originSignature = Data("\(info.st_ino)-\(info.st_size)-\(info.st_mtimespec.tv_sec)-\(info.st_mtimespec.tv_nsec)".utf8)
    let tagResult = originSignature.withUnsafeBytes {
        setxattr(original.path, "com.wallpapermac.aerial.original", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
    }
    try expect(tagResult == 0, "mark the original's backup as staged before replacement")
    let partial = backups.appendingPathComponent(".\(UUID()).partial")
    try Data("partial".utf8).write(to: partial)
    let unrelated = backups.appendingPathComponent(".unknown.partial")
    try Data("keep".utf8).write(to: unrelated)
    let link = backups.appendingPathComponent(".\(UUID()).partial")
    try fm.createSymbolicLink(at: link, withDestinationURL: slot)
    try store.removeInterruptedStaging()
    try expect(!fm.fileExists(atPath: partial.path), "delete interrupted private staging file")
    try expect(fm.fileExists(atPath: unrelated.path) && fm.fileExists(atPath: link.path), "do not follow links or remove unrelated files")
    try expect(try store.restore(), equals: 0, "a crash before the rename doesn't require a restore write")
    try expect(!fm.fileExists(atPath: original.path), "remove the redundant original clone")
    try expect(try Data(contentsOf: slot), equals: Data("original".utf8), "live original was never changed")
}

func testLockScreenWorkspaceLeaseAndBoundedFiles() throws {
    let root = try Fixture().root.resolvingSymlinksInPath()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: root) }
    let storage = LockScreenStorage.appFiles(under: root)
    var first: LockScreenWorkspace? = try LockScreenWorkspace(root: storage)
    do {
        _ = try LockScreenWorkspace(root: storage)
        throw TestFailure(message: "a second instance cannot recover or delete an active encoder's work")
    } catch LockScreenWorkspace.Failure.busy {}
    let work = try first!.makeWorkDirectory()
    let leftover = work.appendingPathComponent("silent.mov")
    try Data("interrupted export".utf8).write(to: leftover)
    let unrelated = work.appendingPathComponent("keep.txt")
    try Data("do not delete".utf8).write(to: unrelated)
    let link = work.appendingPathComponent("loop.mov")
    try fm.createSymbolicLink(at: link, withDestinationURL: unrelated)
    let still = try first!.storeStill(Data("scene frame".utf8))
    for _ in 0..<30 {
        try expect(try first!.storeStill(Data("scene frame".utf8)), equals: still, "identical still content must reuse its URL")
    }
    for i in 0..<30 {
        let changed = try first!.storeStill(Data("other-frame-\(i)".utf8))
        try expect(changed != still, "different still content needs a fresh URL")
        try first!.removeUnusedStills(keeping: [still.path, changed.path])
    }
    try expect(try fm.contentsOfDirectory(atPath: still.deletingLastPathComponent().path).count,
               equals: 2, "retain at most the explicitly referenced stills")
    first = nil // crash releases OS lease, not the files
    let second = try LockScreenWorkspace(root: storage)
    try second.removeInterruptedWork()
    try expect(!fm.fileExists(atPath: leftover.path), "recovery removes interrupted movie")
    try expect(fm.fileExists(atPath: unrelated.path) && fm.fileExists(atPath: link.path), "recovery won't follow links or delete other files")
    try second.removeUnusedStills(keeping: [still.path])
    try expect(try fm.contentsOfDirectory(atPath: still.deletingLastPathComponent().path), equals: [still.lastPathComponent],
               "only referenced still survives recovery")
    try second.removeUnusedStills(keeping: [])
    try expect(!fm.fileExists(atPath: still.path), "no lock stills are kept after restore")
}

func testAerialRollbackAndSymlinks() throws {
    let root = try Fixture().root.resolvingSymlinksInPath()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: root) }
    let videos = root.appendingPathComponent("Videos")
    let store = AerialSlotStore(videos: videos, backups: root.appendingPathComponent("Backups"))
    let first = videos.appendingPathComponent("00000000-0000-0000-0000-000000000001.mov")
    let link = videos.appendingPathComponent("FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF.mov")
    let movie = root.appendingPathComponent("loop.mov")
    try fm.createDirectory(at: videos, withIntermediateDirectories: true)
    try Data("old".utf8).write(to: first)
    try Data("new".utf8).write(to: movie)
    try fm.createSymbolicLink(at: link, withDestinationURL: movie)
    do {
        try store.install(movie)
        throw TestFailure(message: "symlink must not be replaced")
    } catch AerialSlotStore.Failure.unsafeFile {}
    try expect(try Data(contentsOf: first), equals: Data("old".utf8), "roll back already written slot")
    try expect(try fm.destinationOfSymbolicLink(atPath: link.path), equals: movie.path, "symlink preserved")
    try expect(try Data(contentsOf: movie), equals: Data("new".utf8), "symlink target untouched")
}

func testLockScreenCleanupRequiresAStablePreview() async throws {
    let home = try Fixture().root.resolvingSymlinksInPath()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: home) }
    let root = LockScreenStorage.systemImageCache(under: home)
    let trash = home.appendingPathComponent("FixtureTrash")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    try fm.createDirectory(at: trash, withIntermediateDirectories: true)
    // An artificial clock makes ctime old enough without waiting or changing system time.
    let now = Date().addingTimeInterval(7200)
    let source = home.appendingPathComponent("selected.png")
    try Data("selected wallpaper".utf8).write(to: source)
    let stamp = try require(try source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, "fixture date")
    let database = root.appendingPathComponent("cacheVersion.db")
    let unknown = root.appendingPathComponent("unrelated.bmp")
    let nested = root.appendingPathComponent("nested")
    try fm.createDirectory(at: nested, withIntermediateDirectories: true)
    try Data("database".utf8).write(to: database)
    // BMP file header with a little-endian file size of 8192.
    var bitmap = Data([0x42, 0x4d, 0, 32, 0, 0])
    bitmap.append(Data(repeating: 15, count: 8186))
    try bitmap.write(to: unknown)
    func image(_ id: Int, group: String = "1600-2560-0", active: Bool = false, recent: Bool = false) throws -> URL {
        let time = active ? stamp : stamp.addingTimeInterval(-Double(id + 10))
        let name = String(format: "%064llx-%@-%016llx.bmp", Int64(id), group, time.timeIntervalSinceReferenceDate.bitPattern)
        let file = root.appendingPathComponent(name)
        try bitmap.write(to: file)
        let date = now.addingTimeInterval(recent ? -15 : -10_000 + Double(id))
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        return file
    }
    let removable = try image(1)
    let changed = try image(2)
    let removed = try image(3)
    let rejected = try image(4)
    let selected = try image(5, active: true)
    let direct = try image(6)
    let lateSelection = try image(7)
    let invalid = try image(8)
    try Data(repeating: 9, count: 128).write(to: invalid)
    try fm.setAttributes([.modificationDate: now.addingTimeInterval(-10_000)], ofItemAtPath: invalid.path)
    let linked = try image(9)
    try fm.linkItem(at: linked, to: home.appendingPathComponent("hard-link"))
    let symlink = try image(10)
    try fm.removeItem(at: symlink)
    try fm.createSymbolicLink(at: symlink, withDestinationURL: source)
    let recent = try image(11, recent: true)
    let preserved = try [12, 13, 14].map { try image($0) }
    let otherSize = try [15, 16, 17].map { try image($0, group: "2560-1440-0") }
    let recentOnly = try (18...21).map { try image($0, group: "3840-2160-0", recent: true) }
    let nestedImage = nested.appendingPathComponent(removable.lastPathComponent)
    try bitmap.write(to: nestedImage)
    let plan = try await LockScreenCacheCleanup.preview(under: home, protecting: [source, direct], now: now)
    // The recent entry and the last two preserved entries are the newest three.
    try expect(plan.fileCount, equals: 7, "preview excludes the database, active frames, nested files, links and most recent BMPs")
    try expect(plan.allocatedBytes > 0 && fm.fileExists(atPath: removable.path), "preview is read only")
    try bitmap.write(to: changed, options: .atomic)
    try fm.removeItem(at: removed)
    let added = try image(0)
    let result = try await LockScreenCacheCleanup.moveToTrash(
        plan, protecting: [source, direct, lateSelection], now: now,
        trash: { url in
            if url.lastPathComponent == rejected.lastPathComponent { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
        }
    )
    try expect(result.moved, equals: 2, "only unchanged confirmed files move")
    try expect(result.failed, equals: 1, "isolate individual failures")
    try expect(result.firstError?.contains("没有权限") == true, "explain denied moves")
    try expect(result.skipped, equals: 4, "skip changed, vanished, newly active and invalid BMPs")
    try expect(result.movedBytes > 0 && result.movedBytes < plan.allocatedBytes, "moved bytes exclude skipped items")
    try expect(try Data(contentsOf: trash.appendingPathComponent(removable.lastPathComponent)), equals: bitmap, "recoverable fixture trash")
    for url in [changed, rejected, selected, direct, lateSelection, invalid, linked, symlink, recent, added,
                nestedImage, source, database, unknown] + Array(preserved.suffix(2)) + otherSize + recentOnly {
        try expect(fm.fileExists(atPath: url.path), "protected cache item was touched: \(url.lastPathComponent)")
    }

    for id in 22...29 { _ = try image(id, group: "1200-900-0") }
    let stopPlan = try await LockScreenCacheCleanup.preview(under: home, protecting: [source, direct, lateSelection], now: now)
    let stopped = try await Task {
        try await LockScreenCacheCleanup.moveToTrash(
            stopPlan, protecting: [source, direct, lateSelection], now: now,
            trash: { url in
                try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
                withUnsafeCurrentTask { $0?.cancel() }
            }
        )
    }.value
    try expect(stopped.stopped && stopped.moved == 1, "stopping after a move reports the partial result")
    try expect(try fm.contentsOfDirectory(atPath: trash.path).count, equals: 3, "no further moves after cancellation")

    let saved = home.appendingPathComponent("original-cache")
    try fm.moveItem(at: root, to: saved)
    try fm.createSymbolicLink(at: root, withDestinationURL: saved)
    do {
        _ = try await LockScreenCacheCleanup.moveToTrash(plan, protecting: [], now: now, trash: { _ in
            throw TestFailure(message: "must never traverse a redirected cache")
        })
        throw TestFailure(message: "symlinked cache must be rejected")
    } catch LockScreenCacheCleanup.Failure.unavailable {}
    try fm.removeItem(at: root)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    do {
        _ = try await LockScreenCacheCleanup.moveToTrash(plan, protecting: [], now: now, trash: { _ in
            throw TestFailure(message: "must never visit a replacement cache")
        })
        throw TestFailure(message: "a different directory must invalidate the confirmation")
    } catch LockScreenCacheCleanup.Failure.changed {}
}

func testAerialDisplaySelection() throws {
    let first = UUID(), second = UUID(), third = UUID()
    let a = UUID(), b = UUID()
    func binary(_ plist: Any) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
    }
    func wallpaper(_ asset: String, linked: Bool = false) throws -> [String: Any] {
        let choice: [String: Any] = ["Provider": "com.apple.wallpaper.choice.aerials",
                                     "Configuration": try binary(["assetID": asset])]
        return [linked ? "Linked" : "Desktop": ["Content": ["Choices": [choice]]]]
    }
    let standard = ["Desktop": ["Content": ["Choices": [["Provider": "default"]]]]]
    let still = ["Desktop": ["Content": ["Choices": [["Provider": "com.apple.wallpaper.choice.image"]]]]]
    var root: [String: Any] = [
        "AllSpacesAndDisplays": "$null",
        "Displays": [first.uuidString.lowercased(): try wallpaper(a.uuidString, linked: true),
                     second.uuidString: try wallpaper(b.uuidString.lowercased()), third.uuidString: still],
        "Spaces": ["": ["Displays": [first.uuidString: standard]], "old": ["Displays": [third.uuidString: standard]]]
    ]
    let selections = try AerialDisplaySelection(data: binary(root), systemMajorVersion: 26)
    try expect(selections.choice(for: first.uuidString), equals: .movie(a), "linked display by hardware UUID")
    try expect(selections.choice(for: second.uuidString), equals: .movie(b), "independent secondary Aerial")
    try expect(selections.choice(for: third.uuidString), equals: .other, "inactive Spaces cannot override a static selection")
    try expect(selections.choice(for: nil), equals: .unknown, "unknown monitor never gets an arbitrary movie")
    root["AllSpacesAndDisplays"] = try wallpaper(b.uuidString)
    let shared = try AerialDisplaySelection(data: binary(root), systemMajorVersion: 26)
    try expect(shared.choice(for: first.uuidString), equals: .movie(b), "show on all Spaces wins over remembered settings")
    root["AllSpacesAndDisplays"] = standard
    let tahoe = try AerialDisplaySelection(data: binary(root), systemMajorVersion: 26)
    let future = try AerialDisplaySelection(data: binary(root), systemMajorVersion: 27)
    try expect(tahoe.choice(for: nil), equals: .movie(UUID(uuidString: "4C108785-A7BA-422E-9C79-B0129F1D5550")!), "Tahoe default")
    try expect(future.choice(for: nil), equals: .unknown, "no assumption about newer system defaults")
    root["AllSpacesAndDisplays"] = try wallpaper("shuffle-all-aerials")
    let shuffle = try AerialDisplaySelection(data: binary(root), systemMajorVersion: 26)
    try expect(shuffle.choice(for: first.uuidString), equals: .unknown, "shuffle isn't a unique file")
}

func testAerialIndependentSlotRecovery() throws {
    let root = try Fixture().root.resolvingSymlinksInPath()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: root) }
    let videos = root.appendingPathComponent("Videos")
    let backups = root.appendingPathComponent("Backups")
    let store = AerialSlotStore(videos: videos, backups: backups)
    let a = UUID(), b = UUID()
    let first = videos.appendingPathComponent("\(a.uuidString.lowercased()).mov")
    let second = videos.appendingPathComponent("\(b).mov")
    let movie = root.appendingPathComponent("loop.mov")
    try fm.createDirectory(at: videos, withIntermediateDirectories: true)
    try Data("first".utf8).write(to: first)
    try Data("second".utf8).write(to: second)
    try expect(try store.downloadedIDs(), equals: Set([a, b]), "identify actual downloads")
    try Data("primary".utf8).write(to: movie)
    try store.install(movie, in: a)
    try expect(try Data(contentsOf: second), equals: Data("second".utf8), "primary leaves other slots intact")
    try Data("secondary".utf8).write(to: movie)
    try store.install(movie, in: b)
    try expect(try Data(contentsOf: first), equals: Data("primary".utf8), "secondary does not replace primary")
    try expect(try Data(contentsOf: second), equals: Data("secondary".utf8), "independent second source")
    try expect(try store.restore(only: b), equals: 1, "withdraw only secondary")
    try expect(try Data(contentsOf: first), equals: Data("primary".utf8), "secondary release cannot reset primary")
    try expect(try Data(contentsOf: second), equals: Data("second".utf8), "secondary original recovered")
    try fm.removeItem(at: first)
    try store.install(movie, in: b)
    try expect(try store.restore(only: b), equals: 1, "unrelated missing primary cannot block secondary")
    try expect(try fm.contentsOfDirectory(atPath: backups.path), equals: [first.lastPathComponent], "preserve unavailable primary's original")
    do {
        try store.install(movie, in: UUID())
        throw TestFailure(message: "nonexistent slot must not replace any movie")
    } catch AerialSlotStore.Failure.noDownload {}
}
