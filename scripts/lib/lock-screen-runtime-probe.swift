import AppKit
import AVFoundation
import Foundation
@testable import WallpaperMac
import WallpaperMacCore

private struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

@MainActor
private final class Fixtures {
    let support: URL
    let defaults: UserDefaults
    let domain: String
    let screens: [DisplayService.Display]
    let original: URL
    var currentDesktop: [String: URL]
    var desktops: [(String, URL)] = []
    var deniedDisplays: Set<String> = []
    var items: [UUID: WallpaperItem] = [:]
    var applied: [String: UUID] = [:]
    var isQueued = false
    var showsHidden = false
    var disconnected: Set<String> = []
    var webSnapshot: NSImage?
    var readsWeb = 0
    var refreshes = 0
    var cache: LockScreenStorage.Usage = .unavailable
    var date = Date(timeIntervalSince1970: 20_000_000)
    var delays: [UUID: TimeInterval] = [:]
    var active = 0
    var peakActive = 0
    var exports: [String] = []

    init(root: URL, screens: [DisplayService.Display]) throws {
        self.support = root
        self.screens = screens
        domain = "WallpaperMac.LockScreenProbe.\(UUID())"
        defaults = UserDefaults(suiteName: domain)!
        let original = root.appendingPathComponent("original.png")
        self.original = original
        currentDesktop = Dictionary(uniqueKeysWithValues: screens.map { ($0.id, original) })
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try writePNG(colour: NSColor.blue, to: original)
    }

    deinit { defaults.removePersistentDomain(forName: domain) }

    var backup: URL { root.appendingPathComponent("AerialBackups", isDirectory: true) }
    var root: URL { LockScreenStorage.appFiles(under: support) }
    var videos: URL { support.appendingPathComponent("com.apple.wallpaper/aerials/videos", isDirectory: true) }
    var firstID: String { screens[0].id }

    func aerialSlot(contents: String = "original aerial") throws -> URL {
        try FileManager.default.createDirectory(at: videos, withIntermediateDirectories: true)
        let file = videos.appendingPathComponent("\(UUID()).mov")
        try Data(contents.utf8).write(to: file)
        return file
    }

    func setSelections(_ slots: [URL?], shared: Bool = false) throws {
        func entry(_ url: URL?) throws -> [String: Any] {
            var choice: [String: Any] = ["Provider": "com.apple.wallpaper.choice.image"]
            if let url {
                let asset = url.deletingPathExtension().lastPathComponent
                choice = ["Provider": "com.apple.wallpaper.choice.aerials",
                          "Configuration": try PropertyListSerialization.data(fromPropertyList: ["assetID": asset], format: .binary, options: 0)]
            }
            return ["Desktop": ["Content": ["Choices": [choice]]]]
        }
        var index: [String: Any] = [:]
        if shared {
            index["AllSpacesAndDisplays"] = try entry(slots[0])
        } else {
            var records: [String: Any] = [:]
            for (screen, slot) in zip(screens, slots) {
                guard let uuid = screen.identity.uuid else { throw Failure("display needs a UUID") }
                records[uuid] = try entry(slot)
            }
            index["Displays"] = records
        }
        let dir = support.appendingPathComponent("com.apple.wallpaper/Store")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: index, format: .binary, options: 0)
        try data.write(to: dir.appendingPathComponent("Index.plist"), options: .atomic)
    }

    func wallpaper(_ name: String, color: NSColor, type: WallpaperType = .image) throws -> WallpaperItem {
        let file = support.appendingPathComponent("\(name).png")
        try writePNG(colour: color, to: file)
        let item = WallpaperItem(id: UUID(), name: name, type: type, sourceURL: file, storageMode: .externalReference)
        items[item.id] = item
        return item
    }

    func select(_ item: WallpaperItem, on id: String? = nil) {
        applied[id ?? firstID] = item.id
        announce(item, display: id ?? firstID)
    }

    func announce(_ item: WallpaperItem, display: String? = nil, webReady: Bool = false) {
        NotificationCenter.default.post(
            name: webReady ? .wallpaperMacLockScreenWebReady : .wallpaperMacAppliedWallpaperChanged,
            object: nil,
            userInfo: ["displayID": display ?? firstID, "itemID": item.id]
        )
    }

    func makeService(useAerial: Bool, cacheController: LockScreenCacheController? = nil, installSpacing: Duration = .zero, queueSpacing: TimeInterval = 6 * 60 * 60)
        -> LockScreenWallpaperService
    {
        let service = LockScreenWallpaperService(
            defaults: defaults, support: support, refreshAerial: { [weak self] in self?.refreshes += 1 },
            cacheController: cacheController, useAerial: useAerial, desktopAccess: .init(
                get: { [weak self] screen in
                    guard let self, let display = self.screens.first(where: { $0.screen == screen }) else { return nil }
                    return self.currentDesktop[display.id]
                },
                options: { _ in [.imageScaling: NSNumber(value: NSImageScaling.scaleNone.rawValue)] },
                set: { [weak self] url, screen, _ in
                    guard let self, let display = self.screens.first(where: { $0.screen == screen }) else { return }
                    if self.deniedDisplays.contains(display.id) { throw Failure("display write rejected") }
                    self.currentDesktop[display.id] = url
                    self.desktops.append((display.id, url))
                }
            ),
            installSpacing: installSpacing,
            queueSpacing: queueSpacing,
            now: { [weak self] in self?.date ?? Date() },
            measureLegacyCache: { [weak self] in self?.cache ?? .unavailable },
            prepareMovie: { [weak self] item, _, _, still, directory in
                guard let self else { throw Failure("fixture released during export") }
                if item.type == .image || item.type == .web { try require(still != nil, "decoded still required") }
                self.active += 1
                self.peakActive = max(self.active, self.peakActive)
                self.exports.append(item.name)
                defer { self.active -= 1 }
                if let seconds = self.delays[item.id] {
                    // Simulate a noninterruptible encoder: it finishes its
                    // file even after cancellation, but it must never commit.
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { continuation.resume() }
                    }
                }
                let loop = directory.appendingPathComponent("loop.mov")
                try Data("encoder scratch".utf8).write(to: loop)
                let file = directory.appendingPathComponent("silent.mov")
                try Data(item.name.utf8).write(to: file)
                return file
            }
        )
        service.configure(context: .init(
            item: { [weak self] in self?.items[$0] },
            displays: { [weak self] in self?.screens.filter { self?.disconnected.contains($0.id) != true } ?? [] },
            applied: { [weak self] in self?.applied ?? [:] },
            fitMode: { .fill },
            isQueued: { [weak self] _ in self?.isQueued == true },
            showsHidden: { [weak self] in self?.showsHidden == true },
            snapshot: { [weak self] _ in
                self?.readsWeb += 1
                return self?.webSnapshot
            }
        ))
        return service
    }
}

