import AppKit
import WallpaperMacCore

/// System Aerial playback is shared across displays. Only the separately enabled
/// Aerial mode uses this backend. All commits and restores serialize on MainActor.
@MainActor
final class LockScreenAerial: NSObject {
    static var supported: Bool { ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 16 }
    private let store: AerialSlotStore
    private let refresh: () -> Void
    private var installed: WallpaperItem?
    private var locked = false
    private var refreshPending = false
    private var nextInstall = ContinuousClock.now
    private var worker: Task<Void, Never>?
    private var request: Request?
    private struct Request: Equatable {
        let item: WallpaperItem
        let displayID: String
        let size: CGSize
    }

    init(support: URL, refresh: @escaping () -> Void) {
        store = AerialSlotStore(
            videos: support.appendingPathComponent("com.apple.wallpaper/aerials/videos", isDirectory: true),
            backups: support.appendingPathComponent("WallpaperMac/LockScreen/AerialBackups", isDirectory: true)
        )
        self.refresh = refresh
        super.init()
        for name in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
            DistributedNotificationCenter.default().addObserver(
                self, selector: #selector(lockChanged(_:)), name: Notification.Name(name),
                object: nil, suspensionBehavior: .deliverImmediately
            )
        }
    }

    deinit { DistributedNotificationCenter.default().removeObserver(self) }

    @objc private func lockChanged(_ notification: Notification) {
        locked = notification.name.rawValue == "com.apple.screenIsLocked"
        if !locked && (installed != nil || refreshPending) { refreshIfUnlocked() }
    }

    private func refreshIfUnlocked() {
        refreshPending = locked
        if !locked { refresh() }
    }

    static func reloadSystemAerials() {
        // Ask only this login's wallpaper processes to reopen the swapped files.
        // macOS relaunches them. Never restart either during a lock.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        process.arguments = ["-u", NSUserName(), "WallpaperAerialsExtension", "WallpaperAgent"]
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { NSLog("WallpaperMac: %@", error.localizedDescription) }
    }

    func restore() throws {
        worker?.cancel()
        request = nil
        nextInstall = .now
        let wasInstalled = installed != nil
        installed = nil
        var count = 0
        defer { if wasInstalled || count > 0 { refreshIfUnlocked() } }
        count = try store.restore()
    }

    func schedule(
        item: WallpaperItem, displayID: String, size: CGSize, force: Bool,
        still: @escaping @MainActor () async throws -> CGImage?,
        isCurrent: @escaping @MainActor () -> Bool,
        report: @escaping @MainActor (String?, Error?) -> Void
    ) {
        let next = Request(item: item, displayID: displayID, size: size)
        guard force || next != request else { return }
        if installed?.isHidden == true && !item.isHidden {
            // Do not leave private content visible during the rotation cooldown.
            do { try restore() } catch { report(nil, error); return }
        }
        request = next
        let previous = worker
        previous?.cancel()
        report("正在准备“\(item.name)”的锁屏画面…", nil)
        worker = Task { [weak self] in
            // A cancelled encoder can take a moment to drain. Do not overlap renderers.
            await previous?.value
            guard let self, !Task.isCancelled else { return }
            do {
                try await Task.sleep(for: .milliseconds(400))
                try self.store.checkDownloads()
                if self.nextInstall > .now {
                    report("等待同步“\(item.name)”（每 30 秒最多替换一次）", nil)
                    try await ContinuousClock().sleep(until: self.nextInstall)
                }
                guard isCurrent() else { return }
                let image = try await still()
                try Task.checkCancellation()
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("WallpaperMac-Lock-\(UUID())", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: directory) }
                report("正在生成“\(item.name)”的静音锁屏视频…", nil)
                let movie = try await LockScreenMedia.prepareMovie(item: item, size: size, still: image, directory: directory)
                guard !Task.isCancelled, isCurrent() else { return }
                try self.store.install(movie)
                self.installed = item
                self.nextInstall = .now.advanced(by: .seconds(30))
                self.refreshIfUnlocked()
                report("已替换航拍视频 · \(item.name)", nil)
            } catch {
                guard !Task.isCancelled, isCurrent() else { return }
                self.request = nil
                do { try self.restore() } catch { report(nil, error); return }
                report(nil, error)
            }
        }
    }
}
