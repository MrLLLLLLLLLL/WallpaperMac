import Foundation
import Darwin

/// A stored path is not proof of ownership. Only mutate a recognized layout
/// belonging to the expected item. The selected library itself can be an alias.
public struct LibraryResourcePaths: Sendable {
    private let root: URL

    public init(libraryURL: URL) {
        root = libraryURL.standardizedFileURL
    }

    public func contains(_ url: URL) -> Bool {
        guard url.isFileURL, root.isFileURL else { return false }
        let components = url.pathComponents
        let base = root.pathComponents
        guard components.count > base.count, components.starts(with: base) else { return false }
        var current = root
        for part in components.dropFirst(base.count) {
            guard part != ".", part != "..", !part.isEmpty else { return false }
            current.appendPathComponent(part)
            var info = stat()
            if lstat(current.path, &info) == 0 {
                guard info.st_mode & S_IFMT != S_IFLNK else { return false }
            } else if errno != ENOENT {
                return false
            }
        }
        return true
    }

    enum Layout { case current, legacy }

    func layout(of url: URL, id: UUID) -> Layout? {
        let assets = root.appendingPathComponent("Assets")
        let parent = url.deletingLastPathComponent().path
        if parent == assets.appendingPathComponent(id.uuidString).path {
            return .current
        }
        let prefix = id.uuidString + "-"
        let name = url.lastPathComponent
        guard parent == assets.path, name.hasPrefix(prefix),
              !["", ".", ".."].contains(String(name.dropFirst(prefix.count))) else { return nil }
        return .legacy
    }

    public func ownsAsset(_ item: WallpaperItem) -> Bool {
        item.storageMode == .managedCopy && layout(of: item.sourceURL, id: item.id) != nil && contains(item.sourceURL)
    }

    public func ownsGeneratedFile(_ url: URL, directory: String, id: UUID) -> Bool {
        url.deletingLastPathComponent().path == root.appendingPathComponent(directory).path
            && url.deletingPathExtension().lastPathComponent == id.uuidString
            && !url.pathExtension.isEmpty && contains(url)
    }

    /// Property files are generated with fresh UUID names, even for folders.
    public func ownsProperty(_ url: URL, item: WallpaperItem) -> Bool {
        let directory = item.sourceURL.appendingPathComponent("wallpapermac-properties")
        return url.deletingLastPathComponent().path == directory.path
            && UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil
            && ownsAsset(item) && contains(url)
    }
}