private func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    guard try condition() else { throw Failure(message) }
}

private func writePNG(colour: NSColor, to url: URL) throws {
    let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 160, pixelsHigh: 90, bitsPerSample: 8,
                                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
    colour.setFill()
    NSBezierPath(rect: NSRect(x: 0, y: 0, width: 160, height: 90)).fill()
    NSGraphicsContext.restoreGraphicsState()
    try image.representation(using: .png, properties: [:])!.write(to: url)
}

@MainActor
private func wait(_ message: String, seconds: Double = 6, until: () throws -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
    while ContinuousClock.now < deadline {
        if try until() { return }
        try await Task.sleep(for: .milliseconds(40))
    }
    throw Failure(message)
}

@MainActor
private func testReusableCacheDates(_ f: Fixtures) async throws {
    let a = try f.wallpaper("stable", color: .green)
    let b = try f.wallpaper("video", color: .blue, type: .video)
    let web = try f.wallpaper("dynamic", color: .red, type: .web)
    f.webSnapshot = NSImage(contentsOf: web.sourceURL)
    let slot = try f.aerialSlot()
    try f.setSelections([slot], shared: true)
    let home = f.support.appendingPathComponent("cache-home")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    LockScreenCachePolicy(maximum: "3.5", target: "1.25", enabled: true)!.save(to: f.defaults)
    let cache = LockScreenCacheController(defaults: f.defaults, home: home, writeDelay: .milliseconds(50), desktops: { [] })
    f.defaults.set(true, forKey: SettingsKey.lockScreenSyncEnabled(useAerial: true))
    let service = f.makeService(useAerial: true, cacheController: cache)
    defer { service.restoreOriginalWallpapers() }
    func stamp(_ file: URL) throws -> String {
        var s = stat()
        try require(lstat(file.path, &s) == 0, "missing timestamp fixture")
        return "\(s.st_mtimespec.tv_sec)-\(s.st_mtimespec.tv_nsec)"
    }
    func install(_ item: WallpaperItem) async throws -> String {
        let count = f.refreshes
        f.select(item)
        try await wait("rotation did not install \(item.name)") { f.refreshes > count }
        return try stamp(slot)
    }
    let input = try stamp(a.sourceURL)
    let first = try await install(a)
    let video = try await install(b)
    let repeated = try await install(a)
    let repeatedVideo = try await install(b)
    try require(first == repeated && video == repeatedVideo && video != first, "A-B-A repeated source generated a new Aerial key")
    try require(try stamp(a.sourceURL) == input, "source file time changed")
    try writePNG(colour: .purple, to: a.sourceURL)
    let changed = try await install(a)
    try require(changed != first, "changed source reused stale Aerial image")
    let dynamic = try await install(web)
    _ = try await install(b)
    let newDynamic = try await install(web)
    try require(dynamic != newDynamic, "web snapshot dates must remain fresh")
    f.items[a.id]?.fitModeOverride = .fit
    let resized = try await install(a)
    try require(resized != changed, "changing the fit mode reused the previous rendition")
    let hidden = try f.wallpaper("private", color: .gray)
    f.items[hidden.id]?.isHidden = true
    f.showsHidden = true
    f.defaults.set(true, forKey: SettingsKey.lockScreenIncludeHidden)
    let privateDate = try await install(hidden)
    _ = try await install(b)
    let laterDate = try await install(hidden)
    try require(privateDate != laterDate, "private files must not enter the cache-date history")
    try require(cache.lastChecked != nil, "configured cache manager never measured")
    let before = cache.lastChecked
    _ = try await install(a)
    try await wait("committing a wallpaper did not schedule a cache check") { cache.lastChecked != before }
}

