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

    func makeService(useAerial: Bool, installSpacing: Duration = .zero, queueSpacing: TimeInterval = 6 * 60 * 60)
        -> LockScreenWallpaperService
    {
        let service = LockScreenWallpaperService(
            defaults: defaults, support: support, refreshAerial: { [weak self] in self?.refreshes += 1 },
            useAerial: useAerial, desktopAccess: .init(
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
            displays: { [weak self] in self?.screens ?? [] },
            applied: { [weak self] in self?.applied ?? [:] },
            fitMode: { .fill },
            isQueued: { [weak self] _ in self?.isQueued == true },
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
    if f.screens.count > 1 { f.select(green, on: f.screens[1].id) }
    service.updatePreference()
    try await wait("main image not installed") { service.status?.contains("· red") == true }
    try require(try String(contentsOf: slot1, encoding: .utf8) == "red" && String(contentsOf: slot2, encoding: .utf8) == "red", "main wallpaper is shared")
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
    try require(try FileManager.default.contentsOfDirectory(atPath: f.backup.path).count == 2, "backups grew with rotation")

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
private func testStaleDesktopHistory(_ f: Fixtures) async throws {
    let fm = FileManager.default
    let wallpaper = try f.wallpaper("current", color: .green)
    let slot = try f.aerialSlot()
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
    f.select(red)
    f.deniedDisplays = Set(f.screens.map(\.id))
    f.defaults.set(true, forKey: SettingsKey.lockScreenSyncEnabled(useAerial: false))
    let service = f.makeService(useAerial: false)
    try await wait("write failure didn't reach settings") { service.lastError?.contains("display write rejected") == true }
    try require(service.status == nil && f.desktops.isEmpty, "failed write was presented as a success")
    try require(f.defaults.object(forKey: SettingsKey.lockScreenLastLegacyQueueWrite) == nil, "failed write charged cooldown")
    try require((f.defaults.dictionary(forKey: SettingsKey.lastSyncedDesktopImages) ?? [:]).isEmpty, "failed write left a journal")
    let stillDirectory = f.root.appendingPathComponent("Stills")
    try require(try FileManager.default.contentsOfDirectory(atPath: stillDirectory.path).isEmpty, "failed write left an orphan still")
    if f.screens.count > 1 {
        f.deniedDisplays = [f.firstID]
        service.updatePreference()
        try await wait("partial failure wasn't reported") { service.lastError != nil && !f.desktops.isEmpty }
        try require(service.status == nil && f.desktops.count == f.screens.count - 1, "reported a partial commit as successful")
        for _ in 0..<5 { service.synchronizeAll() }
    }
    f.deniedDisplays = []
    service.updatePreference()
    try await wait("manual retry was blocked") { service.status?.contains("· red") == true }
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
        try await testAerial(Fixtures(root: root.appendingPathComponent("aerial"), screens: screens))
        print("AERIAL DEDUP, QUEUE, MIGRATION, WEB READY AND RESTORE PASSED (\(screens.count) displays)")
        try await testStaleDesktopHistory(Fixtures(root: root.appendingPathComponent("migration"), screens: screens))
        print("MISSING ORIGINAL, MANUAL DESKTOP CHANGE AND STALE SECONDARY RECORD PASSED")
        try await testLegacy(Fixtures(root: root.appendingPathComponent("legacy"), screens: screens))
        print("LEGACY STORAGE LIMIT, OVERRIDE REMOVAL, QUEUE CADENCE AND RESTORE PASSED")
        try await testLegacyFailures(Fixtures(root: root.appendingPathComponent("errors"), screens: screens))
        print("LEGACY WRITE FAILURE, PARTIAL RETRY AND RESTORATION RETRY PASSED")
        try await testRealMovie(root.appendingPathComponent("movies"))
        print("REAL AVFOUNDATION SILENT LOOP ENCODE, DECODE AND EXPORT PASSED")
        try await testSceneMovie(root.appendingPathComponent("scene"))
        print("METAL SCENE FRAME AND SILENT MOVIE PASSED")
        print("LOCK_SCREEN_RUNTIME_TEST_PASSED")
    }
}
