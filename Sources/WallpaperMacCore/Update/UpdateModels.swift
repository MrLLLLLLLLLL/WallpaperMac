import Foundation

/// A GitHub release that is newer than the running application.
public struct AvailableUpdate: Equatable, Sendable {
    public let version: String
    public let notes: ReleaseNotes
    public var releaseNotes: String { notes.markdown }
    public let releasePageURL: URL
    public let zipURL: URL
    /// Published asset size, so the settings UI can show the package size
    /// before the first byte arrives.
    public let downloadSizeBytes: Int64?
    public let checksumsURL: URL?
    public let signatureURL: URL?
    public let publishedAt: Date?
    public var hasVerificationAssets: Bool { checksumsURL != nil && signatureURL != nil }

    public init(
        version: String,
        releaseNotes: String,
        releasePageURL: URL,
        zipURL: URL,
        downloadSizeBytes: Int64? = nil,
        checksumsURL: URL?,
        signatureURL: URL? = nil,
        publishedAt: Date?
    ) {
        self.version = version
        self.notes = ReleaseNotes(markdown: releaseNotes)
        self.releasePageURL = releasePageURL
        self.zipURL = zipURL
        self.downloadSizeBytes = downloadSizeBytes
        self.checksumsURL = checksumsURL
        self.signatureURL = signatureURL
        self.publishedAt = publishedAt
    }
}

public enum UpdateCheckResult: Equatable, Sendable {
    case upToDate(currentVersion: String)
    case updateAvailable(AvailableUpdate)
}

public enum UpdateCheckError: Error, Equatable, Sendable, LocalizedError {
    case invalidCurrentVersion(String)
    case network(String)
    case rateLimited
    case retryAfter(Date)
    case notFound
    case invalidResponse
    case missingAsset(String)
    case invalidAssetURL(String)
    case invalidReleaseVersion(String)

    public var errorDescription: String? {
        switch self {
        case .invalidCurrentVersion(let version):
            return "无法解析当前版本号：\(version)"
        case .network(let message):
            return "网络请求失败：\(message)"
        case .rateLimited:
            return "检查更新过于频繁，请稍后再试"
        case .retryAfter(let date):
            return "GitHub 暂时限制了请求，将在 \(date.formatted(date: .omitted, time: .standard)) 后重试。"
        case .notFound:
            return "未找到任何发布版本"
        case .invalidResponse:
            return "更新服务返回了无法解析的数据"
        case .missingAsset(let name):
            return "发布资源缺少必要文件：\(name)"
        case .invalidAssetURL(let name):
            return "发布资源地址不安全或与文件名不匹配：\(name)"
        case .invalidReleaseVersion(let tag):
            return "无法解析发布版本号：\(tag)"
        }
    }
}

public enum UpdateSignaturePolicy: Equatable, Sendable {
    /// Reject any release that does not carry a valid signature asset.
    case required
    /// Verify signatures when the release publishes one; allow unsigned
    /// artifacts otherwise. Useful while rolling the first signed build.
    case ifPresent
}
