import Darwin
import Foundation
import WallpaperMacCore

/// A 32x64 top-down BGRA bitmap. Real data is unnecessary for the header guard.
func cacheFixtureBitmap() -> Data {
    var bytes = Data(repeating: 0, count: 54 + 32 * 64 * 4)
    bytes[0] = 0x42
    bytes[1] = 0x4d
    bytes[2] = 54
    bytes[3] = 32
    bytes[10] = 54
    bytes[14] = 40
    bytes[18] = 32
    bytes[22] = 192
    bytes[23] = 255
    bytes[24] = 255
    bytes[25] = 255
    bytes[26] = 1
    bytes[28] = 32
    return bytes
}

private struct CacheFixture {
    let home: URL
    let now = Date().addingTimeInterval(10_800)
    let bitmap = cacheFixtureBitmap()
    let fm = FileManager.default
    var image: URL { LockScreenStorage.systemImageCache(under: home) }
    var aerial: URL { LockScreenStorage.systemAerialCache(under: home) }
    var support: URL { home.appendingPathComponent("Library/Application Support") }

    init() throws {
        home = try Fixture().root.resolvingSymlinksInPath()
    }

    func make(_ directory: URL) throws {
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    @discardableResult
    func file(_ index: Int, in directory: URL, slot: Int = 1, date: Date? = nil, group: String = "2560-1440-0") throws -> URL {
        let stamp = date ?? now.addingTimeInterval(-30_000 + Double(index))
        let name = String(format: "%064llx-%@-%016llx.bmp", Int64(slot), group, stamp.timeIntervalSinceReferenceDate.bitPattern)
        let file = directory.appendingPathComponent(name)
        try bitmap.write(to: file)
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-7_200 + Double(index))], ofItemAtPath: file.path)
        return file
    }

    func preview() async throws -> LockScreenCacheCleanup.Plan {
        try await LockScreenCacheCleanup.preview(under: home, protecting: [], now: now)
    }

    func trim(_ plan: LockScreenCacheCleanup.Plan, max: Int64 = 1, target: Int64 = 0) async throws -> LockScreenCacheCleanup.Result {
        let limits = try require(LockScreenCacheCleanup.Limits(maximumBytes: max, targetBytes: target), "test limits")
        return try await LockScreenCacheCleanup.trimToLimit(plan, limits: limits, protecting: [], now: now)
    }

    func exists(_ file: URL) -> Bool { fm.fileExists(atPath: file.path) }
    func remove() { try? fm.removeItem(at: home) }
}

