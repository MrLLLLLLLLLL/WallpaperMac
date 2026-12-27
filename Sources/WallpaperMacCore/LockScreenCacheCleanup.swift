import Darwin
import Foundation

/// Only macOS's two known extension directories can supply cleanup candidates.
/// The app's encoder, snapshots, downloaded videos and backups are never targets.
public enum LockScreenCacheCleanup {
    public struct Limits: Equatable, Sendable {
        public let maximumBytes: Int64
        public let targetBytes: Int64

        public init?(maximumBytes: Int64, targetBytes: Int64) {
            guard targetBytes >= 0, targetBytes < maximumBytes else { return nil }
            self.maximumBytes = maximumBytes
            self.targetBytes = targetBytes
        }
    }

    public struct Summary: Equatable, Sendable {
        public let image: LockScreenStorage.Usage
        public let aerial: LockScreenStorage.Usage
        public var combined: LockScreenStorage.Usage { image.adding(aerial) }
        public let candidateBytes: Int64
        public let candidateCount: Int
        public let cleanupFailure: Failure?

        public func reached(_ limit: Int64) -> Bool {
            guard limit > 0, let bytes = combined.allocatedBytes else { return false }
            return bytes >= limit
        }
    }

    public struct Plan: Identifiable, Sendable {
        public let id = UUID()
        public let summary: Summary
        fileprivate let home: URL
        fileprivate let directories: [Kind: Directory]
        fileprivate let entries: [Entry]
        public var fileCount: Int { summary.candidateCount }
        public var allocatedBytes: Int64 { summary.candidateBytes }
    }

    public struct Result: Sendable {
        public fileprivate(set) var moved = 0
        public fileprivate(set) var movedBytes: Int64 = 0
        public fileprivate(set) var skipped = 0
        public fileprivate(set) var failed = 0
        public fileprivate(set) var stopped = false
        public fileprivate(set) var firstError: String?
    }

    public enum Failure: LocalizedError, Equatable, Sendable {
        case unavailable, protectionUnavailable, changed, busyCheck

        public var errorDescription: String? {
            switch self {
            case .unavailable: return "无法安全读取全部墙纸缓存，已暂停清理。请在访达中检查目录和权限。"
            case .protectionUnavailable: return "无法核对航拍视频和恢复备份，已暂停清理。仍可查看缓存占用。"
            case .changed: return "系统墙纸缓存目录已变化，请刷新后再试。"
            case .busyCheck: return "无法核对正在使用的缓存文件，已暂停清理。"
            }
        }
    }

    fileprivate enum Kind: Sendable { case image, aerial }

    fileprivate struct Directory: Equatable, Sendable {
        let url: URL
        let device: dev_t
        let inode: ino_t

        init(_ url: URL, fd: Int32) throws {
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == getuid() else { throw Failure.unavailable }
            self.url = url
            device = info.st_dev
            inode = info.st_ino
        }

        /// A missing extension is normal. Access errors and links must not be
        /// treated as an empty cache or used to make an eviction decision.
        static func openDirectory(_ url: URL) throws -> Int32? {
            guard url.isFileURL else { throw Failure.unavailable }
            let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
            if fd >= 0 { return fd }
            if errno == ENOENT { return nil }
            throw Failure.unavailable
        }

        func isCurrent() -> Bool {
            var info = stat()
            return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR &&
                info.st_uid == getuid() && info.st_dev == device && info.st_ino == inode
        }
    }

