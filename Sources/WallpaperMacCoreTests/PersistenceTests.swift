import Foundation
import WallpaperMacCore

func testSnapshotRejectsDelayedRevisions() throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let path = fixture.root.appendingPathComponent("snapshot")
    try runAsyncTest {
        let writer = DeferredDiskWriter(debounce: 60)
        for index in 1...100 {
            let revision = UInt64(2 * index)
            let bytes = Data([UInt8(index)])
            await writer.schedule(revision: revision) { try bytes.write(to: path) }
            await writer.schedule(revision: revision - 1) { try Data().write(to: path) }
            try await writer.flush().get()
            await writer.schedule(revision: revision) { try Data().write(to: path) }
            try await writer.flush().get()
            try expect(try Data(contentsOf: path), equals: bytes, "late or duplicate snapshot")
        }
    }
}

func testFailedSnapshotCanRetry() throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let path = fixture.root.appendingPathComponent("missing/snapshot")
    try runAsyncTest {
        let writer = DeferredDiskWriter(debounce: 60)
        await writer.schedule { try Data([42]).write(to: path) }
        for _ in 0..<2 {
            if case .success = await writer.flush() {
                throw TestFailure(message: "failed write reported success")
            }
        }
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await writer.flush().get()
        try expect(try Data(contentsOf: path), equals: Data([42]), "retry must persist pending snapshot")
    }
}

func runMainActorTest(_ body: @escaping @MainActor () async throws -> Void) throws {
    let result = AsyncTestResult()
    let finished = DispatchSemaphore(value: 0)
    let task = Task { @MainActor in
        do { try await body() } catch { result.record(error) }
        finished.signal()
    }
    let deadline = Date(timeIntervalSinceNow: 30)
    while finished.wait(timeout: .now()) != .success {
        guard Date() < deadline else {
            task.cancel()
            throw TestFailure(message: "main actor test timed out")
        }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005))
    }
    if let error = result.recordedError() { throw error }
}

func testImmediateLibrarySnapshotSwitch() throws {
    try runMainActorTest {
        let libraries = try [Fixture(), Fixture()]
        defer { for fixture in libraries { try? FileManager.default.removeItem(at: fixture.root) } }
        let id = UUID().uuidString
        let paths = libraries.map { $0.root.appendingPathComponent(id) }
        for index in 1...100 {
            let session = LibrarySnapshotWriter(writer: DeferredDiskWriter(debounce: 60))
            let target = paths[index % 2]
            for seq in 1...100 {
                let snapshot = Data([UInt8(index), UInt8(seq)])
                session.schedule { try snapshot.write(to: target, options: .atomic) }
            }
            try await session.flush()
            try expect(try Data(contentsOf: target), equals: Data([UInt8(index), 100]), "last submission")
            if index > 1 {
                try expect(try Data(contentsOf: paths[(index - 1) % 2]), equals: Data([UInt8(index - 1), 100]), "prior session unchanged")
            }
        }
    }
}