func testLockScreenCombinedCacheLimits() async throws {
    let f = try CacheFixture()
    defer { f.remove() }
    typealias Limits = LockScreenCacheCleanup.Limits
    for (maximum, target) in [(0, 0), (1, -1), (12, 12), (10, 11)] {
        try expect(Limits(maximumBytes: Int64(maximum), targetBytes: Int64(target)) == nil, "invalid thresholds must never authorize cleanup")
    }
    try expect(try await f.preview().summary.combined, equals: .missing, "extensions may not exist yet")
    try f.make(f.aerial)
    let a = try (1...7).map { try f.file(2 * $0, in: f.aerial) }
    let b = try (1...5).map { try f.file(2 * $0, in: f.aerial, slot: 2) }
    let aerialOnly = try await f.preview()
    try expect(aerialOnly.summary.image, equals: .missing, "Aerial-only installation")
    try expect(aerialOnly.fileCount, equals: 6, "protect three newest pictures per Aerial slot")
    let bytes = try require(aerialOnly.summary.aerial.allocatedBytes, "Aerial allocation") / 12
    try expect(bytes >= Int64(f.bitmap.count), "allocated bytes, not logical bytes")
    try f.make(f.image)
    let i = try (1...5).map { try f.file(2 * $0 - 1, in: f.image, slot: $0) }
    let plan = try await f.preview()
    let total = bytes * 17
    try expect(plan.summary.combined, equals: .measured(allocatedBytes: total, fileCount: 17), "both extensions count toward the cap")
    try expect(plan.fileCount, equals: 8, "one image group plus two independent Aerial groups")
    try expect(try await f.trim(plan, max: total + 1, target: bytes).moved, equals: 0, "no eviction below cap")
    let result = try await f.trim(plan, max: total, target: total - bytes * 3)
    try expect(result.moved, equals: 3, "evict exactly to the chosen lower target at equality")
    try expect(result.movedBytes, equals: bytes * 3, "actual byte count")
    try expect(!f.exists(i[0]) && !f.exists(a[0]) && !f.exists(b[0]) && f.exists(i[1]), "oldest eligible first across directories")
    let after = try await f.preview()
    try expect(after.summary.combined.allocatedBytes, equals: total - bytes * 3, "post-cleanup measurement")
    try expect(try await f.trim(after, max: total, target: 0).moved, equals: 0, "don't keep evicting below high-water mark")
    let result2 = try await f.trim(after)
    try expect(result2.moved, equals: 5, "a zero target only removes remaining eligible files")
    for file in Array(a.suffix(3)) + Array(b.suffix(3)) + Array(i.suffix(3)) {
        try expect(f.exists(file), "target cannot override retained pictures")
    }
    try expect(try await f.preview().fileCount, equals: 0, "no retry loop when only protected files remain")
}

func testLockScreenCacheProtectsLiveMoviesAndOpenFiles() async throws {
    let f = try CacheFixture()
    defer { f.remove() }
    let backups = LockScreenStorage.aerialBackups(in: LockScreenStorage.appFiles(under: f.support))
    let videos = LockScreenStorage.aerialVideos(under: f.support)
    try [backups, videos, f.aerial].forEach(f.make)
    let live = videos.appendingPathComponent("\(UUID()).mov")
    let original = backups.appendingPathComponent(live.lastPathComponent)
    try Data("active".utf8).write(to: live)
    try Data("recovery".utf8).write(to: original)
    let stamp = Date().addingTimeInterval(-86_400)
    try f.fm.setAttributes([.modificationDate: stamp], ofItemAtPath: live.path)
    try f.fm.setAttributes([.modificationDate: stamp.addingTimeInterval(8)], ofItemAtPath: original.path)
    let active = try f.file(1, in: f.aerial, date: stamp)
    let saved = try f.file(2, in: f.aerial, date: stamp.addingTimeInterval(8))
    let opened = try f.file(3, in: f.aerial)
    let invalid = try f.file(4, in: f.aerial)
    var bad = f.bitmap
    bad[26] = 7
    try bad.write(to: invalid)
    let good = try f.file(5, in: f.aerial)
    let hard = try f.file(6, in: f.aerial)
    try f.fm.linkItem(at: hard, to: f.home.appendingPathComponent("reference"))
    let link = try f.file(7, in: f.aerial)
    try f.fm.removeItem(at: link)
    try f.fm.createSymbolicLink(at: link, withDestinationURL: live)
    let db = f.aerial.appendingPathComponent("cacheVersion.db")
    let other = f.aerial.appendingPathComponent("cache.bmp.sb-123")
    try f.bitmap.write(to: db)
    try f.bitmap.write(to: other)
    let nested = f.aerial.appendingPathComponent("nested")
    try f.make(nested)
    let ignored = try f.file(8, in: nested)
    let unknown = LockScreenStorage.systemCacheRoot(under: f.home).appendingPathComponent("extension-unrelated")
    try f.make(unknown)
    let outside = try f.file(9, in: unknown)
    for index in 10...12 { try f.file(index, in: f.aerial) }
    let plan = try await f.preview()
    try expect(plan.fileCount, equals: 3, "protect originals and downloads, unknown files, links and subdirectories")
    let handle = try FileHandle(forReadingFrom: opened)
    defer { try? handle.close() }
    let result = try await f.trim(plan)
    try expect(result.moved == 1 && result.skipped == 2 && !f.exists(good), "valid header required, open file skipped")
    for file in [live, original, active, saved, opened, invalid, hard, link, db, other, ignored, outside] {
        try expect(f.exists(file), "unexpected cleanup of \(file.lastPathComponent)")
    }
}

