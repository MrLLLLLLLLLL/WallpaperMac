import Foundation

/// How a Workshop browse page is ordered. The raw value is Steam's
/// `browsesort` query value; `days` only applies to `trending`.
public enum WorkshopBrowseSort: String, CaseIterable, Identifiable, Sendable, Hashable {
    case trending = "trend"
    case topRated = "toprated"
    case mostSubscribed = "totaluniquesubscribers"
    case newest = "mostrecent"
    case recentlyUpdated = "lastupdated"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .trending: return "热门趋势"
        case .topRated: return "好评最多"
        case .mostSubscribed: return "订阅最多"
        case .newest: return "最新发布"
        case .recentlyUpdated: return "最近更新"
        }
    }

    /// Trending is windowed; the other sorts ignore `days`.
    public var days: Int { 30 }
}

/// Age-rating filter matching Wallpaper Engine's own Workshop filter list.
/// Steam exposes these as tags on every item.
public enum WorkshopAgeRating: String, CaseIterable, Identifiable, Sendable, Hashable {
    case everyone = "Everyone"
    case questionable = "Questionable"
    case mature = "Mature"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .everyone: return "大众级"
        case .questionable: return "家长指导级"
        case .mature: return "限制级"
        }
    }
}

/// Everything the browse grid needs to describe a query. Kept pure so URL
/// construction and default/exclusion rules are unit-testable.
public struct WorkshopBrowseQuery: Equatable, Hashable, Sendable {
    public var search: String
    public var kindFilters: Set<WorkshopKind>
    public var sort: WorkshopBrowseSort
    public var page: Int
    public var ageRatings: Set<WorkshopAgeRating>
    /// Presets also carry a regular type (such as Web). This switch includes
    /// them alongside ordinary wallpapers without requiring the Preset tag.
    public var showPresets: Bool
    /// Server-side Workshop tags are conjunctive: an item must carry all of
    /// them. Type and age-rating options use exclusions for OR within a facet.
    public var requiredTags: Set<String>
    /// Optional resolution and ordinary tags form one disjunctive group. Steam
    /// cannot express this in one browse URL, so matching happens after details
    /// are loaded.
    public var matchingAnyTags: Set<String>
    /// Types to exclude when no explicit type selection is active.
    public var excludedKinds: Set<WorkshopKind>

    /// Compatibility accessor for callers that still model a single type.
    public var kindFilter: WorkshopKind? {
        kindFilters.count == 1 ? kindFilters.first : nil
    }

    /// Compatibility accessor for callers that still model a single rating.
    public var ageRating: WorkshopAgeRating? {
        ageRatings.count == 1 ? ageRatings.first : nil
    }

    public init(
        search: String = "",
        kindFilter: WorkshopKind? = nil,
        sort: WorkshopBrowseSort = .trending,
        page: Int = 1,
        ageRating: WorkshopAgeRating? = nil,
        excludedKinds: Set<WorkshopKind> = [],
        kindFilters: Set<WorkshopKind> = [],
        ageRatings: Set<WorkshopAgeRating> = [],
        requiredTags: Set<String> = [],
        matchingAnyTags: Set<String> = [],
        showPresets: Bool = false
    ) {
        self.search = search
        self.kindFilters = kindFilters.isEmpty ? kindFilter.map { Set([$0]) } ?? [] : kindFilters
        self.sort = sort
        self.page = max(1, page)
        self.showPresets = showPresets
        self.ageRatings = ageRatings.isEmpty ? ageRating.map { Set([$0]) } ?? [] : ageRatings
        let normalizedTags = requiredTags
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        self.requiredTags = Set(normalizedTags)
        self.matchingAnyTags = Set(matchingAnyTags
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty })
        self.excludedKinds = excludedKinds
    }

    public func matchesAnySelectedTag(in itemTags: [String]) -> Bool {
        matchingAnyTags.isEmpty || itemTags.contains { itemTag in
            matchingAnyTags.contains { selectedTag in
                itemTag.localizedCaseInsensitiveCompare(selectedTag) == .orderedSame
            }
        }
    }

    public func matches(_ item: WorkshopBrowseItem) -> Bool {
        guard showPresets || !item.isPreset else { return false }
        let matchesKind = kindFilters.isEmpty
            ? !excludedKinds.contains(item.kind)
            : kindFilters.contains(item.kind)
        return matchesKind && matchesAnySelectedTag(in: item.tags)
    }

    /// Tag name used for a single type selection. Multiple types are OR-ed
    /// through `excludedtags[]`, because Steam treats required tags as AND.
    public var kindTag: String? {
        guard let kind = kindFilter else { return nil }
        switch kind {
        case .video: return "Video"
        case .web: return "Web"
        case .scene: return "Scene"
        case .application: return "Application"
        case .unknown: return nil
        }
    }

    public var excludedKindTags: [String] {
        let knownKinds: [WorkshopKind] = [.video, .web, .scene, .application]
        if !kindFilters.isEmpty {
            // A single selection is expressed as one required tag. For a
            // multi-selection, exclude unselected kinds to express OR.
            guard kindFilters.count > 1 else { return [] }
            return knownKinds.filter { !kindFilters.contains($0) }.compactMap(Self.tag(for:)).sorted()
        }
        return excludedKinds.compactMap(Self.tag(for:)).sorted()
    }

    public var excludedAgeRatingTags: [String] {
        guard ageRatings.count > 1 else { return [] }
        return WorkshopAgeRating.allCases
            .filter { !ageRatings.contains($0) }
            .map(\.rawValue)
            .sorted()
    }

    private static func tag(for kind: WorkshopKind) -> String? {
        switch kind {
        case .video: return "Video"
        case .web: return "Web"
        case .scene: return "Scene"
        case .application: return "Application"
        case .unknown: return nil
        }
    }

    /// Tags accepted by Steam in `requiredtags[]`, sorted for stable URLs.
    public var requiredTagList: [String] {
        requiredTags.filter { showPresets || !WorkshopBrowseItem.isPresetTag($0) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}
