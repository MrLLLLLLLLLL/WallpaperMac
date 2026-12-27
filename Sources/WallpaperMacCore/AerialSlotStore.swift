import Darwin
import Foundation

/// macOS 26 uses one set of downloaded Aerial movies across displays and Spaces.
/// The backup directory doubles as the recovery journal. Clones and atomic renames
/// stay on the same APFS volume. Never edit a downloaded movie in place.
public struct AerialSlotStore: Sendable {
    private let videos: URL
    private let backups: URL
    private let marker = "com.wallpapermac.aerial"
    private let originalMarker = "com.wallpapermac.aerial.original"
    private var fm: FileManager { .default }

    public init(videos: URL, backups: URL) {
        self.videos = videos
        self.backups = backups
    }

    public enum Failure: LocalizedError {
        case noDownload, unsafeFile, changed
        public var errorDescription: String? {
            switch self {
            case .noDownload: return "请在系统设置的“墙纸”中下载并选用一款 Apple 航拍墙纸，开启“显示为屏幕保护程序”，然后重试。"
            case .unsafeFile: return "航拍视频或备份路径异常，已停止替换。"
            case .changed: return "系统航拍文件已被修改或移除。未覆盖现有文件；原件保留在 WallpaperMac/LockScreen/AerialBackups 中。"
            }
        }
    }

    private func contents(of directory: URL) throws -> [URL] {
        guard directory.standardizedFileURL.path == directory.resolvingSymlinksInPath().standardizedFileURL.path else {
            throw Failure.unsafeFile
        }
        do { return try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        }
    }

    private func movies(in directory: URL) throws -> [URL] {
        try contents(of: directory)
            .filter { $0.pathExtension.lowercased() == "mov" && UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil }
            .sorted { $0.path < $1.path }
    }

    private func checkFile(_ url: URL) throws -> stat {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_uid == getuid() else { throw Failure.unsafeFile }
        return info
    }

    private func signature(_ file: URL) throws -> Data {
        let info = try checkFile(file)
        return Data("\(info.st_ino)-\(info.st_size)-\(info.st_mtimespec.tv_sec)-\(info.st_mtimespec.tv_nsec)".utf8)
    }

    private func attribute(_ key: String, at file: URL) throws -> Data? {
        let count = getxattr(file.path, key, nil, 0, 0, XATTR_NOFOLLOW)
        if count < 0 && errno == ENOATTR { return nil }
        guard (0...65536).contains(count) else { throw Failure.unsafeFile }
        var data = Data(count: count)
        let read = data.withUnsafeMutableBytes { getxattr(file.path, key, $0.baseAddress, count, 0, XATTR_NOFOLLOW) }
        guard read == count else { throw Failure.changed }
        return data
    }

