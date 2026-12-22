import Darwin
import Foundation

/// A save may run well after the read that produced it. Keep the filesystem
/// identity so that a directory or volume mounted at the same path is not
/// mistaken for the library that was read.
struct PlaybackLibraryDirectory: Equatable {
    let device: dev_t
    let inode: ino_t

    init(at url: URL) throws {
        let url = url.standardizedFileURL
        var info = stat()
        guard stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw WallpaperStoreError.queuePersistenceBlocked("壁纸库目录不可用：\(url.path)")
        }
        // When a disk is offline, a leftover folder under /Volumes can
        // still be reachable on the boot disk. Never initialize it as a library.
        let components = url.pathComponents
        if components.count >= 3, components[1] == "Volumes" {
            var filesystem = statfs()
            guard statfs(url.path, &filesystem) == 0 else {
                throw WallpaperStoreError.queuePersistenceBlocked("无法确认壁纸库所在的卷：\(url.path)")
            }
            let mountPath = withUnsafeBytes(of: &filesystem.f_mntonname) { bytes in
                String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard URL(fileURLWithPath: mountPath).pathComponents.starts(with: components.prefix(3)) else {
                throw WallpaperStoreError.queuePersistenceBlocked("壁纸库所在的卷尚未挂载：\(components[2])")
            }
        }
        device = info.st_dev
        inode = info.st_ino
    }
}
