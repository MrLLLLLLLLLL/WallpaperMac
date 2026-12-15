import Foundation

/// Content kind of a Workshop item as advertised by Steam's tags.
/// Tags are a pre-download hint only; `project.json` remains authoritative
/// after the files land on disk.
public enum WorkshopKind: String, Equatable, Hashable, Sendable, Codable {
    case video
    case web
    case scene
    case application
    case unknown
}

/// Normalized subset of `ISteamRemoteStorage/GetPublishedFileDetails` that the
/// import flow needs. The endpoint is anonymous and needs no API key.
public struct WorkshopMetadata: Equatable, Sendable {
    public let itemID: String
    public let title: String
    public let itemDescription: String
    public let tags: [String]
    public let fileSizeBytes: Int64?
    public let previewURL: URL?
    public let consumerAppID: Int?
    /// `result == 1` from Steam; false means removed/hidden/nonexistent.
    public let isAvailable: Bool

    public init(
        itemID: String,
        title: String,
        itemDescription: String,
        tags: [String],
        fileSizeBytes: Int64?,
        previewURL: URL?,
        consumerAppID: Int?,
        isAvailable: Bool
    ) {
        self.itemID = itemID
        self.title = title
        self.itemDescription = itemDescription
        self.tags = tags
        self.fileSizeBytes = fileSizeBytes
        self.previewURL = previewURL
        self.consumerAppID = consumerAppID
        self.isAvailable = isAvailable
    }

    public var isWallpaperEngineItem: Bool {
        consumerAppID == 431960
    }
}

public enum WorkshopUnsupportedReason: Error, Equatable, Sendable, LocalizedError {
    case invalidSceneProject
    case application
    case unknownType(String?)
    case missingEntryFile(String)
    case entryFileMissingOnDisk(String)
    case preset

    public var userMessage: String {
        switch self {
        case .invalidSceneProject:
            return "该 Scene 壁纸项目无法解析，或缺少 scene.json。"
        case .application:
            return "应用（Application）壁纸是 Windows 程序，无法在 macOS 上运行。"
        case .unknownType(let type):
            return "无法识别的壁纸类型（\(type ?? "缺失")），创意工坊当前支持普通视频、网页和可解析的 Scene 壁纸。"
        case .missingEntryFile(let file):
            return "工坊项目缺少入口文件（\(file)）。"
        case .entryFileMissingOnDisk(let file):
            return "下载完成但找不到入口文件（\(file)），请重试下载。"
        case .preset:
            return "创意工坊不提供预设壁纸的下载导入。"

        }
    }

    public var errorDescription: String? { userMessage }
}

// MARK: - Steam API wire format

struct WorkshopDetailsResponse: Decodable {
    struct FileDetails: Decodable {
        let publishedfileid: String?
        let result: Int?
        let title: String?
        let description: String?
        let file_size: String?
        let preview_url: String?
        let consumer_app_id: Int?
        let tags: [Tag]?

        struct Tag: Decodable {
            let tag: String?
        }
    }

    let response: Payload?

    struct Payload: Decodable {
        let result: Int?
        let resultcount: Int?
        let publishedfiledetails: [FileDetails]?
    }
}

public enum WorkshopMetadataParser {
    /// Parses a GetPublishedFileDetails body. `requestedID` fills in when the
    /// wire object omits the id (Steam sometimes does).
    public static func parse(data: Data, requestedID: String) throws -> WorkshopMetadata {
        let decoded = try JSONDecoder().decode(WorkshopDetailsResponse.self, from: data)
        guard let details = decoded.response?.publishedfiledetails?.first else {
            throw WorkshopMetadataError.emptyResponse
        }
        guard let row = row(details, fallbackID: requestedID) else {
            throw WorkshopMetadataError.emptyResponse
        }
        return row
    }

    /// Parses every row of a batched details answer. Rows Steam refused or
    /// that carry non-numeric ids are dropped; an entirely empty body throws.
    public static func parseAll(data: Data) throws -> [WorkshopMetadata] {
        let decoded = try JSONDecoder().decode(WorkshopDetailsResponse.self, from: data)
        guard let rows = decoded.response?.publishedfiledetails, !rows.isEmpty else {
            throw WorkshopMetadataError.emptyResponse
        }
        return rows.compactMap { row($0, fallbackID: nil) }
    }

    private static func row(
        _ details: WorkshopDetailsResponse.FileDetails,
        fallbackID: String?
    ) -> WorkshopMetadata? {
        let result = details.result ?? 0
        let id = details.publishedfileid ?? fallbackID ?? ""
        // Steam's id may later feed filesystem paths; refuse non-digits here.
        // Length/traversal policy for downloads is enforced again in
        // WorkshopDownloadCoordinator and WorkshopLink.parse.
        guard !id.isEmpty, id.allSatisfy({ $0.isASCII && $0.isNumber }), id.count <= 20 else {
            return nil
        }
        let preview = details.preview_url.flatMap { URL(string: $0) }
        let size = details.file_size.flatMap { Int64($0) }
        return WorkshopMetadata(
            itemID: id,
            title: details.title ?? "",
            itemDescription: details.description ?? "",
            tags: (details.tags ?? []).compactMap(\.tag),
            fileSizeBytes: size,
            previewURL: preview,
            consumerAppID: details.consumer_app_id,
            isAvailable: result == 1
        )
    }
}

public enum WorkshopMetadataError: Error, Equatable, Sendable, LocalizedError {
    case emptyResponse
    case network(String)
    case httpStatus(Int)
    case unavailable

    public var errorDescription: String? {
        switch self {
        case .emptyResponse:
            return "Steam 未返回条目信息，请检查链接后重试。"
        case .network(let message):
            return "无法连接 Steam：\(message)。大陆网络下 api.steampowered.com 可能需要代理或稍后重试。"
        case .httpStatus(let code):
            return "Steam 接口返回 HTTP \(code)，请稍后重试。"
        case .unavailable:
            return "该工坊条目不可用。"
        }
    }
}