    private func setAttribute(_ key: String, data: Data, at file: URL) throws {
        let result = data.withUnsafeBytes { setxattr(file.path, key, $0.baseAddress, data.count, 0, XATTR_NOFOLLOW) }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private func removeAttribute(_ key: String, at file: URL) throws {
        let result = removexattr(file.path, key, XATTR_NOFOLLOW)
        guard result == 0 || errno == ENOATTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private func clone(_ source: URL, to destination: URL) throws {
        guard clonefile(source.path, destination.path, UInt32(CLONE_NOFOLLOW)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func replace(_ destination: URL, with source: URL) throws {
        guard rename(source.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    public func hasOriginals() throws -> Bool { !(try movies(in: backups)).isEmpty }

    public func checkDownloads() throws {
        _ = try downloadedSlots()
    }

    public func downloadedIDs() throws -> Set<UUID> {
        Set(try movies(in: videos).compactMap(Self.movieID))
    }

    public func recoveryIDs() throws -> Set<UUID> {
        Set(try movies(in: backups).compactMap(Self.movieID))
    }

    private static func movieID(_ url: URL) -> UUID? {
        UUID(uuidString: url.deletingPathExtension().lastPathComponent)
    }

    private func movies(in directory: URL, matching id: UUID?) throws -> [URL] {
        let files = try movies(in: directory)
        guard let id else { return files }
        let matching = files.filter { Self.movieID($0) == id }
        guard matching.count <= 1 else { throw Failure.unsafeFile }
        return matching
    }

    private func downloadedSlots(matching id: UUID? = nil) throws -> [URL] {
        let slots = try movies(in: videos, matching: id)
        let names = Set(slots.map(\.lastPathComponent))
        // A removed download must not silently disappear from our checks
        // while its original is still in the recovery journal.
        guard try movies(in: backups, matching: id).allSatisfy({ names.contains($0.lastPathComponent) }) else {
            throw Failure.changed
        }
        guard !slots.isEmpty else { throw Failure.noDownload }
        return slots
    }

    /// Called on restart while holding the sync lease. A crash can leave a
    /// staged clone, but no staged clone is an original recovery file.
    public func removeInterruptedStaging() throws {
        for file in try contents(of: backups) {
            let name = file.lastPathComponent
            guard name.hasPrefix("."), name.hasSuffix(".partial"),
                  UUID(uuidString: String(name.dropFirst().dropLast(8))) != nil else { continue }
            var info = stat()
            guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else { continue }
            try fm.removeItem(at: file)
        }
    }

    public func install(_ movie: URL, in id: UUID? = nil, cacheDate: Date? = nil) throws {
        let slots = try downloadedSlots(matching: id)
        _ = try checkFile(movie)
        try fm.createDirectory(at: backups, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Preflight the whole set before moving or cloning anything. Refuse
        // to adopt a slot that another process replaced while we owned it.
        let targets = try slots.map { slot in
            let signature = try signature(slot)
            let original = backups.appendingPathComponent(slot.lastPathComponent)
            let hasOriginal = try fileExists(original)
            if hasOriginal {
                _ = try checkFile(original)
                guard try attribute(marker, at: slot) == signature else { throw Failure.changed }
            } else {
                guard try attribute(marker, at: slot) == nil else { throw Failure.changed }
            }
            return (slot, signature, original, hasOriginal)
        }
        do {
            for (slot, before, original, hasOriginal) in targets {
                if !hasOriginal {
                    let stagedOriginal = backups.appendingPathComponent(".\(UUID()).partial")
                    try clone(slot, to: stagedOriginal)
                    defer { try? fm.removeItem(at: stagedOriginal) }
                    // If interrupted before replacing the slot, we can
                    // distinguish the untouched Apple original from a new download.
                    try setAttribute(originalMarker, data: before, at: stagedOriginal)
                    try replace(original, with: stagedOriginal)
                }
                let staged = backups.appendingPathComponent(".\(UUID()).partial")
                try clone(movie, to: staged)
                defer { try? fm.removeItem(at: staged) }
                // Only the private clone may receive the reusable timestamp.
                // Record its ownership signature after setting the date.
                if let cacheDate {
                    try fm.setAttributes([.modificationDate: cacheDate], ofItemAtPath: staged.path)
                }
                for key in ["SourceURL", "LastETag"] {
                    if let value = try attribute(key, at: original) {
                        try setAttribute(key, data: value, at: staged)
                    }
                }
                try setAttribute(marker, data: signature(staged), at: staged)
                guard try signature(slot) == before else { throw Failure.changed }
                try replace(slot, with: staged)
            }
        } catch {
            _ = try? restore(only: id)
            throw error
        }
    }

    private func fileExists(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        if errno == ENOENT { return false }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    /// Retry every pending slot even if one restore fails. Use a single,
    /// persistent backup per slot; an external replacement wins, and we don't
    /// create an additional .saved file on each retry.
    @discardableResult
    public func restore(only id: UUID? = nil) throws -> Int {
        let originals = try movies(in: backups, matching: id)
        guard !originals.isEmpty else { return 0 }
        _ = try movies(in: videos)
        var restored = 0
        var failure: Error?
        for original in originals {
            do {
                _ = try checkFile(original)
                let slot = videos.appendingPathComponent(original.lastPathComponent)
                guard try fileExists(slot) else { throw Failure.changed }
                let current = try signature(slot)
                let installed = try attribute(marker, at: slot)
                if installed == nil, try attribute(originalMarker, at: original) == current {
                    // The first clone completed but the original was not
                    // overwritten. Its untouched live copy is already restored.
                    try fm.removeItem(at: original)
                    continue
                }
                guard installed == current else { throw Failure.changed }
                try removeAttribute(originalMarker, at: original)
                guard try signature(slot) == current else { throw Failure.changed }
                try replace(slot, with: original)
                restored += 1
            } catch { failure = error }
        }
        if let failure { throw failure }
        return restored
    }
}
