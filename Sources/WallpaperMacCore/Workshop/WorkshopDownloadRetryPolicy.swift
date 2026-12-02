import Foundation

/// Tracks bounded automatic retries for individual Workshop queue items.
/// `retryLimit` counts retries after the initial attempt.
public struct WorkshopDownloadRetryPolicy: Equatable, Sendable {
    public enum FailureAction: Equatable, Sendable {
        case retry(number: Int)
        case skipAfterExhaustion(retries: Int)
    }

    public static let defaultRetryLimit = 3

    private var retryCounts: [String: Int] = [:]
    private var exhaustedItemIDs: Set<String> = []

    public init() {}

    public func retryCount(for itemID: String) -> Int {
        retryCounts[itemID, default: 0]
    }

    public func isAutomaticallySkipped(_ itemID: String) -> Bool {
        exhaustedItemIDs.contains(itemID)
    }

    @discardableResult
    public mutating func recordFailure(
        for itemID: String,
        maximumRetries: Int = Self.defaultRetryLimit
    ) -> FailureAction {
        let retries = retryCount(for: itemID)
        guard retries < max(0, maximumRetries) else {
            exhaustedItemIDs.insert(itemID)
            return .skipAfterExhaustion(retries: retries)
        }

        let nextRetry = retries + 1
        retryCounts[itemID] = nextRetry
        return .retry(number: nextRetry)
    }

    public mutating func reset(for itemID: String) {
        retryCounts[itemID] = nil
        exhaustedItemIDs.remove(itemID)
    }

    public mutating func resetAll() {
        retryCounts.removeAll()
        exhaustedItemIDs.removeAll()
    }
}