    fileprivate struct Entry: Hashable, Sendable {
        let kind: Kind
        let name: String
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
        let accessedNanos: Int
        var lastUse: Int { max(accessed, modified, changed) }

        init?(_ name: String, kind: Kind, directory: Directory, info: stat) {
            // The final field encodes the source modification date as an
            // NSDate bit pattern. An Aerial prefix identifies a reusable slot.
            guard name.hasSuffix(".bmp"), info.st_mode & S_IFMT == S_IFREG,
                  info.st_dev == directory.device, info.st_uid == getuid(), info.st_nlink == 1,
                  (54...Int64(UInt32.max)).contains(info.st_size), info.st_blocks > 0 else { return nil }
            let parts = name.dropLast(4).split(separator: "-", omittingEmptySubsequences: false)
            guard parts.count == 5, parts[0].utf8.count == 64, parts[0].utf8.allSatisfy(Self.isHex),
                  parts[1...2].allSatisfy({ !$0.isEmpty && $0.utf8.count <= 6 && $0.first != "0"
                      && $0.utf8.allSatisfy { (48...57).contains($0) } }),
                  parts[3] == "0", parts[4].utf8.count == 16, parts[4].utf8.allSatisfy(Self.isHex),
                  let bits = UInt64(parts[4], radix: 16) else { return nil }
            let timestamp = Double(bitPattern: bits)
            guard timestamp.isFinite else { return nil }
            self.kind = kind
            self.name = name
            group = parts[(kind == .aerial ? 0 : 1)...3].joined(separator: "-")
            sourceTime = timestamp + Date.timeIntervalBetween1970AndReferenceDate
            inode = info.st_ino
            length = info.st_size
            bytes = info.st_blocks * 512
            modified = info.st_mtimespec.tv_sec
            modifiedNanos = info.st_mtimespec.tv_nsec
            changed = info.st_ctimespec.tv_sec
            changedNanos = info.st_ctimespec.tv_nsec
            accessed = info.st_atimespec.tv_sec
            accessedNanos = info.st_atimespec.tv_nsec
        }

        private static func isHex(_ c: UInt8) -> Bool {
            (48...57).contains(c) || (97...102).contains(c)
        }

        /// Header reads can update atime, so they belong solely to the commit.
        /// Pin the directory and hold the file lock until the operation ends.
        func commit(in directory: Directory, fd: Int32, trash: (@Sendable (URL) throws -> Void)?) throws -> Bool {
            guard directory.isCurrent() else { throw Failure.changed }
            let file = openat(fd, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK)
            guard file >= 0 else { return false }
            defer { close(file) }
            var info = stat()
            guard fstat(file, &info) == 0,
                  Entry(name, kind: kind, directory: directory, info: info) == self,
                  isBitmap(file), !Task.isCancelled,
                  fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_dev == directory.device, info.st_ino == inode, info.st_nlink == 1,
                  info.st_size == length, info.st_ctimespec.tv_sec == changed,
                  info.st_ctimespec.tv_nsec == changedNanos else { return false }
            if let trash {
                try trash(directory.url.appendingPathComponent(name))
            } else if unlinkat(fd, name, 0) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return true
        }

        private func isBitmap(_ file: Int32) -> Bool {
            var header = [UInt8](repeating: 0, count: 54)
            guard read(file, &header, 54) == 54, header[0] == 0x42, header[1] == 0x4d else { return false }
            func word(_ offset: Int, _ count: Int = 4) -> Int64 {
                header[offset..<(offset + count)].reversed().reduce(Int64(0)) { $0 * 256 + Int64($1) }
            }
            let offset = word(10), dib = word(14), width = word(18)
            let height = abs(Int64(Int32(bitPattern: UInt32(word(22)))))
            let depth = word(28, 2)
            guard word(2) == length, [40, 108, 124].contains(dib), offset >= 14 + dib,
                  (1...65536).contains(width), (1...65536).contains(height),
                  word(26, 2) == 1, [24, 32].contains(depth), [0, 3].contains(word(30)) else { return false }
            return offset + ((width * depth + 31) / 32) * 4 * height == length
        }
    }

    private struct Protection {
        let inodes: Set<ino_t>
        let times: [Double]

        init(_ urls: [URL], videos: [URL], directory: Directory) throws {
            var ids = Set<ino_t>()
            var dates: [Double] = []
            for url in urls + videos where url.isFileURL {
                var info = stat()
                guard stat(url.path, &info) == 0 else {
                    // An unavailable original desktop image can be an old
                    // entry. A movie just enumerated must still be readable.
                    if videos.contains(url) { throw Failure.protectionUnavailable }
                    continue
                }
                if info.st_dev == directory.device { ids.insert(info.st_ino) }
                dates.append(Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
            }
            inodes = ids
            times = dates
        }

        func contains(_ entry: Entry) -> Bool {
            inodes.contains(entry.inode) || times.contains { abs($0 - entry.sourceTime) < 1 }
        }

        /// Aerials can remain selected on a detached display or another Space.
        /// Protect every downloaded movie and its original, using metadata only.
        static func aerialSources(under home: URL) throws -> [URL] {
            let support = home.appendingPathComponent("Library/Application Support", isDirectory: true)
            let locations = [LockScreenStorage.aerialVideos(under: support),
                             LockScreenStorage.aerialBackups(in: LockScreenStorage.appFiles(under: support))]
            var sources: [URL] = []
            for location in locations {
                guard let fd = try Directory.openDirectory(location) else { continue }
                defer { close(fd) }
                let directory = try Directory(location, fd: fd)
                for file in try FileManager.default.contentsOfDirectory(at: location, includingPropertiesForKeys: nil)
                where file.pathExtension.lowercased() == "mov" {
                    sources.append(file)
                }
                guard directory.isCurrent() else { throw Failure.changed }
            }
            return sources
        }
    }