@MainActor
private func testAerial(_ f: Fixtures) async throws {
    let red = try f.wallpaper("red", color: .red)
    let blue = try f.wallpaper("blue", color: .blue)
    let green = try f.wallpaper("green", color: .green)
    let stale = f.support.appendingPathComponent("old-lock-screen.png")
    try Data("old generated picture".utf8).write(to: stale)
    // Upgrade from 0.3.9's static-only mode. Restore the old wallpaper without
    // opting into new Aerial writes on the user's behalf.
    f.defaults.set(true, forKey: "WallpaperMac.lockScreenSyncEnabled")
    f.defaults.set([f.firstID: stale.path], forKey: SettingsKey.lastSyncedDesktopImages)
    f.defaults.set([f.firstID: f.original.path], forKey: SettingsKey.originalDesktopImages)
    f.currentDesktop[f.firstID] = stale
    f.applied[f.firstID] = red.id
    let service = f.makeService(useAerial: true, installSpacing: .milliseconds(700))
    try require(f.currentDesktop[f.firstID] == f.original && f.desktops.count == 1, "upgrade did not restore old still")
    try require(!f.defaults.bool(forKey: SettingsKey.lockScreenSyncEnabled(useAerial: true)), "static consent is not Aerial consent")
    try require(f.exports.isEmpty && f.refreshes == 0, "disabled migration cannot export/restart")

    f.defaults.set(true, forKey: SettingsKey.lockScreenSyncEnabled(useAerial: true))
    service.updatePreference()
    try await wait("missing Aerial should report a download instruction") { service.lastError?.contains("下载") == true }
    try require(f.desktops.count == 1 && f.exports.isEmpty, "no fallback to a macOS 26 bitmap")

    let slot1 = try f.aerialSlot()
    let slot2 = try f.aerialSlot(contents: "second original")
    try f.setSelections([slot1], shared: true)
    if f.screens.count > 1 { f.select(green, on: f.screens[1].id) }
    service.updatePreference()
    try await wait("main image not installed") { service.status?.contains("· red") == true }
    try require(try String(contentsOf: slot1, encoding: .utf8) == "red" && String(contentsOf: slot2, encoding: .utf8) == "second original", "only the shared Aerial may be replaced")
    try require(f.exports == ["red"] && f.refreshes == 1, "one install on enable")

    // Repeated notifications, second-display changes and metadata enrichment
    // do not create cache files, trigger exports or bounce the Apple agent.
    f.items[red.id]?.lastUsedAt = Date()
    for _ in 0..<10 { f.announce(red); service.synchronizeAll() }
    if f.screens.count > 1 { f.select(blue, on: f.screens[1].id) }
    try await Task.sleep(for: .milliseconds(550))
    try require(f.exports == ["red"] && f.refreshes == 1, "identical input was re-exported")

    f.delays[blue.id] = 0.65
    f.select(blue)
    try await wait("new movie didn't enter exporter") { f.exports.contains("blue") }
    f.select(green)
    try require(try String(contentsOf: slot1, encoding: .utf8) == "red", "do not tear down good output while preparing")
    try await wait("latest movie didn't commit") { service.status?.contains("· green") == true }
    try require(try String(contentsOf: slot1, encoding: .utf8) == "green", "stale movie was installed")
    try require(f.exports == ["red", "blue", "green"] && f.refreshes == 2 && f.peakActive == 1, "coalesce then serialize")
    let work = f.root.appendingPathComponent("Work")
    try require(try FileManager.default.contentsOfDirectory(atPath: work.path).isEmpty, "exports left temporary files")
    try require(try FileManager.default.contentsOfDirectory(atPath: f.backup.path).count == 1, "backups grew with rotation")

    let web = try f.wallpaper("web", color: .orange, type: .web)
    f.select(web)
    try await wait("didn't wait for web page") { f.readsWeb > 0 }
    f.webSnapshot = NSImage(contentsOf: web.sourceURL)
    for _ in 0..<10 { f.announce(web, webReady: true) }
    try await wait("web image never synchronized") { service.status?.contains("· web") == true }
    for _ in 0..<10 { f.announce(web, webReady: true) }
    try await Task.sleep(for: .milliseconds(500))
    try require(f.exports.filter { $0 == "web" }.count == 1, "late ready must not re-encode an installed page")
    try require(f.desktops.count == 1, "modern sync must not write static wallpapers")

    // Hiding the primary item must restore immediately. Use a secondary
    // wallpaper, if present, only after the first item has been withdrawn.
    f.items[web.id]?.isHidden = true
    service.synchronizeAll()
    try require(try String(contentsOf: slot1, encoding: .utf8) == "original aerial",
                "hidden wallpaper remained in the Aerial slot")
    if f.screens.count > 1 {
        try await wait("second screen wasn't promoted") { service.status?.contains("· blue") == true }
        f.items[blue.id]?.isHidden = true
        service.synchronizeAll()
        try require(try String(contentsOf: slot2, encoding: .utf8) == "second original",
                    "all applied items are private, restore all original slots")
        f.items[blue.id]?.isHidden = false
    }
    f.select(green)
    try await wait("public wallpaper couldn't reclaim Aerial slots") { service.status?.contains("· green") == true }

    // Turning off mid-export cannot install late. App termination also waits
    // for the cancelled encoder (it simulates a noninterruptible session).
    f.delays[blue.id] = 0.6
    f.select(blue)
    try await wait("cancel case didn't reach the exporter") { f.exports.last == "blue" }
    f.defaults.set(false, forKey: SettingsKey.lockScreenSyncEnabled(useAerial: true))
    service.updatePreference()
    try require(try String(contentsOf: slot1, encoding: .utf8) == "original aerial" && String(contentsOf: slot2, encoding: .utf8) == "second original",
                "turning off did not restore both original slots")
    await service.stopPreparingForTermination()?.value
    service.restoreOriginalWallpapers()
    try require(try String(contentsOf: slot1, encoding: .utf8) == "original aerial", "cancelled source replaced a restored slot")
    try require(try FileManager.default.contentsOfDirectory(atPath: f.backup.path).isEmpty, "backups remained after successful recovery")
    try require(try FileManager.default.contentsOfDirectory(atPath: work.path).isEmpty, "cancelled exports left temporary movies")
}

