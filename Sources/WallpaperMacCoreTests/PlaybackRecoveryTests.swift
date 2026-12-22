import Foundation
import WallpaperMacCore

private struct PlaybackFixture {
    static let fileNames = [
        "playback-queues.json", "display-playback-bindings.json",
        "display-assignments.json", "display-profiles.json"
    ]
    let fixture: Fixture
    let queues: [PlaybackQueue]
    let bindings: [DisplayPlaybackBinding]
    let assignments: [DisplayAssignment]
    let profiles: DisplayProfileDocument
    var library: URL { fixture.library }
    var store: WallpaperStore { fixture.store }

    init() throws {
        fixture = try Fixture()
        try FileManager.default.createDirectory(at: fixture.library, withIntermediateDirectories: false)
        let normal = PlaybackQueue(name: "正常", wallpaperIDs: [UUID(), UUID()], createdAt: Date(timeIntervalSince1970: 10))
        let hidden = PlaybackQueue(name: "隐藏", wallpaperIDs: [UUID()], createdAt: Date(timeIntervalSince1970: 20))
        queues = [.defaultQueue, normal, hidden]
        let binding = DisplayPlaybackBinding(
            displayID: "display-1",
            displayName: "显示器",
            activeQueueID: normal.id,
            defaultQueueID: normal.id,
            hiddenQueueID: hidden.id,
            queueStates: [
                normal.id: DisplayQueueState(queueID: normal.id, currentIndex: 1, isPlaying: true, isEnabled: true),
                hidden.id: DisplayQueueState(queueID: hidden.id, currentIndex: 0, isEnabled: true)
            ]
        )
        bindings = [binding]
        assignments = [
            DisplayAssignment(
                id: binding.displayID, displayName: binding.displayName, isConnected: true,
                wallpaperID: normal.wallpaperIDs[1], applicationState: .applied
            )
        ]
        profiles = DisplayProfileDocument(unmatchedLegacyAssignments: assignments, unmatchedLegacyBindings: bindings)
        let first = fixture.store.loadPlaybackQueueConfiguration()
        try save(loadID: require(first.loadID, "a reachable empty library must be writable"))
    }

    func save(loadID: UUID) throws {
        try store.savePlaybackState(
            loadID: loadID, queues: queues, bindings: bindings, assignments: assignments, profiles: profiles
        )
    }

    func expectRestored(_ loaded: PlaybackQueueLoadResult) throws {
        try expect(loaded.blocksPersistence, equals: false, loaded.loadError ?? "load succeeds")
        try expect(loaded.queues.map(\.id), equals: queues.map(\.id), "queue identities")
        try expect(loaded.queues.map(\.wallpaperIDs), equals: queues.map(\.wallpaperIDs), "queue members and order")
        try expect(loaded.bindings, equals: bindings, "normal and hidden queue slots and progress")
        try expect(loaded.assignments, equals: assignments, "assignments")
        try expect(loaded.profiles, equals: profiles, "profiles")
    }

    func contents(in directory: URL? = nil) throws -> [String: Data] {
        let directory = directory ?? library
        return try Dictionary(uniqueKeysWithValues: Self.fileNames.compactMap { name in
            let url = directory.appendingPathComponent(name)
            return FileManager.default.fileExists(atPath: url.path) ? (name, try Data(contentsOf: url)) : nil
        })
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: fixture.root)
    }
}

private func requireBlocked(_ work: () throws -> Void) throws {
    do {
        try work()
        throw TestFailure(message: "a blocked write unexpectedly succeeded")
    } catch WallpaperStoreError.queuePersistenceBlocked {
        // Expected.
    }
}

func testPlaybackStateWaitsForUnavailableLibrary() throws {
    let fixture = try PlaybackFixture()
    defer { fixture.cleanup() }
    let fm = FileManager.default
    let before = try fixture.contents()
    let offline = fixture.fixture.root.appendingPathComponent("Offline")
    try fm.moveItem(at: fixture.library, to: offline)

    let freshStore = WallpaperStore(libraryURL: fixture.library)
    let load = freshStore.loadPlaybackQueueConfiguration()
    try expect(load.blocksPersistence, equals: true, "unavailable directory can't be a fresh library")
    try expect(load.loadID, equals: nil, "no write authorization")
    try requireBlocked { try freshStore.save(playbackQueues: [.defaultQueue], displayPlaybackBindings: []) }
    try expect(!fm.fileExists(atPath: fixture.library.path), "failed load and save never recreate the missing directory")
    try expect(try fixture.contents(in: offline), equals: before, "original files are unchanged while offline")

    try fm.moveItem(at: offline, to: fixture.library)
    let restored = freshStore.loadPlaybackQueueConfiguration()
    try fixture.expectRestored(restored)
    try expect(try fixture.contents(), equals: before, "loading the restored volume does not write fallback state")
}

