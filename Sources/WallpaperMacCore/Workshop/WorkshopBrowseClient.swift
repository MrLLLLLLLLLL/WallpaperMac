import Foundation

/// One tile in the Workshop browse grid.
public struct WorkshopBrowseItem: Identifiable, Equatable, Sendable {
    /// Default exclusions only. A query can explicitly include presets.
    public static let hiddenBrowseTagNames = ["Preset"]

    public let id: String
    public let title: String
    public let previewURL: URL?
    public let tags: [String]
    public let fileSizeBytes: Int64?
    public let itemDescription: String
    public let metadataLoaded: Bool

    public init(
        id: String,
        title: String,
        previewURL: URL?,
        tags: [String],
        fileSizeBytes: Int64?,
        itemDescription: String,
        metadataLoaded: Bool = true
    ) {
        self.id = id
        self.title = title
        self.previewURL = previewURL
        self.tags = tags
        self.fileSizeBytes = fileSizeBytes
        self.itemDescription = itemDescription
        self.metadataLoaded = metadataLoaded
    }

    public var kind: WorkshopKind {
        if tags.contains("Application") { return .application }
        if tags.contains("Scene") { return .scene }
        if tags.contains("Web") { return .web }
        if tags.contains("Video") { return .video }
        return .unknown
    }

    /// Steam attaches exactly one of these to every Workshop item.
    public var ageRating: WorkshopAgeRating? {
        if tags.contains("Everyone") { return .everyone }
        if tags.contains("Questionable") { return .questionable }
        if tags.contains("Mature") { return .mature }
        return nil
    }

    /// Default visibility for callers without a query.
    public var isHiddenFromBrowse: Bool { isPreset }
    public var isBrowseable: Bool { !isHiddenFromBrowse }

    public var isPreset: Bool {
        tags.contains(where: Self.isPresetTag)
    }

    static func isPresetTag(_ tag: String) -> Bool {
        normalizedTag(tag) == "preset"
    }

    /// Tag-level download eligibility; the import planner validates the
    /// downloaded project's manifest and entry files. Presets depend on a
    /// separate Workshop item and are never standalone downloads.
    public var isImportable: Bool {
        (kind == .video || kind == .web || kind == .scene) && !isPreset
    }

    private static func normalizedTag(_ tag: String) -> String {
        tag.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}

public struct WorkshopBrowsePage: Equatable, Sendable {
    public let items: [WorkshopBrowseItem]
    public let page: Int
    public let hasNext: Bool

    public init(items: [WorkshopBrowseItem], page: Int, hasNext: Bool) {
        self.items = items
        self.page = page
        self.hasNext = hasNext
    }
}

/// Each client owns one session's caches. A Steam Community loader supplies
/// complete items directly. Guests use the public listing and details API.
public actor WorkshopBrowseClient {
    public enum BrowseError: Error, Equatable, Sendable, LocalizedError {
        case network(String)
        case httpStatus(Int)
        case layoutChanged
        case emptyPage
        case detailsUnavailable
        case videoProjectsOnly
        case presetHidden

        public var errorDescription: String? {
            switch self {
            case .network(let message):
                return "无法浏览创意工坊：\(message)。steamcommunity.com 在大陆网络下通常需要系统代理。"
            case .httpStatus(let code):
                return "创意工坊页面返回 HTTP \(code)，请稍后重试。"
            case .layoutChanged:
                return "Steam 页面结构已变化，暂时无法解析列表。可以改用条目链接导入。"
            case .emptyPage:
                return "没有更多结果了。"
            case .detailsUnavailable:
                return "已找到此页工坊条目，但 Steam 暂未返回条目详情。请重试，当前页不会被当作末页。"
            case .videoProjectsOnly:
                return "只能查看 Wallpaper Engine 创意工坊中当前可访问的条目。"
            case .presetHidden:
                return "这是预设壁纸。勾选「显示预设」后可查看。"
            }
        }
    }

    public static let appID = 431960
    public static let pageSize = 30

    private let session: URLSession
    private let metadataClient: WorkshopMetadataClient
    private let community: WorkshopCommunityPage.Loader?
    private struct CachedPage {
        let value: WorkshopBrowsePage
        let storedAt: Date
    }
    private var pageCache: [WorkshopBrowseQuery: CachedPage] = [:]
    private var listingCache: [WorkshopBrowseQuery: CachedPage] = [:]
    private let cacheLifetime: TimeInterval = 300
    private let maximumCachedPages = 42
    private let listingRetryLimit = 3

    public init(
        session: URLSession = .shared,
        metadataClient: WorkshopMetadataClient = WorkshopMetadataClient(),
        community: WorkshopCommunityPage.Loader? = nil
    ) {
        self.session = session
        self.metadataClient = metadataClient
        self.community = community
    }

    /// Builds the public browse URL from a query. Required tags are conjunctive;
    /// multi-select type and rating facets are represented with exclusions.
    public static func browseURL(for query: WorkshopBrowseQuery) -> URL {
        var items: [(String, String)] = [
            ("appid", String(appID)),
            ("section", "readytouseitems"),
            ("browsesort", query.sort.rawValue),
            ("days", String(query.sort.days)),
            ("searchtext", query.search),
            ("p", String(query.page)),
            ("numperpage", String(pageSize)),
            ("l", "english")
        ]
        if let kindTag = query.kindTag {
            items.append(("requiredtags[]", kindTag))
        }
        if let rating = query.ageRating {
            items.append(("requiredtags[]", rating.rawValue))
        }
        items.append(contentsOf: query.requiredTagList.map { ("requiredtags[]", $0) })
        items.append(contentsOf: query.excludedKindTags
            .map { ("excludedtags[]", $0) })
        items.append(contentsOf: query.excludedAgeRatingTags.map { ("excludedtags[]", $0) })
        if !query.showPresets {
            items.append(contentsOf: WorkshopBrowseItem.hiddenBrowseTagNames.map { ("excludedtags[]", $0) })
        }
        let unreserved = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
        )
        var components = URLComponents()
        components.scheme = "https"
        components.host = "steamcommunity.com"
        components.path = "/workshop/browse/"
        components.percentEncodedQuery = items.map { name, value in
            (name.addingPercentEncoding(withAllowedCharacters: unreserved) ?? name) + "="
                + (value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "")
        }.joined(separator: "&")
        return components.url!
    }