@MainActor
private func testIndependentAerials(_ f: Fixtures) async throws {
    let a = try f.aerialSlot(contents: "A")
    let b = try f.aerialSlot(contents: "B")
    let first = f.firstID
    let second = f.screens[1].id
    let red = try f.wallpaper("primary", color: .red)
    let blue = try f.wallpaper("secondary", color: .blue)
    let green = try f.wallpaper("next", color: .green)
    let missing = f.root.appendingPathComponent("stale.png")
    f.currentDesktop[second] = missing
    f.applied = [first: red.id, second: blue.id]
    f.isQueued = true
    try f.setSelections([a, nil])
    f.defaults.set(true, forKey: SettingsKey.lockScreenSyncEnabled(useAerial: true))
    let service = f.makeService(useAerial: true, installSpacing: .milliseconds(800))
    func output(_ file: URL) throws -> String { try String(contentsOf: file, encoding: .utf8) }
    try await wait("stale secondary prevented first screen sync") { try output(a) == red.name }
    try require(service.setupNotice?.contains(f.screens[1].name) == true && service.setupNotice?.contains("旧锁屏图片") == true,
                "missing legacy picture requires a named setup instruction even without a restore record")
    try require(try output(b) == "B" && f.exports == [red.name] && f.desktops.isEmpty, "non-Aerial screen caused a stray write")
    try f.setSelections([a, a])
    service.updatePreference()
    try require(service.setupNotice?.contains("共用") == true, "shared Aerial should explain why pictures must match")
    f.currentDesktop[second] = f.original
    try f.setSelections([a, b])
    service.updatePreference()
    try await wait("second monitor did not join") { try output(b) == blue.name }
    try require(try output(a) == red.name && f.exports == [red.name, blue.name], "joining the second screen restarted the first")
    try require(service.setupNotice == nil && service.lastError == nil, "setup guidance should clear on retry")
    f.delays[green.id] = 0.6
    f.select(green, on: second)
    try await wait("second monitor export was starved") { f.exports.last == green.name }
    f.select(blue, on: first)
    for _ in 0..<10 { f.announce(blue, display: first) }
    try await wait("independent rotations failed") { try output(a) == blue.name && output(b) == green.name }
    try require(f.exports == [red.name, blue.name, green.name, blue.name] && f.peakActive == 1, "cross-display cancellation or concurrent encoding")
    f.disconnected.insert(second)
    service.synchronizeAll()
    try require(try output(a) == blue.name && output(b) == "B", "detaching the secondary should only restore its movie")
    f.disconnected.remove(second)
    f.select(red, on: second)
    try await wait("secondary didn't rejoin after reconnect") { try output(b) == red.name }
    try f.setSelections([b, a])
    service.synchronizeAll()
    try await wait("changed Aerial ownership did not remap both displays") { try output(a) == red.name && output(b) == blue.name }
    try require(f.desktops.isEmpty, "modern multi-display sync generated static wallpapers")
    service.restoreOriginalWallpapers()
    try require(try output(a) == "A" && output(b) == "B", "each slot must recover its own original")
}

@MainActor
private func testHiddenQueues(_ f: Fixtures) async throws {
    let first = f.firstID
    let second = f.screens[1].id
    let a = try f.aerialSlot(contents: "A")
    let b = try f.aerialSlot(contents: "B")
    try f.setSelections([a, b])
    let red = try f.wallpaper("open-red", color: .red)
    let blue = try f.wallpaper("open-blue", color: .blue)
    let x = try f.wallpaper("private-a", color: .orange)
    let y = try f.wallpaper("private-b", color: .purple)
    let z = try f.wallpaper("private-c", color: .gray)
    for id in [x.id, y.id, z.id] { f.items[id]?.isHidden = true }
    func output(_ file: URL) throws -> String { try String(contentsOf: file, encoding: .utf8) }
    f.isQueued = true
    f.defaults.set(true, forKey: SettingsKey.lockScreenSyncEnabled(useAerial: true))
    f.applied = [first: red.id, second: blue.id]
    let service = f.makeService(useAerial: true, installSpacing: .milliseconds(650))
    try await wait("two public playlists did not render") { try output(a) == red.name && output(b) == blue.name }
    try require(f.refreshes == 1, "two screens must coalesce system refreshes")
    f.showsHidden = true
    f.applied = [first: x.id, second: y.id]
    service.synchronizeAll()
    try require(service.status?.contains("保留上次公开画面") == true && service.status?.contains("等待应用") == false, "opt-out should clearly explain privacy")
    try await Task.sleep(for: .milliseconds(700))
    try require(try output(a) == red.name && output(b) == blue.name && f.exports.count == 2, "unlocking alone disclosed private media")
    f.defaults.set(true, forKey: SettingsKey.lockScreenIncludeHidden)
    service.updatePreference()
    try await wait("unlocked hidden queues did not render after consent") { try output(a) == x.name && output(b) == y.name }
    try require(service.status?.contains("private") == false && service.status?.contains("隐藏壁纸") == true, "do not publish private titles")
    f.delays[z.id] = 0.7
    f.select(z, on: second)
    try await wait("secondary hidden rotation did not start") { f.exports.last == z.name }
    f.showsHidden = false
    service.synchronizeAll()
    try require(try output(a) == "A" && output(b) == "B", "relocking did not immediately withdraw every private frame")
    try await Task.sleep(for: .milliseconds(850))
    try require(try output(a) == "A" && output(b) == "B", "stale private export replaced a restored slot")
    f.applied = [first: red.id, second: blue.id]
    service.synchronizeAll()
    try await wait("public playback failed to return after relock") { try output(a) == red.name && output(b) == blue.name }
    f.showsHidden = true
    f.applied = [first: x.id, second: y.id]
    service.synchronizeAll()
    try await wait("opt-in was lost across visibility changes") { try output(a) == x.name && output(b) == y.name }
    f.defaults.set(false, forKey: SettingsKey.lockScreenIncludeHidden)
    service.updatePreference()
    try require(try output(a) == "A" && output(b) == "B", "revoking permission kept private media installed")
    try require(try FileManager.default.contentsOfDirectory(atPath: f.backup.path).isEmpty, "withdrawal left stale backups")
    service.restoreOriginalWallpapers()
}

@MainActor
private func testIndependentLegacy(_ f: Fixtures) async throws {
    let first = f.firstID
    let second = f.screens[1].id
    let red = try f.wallpaper("red", color: .red)
    let blue = try f.wallpaper("blue", color: .blue)
    f.isQueued = true
    f.defaults.set(true, forKey: SettingsKey.lockScreenSyncEnabled(useAerial: false))
    f.applied = [first: red.id]
    let service = f.makeService(useAerial: false)
    try await wait("legacy primary only") { f.desktops.count == 1 }
    let redFile = f.currentDesktop[first]!
    try require(f.currentDesktop[second] == f.original, "idle secondary was overwritten")
    f.date.addTimeInterval(60)
    f.select(blue, on: second)
    try await wait("secondary blocked by primary queue cooldown") { f.desktops.count == 2 }
    let blueFile = f.currentDesktop[second]!
    try require(redFile != blueFile && blueFile != f.original, "two screens should have different stills")
    f.date.addTimeInterval(6 * 60 * 60 - 60)
    f.applied = [first: blue.id, second: red.id]
    service.synchronizeAll()
    try await wait("independent cooldown did not expire") { f.desktops.count == 3 }
    try require(f.currentDesktop[first] == blueFile && f.currentDesktop[second] == blueFile, "one screen should still be cooling down")
    try require(FileManager.default.fileExists(atPath: blueFile.path), "shared snapshot deleted while still referenced")
    f.date.addTimeInterval(61)
    service.synchronizeAll()
    try await wait("secondary legacy cadence did not expire") { f.desktops.count == 4 }
    try require(f.currentDesktop[second] == redFile && f.currentDesktop[first] == blueFile, "secondary did not resume independently")
    try require((f.defaults.dictionary(forKey: SettingsKey.lockScreenLastQueueWrites) as? [String: Date])?.count == 2,
                "per-display legacy queue cooldowns must persist")
    service.restoreOriginalWallpapers()
    try require(f.currentDesktop.values.allSatisfy { $0 == f.original }, "failed to restore original legacy desktops")
}

