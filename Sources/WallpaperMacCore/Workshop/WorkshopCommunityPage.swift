import Foundation

/// A SteamCMD login enables direct Community queries, but only a verified
/// Community sign-in gives WebKit access to account-specific results.
public enum WorkshopQuerySource: Sendable, Equatable {
    case publicWorkshop
    case steamCommunity

    public init(steamLoggedIn: Bool, communitySession: Bool) {
        self = steamLoggedIn || communitySession ? .steamCommunity : .publicWorkshop
    }
}

/// Only the visible Workshop result fields and a login flag cross the WebKit
/// boundary. Neither account identifiers nor login material belong in a query.
public struct WorkshopCommunityPage: Sendable {
    public typealias Loader = @Sendable (URL) async throws -> WorkshopCommunityPage

    public let signedIn: Bool
    public let page: WorkshopBrowsePage

    private struct Payload: Decodable {
        let signedIn: Bool
        let currentPage: Int
        let totalPages: Int
        let results: [Row]

        struct Row: Decodable {
            let id: String
            let appID: Int
            let title: String
            let tags: [String]
            let preview: URL?
            let size: String?
            let description: String?
        }
    }

    public init(json: Data) throws {
        guard let payload = try? JSONDecoder().decode(Payload.self, from: json),
              payload.currentPage > 0, payload.totalPages >= 0,
              payload.results.count <= WorkshopBrowseClient.pageSize else {
            throw WorkshopBrowseClient.BrowseError.layoutChanged
        }
        var seen = Set<String>()
        let items: [WorkshopBrowseItem] = payload.results.compactMap { row in
            guard row.appID == WorkshopBrowseClient.appID,
                  WorkshopLink.parse(row.id)?.itemID == row.id,
                  seen.insert(row.id).inserted else { return nil }
            let preview = row.preview.flatMap { url -> URL? in
                guard url.scheme == "https", let host = url.host?.lowercased(),
                      ["steamusercontent.com", "steamstatic.com", "akamaihd.net"].contains(where: {
                          host == $0 || host.hasSuffix("." + $0)
                      }) else { return nil }
                return url
            }
            return WorkshopBrowseItem(
                id: row.id, title: row.title.isEmpty ? row.id : row.title,
                previewURL: preview, tags: row.tags,
                fileSizeBytes: row.size.flatMap(Int64.init),
                itemDescription: row.description ?? ""
            )
        }
        guard payload.results.isEmpty || !items.isEmpty else {
            throw WorkshopBrowseClient.BrowseError.videoProjectsOnly
        }
        signedIn = payload.signedIn
        page = WorkshopBrowsePage(
            items: items, page: payload.currentPage, hasNext: payload.currentPage < payload.totalPages
        )
    }

    static func detailURL(itemID: String) throws -> URL {
        guard WorkshopLink.parse(itemID)?.itemID == itemID,
              let url = URL(string: "https://steamcommunity.com/sharedfiles/filedetails/?id=\(itemID)&l=english") else {
            throw WorkshopMetadataError.unavailable
        }
        return url
    }
}
