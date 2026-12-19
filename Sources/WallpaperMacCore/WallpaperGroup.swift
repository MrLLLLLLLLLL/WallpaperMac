import Foundation

public struct WallpaperGroup: Identifiable, Codable, Equatable, Sendable {
    public static let ungroupedName = "未分组"
    public var displayName: String {
        name == Self.ungroupedName ? "\(name)（自定义）" : name
    }

    public let id: UUID
    public var name: String
    public let createdAt: Date

    public init(id: UUID = UUID(), name: String, createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
    }
}

public extension WallpaperItem {
    /// A missing group file must not strand wallpapers or rewrite their original IDs.
    func isUngrouped(in groupIDs: Set<UUID>) -> Bool {
        guard let groupID else { return true }
        return !groupIDs.contains(groupID)
    }
}