@MainActor
private func testIndependentRecovery(_ f: Fixtures) async throws {
    let lost = try f.aerialSlot(contents: "lost original")
    let working = try f.aerialSlot(contents: "secondary original")
    try f.setSelections([lost, working])
    let interrupted = AerialSlotStore(videos: f.videos, backups: f.backup)
    try interrupted.install(f.original)
    try FileManager.default.removeItem(at: lost)
    let item = try f.wallpaper("secondary", color: .orange)
    f.applied = [f.firstID: item.id, f.screens[1].id: item.id]
    f.defaults.set(true, forKey: SettingsKey.lockScreenSyncEnabled(useAerial: true))
    let service = f.makeService(useAerial: true)
    try await wait("failed recovery blocked an unrelated display") {
        (try? String(contentsOf: working, encoding: .utf8)) == item.name
    }
    try require(service.lastError != nil && f.exports == [item.name], "the missing movie must be reported and skipped")
    service.restoreOriginalWallpapers()
    try require(try String(contentsOf: working, encoding: .utf8) == "secondary original", "secondary recovery failed")
    try require(try String(contentsOf: f.backup.appendingPathComponent(lost.lastPathComponent), encoding: .utf8) == "lost original",
                "unresolved backup was removed")
    try require(!FileManager.default.fileExists(atPath: lost.path), "external removal was reversed")
}

@MainActor
private func testLegacyHiddenRecovery(_ f: Fixtures) async throws {
    let item = try f.wallpaper("secret", color: .green)
    f.items[item.id]?.isHidden = true
    f.showsHidden = true
    f.defaults.set(true, forKey: SettingsKey.lockScreenSyncEnabled(useAerial: false))
    f.defaults.set(true, forKey: SettingsKey.lockScreenIncludeHidden)
    f.applied = [f.firstID: item.id]
    f.currentDesktop[f.firstID] = f.support.appendingPathComponent("missing-original.jpg")
    let service = f.makeService(useAerial: false)
    try await wait("private still attempted without a safe original") { service.lastError?.contains("原桌面图片不可用") == true }
    try require(f.desktops.isEmpty && service.lastError?.contains(item.name) == false, "private information leaked")
    f.currentDesktop[f.firstID] = f.original
    service.updatePreference()
    try await wait("private still wasn't applied after fixing the original") { f.desktops.count == 1 }
    let still = f.currentDesktop[f.firstID]!
    f.showsHidden = false
    service.synchronizeAll()
    try require(f.currentDesktop[f.firstID] == f.original && !FileManager.default.fileExists(atPath: still.path),
                "private still retained after relock")
    service.restoreOriginalWallpapers()
}

