import Foundation

/// Semantic groups used inside the Workshop's single top-level resolution
/// filter. Raw Steam tag names remain the query values.
public enum WorkshopResolutionGroup: String, CaseIterable, Identifiable, Sendable, Hashable {
    case standardDefinition
    case portrait
    case ultrawide
    case dualMonitor
    case tripleMonitor
    case portraitMonitor
    case exactDimensions
    case other

    public var id: String { rawValue }

    public static func classify(_ tag: String) -> WorkshopResolutionGroup? {
        let value = normalized(tag)
        let hasDimensions = value.range(of: #"\d{3,5}\s*[x×]\s*\d{3,5}"#, options: .regularExpression) != nil
        if ["portrait monitor", "vertical monitor", "portrait display"].contains(where: value.contains) {
            return .portraitMonitor
        }
        if ["dual monitor", "dual-monitor", "dual monitors", "dual screen", "dual-screen", "double monitor", "2 monitors"].contains(where: value.contains) {
            return .dualMonitor
        }
        if ["triple monitor", "triple monitors", "triple screen", "triple-screen", "3 monitors"].contains(where: value.contains) {
            return .tripleMonitor
        }
        if ["portrait", "vertical", "vertical screen"].contains(where: value.contains) {
            return .portrait
        }
        if value.contains("ultrawide") || value.contains("ultra wide") || value.contains("ultra-wide") {
            return .ultrawide
        }
        if ["sd", "standard definition", "standard resolution", "low resolution", "480p", "576p"].contains(value) {
            return .standardDefinition
        }
        if value == "other resolution" || value == "unspecified resolution" {
            return .other
        }
        if hasDimensions {
            return .exactDimensions
        }
        return nil
    }

    private static func normalized(_ tag: String) -> String {
        tag.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "–", with: "-")
    }
}
/// A stable seed for the tag sidebar. Steam does not expose a reliable public
/// endpoint for the complete, changing tag catalog, so live tags are merged
/// into this known catalog as browse pages are read.
public enum WorkshopBrowseTaxonomy {
    public static var knownFilterTags: [String] {
        let knownSteamTags = [
            "Abstract", "Anime", "Animal", "Animals", "Architecture", "Audio responsive", "Artwork",
            "Boys", "Cartoon", "Car", "Cars", "City", "Christmas", "CGI", "Cyberpunk", "Cute",
            "Customizable", "Dark", "Dynamic resolution", "Female", "Females", "Fantasy", "Fireworks",
            "Game", "Games", "Girls", "Halloween", "Illustration", "Interactive", "Internet things",
            "Landscape", "Light", "Looping", "Male", "Males", "Medieval", "Minimalist", "MMD",
            "Movie", "Music", "Nature", "Neon", "Network things", "Not specified style", "No style",
            "Original", "Pixel art", "Portrait", "Portrait monitor", "Rain", "Relaxing", "Relax",
            "Retro", "Sci-fi", "Sci fi", "Science fiction", "Seasonal", "Space", "Sports", "Spring", "Summer",
            "Technology", "TV show", "Vehicle", "Vehicles", "Vertical monitor", "Winter", "Autumn",
            "Fall", "Undefined style", "Unspecified style", "480p", "576p", "SD", "Standard definition", "Standard resolution", "Ultrawide",
            "Ultra wide", "Dual monitor", "Dual monitors", "Dual screen", "Triple monitor", "Triple monitors",
            "Triple screen", "Video", "Web", "Scene", "Application", "Everyone", "Questionable", "Mature",
            "Preset", "Wallpaper"
        ]
        let reserved: Set<String> = [
            "video", "web", "scene", "application", "everyone", "questionable", "mature", "preset", "wallpaper"
        ]
        return Set(knownSteamTags)
            .filter { tag in
                let normalized = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return !reserved.contains(normalized) && WorkshopResolutionGroup.classify(tag) == nil
            }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Combines the seeded catalog with tags discovered in Workshop results.
    /// Generic facets and resolution tags stay in their own top-level filters.
    public static func filterableTags(
        discoveredTags: Set<String>,
        selectedTags: Set<String> = []
    ) -> [String] {
        let reserved: Set<String> = [
            "video", "web", "scene", "application", "everyone", "questionable", "mature", "preset", "wallpaper"
        ]
        var tagsByNormalizedName = Dictionary(
            uniqueKeysWithValues: knownFilterTags.map {
                ($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), $0)
            }
        )
        for tag in discoveredTags.union(selectedTags).sorted(by: {
            $0.localizedStandardCompare($1) == .orderedAscending
        }) {
            let normalized = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !normalized.isEmpty, !reserved.contains(normalized), WorkshopResolutionGroup.classify(tag) == nil else {
                continue
            }
            if tagsByNormalizedName[normalized] == nil {
                tagsByNormalizedName[normalized] = tag
            }
        }
        return tagsByNormalizedName.values.sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
    }
}