    /// One metadata pass per extension supplies both usage and eligible files.
    /// A partial measurement is useful in Settings but never authorizes cleanup.
    public static func scan(under home: URL, protecting urls: [URL], now: Date = Date()) async throws -> Plan {
        try Task.checkCancellation()
        // Foundation shortens /private/var and /private/tmp even after
        // resolvingSymlinksInPath(). Canonicalize only the trusted home, never
        // the extension path below it. O_NOFOLLOW_ANY then covers every child.
        guard home.isFileURL, let physical = realpath(home.path, nil) else { throw Failure.unavailable }
        defer { free(physical) }
        let canonical = URL(fileURLWithPath: String(cString: physical), isDirectory: true)
        guard canonical.standardizedFileURL.path == home.standardizedFileURL.path else { throw Failure.unavailable }
        let home = canonical
        var directories: [Kind: Directory] = [:]
        var eligible: [Entry] = []
        var cleanupFailure: Failure?
        func scanDirectory(_ url: URL, kind: Kind) throws -> LockScreenStorage.Usage {
            try Task.checkCancellation()
            do {
                guard let fd = try Directory.openDirectory(url) else { return .missing }
                defer { close(fd) }
                let directory = try Directory(url, fd: fd)
                var usage = LockScreenStorage.Usage.measured(allocatedBytes: 0, fileCount: 0)
                var groups: [String: [Entry]] = [:]
                var seen = Set<ino_t>()
                for name in try FileManager.default.contentsOfDirectory(atPath: url.path) {
                    try Task.checkCancellation()
                    var info = stat()
                    guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                        if errno == ENOENT { continue }
                        return .unavailable
                    }
                    guard info.st_dev == directory.device else { continue }
                    if info.st_mode & S_IFMT == S_IFDIR {
                        // Count nested data, but never clean it.
                        usage = usage.adding(try LockScreenStorage.measureFiles(at: url.appendingPathComponent(name)))
                        continue
                    }
                    guard info.st_mode & S_IFMT == S_IFREG, seen.insert(info.st_ino).inserted else { continue }
                    usage = usage.adding(.measured(allocatedBytes: info.st_blocks * 512, fileCount: 1))
                    guard let entry = Entry(name, kind: kind, directory: directory, info: info) else { continue }
                    groups[entry.group, default: []].append(entry)
                }
                guard directory.isCurrent() else { return .unavailable }
                directories[kind] = directory
                let protection: Protection
                do {
                    let videos = kind == .aerial && !groups.isEmpty ? try Protection.aerialSources(under: home) : []
                    protection = try Protection(urls, videos: videos, directory: directory)
                } catch {
                    // The cache is readable even if we cannot determine
                    // which frames belong to live or recoverable Aerials.
                    cleanupFailure = .protectionUnavailable
                    return usage
                }
                let cutoff = now.timeIntervalSince1970 - 3600
                for group in groups.values {
                    try Task.checkCancellation()
                    let newestFirst = group.sorted {
                        ($0.modified, $0.modifiedNanos, $0.inode) > ($1.modified, $1.modifiedNanos, $1.inode)
                    }
                    for entry in newestFirst.dropFirst(3)
                    where Double(entry.lastUse) + 1 <= cutoff && !protection.contains(entry) {
                        eligible.append(entry)
                    }
                }
                return usage
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return .unavailable
            }
        }

        let image = try scanDirectory(LockScreenStorage.systemImageCache(under: home), kind: .image)
        let aerial = try scanDirectory(LockScreenStorage.systemAerialCache(under: home), kind: .aerial)
        if image.adding(aerial) == .unavailable { cleanupFailure = .unavailable }
        if cleanupFailure != nil { eligible.removeAll() }
        eligible.sort {
            ($0.lastUse, $0.modified, $0.modifiedNanos, $0.inode) < ($1.lastUse, $1.modified, $1.modifiedNanos, $1.inode)
        }
        try Task.checkCancellation()
        let summary = Summary(image: image, aerial: aerial, candidateBytes: eligible.reduce(0) { $0 + $1.bytes },
                              candidateCount: eligible.count, cleanupFailure: cleanupFailure)
        return Plan(summary: summary, home: home, directories: directories, entries: eligible)
    }

    public static func preview(under home: URL, protecting urls: [URL], now: Date = Date()) async throws -> Plan {
        let plan = try await scan(under: home, protecting: urls, now: now)
        if let failure = plan.summary.cleanupFailure { throw failure }
        return plan
    }

    /// Manual cleanup never falls back to permanent deletion.
    public static func moveToTrash(
        _ plan: Plan, protecting urls: [URL], now: Date = Date(),
        progress: @Sendable (Int) async -> Void = { _ in },
        trash: @escaping @Sendable (URL) throws -> Void
    ) async throws -> Result {
        try await perform(plan, protecting: urls, now: now, limit: nil, progress: progress, trash: trash)
    }