@MainActor
private func testStaleDesktopHistory(_ f: Fixtures) async throws {
    let fm = FileManager.default
    let wallpaper = try f.wallpaper("current", color: .green)
    let slot = try f.aerialSlot()
    try f.setSelections([slot], shared: true)
    var synced: [String: String] = [:]
    var originals: [String: String] = [:]
    for display in f.screens {
        let directory = f.root.appendingPathComponent(display.id, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let active = directory.appendingPathComponent("still-\(UUID()).png")
        try fm.copyItem(at: f.original, to: active)
        f.currentDesktop[display.id] = active
        synced[display.id] = active.path
        originals[display.id] = directory.appendingPathComponent("still-\(UUID()).png").path
    }
    f.defaults.set(synced, forKey: SettingsKey.lastSyncedDesktopImages)
    f.defaults.set(originals, forKey: SettingsKey.originalDesktopImages)
    f.defaults.set(true, forKey: "WallpaperMac.lockScreenSyncEnabled")
    f.select(wallpaper)
    let service = f.makeService(useAerial: true)
    try require(service.recoveryNotice != nil && f.desktops.isEmpty, "missing original must not replace an active picture")
    f.defaults.set(true, forKey: SettingsKey.lockScreenSyncEnabled(useAerial: true))
    service.updatePreference()
    try await Task.sleep(for: .milliseconds(550))
    try require(f.exports.isEmpty && f.refreshes == 0, "must not replace Aerials behind remaining static images")
    try require(synced.values.allSatisfy { fm.fileExists(atPath: $0) }, "must keep snapshots that are still visible")
    // The user has manually changed only the main display. Don't make
    // synchronization wait for a missing file on another monitor.
    f.currentDesktop[f.firstID] = f.original
    service.updatePreference()
    try await wait("a stale secondary record blocked the active Aerial") { service.status?.contains("· current") == true }
    try require(!fm.fileExists(atPath: synced[f.firstID]!), "obsolete primary snapshot not pruned")
    for display in f.screens.dropFirst() {
        try require(fm.fileExists(atPath: synced[display.id]!), "secondary snapshot deleted too soon")
        f.currentDesktop[display.id] = f.original
    }
    service.updatePreference()
    try require(service.recoveryNotice == nil && f.desktops.isEmpty, "new manual selection was overwritten")
    try require(synced.values.allSatisfy { !fm.fileExists(atPath: $0) }, "obsolete snapshots not pruned on retry")
    try require(f.exports.count == 1 && f.refreshes == 1, "history cleanup caused another Aerial export")
    service.restoreOriginalWallpapers()
    try require(try String(contentsOf: slot, encoding: .utf8) == "original aerial", "original Aerial wasn't restored")
}

@MainActor
private func testLegacyAdjustedLimits(_ f: Fixtures) async throws {
    let home = f.support.appendingPathComponent("cache-home")
    try CacheProbe.populate(home, from: 0, count: 20)
    // Each extension is under the cap. Only the combined total reaches it.
    let small = LockScreenCachePolicy(maximum: "0.002", target: "0.001", enabled: true)!
    small.save(to: f.defaults)
    let policy = LockScreenCacheController(defaults: f.defaults, home: home, desktops: { [] })
    let red = try f.wallpaper("needs-quota", color: .red)
    let blue = try f.wallpaper("needs-reset", color: .blue)
    f.select(red)
    f.defaults.set(true, forKey: SettingsKey.lockScreenSyncEnabled(useAerial: false))
    let service = f.makeService(useAerial: false, cacheController: policy)
    defer { service.restoreOriginalWallpapers() }
    try await wait("custom combined limit failed to pause legacy sync") {
        policy.activity == nil && service.status?.contains("0.002 GiB") == true
    }
    try require(f.desktops.isEmpty && policy.summary?.candidateCount == 0, "recent pictures should be protected")
    policy.save(LockScreenCachePolicy(maximum: "0.004", target: "0.001", enabled: true)!)
    try await wait("raising limit did not resume legacy sync") { service.status?.contains("· needs-quota") == true }
    policy.save(small)
    f.select(blue)
    try await wait("lowering limit failed to pause legacy sync") {
        policy.activity == nil && service.status?.contains("0.002 GiB") == true
    }
    try require(f.desktops.count == 1, "second wallpaper ignored reduced limit")
    var disabled = small
    disabled.enabled = false
    policy.save(disabled)
    try await wait("opting out did not restore legacy image-only quota") { service.status?.contains("· needs-reset") == true }
    try require(f.desktops.count == 2, "opt-out should resume a paused display exactly once")
}

@MainActor
private func testLegacy(_ f: Fixtures) async throws {
    let red = try f.wallpaper("red", color: .red)
    let blue = try f.wallpaper("blue", color: .blue)
    // Retained 0.3.9 metadata must not influence which image is actually used.
    f.items[red.id]?.lockScreenOverrideURL = f.original
    f.select(red)
    f.isQueued = true
    f.cache = .measured(allocatedBytes: 1_073_741_824, fileCount: 1)
    f.defaults.set(true, forKey: SettingsKey.lockScreenSyncEnabled(useAerial: false))
    let service = f.makeService(useAerial: false)
    try await wait("legacy readable cache ceiling didn't stop the write") { service.status?.contains("1 GiB") == true }
    try require(f.desktops.isEmpty, "quota was detected after an image write")
    f.cache = .unavailable
    service.updatePreference()
    try await wait("old macOS should work without access to macOS caches") { service.status?.contains("· red") == true }
    guard let still = f.currentDesktop[f.firstID] else { throw Failure("no still installed") }
    try require(still != f.original && still.pathExtension == "jpg", "legacy override was used instead of current wallpaper")
    let expected = try await LockScreenMedia.jpeg(LockScreenMedia.read(red.sourceURL, size: CGSize(width: 1920, height: 1080))!)
    try require(try Data(contentsOf: still) == expected, "legacy still pixels are not from the current wallpaper")
    let start = f.desktops.count
    for _ in 0..<10 { f.announce(red); service.synchronizeAll() }
    try require(f.desktops.count == start, "same still should not call the system repeatedly")
    f.select(blue)
    try await wait("queue cadence did not block a quick rotation") { service.status?.contains("限频") == true }
    try require(f.desktops.count == start, "legacy queue wrote during cooldown")
    f.date.addTimeInterval(6 * 60 * 60)
    service.synchronizeAll()
    try await wait("legacy queue did not resume after cooldown") { service.status?.contains("· blue") == true }
    try require(f.desktops.count == start * 2, "one further write per display")
    try require(!FileManager.default.fileExists(atPath: still.path), "old generated still was not pruned")

    // Existing manual system wallpaper wins on disable.
    f.currentDesktop[f.firstID] = red.sourceURL
    f.defaults.set(false, forKey: SettingsKey.lockScreenSyncEnabled(useAerial: false))
    service.updatePreference()
    try require(f.currentDesktop[f.firstID] == red.sourceURL, "restore overwrote a manual change")
    let stillDirectory = f.root.appendingPathComponent("Stills")
    try require(try FileManager.default.contentsOfDirectory(atPath: stillDirectory.path).isEmpty, "legacy disable left unreferenced stills")
    service.restoreOriginalWallpapers()
}

@MainActor
private func testLegacyFailures(_ f: Fixtures) async throws {
    let red = try f.wallpaper("red", color: .red)
    f.isQueued = true
    for display in f.screens { f.select(red, on: display.id) }
    f.deniedDisplays = Set(f.screens.map(\.id))
    f.defaults.set(true, forKey: SettingsKey.lockScreenSyncEnabled(useAerial: false))
    let service = f.makeService(useAerial: false)
    try await wait("write failure didn't reach settings") { service.lastError?.contains("display write rejected") == true }
    try await wait("failed write was presented as a success") { service.status == nil && f.desktops.isEmpty }
    try require(f.defaults.object(forKey: SettingsKey.lockScreenLastLegacyQueueWrite) == nil, "failed write charged cooldown")
    try require((f.defaults.dictionary(forKey: SettingsKey.lastSyncedDesktopImages) ?? [:]).isEmpty, "failed write left a journal")
    let stillDirectory = f.root.appendingPathComponent("Stills")
    try require(try FileManager.default.contentsOfDirectory(atPath: stillDirectory.path).isEmpty, "failed write left an orphan still")
    if f.screens.count > 1 {
        f.deniedDisplays = [f.firstID]
        service.updatePreference()
        try await wait("partial failure wasn't reported") { service.lastError != nil && !f.desktops.isEmpty }
        try require(service.status?.contains("· red") == true && f.desktops.count == f.screens.count - 1, "partial success must be displayed separately")
        for _ in 0..<5 { service.synchronizeAll() }
    }
    f.deniedDisplays = []
    service.updatePreference()
    try await wait("manual retry was blocked") { service.status?.contains("· red") == true && f.desktops.count == f.screens.count }
    try require(f.desktops.count == f.screens.count && service.lastError == nil, "successful screens were updated twice")
    f.deniedDisplays = [f.firstID]
    f.defaults.set(false, forKey: SettingsKey.lockScreenSyncEnabled(useAerial: false))
    service.updatePreference()
    try require(service.lastError != nil && f.currentDesktop[f.firstID] != f.original, "failed restore lost its journal")
    f.deniedDisplays = []
    service.synchronizeAll()
    try require(service.lastError == nil && f.currentDesktop.values.allSatisfy { $0 == f.original }, "restore retry failed")
    try require(try FileManager.default.contentsOfDirectory(atPath: stillDirectory.path).isEmpty, "restored files haven't been pruned")
    service.restoreOriginalWallpapers()
}

@MainActor
private func testRealMovie(_ root: URL) async throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appendingPathComponent("test.png")
    try writePNG(colour: .red, to: file)
    let size = CGSize(width: 160, height: 90)
    let image = await LockScreenMedia.read(file, size: size)!
    let item = WallpaperItem(id: UUID(), name: "image", type: .image, sourceURL: file, storageMode: .externalReference)
    let movie = try await LockScreenMedia.prepareMovie(item: item, size: size, fitMode: .fill, still: image, directory: root)
    let asset = AVURLAsset(url: movie)
    let tracks = try await asset.loadTracks(withMediaType: .video)
    let audio = try await asset.loadTracks(withMediaType: .audio)
    let duration = try await asset.load(.duration).seconds
    try require(tracks.count == 1 && audio.isEmpty && abs(duration - 180) < 0.2, "not an Aerial-compatible silent loop")
    let frame = try await LockScreenMedia.videoFrame(movie, size: size)
    try require(frame.width == 160 && frame.height == 90, "generated movie doesn't decode")
    let videoDirectory = root.appendingPathComponent("video")
    try FileManager.default.createDirectory(at: videoDirectory, withIntermediateDirectories: true)
    let video = WallpaperItem(id: UUID(), name: "video", type: .video, sourceURL: movie, storageMode: .externalReference)
    let videoLoop = try await LockScreenMedia.prepareMovie(item: video, size: .zero, fitMode: .fit, still: nil, directory: videoDirectory)
    let videoDuration = try await AVURLAsset(url: videoLoop).load(.duration).seconds
    try require(abs(videoDuration - 180) < 0.2, "direct video export must not require a target pixel size")
}

