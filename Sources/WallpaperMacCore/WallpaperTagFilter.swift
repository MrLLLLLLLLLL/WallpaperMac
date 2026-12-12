import Foundation

public struct WallpaperTagOption: Equatable, Identifiable, Sendable {
    /// Canonical identity; display text keeps the author's original spelling.
    public let id: String
    public let title: String
    public let count: Int

    public init(id: String, title: String, count: Int) {
        self.id = id
        self.title = title
        self.count = count
    }
}

public enum WallpaperTagFilter {
    public static func key(_ tag: String) -> String {
        tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public static func normalized(_ tags: [String]) -> [String] {
        var seen = Set<String>()
        return tags.compactMap { tag in
            let title = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, seen.insert(key(title)).inserted else { return nil }
            return title
        }
    }

    public static func matches(_ item: WallpaperItem, selectedTags: Set<String>) -> Bool {
        let selection = Set(selectedTags.map(key).filter { !$0.isEmpty })
        guard !selection.isEmpty else { return true }
        return (item.tags ?? []).contains { selection.contains(key($0)) }
    }

    /// Counts each wallpaper once per tag. Hidden-only labels must never be
    /// offered while the library's hidden section is locked.
    public static func options(
        in items: [WallpaperItem],
        showsHiddenWallpapers: Bool
    ) -> [WallpaperTagOption] {
        var titles: [String: String] = [:]
        var counts: [String: Int] = [:]
        for item in items where showsHiddenWallpapers || !item.isHidden {
            for tag in normalized(item.tags ?? []) {
                let id = key(tag)
                if titles[id] == nil { titles[id] = tag }
                counts[id, default: 0] += 1
            }
        }
        return titles.map { id, title in
            WallpaperTagOption(id: id, title: title, count: counts[id, default: 0])
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
}
