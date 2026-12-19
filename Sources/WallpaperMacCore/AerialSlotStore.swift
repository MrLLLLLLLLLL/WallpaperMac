import Darwin
import Foundation

/// macOS 26 uses one set of downloaded Aerial movies across displays and Spaces.
/// The backup directory doubles as the recovery journal. Clones and atomic renames
/// stay on the same APFS volume. Never edit a downloaded movie in place.
public struct AerialSlotStore: Sendable {
    private let videos: URL
    private let backups: URL
    private let marker = "com.wallpapermac.aerial"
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
            case .changed: return "航拍视频已被其他程序修改，已保留现有文件和备份。"
            }
        }
    }

    private func movies(in directory: URL) throws -> [URL] {
        guard fm.fileExists(atPath: directory.path) else { return [] }
        guard directory.standardizedFileURL.path == directory.resolvingSymlinksInPath().standardizedFileURL.path else {
            throw Failure.unsafeFile
        }
        return try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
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

    public func checkDownloads() throws {
        guard !(try movies(in: videos)).isEmpty else { throw Failure.noDownload }
    }

    public func install(_ movie: URL) throws {
        let slots = try movies(in: videos)
        guard !slots.isEmpty else { throw Failure.noDownload }
        _ = try checkFile(movie)
        try fm.createDirectory(at: backups, withIntermediateDirectories: true)
        _ = try movies(in: backups)
        do {
            for slot in slots {
                let before = try signature(slot)
                let original = backups.appendingPathComponent(slot.lastPathComponent)
                if fm.fileExists(atPath: original.path) {
                    _ = try checkFile(original)
                    guard try attribute(marker, at: slot) == before else { throw Failure.changed }
                } else {
                    guard try attribute(marker, at: slot) == nil else { throw Failure.changed }
                    try clone(slot, to: original)
                }
                let staged = backups.appendingPathComponent(".\(UUID()).partial")
                try clone(movie, to: staged)
                defer { try? fm.removeItem(at: staged) }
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
            _ = try? restore()
            throw error
        }
    }

    /// Retry every pending slot even if one restore fails. An external replacement
    /// wins. Keep its previous original separately rather than overwriting either.
    @discardableResult
    public func restore() throws -> Int {
        let originals = try movies(in: backups)
        guard !originals.isEmpty else { return 0 }
        _ = try movies(in: videos)
        var restored = 0
        var failure: Error?
        for original in originals {
            do {
                _ = try checkFile(original)
                let slot = videos.appendingPathComponent(original.lastPathComponent)
                if fm.fileExists(atPath: slot.path) {
                    let current = try signature(slot)
                    guard try attribute(marker, at: slot) == current else {
                        let saved = backups.appendingPathComponent("\(original.lastPathComponent).\(UUID()).saved")
                        try fm.moveItem(at: original, to: saved)
                        throw Failure.changed
                    }
                }
                try replace(slot, with: original)
                restored += 1
            } catch { failure = error }
        }
        if let failure { throw failure }
        return restored
    }
}
