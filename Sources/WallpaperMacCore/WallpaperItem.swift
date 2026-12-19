import Foundation

public enum WallpaperType: String, Codable, CaseIterable, Equatable, Sendable {
    case image
    case video
    case web
    case scene

    public static func detect(from url: URL, fileManager: FileManager = .default) -> WallpaperType? {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return fromExtension(url.pathExtension)
        }

        if isDirectory.boolValue {
            if WallpaperEngineSceneCompatibility.isSceneProject(at: url, fileManager: fileManager) {
                return .scene
            }
            guard let enumerator = fileManager.enumerator(
                at: url,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else {
                return nil
            }
            let containsHTML = enumerator.contains { candidate in
                guard let candidate = candidate as? URL,
                      ["html", "htm"].contains(candidate.pathExtension.lowercased()) else {
                    return false
                }
                return (try? candidate.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true
            }
            return containsHTML ? .web : nil
        }

        return fromExtension(url.pathExtension)
    }

    private static func fromExtension(_ extensionName: String) -> WallpaperType? {
        switch extensionName.lowercased() {
        case "jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "tif", "tiff":
            return .image
        case "mp4", "mov", "m4v", "webm", "avi", "mkv":
            return .video
        case "html", "htm":
            return .web
        default:
            return nil
        }
    }
}

public enum StorageMode: String, Codable, CaseIterable, Equatable, Sendable {
    case managedCopy
    case externalReference
}

public enum WebWallpaperURL {
    public static func isValid(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else {
            return false
        }
        return true
    }
}

public enum WallpaperAvailability: String, Codable, CaseIterable, Equatable, Sendable {
    case available
    case importing
    case missing
    case unsupported
    case permissionDenied
}

public struct WallpaperMetadata: Codable, Equatable, Sendable {
    public var pixelWidth: Int?
    public var pixelHeight: Int?
    public var durationSeconds: Double?
    public var fileSizeBytes: Int64?
    public var fileExtension: String?