func testPlaybackStateMissingOrUnreadableFilesBlockEveryWrite() throws {
    let fixture = try PlaybackFixture()
    defer { fixture.cleanup() }
    let before = try fixture.contents()
    let fm = FileManager.default
    for name in PlaybackFixture.fileNames {
        let url = fixture.library.appendingPathComponent(name)
        let data = try require(before[name], "original bytes")
        let invalidContents: [Data?] = name == "display-profiles.json"
            ? [nil, Data("{broken".utf8), Data("{}".utf8)]
            : [nil, Data("{broken".utf8)]
        for invalid in invalidContents {
            if let invalid {
                try invalid.write(to: url, options: .atomic)
            } else {
                try fm.removeItem(at: url)
            }
            let store = WallpaperStore(libraryURL: fixture.library)
            let result = store.loadPlaybackQueueConfiguration()
            try expect(result.loadError?.contains(name) == true, "surface missing or corrupt \(name)")
            var expected = before
            expected[name] = invalid
            try requireBlocked { try store.save(playbackQueues: [.defaultQueue], displayPlaybackBindings: []) }
            try requireBlocked { try store.save(displayAssignments: []) }
            try requireBlocked { try store.save(displayProfilesDocument: DisplayProfileDocument()) }
            try expect(try fixture.contents(), equals: expected, "blocked saves leave all four files untouched")
            try data.write(to: url, options: .atomic)
            try fixture.expectRestored(store.loadPlaybackQueueConfiguration())
        }
    }
}

func testPlaybackStateChecksPreviousMigrationEvidence() throws {
    let fixture = try PlaybackFixture()
    defer { fixture.cleanup() }
    let fm = FileManager.default
    let before = try fixture.contents()
    try fm.removeItem(at: fixture.library.appendingPathComponent("playback-state.backup.json"))
    try Data("migrated\n".utf8).write(to: fixture.library.appendingPathComponent("display-queues.migrated"))
    for name in PlaybackFixture.fileNames.prefix(2) {
        try fm.removeItem(at: fixture.library.appendingPathComponent(name))
    }
    let freshStore = WallpaperStore(libraryURL: fixture.library)
    try expect(freshStore.loadPlaybackQueueConfiguration().blocksPersistence, equals: true, "pre-upgrade migration still proves queues existed")
    try requireBlocked { try freshStore.save(playbackQueues: [.defaultQueue], displayPlaybackBindings: []) }
    try expect(try fixture.contents(), equals: before.filter { !PlaybackFixture.fileNames.prefix(2).contains($0.key) }, "legacy profile and assignments stay intact")
}

func testPlaybackStateRejectsDelayedWritesAndReplacementDirectories() throws {
    let fixture = try PlaybackFixture()
    defer { fixture.cleanup() }
    let fm = FileManager.default
    let first = try require(fixture.store.loadPlaybackQueueConfiguration().loadID, "first configuration")
    let queuesURL = fixture.library.appendingPathComponent(PlaybackFixture.fileNames[0])
    let before = try fixture.contents()
    let original = try Data(contentsOf: queuesURL)
    // Same valid queues with different bytes, as if another app or a restore updated them.
    try (original + Data("\n".utf8)).write(to: queuesURL, options: .atomic)
    let modified = try fixture.contents()
    try requireBlocked { try fixture.save(loadID: first) }
    try expect(try fixture.contents(), equals: modified, "delayed save can't overwrite a changed file")
    let second = try require(fixture.store.loadPlaybackQueueConfiguration().loadID, "reload after edit")
    try requireBlocked { try fixture.save(loadID: first) }
    try expect(fixture.store.isPlaybackQueuePersistenceBlocked, equals: false, "old generation should not poison the current load")
    try fm.removeItem(at: queuesURL)
    try requireBlocked { try fixture.save(loadID: second) }
    try expect(!fm.fileExists(atPath: queuesURL.path), "a queued save must not recreate a missing queue file")
    try original.write(to: queuesURL)
    try fixture.save(loadID: require(fixture.store.loadPlaybackQueueConfiguration().loadID, "reload after missing file returned"))
    try fixture.expectRestored(fixture.store.loadPlaybackQueueConfiguration())

    let third = try require(fixture.store.loadPlaybackQueueConfiguration().loadID, "reload before volume replacement")
    let offline = fixture.fixture.root.appendingPathComponent("Offline")
    try fm.moveItem(at: fixture.library, to: offline)
    try fm.createDirectory(at: fixture.library, withIntermediateDirectories: false)
    for (name, data) in try fixture.contents(in: offline) {
        try data.write(to: fixture.library.appendingPathComponent(name))
    }
    let replacement = try fixture.contents()
    try requireBlocked { try fixture.save(loadID: third) }
    try expect(try fixture.contents(), equals: replacement, "same path and content on a replacement directory is insufficient")
    try expect(try fixture.contents(in: offline).keys.sorted(), equals: before.keys.sorted(), "preserve all the offline state")
}

func testPlaybackStateReplaysFullJournal() throws {
    let fixture = try PlaybackFixture()
    defer { fixture.cleanup() }
    let fm = FileManager.default
    let journal = fixture.library.appendingPathComponent("playback-queue-configuration.pending.json")
    let backup = fixture.library.appendingPathComponent("playback-state.backup.json")
    let committed = try Data(contentsOf: backup)
    // Simulate an interruption after the commit was staged but before all
    // four files were installed. The committed payload is entirely usable.
    try committed.write(to: journal)
    for name in PlaybackFixture.fileNames {
        try fm.removeItem(at: fixture.library.appendingPathComponent(name))
    }
    try fixture.expectRestored(WallpaperStore(libraryURL: fixture.library).loadPlaybackQueueConfiguration())
    try expect(!fm.fileExists(atPath: journal.path), "remove the journal only after recovery")
    try expect(try Data(contentsOf: backup), equals: committed, "complete recovery snapshot retained")
}
