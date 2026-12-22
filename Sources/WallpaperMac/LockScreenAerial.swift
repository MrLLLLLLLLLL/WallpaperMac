import AppKit
import WallpaperMacCore

/// Each downloaded Aerial is shared by every screen that selected its UUID.
/// Only read the system selection. Never edit the user's WallpaperAgent store.
@MainActor
final class LockScreenAerial: NSObject {
    // Apps built with an older SDK can see macOS 26 as 16.
    nonisolated static var supported: Bool { ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 16 }
    private let store: AerialSlotStore
    private let refresh: () -> Void
    private let index: URL
    private var installed: Set<UUID> = []
    private var locked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
    private var refreshPending = false

    init(support: URL, refresh: @escaping () -> Void) {
        index = support.appendingPathComponent("com.apple.wallpaper/Store/Index.plist")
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
        if !locked && (!installed.isEmpty || refreshPending) { refreshIfUnlocked() }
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

    func selections() throws -> AerialDisplaySelection {
        try AerialDisplaySelection(
            data: Data(contentsOf: index),
            systemMajorVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        )
    }

    func downloads() throws -> Set<UUID> { try store.downloadedIDs() }
    func recoveryIDs() throws -> Set<UUID> { try store.recoveryIDs() }
    func removeInterruptedStaging() throws { try store.removeInterruptedStaging() }

    func install(_ movie: URL, in slot: UUID) throws {
        try store.install(movie, in: slot)
        installed.insert(slot)
        refreshPending = true
    }

    func restore(only slot: UUID? = nil) throws {
        if let slot {
            if installed.remove(slot) != nil { refreshPending = true }
        } else {
            if !installed.isEmpty || (try? store.hasOriginals()) == true { refreshPending = true }
            installed.removeAll()
        }
        if try store.restore(only: slot) > 0 { refreshPending = true }
    }

    /// Several screens can finish in the same batch. Reload the agent once.
    func flushChanges() {
        if refreshPending && !locked { refreshIfUnlocked() }
    }
}
