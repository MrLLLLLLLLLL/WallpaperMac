import Foundation

/// Coalesces frequent persistence writes (queue advancement, screen changes)
/// off the main actor. Callers snapshot their state on the main actor and hand
/// a write closure; encoding and `Data.write(.atomic)` run on a background
/// task. Writes within the debounce window collapse into one, and a pending
/// write can be flushed synchronously on demand (e.g. before termination).
public actor DeferredDiskWriter {
    private var latestRevision: UInt64 = 0
    private var pendingTask: Task<Void, Never>?
    private var pendingWrite: (() throws -> Void)?
    private let debounce: TimeInterval
    private let onSuccess: @Sendable () -> Void
    private let onError: @Sendable (Error) -> Void

    public init(
        debounce: TimeInterval = 0.4,
        onSuccess: @escaping @Sendable () -> Void = {},
        onError: @escaping @Sendable (Error) -> Void = { _ in }
    ) {
        self.debounce = debounce
        self.onSuccess = onSuccess
        self.onError = onError
    }

    /// Schedules a write. The closure captures an immutable snapshot taken on
    /// the caller's actor; later submissions replace earlier pending ones.
    public func schedule(revision: UInt64? = nil, _ write: @escaping () throws -> Void) {
        // Tasks submitted by the main actor need not arrive in creation order.
        let revision = revision ?? latestRevision + 1
        guard revision > latestRevision else { return }
        latestRevision = revision
        pendingWrite = write
        pendingTask?.cancel()
        pendingTask = Task { [debounce] in
            try? await Task.sleep(nanoseconds: UInt64(debounce * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self.flush()
        }
    }

    /// Runs any pending write immediately and clears it. Safe to call from the
    /// main actor when a durable flush is required.
    @discardableResult
    public func flush() -> Result<Void, Error> {
        pendingTask?.cancel()
        pendingTask = nil
        guard let write = pendingWrite else { return .success(()) }
        pendingWrite = nil
        do {
            try write()
            onSuccess()
            return .success(())
        } catch {
            // Keep the snapshot for an explicit retry. A newer full snapshot
            // may replace it, but an empty flush must never mask a failed save.
            pendingWrite = write
            onError(error)
            return .failure(error)
        }
    }
}

/// One coordinator per library session. The main actor assigns revisions before
/// crossing the actor boundary and waits for the latest submission on flush.
@MainActor
public final class LibrarySnapshotWriter {
    private let writer: DeferredDiskWriter
    private var submission: Task<Void, Never>?
    private var revision: UInt64 = 0

    public init(writer: DeferredDiskWriter) {
        self.writer = writer
    }

    public func schedule(_ write: @escaping () throws -> Void) {
        revision += 1
        submission = Task { [writer, revision] in
            await writer.schedule(revision: revision, write)
        }
    }

    public func flush() async throws {
        while true {
            let target = revision
            await submission?.value
            let result = await writer.flush()
            guard target == revision else { continue }
            submission = nil
            return try result.get()
        }
    }
}
