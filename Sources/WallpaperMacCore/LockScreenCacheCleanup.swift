import Darwin
import Foundation

/// A user-confirmed cleanup of the macOS image extension's shared BMP cache.
/// This never visits the wallpaper library, Work, Stills or AerialBackups.
public enum LockScreenCacheCleanup {
    public struct Plan: Identifiable, Sendable {
        public let id = UUID()
        fileprivate let home: URL
        fileprivate let directory: Directory
        fileprivate let entries: [Entry]
        public var fileCount: Int { entries.count }
        public var allocatedBytes: Int64 { entries.reduce(0) { $0 + $1.bytes } }
    }

    public struct Result: Sendable {
        public fileprivate(set) var moved = 0
        public fileprivate(set) var movedBytes: Int64 = 0
        public fileprivate(set) var skipped = 0
        public fileprivate(set) var failed = 0
        public fileprivate(set) var stopped = false
        public fileprivate(set) var firstError: String?
    }

    public enum Failure: LocalizedError {
        case unavailable, changed

        public var errorDescription: String? {
            switch self {
            case .unavailable: return "无法安全访问系统图片缓存，未清理。可在访达中检查目录和权限。"
            case .changed: return "系统图片缓存目录已变化，请重新统计后再试。"
            }
        }
    }

    fileprivate struct Directory: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t

