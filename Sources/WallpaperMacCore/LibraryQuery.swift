import Foundation

public enum WallpaperLibraryQueryDestination: Equatable, Sendable {
    case workshop
    case all
    case images
    case videos
    case scenes
    case web
    case favorites
    case recent
    case ungrouped(knownGroupIDs: Set<UUID>)
    case group(UUID)
    case displaysOverview
    case display(String)
    case queue(UUID)
}

public enum WallpaperStatusFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case applied
    case unapplied
    case unavailable

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .all: return "全部状态"
        case .applied: return "已应用"
        case .unapplied: return "未应用"
        case .unavailable: return "失效资源"
        }
    }
}

public enum WallpaperSortOrder: String, CaseIterable, Identifiable, Sendable {
    case recentlyAdded
    case recentlyUsed
    case name

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .recentlyAdded: return "最近添加"
        case .recentlyUsed: return "最近使用"
        case .name: return "名称"
        }
    }
}

public enum WallpaperLibraryQuery {
    public static func evaluate(
        items: [WallpaperItem],
        destination: WallpaperLibraryQueryDestination,
        searchText: String,
        selectedType: WallpaperType?,
        statusFilter: WallpaperStatusFilter,
        selectedTags: Set<String>,
        sortOrder: WallpaperSortOrder,
        showsHiddenWallpapers: Bool,
        appliedWallpaperIDs: Set<UUID>,
        assignmentsByDisplay: [String: UUID]
    ) -> [WallpaperItem] {
        let normalizedTags = Set(selectedTags.map(WallpaperTagFilter.key).filter { !$0.isEmpty })
        let searchIsEmpty = searchText.isEmpty
        let filtered = items.filter { item in
            guard showsHiddenWallpapers || !item.isHidden else { return false }
            guard searchIsEmpty || item.name.localizedCaseInsensitiveContains(searchText) else { return false }
            guard selectedType == nil || item.type == selectedType else { return false }

            let isApplied = appliedWallpaperIDs.contains(item.id)
            switch statusFilter {
            case .all:
                break
            case .applied where !isApplied:
                return false
            case .unapplied where isApplied:
                return false
            case .unavailable where item.availability == .available:
                return false
            default:
                break
            }

            let matchesDestination: Bool
            switch destination {
            case .workshop, .all, .displaysOverview, .queue:
                matchesDestination = true
            case .display(let displayID):
                matchesDestination = assignmentsByDisplay[displayID] == item.id
            case .recent:
                matchesDestination = item.lastUsedAt != nil
            case .ungrouped(let ids):
                matchesDestination = item.isUngrouped(in: ids)
            case .group(let groupID):
                matchesDestination = item.groupID == groupID
            case .images:
                matchesDestination = item.type == .image
            case .videos:
                matchesDestination = item.type == .video
            case .scenes:
                matchesDestination = item.type == .scene
            case .web:
                matchesDestination = item.type == .web
            case .favorites:
                matchesDestination = item.isFavorite
            }
            guard matchesDestination else { return false }

            guard !normalizedTags.isEmpty else { return true }
            return (item.tags ?? []).contains { normalizedTags.contains(WallpaperTagFilter.key($0)) }
        }

        let ordered = filtered.sorted { lhs, rhs in
            switch sortOrder {
            case .recentlyAdded:
                return lhs.createdAt > rhs.createdAt
            case .recentlyUsed:
                return (lhs.lastUsedAt ?? .distantPast) > (rhs.lastUsedAt ?? .distantPast)
            case .name:
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        }

        return ordered
    }
}
