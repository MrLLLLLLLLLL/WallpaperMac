import CryptoKit
import Darwin
import Foundation

/// The working movie and the old-system snapshot cache belong to one renderer
/// process at a time. The lease also serializes recovery of the Aerial slots.
public final class LockScreenWorkspace {
    public let root: URL
    private let fd: Int32
    private var work: URL { root.appendingPathComponent("Work", isDirectory: true) }
    private var stills: URL { root.appendingPathComponent("Stills", isDirectory: true) }
    private let fm = FileManager.default

    public enum Failure: LocalizedError {
        case busy, unsafePath

        public var errorDescription: String? {
            switch self {
            case .busy: return "另一个 WallpaperMac 实例正在管理锁屏壁纸，退出它后可重试。"
            case .unsafePath: return "锁屏工作目录或文件异常，已停止访问。"
            }
        }
    }

    public init(root: URL) throws {
        self.root = root.standardizedFileURL
        try Self.ensureDirectory(self.root)
        let lock = self.root.appendingPathComponent(".sync.lock")
        let descriptor = open(lock.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard descriptor >= 0 else { throw Self.ioError() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1 else {
            close(descriptor)
            throw Failure.unsafePath
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let error: Error = errno == EWOULDBLOCK ? Failure.busy : Self.ioError()
            close(descriptor)
            throw error
        }
        fd = descriptor
    }

    // Leave the lock inode in place for the next process. The kernel releases
    // the lease even if this process is killed in the middle of an export.
    deinit { close(fd) }

    /// Called only when taking the lease, before starting an encoder.
    public func removeInterruptedWork() throws {
        guard try Self.validateDirectory(work) else { return }
        for child in try fm.contentsOfDirectory(at: work, includingPropertiesForKeys: nil) {
            guard UUID(uuidString: child.lastPathComponent) != nil,
                  (try? Self.validateDirectory(child)) == true else { continue }
            // Only our own fixed output names are eligible. Leave unexpected
            // files (including links) untouched rather than recursively deleting.
            try removeWorkDirectory(child)
        }
    }

    public func makeWorkDirectory() throws -> URL {
        try Self.ensureDirectory(work)
        let directory = work.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return directory
    }

    public func removeWorkDirectory(_ directory: URL) throws {
        guard directory.deletingLastPathComponent().standardizedFileURL.path == work.standardizedFileURL.path,
              UUID(uuidString: directory.lastPathComponent) != nil,
              try Self.validateDirectory(directory) else { return }
        for name in ["loop.mov", "silent.mov"] {
            let file = directory.appendingPathComponent(name)
            if Self.isOwnedFile(file) { try fm.removeItem(at: file) }
        }
        if try fm.contentsOfDirectory(atPath: directory.path).isEmpty {
            try fm.removeItem(at: directory)
        }
    }

    /// Immutable contents keep a stable wallpaper URL when the same frame is
    /// generated again. A different frame must get a different URL: macOS
    /// may display stale pixels if an existing wallpaper path is overwritten.
    public func storeStill(_ jpeg: Data) throws -> URL {
        try Self.ensureDirectory(stills)
        let digest = SHA256.hash(data: jpeg).map { String(format: "%02x", $0) }.joined()
        let file = stills.appendingPathComponent("still-\(digest).jpg")
        if Self.isOwnedFile(file) { return file }
        var info = stat()
        guard lstat(file.path, &info) != 0, errno == ENOENT else { throw Failure.unsafePath }
        try jpeg.write(to: file, options: [.atomic])
        return file
    }

    /// Keep journalled files even if their display is disconnected. Never
    /// delete underlying wallpaper resources, backups, or macOS image files.
    public func removeUnusedStills(keeping paths: Set<String>) throws {
        guard try Self.validateDirectory(stills) else { return }
        for file in try fm.contentsOfDirectory(at: stills, includingPropertiesForKeys: nil) {
            let name = file.lastPathComponent
            guard name.hasPrefix("still-"), name.hasSuffix(".jpg"),
                  name.count == 74, name.dropFirst(6).dropLast(4).allSatisfy({ "0123456789abcdef".contains($0) }),
                  !paths.contains(file.standardizedFileURL.path), Self.isOwnedFile(file) else { continue }
            try fm.removeItem(at: file)
        }
    }

    private static func isOwnedFile(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid()
    }

    private static func ensureDirectory(_ directory: URL) throws {
        if try validateDirectory(directory) { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard try validateDirectory(directory) else { throw Failure.unsafePath }
    }

    private static func validateDirectory(_ directory: URL) throws -> Bool {
        guard directory.isFileURL,
              directory.standardizedFileURL.path == directory.resolvingSymlinksInPath().standardizedFileURL.path else {
            throw Failure.unsafePath
        }
        var info = stat()
        guard lstat(directory.path, &info) == 0 else {
            if errno == ENOENT { return false }
            throw ioError()
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { throw Failure.unsafePath }
        return true
    }

    private static func ioError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