    /// Extracts published-file ids from a browse page in document order.
    /// Markers cover the SSR JSON, escaped JSON.parse literal, and legacy
    /// `data-publishedfileid` tiles — the same needle set WallpaperMachine
    /// uses so a partial markup change still yields ids.
    public static func itemIDs(in html: String, limit: Int = pageSize) -> [String] {
        guard limit > 0 else { return [] }
        let needles = [
            "sharedfiles/filedetails/?id=",
            "\"publishedfileid\":\"",
            "publishedfileid\\\":\\\"",
            "data-publishedfileid=\""
        ]
        let bytes = Array(html.utf8)
        var found: [(offset: Int, id: String)] = []
        for needleText in needles {
            let needle = Array(needleText.utf8)
            guard !needle.isEmpty, bytes.count >= needle.count else { continue }
            var named = Set<String>()
            var from = 0
            while named.count < limit {
                guard let at = firstIndex(of: needle, in: bytes, from: from) else { break }
                from = at + needle.count
                if let id = digits(at: from, in: bytes), named.insert(id).inserted {
                    found.append((at, id))
                }
            }
        }
        var unique = Set<String>()
        var ids: [String] = []
        for entry in found.sorted(by: { $0.offset < $1.offset })
        where unique.insert(entry.id).inserted {
            ids.append(entry.id)
            if ids.count >= limit { break }
        }
        return ids
    }