@MainActor
private func testSceneMovie(_ root: URL) async throws {
    let source = root.appendingPathComponent("source")
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    let manifest = #"{"type":"scene","file":"scene.json","title":"Lock Screen Test"}"#
    let scene = #"{"general":{"orthogonalprojection":{"width":160,"height":90},"clearcolor":"0 1 0"},"objects":[]}"#
    try Data(manifest.utf8).write(to: source.appendingPathComponent("project.json"))
    try Data(scene.utf8).write(to: source.appendingPathComponent("scene.json"))
    let item = WallpaperItem(name: "scene", type: .scene, sourceURL: source, storageMode: .externalReference)
    let size = CGSize(width: 160, height: 90)
    let still = try await LockScreenMedia.sceneFrame(item, size: size, fitMode: .fill)
    let movie = try await LockScreenMedia.prepareMovie(item: item, size: size, fitMode: .fill, still: nil, directory: root)
    let decoded = try await LockScreenMedia.videoFrame(movie, size: size)
    for frame in [still, decoded] {
        guard let pixel = NSBitmapImageRep(cgImage: frame).colorAt(x: 80, y: 45)?.usingColorSpace(.deviceRGB) else {
            throw Failure("could not sample scene frame")
        }
        try require(pixel.greenComponent > 0.7 && pixel.redComponent < 0.3 && pixel.blueComponent < 0.3,
                    "Metal scene did not reach the output frame: \(pixel)")
    }
    let asset = AVURLAsset(url: movie)
    let tracks = try await asset.loadTracks(withMediaType: .video)
    let audio = try await asset.loadTracks(withMediaType: .audio)
    let duration = try await asset.load(.duration).seconds
    let fps = try await tracks.first?.load(.nominalFrameRate)
    try require(tracks.count == 1 && audio.isEmpty && fps == 30 && abs(duration - 180) < 0.2, "scene loop format")
    try require(try FileManager.default.contentsOfDirectory(atPath: source.path).count == 2, "scene project accumulated caches")
}