    public init(
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        durationSeconds: Double? = nil,
        fileSizeBytes: Int64? = nil,
        fileExtension: String? = nil
    ) {
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.durationSeconds = durationSeconds
        self.fileSizeBytes = fileSizeBytes
        self.fileExtension = fileExtension
    }
}

public struct WallpaperItem: Identifiable, Codable, Equatable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case id, name, type, sourceURL, playbackURL, entryURL, relativeEntryPath, storageMode, thumbnailURL, lockScreenOverrideURL, metadata, availability
        case createdAt, lastUsedAt, isFavorite, groupID, fitModeOverride, webInteractionEnabled, isHidden
        case workshopItemID, workshopProperties, workshopPropertyDefaults, tags
    }

    public let id: UUID
    public var name: String
    public var type: WallpaperType
    public var sourceURL: URL
    /// Optional app-managed copy used when the source container needs a playback-only compatibility fix.
    public var playbackURL: URL?
    public var entryURL: URL?
    /// Entry path relative to `sourceURL` for web projects whose source is a
    /// directory. Persisted so relocation still knows the user's chosen entry
    /// after a restart, when the original directory may no longer exist.
    public var relativeEntryPath: String?
    /// Optional per-wallpaper fit override; nil inherits the global policy.
    public var fitModeOverride: WallpaperFitMode?
    /// Only legacy web records lack a choice. New web imports explicitly opt out.
    public internal(set) var webInteractionEnabled: Bool?
    public var allowsWebInteraction: Bool { type == .web && webInteractionEnabled == true }
    /// Conceals the wallpaper from the library and queue while the hidden
    /// wallpapers switch is locked. The file itself is not encrypted.
    public var isHidden: Bool
    public var storageMode: StorageMode

    public func effectiveFitMode(global: WallpaperFitMode) -> WallpaperFitMode {
        fitModeOverride ?? global
    }

    public var thumbnailURL: URL?
    /// Optional user-selected static image used instead of the generated lock
    /// preview. Kept in the library so migration can rebase it with the index.
    public var lockScreenOverrideURL: URL?
    public var metadata: WallpaperMetadata?
    public var availability: WallpaperAvailability
    /// Steam Workshop id for items imported through the Workshop browser.
    /// Optional so older library indexes continue to decode unchanged.
    public var workshopItemID: String?
    /// Author tags retained from Workshop or an explicitly imported project.
    /// nil means not yet fetched; [] means fetched with no tags.
    public var tags: [String]?
    /// Resolved Wallpaper Engine settings carried by a Workshop preset.
    public var workshopProperties: [String: WorkshopJSONValue]?
    /// Original resolved values used by this wallpaper, for a one-click reset.
    public var workshopPropertyDefaults: [String: WorkshopJSONValue]?
    public var createdAt: Date
    public var lastUsedAt: Date?
    public var isFavorite: Bool
    public var groupID: UUID?

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        type = try container.decode(WallpaperType.self, forKey: .type)
        sourceURL = try container.decode(URL.self, forKey: .sourceURL)
        playbackURL = try container.decodeIfPresent(URL.self, forKey: .playbackURL)
        entryURL = try container.decodeIfPresent(URL.self, forKey: .entryURL)
        relativeEntryPath = try container.decodeIfPresent(String.self, forKey: .relativeEntryPath)
        fitModeOverride = try container.decodeIfPresent(WallpaperFitMode.self, forKey: .fitModeOverride)
        webInteractionEnabled = type == .web
            ? try container.decodeIfPresent(Bool.self, forKey: .webInteractionEnabled) : nil
        isHidden = try container.decodeIfPresent(Bool.self, forKey: .isHidden) ?? false
        storageMode = try container.decode(StorageMode.self, forKey: .storageMode)
        thumbnailURL = try container.decodeIfPresent(URL.self, forKey: .thumbnailURL)
        lockScreenOverrideURL = try container.decodeIfPresent(URL.self, forKey: .lockScreenOverrideURL)
        metadata = try container.decodeIfPresent(WallpaperMetadata.self, forKey: .metadata)
        // Legacy archives omitted several fields. Fall back conservatively:
        // missing availability must not look healthy, and missing createdAt
        // must not sort the item as brand new.
        availability = try container.decodeIfPresent(WallpaperAvailability.self, forKey: .availability) ?? .missing
        workshopItemID = try container.decodeIfPresent(String.self, forKey: .workshopItemID)
        tags = try container.decodeIfPresent([String].self, forKey: .tags).map(WallpaperTagFilter.normalized)
        workshopProperties = try container.decodeIfPresent(
            [String: WorkshopJSONValue].self,
            forKey: .workshopProperties
        )
        workshopPropertyDefaults = try container.decodeIfPresent(
            [String: WorkshopJSONValue].self,
            forKey: .workshopPropertyDefaults
        )
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? .distantPast
        lastUsedAt = try container.decodeIfPresent(Date.self, forKey: .lastUsedAt)
        isFavorite = try container.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
        groupID = try container.decodeIfPresent(UUID.self, forKey: .groupID)
    }

    public init(
        id: UUID = UUID(),
        name: String,
        type: WallpaperType,
        sourceURL: URL,
        playbackURL: URL? = nil,
        entryURL: URL? = nil,
        relativeEntryPath: String? = nil,
        fitModeOverride: WallpaperFitMode? = nil,
        webInteractionEnabled: Bool = false,
        isHidden: Bool = false,
        storageMode: StorageMode,
        thumbnailURL: URL? = nil,
        lockScreenOverrideURL: URL? = nil,
        metadata: WallpaperMetadata? = nil,
        availability: WallpaperAvailability = .available,
        workshopItemID: String? = nil,
        tags: [String]? = nil,
        workshopProperties: [String: WorkshopJSONValue]? = nil,
        workshopPropertyDefaults: [String: WorkshopJSONValue]? = nil,
        createdAt: Date = Date(),
        lastUsedAt: Date? = nil,
        isFavorite: Bool = false,
        groupID: UUID? = nil
    ) {
        self.id = id
        self.name = name
        self.type = type
        self.sourceURL = sourceURL
        self.playbackURL = playbackURL
        self.entryURL = entryURL
        self.relativeEntryPath = relativeEntryPath
        self.fitModeOverride = fitModeOverride
        self.webInteractionEnabled = type == .web ? webInteractionEnabled : nil
        self.isHidden = isHidden
        self.storageMode = storageMode
        self.thumbnailURL = thumbnailURL
        self.lockScreenOverrideURL = lockScreenOverrideURL
        self.metadata = metadata
        self.availability = availability
        self.workshopItemID = workshopItemID
        self.tags = tags.map(WallpaperTagFilter.normalized)
        self.workshopProperties = workshopProperties
        self.workshopPropertyDefaults = workshopPropertyDefaults
        self.createdAt = createdAt
        self.lastUsedAt = lastUsedAt
        self.isFavorite = isFavorite
        self.groupID = groupID
    }
}
