import Foundation

/// The two macOS extensions share their caches with other wallpaper clients.
/// The app's encoder workspace and recovery files are never part of the limit.
public enum LockScreenStorage {
    public static func systemCacheRoot(under home: URL) -> URL {
        home.appendingPathComponent(
            "Library/Containers/com.apple.wallpaper.agent/Data/Library/Caches/com.apple.wallpaper.caches",
            isDirectory: true
        )
    }

    public static func systemImageCache(under home: URL) -> URL {
        systemCacheRoot(under: home).appendingPathComponent("extension-com.apple.wallpaper.extension.image", isDirectory: true)
    }

    public static func systemAerialCache(under home: URL) -> URL {
        systemCacheRoot(under: home).appendingPathComponent("extension-com.apple.wallpaper.extension.aerials", isDirectory: true)
    }

    public static func aerialVideos(under applicationSupport: URL) -> URL {
        applicationSupport.appendingPathComponent("com.apple.wallpaper/aerials/videos", isDirectory: true)
    }

    public static func appFiles(under applicationSupport: URL) -> URL {
        applicationSupport.appendingPathComponent("WallpaperMac/LockScreen", isDirectory: true)
    }

    public static func aerialBackups(in appFiles: URL) -> URL {
        appFiles.appendingPathComponent("AerialBackups", isDirectory: true)
    }

    public enum Usage: Equatable, Sendable {
        case measured(allocatedBytes: Int64, fileCount: Int)
        case missing
        case unavailable

        public var allocatedBytes: Int64? {
            switch self {
            case .measured(let bytes, _): return bytes
            case .missing: return 0
            case .unavailable: return nil
            }
        }

        func adding(_ other: Usage) -> Usage {
            switch (self, other) {
            case (.unavailable, _), (_, .unavailable): return .unavailable
            case (.missing, _): return other
            case (_, .missing): return self
            case let (.measured(a, x), .measured(b, y)):
                let (total, overflow) = a.addingReportingOverflow(b)
                return overflow ? .unavailable : .measured(allocatedBytes: total, fileCount: x + y)
            }
        }
    }

    public static func measure(at directory: URL) async throws -> Usage {
        let worker = Task.detached(priority: .utility) { try measureFiles(at: directory) }
        return try await withTaskCancellationHandler {
            let usage = try await worker.value
            try Task.checkCancellation()
            return usage
        } onCancel: {
            worker.cancel()
        }
    }

    static func measureFiles(at directory: URL) throws -> Usage {
        try Task.checkCancellation()
        guard directory.isFileURL else { return .unavailable }
        // Settings reuses the same URL when refreshing after a Finder change.
        // Recheck the directory and link flags even if a previous scan succeeded.
        var directory = directory
        directory.removeAllCachedResourceValues()
        let kindKeys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        do {
            let root = try directory.resourceValues(forKeys: kindKeys)
            guard root.isDirectory == true, root.isSymbolicLink == false else { return .unavailable }
        } catch {
            return isMissing(error) ? .missing : .unavailable
        }

        let keys = kindKeys.union([.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
        var failed = false
        guard let files = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: Array(keys),
            errorHandler: { url, error in
                // WallpaperAgent can remove an entry during enumeration.
                if url != directory && isMissing(error) { return true }
                failed = true
                return false
            }
        ) else { return .unavailable }

        var allocatedBytes: Int64 = 0
        var count = 0
        for case let url as URL in files {
            try Task.checkCancellation()
            do {
                let values = try url.resourceValues(forKeys: keys)
                guard values.isSymbolicLink == false, values.isRegularFile == true else { continue }
                guard let bytes = values.totalFileAllocatedSize ?? values.fileAllocatedSize, bytes >= 0 else {
                    return .unavailable
                }
                let (total, overflow) = allocatedBytes.addingReportingOverflow(Int64(bytes))
                guard !overflow else { return .unavailable }
                allocatedBytes = total
                count += 1
            } catch {
                if !isMissing(error) { return .unavailable }
            }
        }
        try Task.checkCancellation()
        return failed ? .unavailable : .measured(allocatedBytes: allocatedBytes, fileCount: count)
    }

    private static func isMissing(_ error: Error) -> Bool {
        let error = error as NSError
        switch error.domain {
        case NSCocoaErrorDomain:
            return error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError
        case NSPOSIXErrorDomain:
            return error.code == Int(ENOENT)
        default:
            return false
        }
    }
}