func testLockScreenCacheRejectsIncompleteOrStaleTotals() async throws {
    let f = try CacheFixture()
    defer { f.remove() }
    try f.make(f.image)
    let files = try (1...6).map { try f.file($0, in: f.image) }
    let initial = try await f.preview()
    try expect(initial.summary.aerial, equals: .missing, "a missing extension must not disable image cleanup")
    try f.fm.createSymbolicLink(at: f.aerial, withDestinationURL: f.image)
    let partial = try await LockScreenCacheCleanup.scan(under: f.home, protecting: [], now: f.now)
    try expect(partial.summary.image == initial.summary.image && partial.summary.aerial == .unavailable, "keep independent good reading")
    try expect(partial.summary.combined == .unavailable && !partial.summary.reached(1) && partial.fileCount == 0,
               "unreadable cannot silently become zero")
    do {
        _ = try await f.trim(initial)
        throw TestFailure(message: "redirect between scan and eviction")
    } catch LockScreenCacheCleanup.Failure.unavailable {}
    try f.fm.removeItem(at: f.aerial)
    let total = try require(initial.summary.combined.allocatedBytes, "fixture size")
    try f.fm.removeItem(at: files[1])
    try expect(try await f.trim(initial, max: total, target: 0).moved, equals: 0, "a shrinking cache may drop below the threshold")
    try f.bitmap.write(to: files[0], options: .atomic)
    let additional = try f.file(0, in: f.image)
    let result = try await f.trim(initial)
    try expect(result.moved == 1 && f.exists(files[0]) && f.exists(additional), "skip replacement inode and new files")
    let preview = try await f.preview()
    let limits = try require(LockScreenCacheCleanup.Limits(maximumBytes: 1, targetBytes: 0), "fixture limits")
    let cancelled = try await Task {
        try await LockScreenCacheCleanup.trimToLimit(preview, limits: limits, protecting: [], now: f.now,
            progress: { _ in withUnsafeCurrentTask { $0?.cancel() } })
    }.value
    try expect(cancelled.stopped && cancelled.moved == 0, "stop before first irreversible operation")
}

func testLockScreenCacheRetainsTotalsWithoutMovieAccess() async throws {
    let f = try CacheFixture()
    defer { f.remove() }
    try f.make(f.aerial)
    let images = try (1...6).map { try f.file($0, in: f.aerial) }
    let before = try await f.preview()
    try expect(before.fileCount, equals: 3, "fixture has removable images")
    let videos = LockScreenStorage.aerialVideos(under: f.support)
    try f.make(videos.deletingLastPathComponent())
    try f.fm.createSymbolicLink(at: videos, withDestinationURL: f.aerial)
    let blocked = try await LockScreenCacheCleanup.scan(under: f.home, protecting: [], now: f.now)
    try expect(blocked.summary.combined, equals: before.summary.combined, "readable totals must survive a failed protection check")
    try expect(blocked.summary.cleanupFailure == .protectionUnavailable && blocked.fileCount == 0, "no targets without source checks")
    for plan in [before, blocked] {
        do {
            _ = try await f.trim(plan)
            throw TestFailure(message: "redirected movies directory must block automatic cleanup")
        } catch LockScreenCacheCleanup.Failure.protectionUnavailable {}
    }
    try expect(images.allSatisfy(f.exists), "blocked scan must preserve the images")
    try f.fm.removeItem(at: videos)
    try expect(try await f.preview().fileCount, equals: 3, "restoring access must restore the preview")
}