    /// Only called after explicit opt-in. The trigger and the lower target
    /// are independent so the next wallpaper change need not evict again.
    public static func trimToLimit(
        _ plan: Plan, limits: Limits, protecting urls: [URL], now: Date = Date(),
        progress: @Sendable (Int) async -> Void = { _ in }
    ) async throws -> Result {
        if let failure = plan.summary.cleanupFailure { throw failure }
        guard plan.summary.reached(limits.maximumBytes) else { return Result() }
        return try await perform(plan, protecting: urls, now: now, limit: limits, progress: progress, trash: nil)
    }

    private static func perform(
        _ plan: Plan, protecting urls: [URL], now: Date, limit: Limits?,
        progress: @Sendable (Int) async -> Void, trash: (@Sendable (URL) throws -> Void)?
    ) async throws -> Result {
        try Task.checkCancellation()
        guard !plan.entries.isEmpty else { return Result() }
        let refreshed = try await preview(under: plan.home, protecting: urls, now: now)
        guard plan.directories == refreshed.directories else { throw Failure.changed }
        var goal = Int64.max
        if let limit {
            guard let total = refreshed.summary.combined.allocatedBytes, total >= limit.maximumBytes else { return Result() }
            goal = total - limit.targetBytes
        }
        let candidates = Set(refreshed.entries)
        var descriptors: [Kind: Int32] = [:]
        defer { for fd in descriptors.values { close(fd) } }
        for kind in Set(plan.entries.map(\.kind)) {
            guard let directory = plan.directories[kind],
                  let fd = try Directory.openDirectory(directory.url) else { throw Failure.changed }
            descriptors[kind] = fd
            guard try Directory(directory.url, fd: fd) == directory else { throw Failure.changed }
            guard access(directory.url.path, W_OK | X_OK) == 0 else { throw Failure.unavailable }
        }
        let directories = descriptors.keys.compactMap { plan.directories[$0] }
        var openFiles = try openInodes(in: directories)
        var nextCheck = ContinuousClock.now.advanced(by: .seconds(5))
        var result = Result()
        for (index, entry) in plan.entries.enumerated() {
            if result.movedBytes >= goal { break }
            if index.isMultiple(of: 32) { await progress(index) }
            if Task.isCancelled {
                result.stopped = true
                break
            }
            // A large Trash operation can last minutes. Don't rely on the
            // original list of open files for the entire operation.
            if ContinuousClock.now >= nextCheck {
                do {
                    openFiles = try openInodes(in: directories)
                    nextCheck = .now.advanced(by: .seconds(5))
                } catch {
                    result.stopped = true
                    if !Task.isCancelled { result.firstError = error.localizedDescription }
                    break
                }
            }
            guard candidates.contains(entry), !openFiles.contains(entry.inode),
                  let directory = plan.directories[entry.kind], let fd = descriptors[entry.kind] else {
                result.skipped += 1
                continue
            }
            do {
                guard try entry.commit(in: directory, fd: fd, trash: trash) else {
                    result.skipped += 1
                    continue
                }
                result.moved += 1
                result.movedBytes += entry.bytes
            } catch {
                result.failed += 1
                if result.firstError == nil {
                    let cause = error as NSError
                    switch (cause.domain, cause.code) {
                    case (NSCocoaErrorDomain, NSFileWriteNoPermissionError), (NSCocoaErrorDomain, NSFileReadNoPermissionError),
                         (NSPOSIXErrorDomain, Int(EACCES)), (NSPOSIXErrorDomain, Int(EPERM)):
                        result.firstError = "没有权限清理部分图片，请在访达中检查目录权限。"
                    default:
                        result.firstError = error.localizedDescription
                    }
                }
                if case Failure.changed = error { break }
            }
        }
        if Task.isCancelled { result.stopped = true }
        return result
    }

    /// Query only these directories, in one batch rather than one process
    /// scan per file. Our own open directory descriptors are positive controls:
    /// if lsof cannot see them, no files will be removed.
    private static func openInodes(in directories: [Directory]) throws -> Set<ino_t> {
        try Task.checkCancellation()
        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        task.arguments = ["-nP", "-Fi"] + directories.flatMap { ["+d", $0.url.path] }
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { throw Failure.busyCheck }
        let timeout = DispatchWorkItem { if task.isRunning { task.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15, execute: timeout)
        defer { timeout.cancel() }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        let ids = Set(String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap {
            $0.first == "i" ? ino_t($0.dropFirst()) : nil
        })
        // lsof may return 1 when no child file matched.
        guard task.terminationReason == .exit, (0...1).contains(task.terminationStatus),
              directories.allSatisfy({ ids.contains($0.inode) }) else { throw Failure.busyCheck }
        return ids
    }
}
