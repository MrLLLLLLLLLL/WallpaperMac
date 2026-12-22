import Foundation

/// Read-only interpretation of the current WallpaperAgent selections. A movie
/// belongs to an asset UUID, not a display number or a position in a directory.
/// An unrecognized selection must never cause us to overwrite unrelated movies.
public struct AerialDisplaySelection: Sendable {
    public enum Choice: Equatable, Sendable {
        case movie(UUID)
        case other
        case unknown
    }

    private let shared: Choice?
    private let displays: [UUID: Choice]
    // macOS 26's "default" is Tahoe Day. Do not extrapolate this to future OSes.
    private static let tahoeDay = UUID(uuidString: "4C108785-A7BA-422E-9C79-B0129F1D5550")!

    public init(data: Data, systemMajorVersion: Int) throws {
        guard let root = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw CocoaError(.propertyListReadCorrupt)
        }
        let tahoe = systemMajorVersion == 26 || systemMajorVersion == 16
        shared = (root["AllSpacesAndDisplays"] as? [String: Any]).map { Self.choice($0, tahoe: tahoe) }
        var choices: [UUID: Choice] = [:]
        // Displays is the live selection. The empty Space can hold the
        // fallback for a new display. Other Spaces may be stale or inactive.
        let spaces = root["Spaces"] as? [String: Any]
        let fallback = spaces?[""] as? [String: Any]
        for records in [fallback?["Displays"], root["Displays"]] {
            guard let records = records as? [String: Any] else { continue }
            for (key, value) in records {
                guard let id = UUID(uuidString: key) else { continue }
                choices[id] = (value as? [String: Any]).map { Self.choice($0, tahoe: tahoe) } ?? .unknown
            }
        }
        displays = choices
    }

    public func choice(for displayUUID: String?) -> Choice {
        if let shared { return shared }
        guard let displayUUID, let id = UUID(uuidString: displayUUID) else { return .unknown }
        return displays[id] ?? .unknown
    }

    private static func choice(_ entry: [String: Any], tahoe: Bool) -> Choice {
        // Linked uses the same asset for Desktop and Idle. An independent
        // screen saver alone does not tell us which wallpaper a display uses.
        guard let wallpaper = (entry["Linked"] as? [String: Any]) ?? (entry["Desktop"] as? [String: Any]),
              let content = wallpaper["Content"] as? [String: Any],
              let choices = content["Choices"] as? [[String: Any]], choices.count == 1,
              let choice = choices.first, let provider = choice["Provider"] as? String else { return .unknown }
        if provider == "default" { return tahoe ? .movie(tahoeDay) : .unknown }
        guard provider == "com.apple.wallpaper.choice.aerials" else { return .other }
        guard let data = choice["Configuration"] as? Data,
              let config = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let asset = config["assetID"] as? String,
              let id = UUID(uuidString: asset) else { return .unknown }
        return .movie(id)
    }
}