    /// Steam sometimes omits pagination links even when more results exist.
    /// Treat any non-empty page as pageable; the next request confirms the end
    /// and the UI returns to the last successful page if it is empty.
    public static func hasNextPage(
        html: String,
        currentPage: Int,
        resultCount: Int = 0
    ) -> Bool {
        if resultCount >= pageSize { return true }
        let nextPage = currentPage + 1
        let pattern = "(?:\\?|&(?:amp;)?)p=\(nextPage)(?:&(?:amp;)?|[\\\"'#])"
        if let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
           expression.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)) != nil {
            return true
        }
        if html.localizedCaseInsensitiveContains("data-page=\"\(nextPage)\"") {
            return true
        }
        return resultCount > 0
    }

    /// One browse page for a full query (sort, age rating, exclusions).
    public func browse(
        for query: WorkshopBrowseQuery
    ) async throws -> WorkshopBrowsePage {
        if let cached = pageCache[query], Date().timeIntervalSince(cached.storedAt) < cacheLifetime {
            return cached.value
        }
        let listing = try await browseListing(for: query)
        return try await loadDetails(for: listing, query: query)
    }

    /// Returns server-rendered names and previews before the slower details API
    /// is queried. This keeps the page useful while metadata is enriched.
    public func browseListing(for query: WorkshopBrowseQuery) async throws -> WorkshopBrowsePage {
        if let cached = pageCache[query], Date().timeIntervalSince(cached.storedAt) < cacheLifetime {
            return cached.value
        }
        let listingQuery = Self.queryForServerListing(query)
        if listingQuery != query,
           let cached = pageCache[listingQuery],
           Date().timeIntervalSince(cached.storedAt) < cacheLifetime {
            return cached.value
        }
        if let cached = listingCache[query], Date().timeIntervalSince(cached.storedAt) < cacheLifetime {
            return cached.value
        }
        if let cached = listingCache[listingQuery], Date().timeIntervalSince(cached.storedAt) < cacheLifetime {
            return cached.value
        }
        let listing = try await fetchListingWithRetry(for: listingQuery)
        cacheListing(listing, for: listingQuery)
        return listing
    }

    private static func queryForServerListing(_ query: WorkshopBrowseQuery) -> WorkshopBrowseQuery {
        var listingQuery = query
        listingQuery.matchingAnyTags.removeAll()
        return listingQuery
    }

    /// Enriches a listing with ratings, tags and file sizes, then caches it.
    public func loadDetails(
        for listing: WorkshopBrowsePage,
        query: WorkshopBrowseQuery? = nil
    ) async throws -> WorkshopBrowsePage {
        let ids = listing.items.filter { !$0.metadataLoaded }.map(\.id)
        let enrichedItems: [WorkshopBrowseItem]
        if ids.isEmpty {
            enrichedItems = listing.items
        } else {
            let details = try await enrich(ids: ids)
            guard !details.isEmpty else { throw BrowseError.detailsUnavailable }
            let byID = Dictionary(uniqueKeysWithValues: details.map { ($0.id, $0) })
            // `enrich` has already established Steam availability and the consumer
            // app. Do not let placeholder cards for unavailable or non-Wallpaper-
            // Engine items back into the enriched page.
            enrichedItems = listing.items.compactMap { $0.metadataLoaded ? $0 : byID[$0.id] }
        }
        // Steam sometimes returns excluded tags. Check again before caching or
        // showing tiles, including those from prefetched pages.
        let matchingItems = enrichedItems.filter((query ?? WorkshopBrowseQuery()).matches)
        let result = WorkshopBrowsePage(
            items: matchingItems,
            page: listing.page,
            hasNext: listing.hasNext
        )
        if let query {
            cache(result, for: query)
            cacheListing(result, for: query)
        }
        return result
    }

    private func fetchListingWithRetry(for query: WorkshopBrowseQuery) async throws -> WorkshopBrowsePage {
        var lastError: Error = BrowseError.network("未知错误")
        for attempt in 1...listingRetryLimit {
            try Task.checkCancellation()
            do {
                return try await fetchListing(for: query)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as BrowseError {
                try Task.checkCancellation()
                guard shouldRetry(error), attempt < listingRetryLimit else { throw error }
                lastError = error
            } catch {
                try Task.checkCancellation()
                guard attempt < listingRetryLimit else { throw error }
                lastError = error
            }
            try await Task.sleep(for: .milliseconds(Int64(retryDelay(for: lastError, attempt: attempt) * 1_000)))
        }
        throw lastError
    }

    private func shouldRetry(_ error: BrowseError) -> Bool {
        switch error {
        case .network:
            return true
        case .httpStatus(let status):
            return status == 429 || (500...599).contains(status)
        case .layoutChanged, .emptyPage, .detailsUnavailable, .videoProjectsOnly, .presetHidden:
            return false
        }
    }

    private func retryDelay(for error: Error, attempt: Int) -> Double {
        if let browseError = error as? BrowseError, case .httpStatus(429) = browseError {
            return Double(attempt) * 2.0
        }
        return Double(attempt) * 0.8
    }

    private func fetchListing(for query: WorkshopBrowseQuery) async throws -> WorkshopBrowsePage {
        let url = Self.browseURL(for: query)
        if let community {
            let result = try await community(url)
            try Task.checkCancellation()
            guard result.page.page == query.page else { throw BrowseError.layoutChanged }
            return result.page
        }
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        request.timeoutInterval = 25
        request.setValue(
            "WallpaperMac (macOS; public Workshop browser)",
            forHTTPHeaderField: "User-Agent"
        )

        let html: Data
        let response: URLResponse
        do {
            (html, response) = try await session.data(for: request)
        } catch {
            throw BrowseError.network(error.localizedDescription)
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw BrowseError.httpStatus(http.statusCode)
        }
        guard let pageHTML = String(data: html, encoding: .utf8)
            ?? String(data: html, encoding: .isoLatin1) else {
            throw BrowseError.layoutChanged
        }

        let ids = Self.itemIDs(in: pageHTML)
        guard !ids.isEmpty else {
            if Self.isConfirmedEmptyPage(pageHTML) {
                return WorkshopBrowsePage(items: [], page: query.page, hasNext: false)
            }
            throw BrowseError.layoutChanged
        }

        let summaries = Self.itemSummaries(in: pageHTML)
        let tiles = ids.map { id in
            let summary = summaries[id]
            return WorkshopBrowseItem(
                id: id,
                title: summary?.title ?? id,
                previewURL: summary?.previewURL,
                tags: [],
                fileSizeBytes: nil,
                itemDescription: "",
                metadataLoaded: false
            )
        }
        let hasNext = Self.hasNextPage(
            html: pageHTML,
            currentPage: query.page,
            resultCount: ids.count
        )
        return WorkshopBrowsePage(items: tiles, page: query.page, hasNext: hasNext)
    }

    /// Warms three neighboring pages on either side in sequence. The active
    /// page is loaded first; serialized prefetching avoids competing bursts
    /// against Steam while retaining fast paging once results are cached.
    public func prefetch(around query: WorkshopBrowseQuery, radius: Int = 3) async {
        let safeRadius = min(max(0, radius), 3)
        guard safeRadius > 0 else { return }
        var pages: [Int] = []
        for distance in 1...safeRadius {
            pages.append(query.page + distance)
            if query.page - distance >= 1 { pages.append(query.page - distance) }
        }
        var hasMore = pageCache[query]?.value.hasNext ?? true
        for pageNumber in pages {
            guard !Task.isCancelled else { return }
            if pageNumber > query.page && !hasMore { continue }
            var pageQuery = query
            pageQuery.page = pageNumber
            do {
                let result = try await browse(for: pageQuery)
                if pageNumber > query.page { hasMore = result.hasNext }
            } catch is CancellationError {
                return
            } catch {
                // A failed neighbor should not prevent later pages from being
                // warmed. The active page remains usable and the pager can retry.
            }
        }
    }

    /// Returns tags from the cached neighborhood used by the browse sidebar.
    /// The neighborhood is bounded to avoid loading a catalog for the entire
    /// Workshop before the user has narrowed the result set.
    public func cachedTags(around query: WorkshopBrowseQuery, radius: Int = 3) -> [String] {
        let safeRadius = min(max(0, radius), 3)
        let firstPage = max(1, query.page - safeRadius)
        let lastPage = query.page + safeRadius
        var tags = Set<String>()
        for pageNumber in firstPage...lastPage {
            var pageQuery = query
            pageQuery.page = pageNumber
            guard let cached = pageCache[pageQuery], Date().timeIntervalSince(cached.storedAt) < cacheLifetime else {
                continue
            }
            tags.formUnion(cached.value.items.flatMap(\.tags))
        }
        return tags.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Looks up a single item (paste-a-link path) as a page of one.
    public func lookup(itemID: String, showPresets: Bool = false) async throws -> WorkshopBrowseItem {
        let url = try WorkshopCommunityPage.detailURL(itemID: itemID)
        let item: WorkshopBrowseItem
        if let community {
            let result = try await community(url)
            try Task.checkCancellation()
            guard result.page.items.count == 1, let match = result.page.items.first,
                  match.id == itemID else { throw WorkshopMetadataError.unavailable }
            item = match
        } else {
            let meta = try await metadataClient.fetch(itemID: itemID)
            guard meta.isAvailable, meta.isWallpaperEngineItem else { throw BrowseError.videoProjectsOnly }
            item = Self.tile(from: meta)
        }
        guard showPresets || !item.isPreset else { throw BrowseError.presetHidden }
        return item
    }

    private func enrich(ids: [String]) async throws -> [WorkshopBrowseItem] {
        // One batched details call keeps a 30-tile page to a single round trip.
        let metadatas = try await metadataClient.fetchBatch(itemIDs: ids)
        var byID: [String: WorkshopMetadata] = [:]
        for meta in metadatas { byID[meta.itemID] = meta }
        // Preserve page order; skip ids Steam refused to serve.
        return ids.compactMap { id in
            byID[id].flatMap { metadata in
                guard metadata.isAvailable, metadata.isWallpaperEngineItem else { return nil }
                return Self.tile(from: metadata)
            }
        }
    }

    private func cache(_ page: WorkshopBrowsePage, for query: WorkshopBrowseQuery) {
        let now = Date()
        pageCache = pageCache.filter { now.timeIntervalSince($0.value.storedAt) < cacheLifetime }
        pageCache[query] = CachedPage(value: page, storedAt: now)
        pruneCachesIfNeeded()
    }

    private func cacheListing(_ page: WorkshopBrowsePage, for query: WorkshopBrowseQuery) {
        let now = Date()
        listingCache = listingCache.filter { now.timeIntervalSince($0.value.storedAt) < cacheLifetime }
        listingCache[query] = CachedPage(value: page, storedAt: now)
        pruneCachesIfNeeded()
    }

    private func pruneCachesIfNeeded() {
        if pageCache.count > maximumCachedPages {
            let keys = pageCache.sorted { $0.value.storedAt < $1.value.storedAt }
                .prefix(pageCache.count - maximumCachedPages).map(\.key)
            for key in keys { pageCache.removeValue(forKey: key) }
        }
        if listingCache.count > maximumCachedPages {
            let keys = listingCache.sorted { $0.value.storedAt < $1.value.storedAt }
                .prefix(listingCache.count - maximumCachedPages).map(\.key)
            for key in keys { listingCache.removeValue(forKey: key) }
        }
    }

    private static func isConfirmedEmptyPage(_ html: String) -> Bool {
        let lowercased = html.lowercased()
        return lowercased.contains("no items matching")
            || lowercased.contains("no items found")
            || lowercased.contains("no results found")
    }

    static func tile(from metadata: WorkshopMetadata) -> WorkshopBrowseItem {
        WorkshopBrowseItem(
            id: metadata.itemID,
            title: metadata.title.isEmpty ? metadata.itemID : metadata.title,
            previewURL: metadata.previewURL,
            tags: metadata.tags,
            fileSizeBytes: metadata.fileSizeBytes,
            itemDescription: metadata.itemDescription,
            metadataLoaded: true
        )
    }

    /// Extracts the title and preview already present in Steam's SSR tile.
    /// Handles absolute and relative links plus Steam's lazy-image attributes.
    /// Details such as tags and sizes remain the responsibility of the API.
    public static func itemSummaries(in html: String) -> [String: (title: String, previewURL: URL?)] {
        let pattern = #"(?is)<a\b[^>]*href=[\"'](?:(?:https?:)?//steamcommunity\.com)?/sharedfiles/filedetails/\?id=(\d+)[^\"']*[\"'][^>]*>(.*?)</a>"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [:] }
        let nsHTML = html as NSString
        var summaries: [String: (String, URL?)] = [:]
        for match in expression.matches(in: html, range: NSRange(location: 0, length: nsHTML.length)) {
            guard match.numberOfRanges == 3 else { continue }
            let id = nsHTML.substring(with: match.range(at: 1))
            let tileHTML = nsHTML.substring(with: match.range(at: 2))
            let image = (try? NSRegularExpression(
                pattern: #"(?is)<img\b[^>]*>"#
            ))?.firstMatch(
                in: tileHTML,
                range: NSRange(location: 0, length: (tileHTML as NSString).length)
            )
            let imageTag = image.map { (tileHTML as NSString).substring(with: $0.range) } ?? ""
            let title = (imageTag.isEmpty ? nil : attribute("alt", in: imageTag))
                ?? (imageTag.isEmpty ? nil : attribute("title", in: imageTag))
                ?? plainText(in: tileHTML)
            guard !title.isEmpty else { continue }
            let source = imageTag.isEmpty ? nil
                : (attribute("src", in: imageTag) ?? attribute("data-src", in: imageTag))
                .flatMap(URL.init(string:))
            summaries[id] = (title, source)
        }
        return summaries
    }

    private static func plainText(in html: String) -> String {
        let stripped = html.replacingOccurrences(of: #"(?is)<[^>]+>"#, with: "", options: .regularExpression)
        return decodeHTMLEntities(stripped).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func attribute(_ name: String, in tag: String) -> String? {
        let pattern = #"(?is)\b\#(NSRegularExpression.escapedPattern(for: name))\s*=\s*([\"'])(.*?)\1"#
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: tag, range: NSRange(location: 0, length: (tag as NSString).length)),
              match.numberOfRanges > 2 else { return nil }
        let value = (tag as NSString).substring(with: match.range(at: 2))
        return decodeHTMLEntities(value)
    }

    private static func decodeHTMLEntities(_ value: String) -> String {
        var decoded = value
        for (entity, replacement) in [
            ("&amp;", "&"), ("&quot;", "\""), ("&#39;", "'"), ("&#x27;", "'"),
            ("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", " ")
        ] {
            decoded = decoded.replacingOccurrences(of: entity, with: replacement)
        }
        guard let expression = try? NSRegularExpression(pattern: #"&#(?:x([0-9a-fA-F]+)|([0-9]+));"#) else {
            return decoded
        }
        let ns = decoded as NSString
        for match in expression.matches(in: decoded, range: NSRange(location: 0, length: ns.length)).reversed() {
            let tokenRange = match.range(at: 1).location == NSNotFound ? match.range(at: 2) : match.range(at: 1)
            guard let number = UInt32(ns.substring(with: tokenRange), radix: match.range(at: 1).location == NSNotFound ? 10 : 16),
                  let scalar = UnicodeScalar(number) else { continue }
            decoded = (decoded as NSString).replacingCharacters(in: match.range, with: String(scalar))
        }
        return decoded
    }

    private static func digits(at start: Int, in bytes: [UInt8]) -> String? {
        var end = start
        while end < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[end]) {
            end += 1
        }
        guard (5...20).contains(end - start), bytes[start] != UInt8(ascii: "0") else { return nil }
        let id = String(decoding: bytes[start..<end], as: UTF8.self)
        return UInt64(id) == nil ? nil : id
    }

    private static func firstIndex(of needle: [UInt8], in haystack: [UInt8], from start: Int) -> Int? {
        guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
        var index = start
        while index <= haystack.count - needle.count {
            if haystack[index] == needle[0],
               haystack[index..<(index + needle.count)].elementsEqual(needle) {
                return index
            }
            index += 1
        }
        return nil
    }
}

public enum WorkshopDownloadMatcher {
    public struct Index: Sendable {
        private struct LegacyNameKey: Hashable, Sendable {
            let type: WallpaperType
            let name: String
        }

        private let workshopIDs: Set<String>
        private let pathComponents: Set<String>
        private let legacyNames: Set<LegacyNameKey>

        public init(library: [WallpaperItem]) {
            var workshopIDs = Set<String>()
            var pathComponents = Set<String>()
            var legacyNames = Set<LegacyNameKey>()
            for wallpaper in library {
                if let id = wallpaper.workshopItemID { workshopIDs.insert(id) }
                pathComponents.formUnion(wallpaper.sourceURL.pathComponents)
                if wallpaper.workshopItemID == nil {
                    legacyNames.insert(LegacyNameKey(
                        type: wallpaper.type,
                        name: WorkshopDownloadMatcher.normalized(wallpaper.name)
                    ))
                }
            }
            self.workshopIDs = workshopIDs
            self.pathComponents = pathComponents
            self.legacyNames = legacyNames
        }

        public func contains(_ item: WorkshopBrowseItem) -> Bool {
            if workshopIDs.contains(item.id) || pathComponents.contains(item.id) { return true }
            guard let type = WorkshopDownloadMatcher.wallpaperType(for: item.kind) else { return false }
            return legacyNames.contains(LegacyNameKey(
                type: type,
                name: WorkshopDownloadMatcher.normalized(item.title)
            ))
        }
    }

    public static func isDownloaded(_ workshopItem: WorkshopBrowseItem, in library: [WallpaperItem]) -> Bool {
        library.contains { wallpaper in
            if wallpaper.workshopItemID == workshopItem.id { return true }
            if wallpaper.sourceURL.pathComponents.contains(workshopItem.id) { return true }
            guard wallpaper.workshopItemID == nil,
                  wallpaper.type == wallpaperType(for: workshopItem.kind) else { return false }
            return normalized(wallpaper.name) == normalized(workshopItem.title)
        }
    }

    private static func wallpaperType(for kind: WorkshopKind) -> WallpaperType? {
        switch kind {
        case .video: return .video
        case .web: return .web
        case .scene: return .scene
        case .application, .unknown: return nil
        }
    }

    private static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}