        init(_ url: URL) throws {
            var info = stat()
            guard url.isFileURL, url.standardizedFileURL.path == url.resolvingSymlinksInPath().path,
                  lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == getuid() else { throw Failure.unavailable }
            device = info.st_dev
            inode = info.st_ino
        }
    }

    fileprivate struct Entry: Hashable, Sendable {
        let url: URL
        let group: String
        let sourceTime: Double
        let inode: ino_t
        let length: Int64
        let bytes: Int64
        let modified: Int
        let modifiedNanos: Int
        let changed: Int
        let changedNanos: Int
        let accessed: Int

        init?(_ url: URL, in directory: Directory) {
            // Only accept the observed macOS naming scheme. The final field
            // encodes the source modification date as an NSDate bit pattern.
            guard url.pathExtension == "bmp" else { return nil }
            let parts = url.deletingPathExtension().lastPathComponent.split(separator: "-", omittingEmptySubsequences: false)
            guard parts.count == 5, parts[0].utf8.count == 64,
                  parts[0].utf8.allSatisfy(Self.isHex),
                  parts[1...3].allSatisfy({ !$0.isEmpty && $0.utf8.count <= 6 && $0.utf8.allSatisfy { (48...57).contains($0) } }),
                  parts[4].utf8.count == 16, parts[4].utf8.allSatisfy(Self.isHex),
                  let bits = UInt64(parts[4], radix: 16) else { return nil }
            let timestamp = Double(bitPattern: bits)
            guard timestamp.isFinite else { return nil }
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_dev == directory.device, info.st_uid == getuid(), info.st_nlink == 1,
                  (54...Int64(UInt32.max)).contains(info.st_size) else { return nil }
            self.url = url
            group = parts[1...3].joined(separator: "-")
            sourceTime = timestamp + Date.timeIntervalBetween1970AndReferenceDate
            inode = info.st_ino
            length = info.st_size
            bytes = info.st_blocks * 512
            modified = info.st_mtimespec.tv_sec
            modifiedNanos = info.st_mtimespec.tv_nsec
            changed = info.st_ctimespec.tv_sec
            changedNanos = info.st_ctimespec.tv_nsec
            accessed = info.st_atimespec.tv_sec
        }

        private static func isHex(_ c: UInt8) -> Bool {
            (48...57).contains(c) || (97...102).contains(c)
        }

        /// Open only at commit time: reading the header can update access time.
        func isBitmap(in directory: Directory) -> Bool {
            let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == getuid(), info.st_nlink == 1, info.st_dev == directory.device,
                  info.st_ino == inode, info.st_size == length,
                  info.st_ctimespec.tv_sec == changed, info.st_ctimespec.tv_nsec == changedNanos else { return false }
            var header = [UInt8](repeating: 0, count: 6)
            guard read(fd, &header, 6) == 6, header[0] == 0x42, header[1] == 0x4d else { return false }
            let declaredSize = header.dropFirst(2).reversed().reduce(Int64(0)) { $0 * 256 + Int64($1) }
            return declaredSize == length
        }
    }

    /// The file names provide no reliable application ID. Protect the current
    /// desktop images and journalled originals by URL and by source timestamp.
    private struct Protection {
        let inodes: Set<ino_t>
        let times: [Double]

        init(_ urls: [URL], directory: Directory) {
            var ids = Set<ino_t>()
            var dates: [Double] = []
            for url in urls where url.isFileURL {
                var info = stat()
                guard stat(url.path, &info) == 0 else { continue }
                // NSWorkspace and directory enumeration can return different
                // paths for one file, for example /var and /private/var.
                if info.st_dev == directory.device { ids.insert(info.st_ino) }
                dates.append(Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
            }
            inodes = ids
            times = dates
        }

        func contains(_ entry: Entry) -> Bool {
            inodes.contains(entry.inode) || times.contains { abs($0 - entry.sourceTime) < 1 }
        }
    }

    public static func preview(
        under home: URL, protecting urls: [URL], now: Date = Date()
    ) async throws -> Plan {
        try Task.checkCancellation()
        let root = LockScreenStorage.systemImageCache(under: home)
        let directory = try Directory(root)
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        } catch {
            throw Failure.unavailable
        }
        var groups: [String: [Entry]] = [:]
        for file in files {
            try Task.checkCancellation()
            guard let entry = Entry(file, in: directory) else { continue }
            groups[entry.group, default: []].append(entry)
        }
        let protection = Protection(urls, directory: directory)
        let cutoff = now.timeIntervalSince1970 - 3600
        var eligible: [Entry] = []
        for group in groups.values {
            let newestFirst = group.sorted {
                ($0.modified, $0.modifiedNanos, $0.inode) > ($1.modified, $1.modifiedNanos, $1.inode)
            }
            for entry in newestFirst.dropFirst(3)
            where Double(max(entry.accessed, entry.modified, entry.changed)) < cutoff && !protection.contains(entry) {
                eligible.append(entry)
            }
        }
        return Plan(home: home, directory: directory, entries: eligible)
    }

    /// Re-scan after confirmation. A newly eligible file cannot join a plan,
    /// and files that were accessed, replaced or changed are skipped.
    public static func moveToTrash(
        _ plan: Plan,
        protecting urls: [URL],
        now: Date = Date(),
        progress: @Sendable (Int) async -> Void = { _ in },
        trash: @Sendable (URL) throws -> Void
    ) async throws -> Result {
        let refreshed = try await preview(under: plan.home, protecting: urls, now: now)
        guard plan.directory == refreshed.directory else { throw Failure.changed }
        guard access(LockScreenStorage.systemImageCache(under: plan.home).path, W_OK | X_OK) == 0 else {
            throw Failure.unavailable
        }
        let candidates = Set(refreshed.entries)
        var result = Result()
        for (index, entry) in plan.entries.enumerated() {
            if index.isMultiple(of: 32) { await progress(index) }
            // Once any file has moved, report the exact partial result rather
            // than losing the counts to a thrown CancellationError.
            if Task.isCancelled {
                result.stopped = true
                break
            }
            guard candidates.contains(entry),
                  Entry(entry.url, in: plan.directory) == entry,
                  entry.isBitmap(in: plan.directory) else {
                result.skipped += 1
                continue
            }
            do {
                try trash(entry.url)
                result.moved += 1
                result.movedBytes += entry.bytes
            } catch {
                result.failed += 1
                if result.firstError == nil {
                    let cause = error as NSError
                    switch (cause.domain, cause.code) {
                    case (NSCocoaErrorDomain, NSFileWriteNoPermissionError), (NSCocoaErrorDomain, NSFileReadNoPermissionError),
                         (NSPOSIXErrorDomain, Int(EACCES)), (NSPOSIXErrorDomain, Int(EPERM)):
                        result.firstError = "没有权限将部分图片移到废纸篓，请在访达中检查目录权限。"
                    default:
                        result.firstError = error.localizedDescription
                    }
                }
            }
        }
        if !result.stopped { await progress(plan.fileCount) }
        return result
    }
}
