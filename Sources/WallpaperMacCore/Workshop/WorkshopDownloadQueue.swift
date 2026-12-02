import Foundation

/// Ordered pending Workshop downloads. The active download is managed by the
/// caller and is removed from this queue until it finishes or is retried.
public struct WorkshopDownloadQueue: Equatable, Sendable {
    public private(set) var items: [WorkshopBrowseItem] = []

    public init() {}

    public var isEmpty: Bool { items.isEmpty }
    public var count: Int { items.count }
    public var first: WorkshopBrowseItem? { items.first }

    /// Returns the first item that is still eligible to start. Automatically
    /// skipped failures remain in `items` for manual retry or removal.
    public func firstPending(excluding itemIDs: Set<String> = []) -> WorkshopBrowseItem? {
        items.first { !itemIDs.contains($0.id) }
    }

    /// Adds an item once, preserving the order in which distinct items arrive.
    @discardableResult
    public mutating func enqueue(_ item: WorkshopBrowseItem) -> Bool {
        guard !item.id.isEmpty, !contains(item.id) else { return false }
        items.append(item)
        return true
    }

    /// Places a failed item at the front without creating a duplicate.
    public mutating func enqueueFirst(_ item: WorkshopBrowseItem) {
        guard !item.id.isEmpty else { return }
        items.removeAll { $0.id == item.id }
        items.insert(item, at: 0)
    }

    @discardableResult
    public mutating func dequeueFirst() -> WorkshopBrowseItem? {
        guard !items.isEmpty else { return nil }
        return items.removeFirst()
    }

    @discardableResult
    public mutating func remove(_ itemID: String) -> WorkshopBrowseItem? {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return nil }
        return items.remove(at: index)
    }

    public func contains(_ itemID: String) -> Bool {
        items.contains { $0.id == itemID }
    }

    /// Returns a one-based position among pending items.
    public func position(of itemID: String) -> Int? {
        items.firstIndex(where: { $0.id == itemID }).map { $0 + 1 }
    }

    public mutating func removeAll() {
        items.removeAll()
    }
}
