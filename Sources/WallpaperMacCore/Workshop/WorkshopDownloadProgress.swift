import Foundation

public struct WorkshopDownloadProgress: Equatable, Sendable {
    public enum Stage: Equatable, Sendable {
        case preparing
        case installingSteamCMD
        case downloading
        case resolvingPresetDependency
        case checkingProject
        case importing
    }

    public let stage: Stage
    public let itemID: String?
    public let packageName: String?
    public let detail: String?
    public let receivedBytes: Int64?
    public let expectedBytes: Int64?
    private let reportedFraction: Double?

    public init(
        stage: Stage,
        itemID: String? = nil,
        packageName: String? = nil,
        detail: String? = nil,
        receivedBytes: Int64? = nil,
        expectedBytes: Int64? = nil,
        fraction: Double? = nil
    ) {
        self.stage = stage
        self.itemID = itemID
        self.packageName = packageName
        self.detail = detail
        self.receivedBytes = receivedBytes.map { max(0, $0) }
        self.expectedBytes = expectedBytes.flatMap { $0 > 0 ? $0 : nil }
        self.reportedFraction = fraction
    }

    public var fraction: Double? {
        if let receivedBytes, let expectedBytes {
            return min(1, Double(receivedBytes) / Double(expectedBytes))
        }
        guard let reportedFraction, reportedFraction.isFinite else { return nil }
        return min(1, max(0, reportedFraction))
    }
}
