import Foundation
import WallpaperMacCore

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
    try store.install(movie)
    try expect(try Data(contentsOf: first), equals: Data("loop".utf8), "first slot installed")
    try expect(try Data(contentsOf: second), equals: Data("loop".utf8), "second slot installed")
    try expect(try Data(contentsOf: unrelated), equals: Data("other".utf8), "ignore unrelated movies")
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
