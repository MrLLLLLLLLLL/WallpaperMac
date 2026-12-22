import AppKit
import WallpaperMacCore

/// System Aerial playback is shared across displays. The sync service owns the
/// lease, export worker, and cooldown; this type only swaps/recovers the slots
/// and refreshes Apple's wallpaper processes at the appropriate time.
@MainActor
final class LockScreenAerial: NSObject {
    // Apps built with an older SDK can see macOS 26 as 16.
    nonisolated static var supported: Bool { ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 16 }
    private let store: AerialSlotStore
    private let refresh: () -> Void
    private var installed = false
    private var locked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
    private var refreshPending = false

    init(support: URL, refresh: @escaping () -> Void) {
        store = AerialSlotStore(
            videos: support.appendingPathComponent("com.apple.wallpaper/aerials/videos", isDirectory: true),
            backups: LockScreenStorage.appFiles(under: support).appendingPathComponent("AerialBackups", isDirectory: true)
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

    @objc nonisolated private func lockChanged(_ notification: Notification) {
        let isLocked = notification.name.rawValue == "com.apple.screenIsLocked"
        Task { @MainActor [weak self] in self?.updateScreenLock(isLocked) }
    }

    func updateScreenLock(_ isLocked: Bool) {
        locked = isLocked
        // Restarting at unlock also prevents a stale/black renderer on the
        // next lock. Do not restart either system process during a lock.
        if !locked && (installed || refreshPending) { refreshIfUnlocked() }
    }

    private func refreshIfUnlocked() {
        refreshPending = locked
        if !locked { refresh() }
    }

    static func reloadSystemAerials() {
        // Restrict the restart to this user's live wallpaper processes.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        process.arguments = ["-u", NSUserName(), "WallpaperAerialsExtension", "WallpaperAgent"]
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { NSLog("WallpaperMac: %@", error.localizedDescription) }
    }

    func checkDownloads() throws { try store.checkDownloads() }
    func removeInterruptedStaging() throws { try store.removeInterruptedStaging() }

    func install(_ movie: URL) throws {
        try store.install(movie)
        installed = true
        refreshIfUnlocked()
    }

    func restore() throws {
        let mayHaveChanged = installed || (try? store.hasOriginals()) == true
        installed = false
        defer { if mayHaveChanged { refreshIfUnlocked() } }
        try store.restore()
    }
}
