import AppKit
import WallpaperMacCore

/// LiveWallpaper's older macOS fallback and recovery of WallpaperMac 0.3.9's
/// desktop-image writes. Call this only with the account-wide sync lease held.
@MainActor
final class LockScreenLegacyDesktop {
    struct Access {
        var get: (NSScreen) -> URL? = { NSWorkspace.shared.desktopImageURL(for: $0) }
        var options: (NSScreen) -> [NSWorkspace.DesktopImageOptionKey: Any] = {
            NSWorkspace.shared.desktopImageOptions(for: $0) ?? [:]
        }
        var set: (URL, NSScreen, [NSWorkspace.DesktopImageOptionKey: Any]) throws -> Void = {
            try NSWorkspace.shared.setDesktopImageURL($0, for: $1, options: $2)
        }
    }

    private let defaults: UserDefaults
    private let root: URL
    private let access: Access
    private var originals: [String: String]
    private var options: [String: [String: NSNumber]]
    private var synced: [String: String]

    init(defaults: UserDefaults, root: URL, access: Access) {
        self.defaults = defaults
        self.root = root
        self.access = access
        originals = defaults.dictionary(forKey: SettingsKey.originalDesktopImages) as? [String: String] ?? [:]
        options = defaults.dictionary(forKey: SettingsKey.originalDesktopOptions) as? [String: [String: NSNumber]] ?? [:]
        synced = defaults.dictionary(forKey: SettingsKey.lastSyncedDesktopImages) as? [String: String] ?? [:]
    }

    var referencedStillPaths: Set<String> {
        Set((Array(synced.values) + Array(originals.values)).map { URL(fileURLWithPath: $0).standardizedFileURL.path })
    }

    func isShowingSnapshot(on display: DisplayService.Display) -> Bool {
        guard let path = synced[display.id] else { return false }
        return access.get(display.screen)?.standardizedFileURL == URL(fileURLWithPath: path).standardizedFileURL
    }

    private func isGenerated(_ url: URL) -> Bool {
        url.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/")
    }

    func show(
        _ url: URL, on display: DisplayService.Display, requireRestorableOriginal: Bool
    ) -> (written: Bool, failure: String?) {
        let id = display.id
        guard let previous = access.get(display.screen)?.standardizedFileURL, previous.isFileURL else {
            return (false, "无法记录当前系统壁纸，未进行替换。")
        }
        let saved = originals[id]
        let savedOptions = options[id]
        let last = synced[id]
        if requireRestorableOriginal {
            let original = previous.path == last || isGenerated(previous) ? saved.map { URL(fileURLWithPath: $0) } : previous
            guard let original, !isGenerated(original), FileManager.default.isReadableFile(atPath: original.path) else {
                return (false, "原桌面图片不可用，未写入隐藏画面。请先在系统设置中选择可恢复的图片。")
            }
        }
        guard previous != url.standardizedFileURL else { return (false, nil) }
        if previous.path != last, !isGenerated(previous) {
            originals[id] = previous.path
            let current = access.options(display.screen)
            options[id] = [
                "scaling": current[.imageScaling] as? NSNumber,
                "clipping": current[.allowClipping] as? NSNumber
            ].compactMapValues { $0 }
        }
        synced[id] = url.path
        persist()
        do {
            try access.set(url, display.screen, imageOptions(nil))
            return (true, nil)
        } catch {
            // A system write can throw after actually switching wallpapers.
            // Keep the journal and charge the cooldown in that case.
            let current = access.get(display.screen)?.standardizedFileURL
            if current == previous {
                originals[id] = saved
                options[id] = savedOptions
                synced[id] = last
                persist()
            }
            let reason = requireRestorableOriginal ? "静态锁屏写入失败，请检查系统墙纸设置。" : error.localizedDescription
            return (current == url.standardizedFileURL, reason)
        }
    }

    /// A newer manual wallpaper always wins. Keep a record for a disconnected
    /// display so restoration can be retried when the display comes back.
    @discardableResult
    func restore(on displays: [DisplayService.Display]) -> (restored: Int, failures: [String]) {
        var restored = 0
        var failures: [String] = []
        for display in displays {
            let id = display.id
            guard let last = synced[id] else { continue }
            guard let current = access.get(display.screen)?.standardizedFileURL else {
                failures.append("\(display.name)：无法读取系统桌面图片，已保留恢复记录。")
                continue
            }
            if current == URL(fileURLWithPath: last).standardizedFileURL {
                // Some 0.3.9 histories recorded a temporary snapshot as the
                // original. Do not reinstate a stale (possibly private) frame.
                guard let path = originals[id], !isGenerated(URL(fileURLWithPath: path)),
                      FileManager.default.fileExists(atPath: path) else {
                    failures.append("\(display.name)：原桌面图片不可用，已保留当前画面。")
                    continue
                }
                do {
                    try access.set(URL(fileURLWithPath: path), display.screen, imageOptions(options[id]))
                    restored += 1
                } catch {
                    failures.append("\(display.name)：\(error.localizedDescription)")
                    continue
                }
            }
            let restoredOriginal = originals[id]
            synced[id] = nil
            originals[id] = nil
            options[id] = nil
            persist()
            if last != restoredOriginal, !referencedStillPaths.contains(last) {
                removeOldSnapshot(last, displayID: id)
            }
        }
        return (restored, failures)
    }

    private func imageOptions(_ saved: [String: NSNumber]?) -> [NSWorkspace.DesktopImageOptionKey: Any] {
        [
            .imageScaling: saved?["scaling"] ?? NSNumber(value: NSImageScaling.scaleProportionallyUpOrDown.rawValue),
            .allowClipping: saved?["clipping"] ?? NSNumber(value: true)
        ]
    }

    private func persist() {
        defaults.set(originals, forKey: SettingsKey.originalDesktopImages)
        defaults.set(options, forKey: SettingsKey.originalDesktopOptions)
        defaults.set(synced, forKey: SettingsKey.lastSyncedDesktopImages)
    }

    private func removeOldSnapshot(_ path: String, displayID: String) {
        // Older versions normally use still-UUID.png; the first version used
        // UUID.png for web snapshots. Only delete a journalled app-owned file.
        let id = displayID.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
        let directory = root.appendingPathComponent(id, isDirectory: true).standardizedFileURL
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let name = url.deletingPathExtension().lastPathComponent
        guard url.deletingLastPathComponent().path == directory.path,
              url.pathExtension == "png",
              UUID(uuidString: name.hasPrefix("still-") ? String(name.dropFirst(6)) : name) != nil,
              url.resolvingSymlinksInPath().path == url.path,
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink == false else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