/// Real video and Scene paths from the preceding AVFoundation/Metal probes.
/// A successful in-memory route is insufficient: decode the installed movies.
@MainActor
private func testEncodedAerials(_ f: Fixtures, movie: URL, scene: URL) async throws {
    let a = try f.aerialSlot(contents: "A")
    let b = try f.aerialSlot(contents: "B")
    try f.setSelections([a, b])
    var red = WallpaperItem(name: "private-video", type: .video, sourceURL: movie, storageMode: .externalReference)
    var green = WallpaperItem(name: "private-scene", type: .scene, sourceURL: scene, storageMode: .externalReference)
    red.isHidden = true
    green.isHidden = true
    f.items = [red.id: red, green.id: green]
    f.applied = [f.firstID: red.id, f.screens[1].id: green.id]
    f.showsHidden = true
    f.defaults.set(true, forKey: SettingsKey.lockScreenSyncEnabled(useAerial: true))
    f.defaults.set(true, forKey: SettingsKey.lockScreenIncludeHidden)
    let service = LockScreenWallpaperService(
        defaults: f.defaults, support: f.support, refreshAerial: { f.refreshes += 1 }, useAerial: true,
        desktopAccess: .init(get: { _ in f.original }, options: { _ in [:] },
                             set: { _, _, _ in throw Failure("unexpected desktop write") })
    )
    service.configure(context: .init(
        item: { f.items[$0] }, displays: { f.screens }, applied: { f.applied }, fitMode: { .fill },
        isQueued: { _ in true }, showsHidden: { f.showsHidden }, snapshot: { _ in nil }
    ))
    defer { service.restoreOriginalWallpapers() }
    try await wait("real dual-display encode timed out", seconds: 75) {
        if let error = service.lastError { throw Failure(error) }
        return f.refreshes == 1
    }
    let size = CGSize(width: 160, height: 90)
    for (file, expectsRed) in [(a, true), (b, false)] {
        let image = try await LockScreenMedia.videoFrame(file, size: size)
        guard let color = NSBitmapImageRep(cgImage: image).colorAt(x: image.width / 2, y: image.height / 2)?.usingColorSpace(.deviceRGB) else {
            throw Failure("installed frame cannot be sampled")
        }
        try require(expectsRed ? color.redComponent > 0.7 && color.greenComponent < 0.3
                              : color.greenComponent > 0.7 && color.redComponent < 0.3,
                    "display received the wrong movie")
        let audio = try await AVURLAsset(url: file).loadTracks(withMediaType: .audio)
        try require(audio.isEmpty, "installed lock screen movie contains audio")
    }
    f.showsHidden = false
    service.synchronizeAll()
    try require(try Data(contentsOf: a) == Data("A".utf8) && Data(contentsOf: b) == Data("B".utf8),
                "relock left private movies during the 30-second cooldown")
    try require(try FileManager.default.contentsOfDirectory(atPath: f.root.appendingPathComponent("Work").path).isEmpty,
                "real dual export left scratch files")
}

@main
struct RunLockScreenProbe {
    @MainActor static func main() async {
        do {
            try await run()
        } catch {
            FileHandle.standardError.write(Data("LOCK SCREEN TEST FAILED: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    @MainActor static func run() async throws {
        guard CommandLine.arguments.count == 2 else { throw Failure("pass an isolated root directory") }
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).resolvingSymlinksInPath()
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
        try require(home.hasPrefix(root.path + "/"), "test process not isolated from user application support")
        _ = NSApplication.shared
        let screens = DisplayService().displays
        try require(!screens.isEmpty, "requires macOS GUI session")
        try await CacheProbe.run(home: root.appendingPathComponent("cache"))
        try await CacheProbe.testSettings(home: root.appendingPathComponent("cache-panel"))
        try await testReusableCacheDates(Fixtures(root: root.appendingPathComponent("revisions"), screens: screens))
        print("STABLE IMAGE AND VIDEO AERIAL CACHE DATES, SOURCE AND FIT CHANGES, PRIVATE FILES AND DYNAMIC WEB PASSED")
        try await testAerial(Fixtures(root: root.appendingPathComponent("aerial"), screens: screens))
        print("AERIAL DEDUP, QUEUE, MIGRATION, WEB READY AND RESTORE PASSED (\(screens.count) displays)")
        if screens.count >= 2 {
            let pair = Array(screens.prefix(2))
            try await testIndependentAerials(Fixtures(root: root.appendingPathComponent("multi"), screens: pair))
            print("INDEPENDENT AERIALS, STALE SECONDARY, SHARED SLOT, RECONNECT AND REMAPPING PASSED")
            try await testIndependentRecovery(Fixtures(root: root.appendingPathComponent("crash"), screens: pair))
            print("SECONDARY RECOVERED DESPITE MISSING PRIMARY AFTER CRASH")
            try await testHiddenQueues(Fixtures(root: root.appendingPathComponent("hidden"), screens: pair))
            print("HIDDEN QUEUES, OPT-IN, RELOCK, CANCELLATION AND REVOCATION PASSED")
            try await testIndependentLegacy(Fixtures(root: root.appendingPathComponent("stills"), screens: pair))
            print("INDEPENDENT LEGACY ROTATION AND COOLDOWNS PASSED")
        }
        try await testStaleDesktopHistory(Fixtures(root: root.appendingPathComponent("migration"), screens: screens))
        print("MISSING ORIGINAL, MANUAL DESKTOP CHANGE AND STALE SECONDARY RECORD PASSED")
        try await testLegacy(Fixtures(root: root.appendingPathComponent("legacy"), screens: screens))
        print("LEGACY STORAGE LIMIT, OVERRIDE REMOVAL, QUEUE CADENCE AND RESTORE PASSED")
        try await testLegacyAdjustedLimits(Fixtures(root: root.appendingPathComponent("legacy-quota"), screens: screens))
        print("LEGACY COMBINED LIMIT, ADJUSTMENT AND OPT-OUT RECOVERY PASSED")
        try await testLegacyHiddenRecovery(Fixtures(root: root.appendingPathComponent("legacy-hidden"), screens: screens))
        print("LEGACY HIDDEN WALLPAPER PROTECTION AND WITHDRAWAL PASSED")
        try await testLegacyFailures(Fixtures(root: root.appendingPathComponent("errors"), screens: screens))
        print("LEGACY WRITE FAILURE, PARTIAL RETRY AND RESTORATION RETRY PASSED")
        try await testRealMovie(root.appendingPathComponent("movies"))
        print("REAL AVFOUNDATION SILENT LOOP ENCODE, DECODE AND EXPORT PASSED")
        try await testSceneMovie(root.appendingPathComponent("scene"))
        print("METAL SCENE FRAME AND SILENT MOVIE PASSED")
        if screens.count >= 2 {
            try await testEncodedAerials(
                Fixtures(root: root.appendingPathComponent("encoded"), screens: Array(screens.prefix(2))),
                movie: root.appendingPathComponent("movies/silent.mov"), scene: root.appendingPathComponent("scene/source")
            )
            print("TWO DISTINCT REAL VIDEO AND SCENE FRAMES, SILENT AUDIO AND IMMEDIATE RELOCK PASSED")
        }
        print("LOCK_SCREEN_RUNTIME_TEST_PASSED")
    }
}
