import AppKit
import WallpaperMacCore

extension Notification.Name {
    /// Sent after a wallpaper is presented or its appearance changes.
    static let wallpaperMacAppliedWallpaperChanged = Notification.Name("WallpaperMacAppliedWallpaperChanged")
    /// Sent once for each web view's first successful navigation. A page
    /// that timed out before giving us a snapshot can now be retried.
    static let wallpaperMacLockScreenWebReady = Notification.Name("WallpaperMacLockScreenWebReady")
}

private enum LockScreenSyncError: LocalizedError {
    case imageUnavailable(String), webNotReady(String)

    var errorDescription: String? {
        switch self {
        case .imageUnavailable(let name): return "无法读取“\(name)”的锁屏画面。"
        case .webNotReady(let name): return "正在等待“\(name)”的网页画面。"
        }
    }
}

/// One opt-in shared output, selected with LiveWallpaper's OS split: a silent
/// loop in the Apple Aerial slots on macOS 26+, or a static frame on older OSes.
/// Never fall back to writing desktop pictures on a modern OS.
@MainActor
final class LockScreenWallpaperService: ObservableObject {
    static let shared = LockScreenWallpaperService(
        defaults: .standard,
        support: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0],
        refreshAerial: LockScreenAerial.reloadSystemAerials
    )

    struct Context {
        let item: (UUID) -> WallpaperItem?
        let displays: () -> [DisplayService.Display]
        let applied: () -> [String: UUID]
        let fitMode: () -> WallpaperFitMode
        let isQueued: (String) -> Bool
        let snapshot: (String) async throws -> NSImage?
    }

    private struct Input: Equatable {
        let id: UUID
        let type: WallpaperType
        let source: URL
        let size: CGSize
        let fitMode: WallpaperFitMode
        let properties: [String: WorkshopJSONValue]
        let defaults: [String: WorkshopJSONValue]
    }

    private struct Target {
        let item: WallpaperItem
        let displayID: String
        let source: URL
        let input: Input
        let isQueued: Bool
    }

    @Published private(set) var lastError: String?
    @Published private(set) var recoveryNotice: String?
    @Published private(set) var status: String?
    private var context: Context?
    private let defaults: UserDefaults
    private let root: URL
    private let useAerial: Bool
    private let access: LockScreenLegacyDesktop.Access
    private let aerial: LockScreenAerial
    private let installSpacing: Duration
    private let queueSpacing: TimeInterval
    private let now: () -> Date
    private let measureLegacyCache: () async throws -> LockScreenStorage.Usage
    private let prepareMovie: (WallpaperItem, CGSize, WallpaperFitMode, CGImage?, URL) async throws -> URL
    private var legacy: LockScreenLegacyDesktop?
    private var workspace: LockScreenWorkspace?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var worker: Task<Void, Never>?
    private var generation = UUID()
    private var nextInstall = ContinuousClock.now
    private var lastLegacyQueueInstall: Date?
    private var pending: Input?
    private var installed: Input?
    private var installedStill: URL?
    private var failure: Input?
    private var waitingForWeb = false
    private var mayManageAerial = false
    private var blocked = false
    private var terminating = false
    private var appliedLegacyStill: (url: URL, displays: [String])?
    private var syncKey: String { SettingsKey.lockScreenSyncEnabled(useAerial: useAerial) }
    private var enabled: Bool { defaults.bool(forKey: syncKey) }

    init(
        defaults: UserDefaults,
        support: URL,
        refreshAerial: @escaping () -> Void,
        useAerial: Bool? = nil,
        desktopAccess: LockScreenLegacyDesktop.Access = .init(),
        installSpacing: Duration = .seconds(30),
        queueSpacing: TimeInterval = 6 * 60 * 60,
        now: @escaping () -> Date = Date.init,
        measureLegacyCache: @escaping () async throws -> LockScreenStorage.Usage = {
            try await LockScreenStorage.measure(at: LockScreenStorage.systemImageCache(
                under: FileManager.default.homeDirectoryForCurrentUser
            ))
        },
        prepareMovie: @escaping (WallpaperItem, CGSize, WallpaperFitMode, CGImage?, URL) async throws -> URL = {
            try await LockScreenMedia.prepareMovie(item: $0, size: $1, fitMode: $2, still: $3, directory: $4)
        }
    ) {
        self.defaults = defaults
        self.root = LockScreenStorage.appFiles(under: support)
        self.useAerial = useAerial ?? LockScreenAerial.supported
        self.access = desktopAccess
        self.installSpacing = installSpacing
        self.queueSpacing = queueSpacing
        self.now = now
        self.measureLegacyCache = measureLegacyCache
        self.lastLegacyQueueInstall = (defaults.object(forKey: SettingsKey.lockScreenLastLegacyQueueWrite) as? Date)
            ?? (defaults.dictionary(forKey: "WallpaperMac.lockScreenLastQueueWrites") as? [String: Date])?.values.max()
        self.prepareMovie = prepareMovie
        aerial = LockScreenAerial(support: support, refresh: refreshAerial)
        let center = NotificationCenter.default
        for name in [Notification.Name.wallpaperMacAppliedWallpaperChanged, .wallpaperMacLockScreenWebReady] {
            observers.append((center, center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let displayID = note.userInfo?["displayID"] as? String,
                      let itemID = note.userInfo?["itemID"] as? UUID else { return }
                let webReady = name == .wallpaperMacLockScreenWebReady
                Task { @MainActor [weak self] in
                    guard let self, self.context?.applied()[displayID] == itemID else { return }
                    if webReady {
                        guard self.target()?.displayID == displayID else { return }
                        if self.waitingForWeb { self.failure = nil }
                    }
                    self.synchronizeAll()
                }
            }))
        }
        for (source, name) in [(center, NSApplication.didChangeScreenParametersNotification),
                               (NSWorkspace.shared.notificationCenter, NSWorkspace.activeSpaceDidChangeNotification)] {
            observers.append((source, source.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.synchronizeAll() }
            }))
        }
    }

    deinit {
        for (center, observer) in observers { center.removeObserver(observer) }
    }

    func configure(context: Context) {
        self.context = context
        migrateLegacyPreference()
        updatePreference()
    }

    private func migrateLegacyPreference() {
        guard useAerial, defaults.object(forKey: syncKey) == nil,
              defaults.bool(forKey: SettingsKey.lockScreenSyncEnabled(useAerial: false)) else { return }
        // Static-only users on macOS 26 never accepted replacing their
        // downloaded videos. Restore their old stills, but request a new
        // opt-in. Previously opted-in Aerial users retain their preference.
        let hadAerial = defaults.bool(forKey: "WallpaperMac.lockScreenAerialEnabled")
        defaults.set(hadAerial, forKey: syncKey)
    }

    func updatePreference() {
        guard context != nil else { return }
        failure = nil
        waitingForWeb = false
        blocked = false
        lastError = nil
        synchronizeAll()
    }

    private func acquireWorkspace() throws -> LockScreenWorkspace {
        if let workspace { return workspace }
        let workspace = try LockScreenWorkspace(root: root)
        try workspace.removeInterruptedWork()
        try aerial.removeInterruptedStaging()
        let legacy = LockScreenLegacyDesktop(defaults: defaults, root: root, access: access)
        try workspace.removeUnusedStills(keeping: legacy.referencedStillPaths)
        try aerial.restore()
        self.legacy = legacy
        self.workspace = workspace
        return workspace
    }

    private func target() -> Target? {
        guard let context else { return nil }
        let applied = context.applied()
        // DisplayService retains NSScreen order (menu-bar display first).
        guard let (display, item) = context.displays().lazy.compactMap({ display -> (DisplayService.Display, WallpaperItem)? in
            guard let id = applied[display.id], let item = context.item(id),
                  !item.isHidden, item.availability == .available else { return nil }
            return (display, item)
        }).first
        else { return nil }
        let frame = display.screen.frame
        let scale = display.screen.backingScaleFactor
        let size = LockScreenMedia.boundedSize(CGSize(width: frame.width * scale, height: frame.height * scale))
        let source = item.playbackURL ?? item.entryURL ?? item.sourceURL
        let fit = item.effectiveFitMode(global: context.fitMode())
        let web = item.type == .web
        let usesProperties = item.type == .scene || web
        let needsSize = item.type != .video || !useAerial
        return Target(
            item: item,
            displayID: display.id,
            source: source,
            input: Input(
                id: item.id, type: item.type, source: source,
                size: needsSize ? size : .zero,
                fitMode: (item.type == .video || web) ? .fill : fit,
                properties: usesProperties ? item.workshopProperties ?? [:] : [:],
                defaults: usesProperties ? item.workshopPropertyDefaults ?? [:] : [:]
            ),
            isQueued: !useAerial && context.isQueued(display.id)
        )
    }

    func synchronizeAll() {
        guard let context, !terminating, !blocked else { return }
        let displays = context.displays()
        if workspace == nil {
            // Disabled installs still need crash recovery, without touching
            // other processes or creating work on a fresh disabled install.
            let wasConfigured = FileManager.default.fileExists(atPath: root.path)
                || !((defaults.dictionary(forKey: SettingsKey.lastSyncedDesktopImages) ?? [:]).isEmpty)
            guard enabled || wasConfigured else { return }
            do {
                _ = try acquireWorkspace()
            } catch {
                fail(error)
                return
            }
        }

        guard enabled, let target = target() else {
            restoreCurrentOutput(on: displays)
            if !blocked { status = enabled ? "等待应用可同步的壁纸…" : nil }
            return
        }

        if let installed, context.item(installed.id)?.isHidden != false {
            // The previous wallpaper was hidden (or the library was removed)
            // after installation. Don't leave it on screen during cooldown.
            restoreCurrentOutput(on: displays)
            guard !blocked else { return }
        }

        // On upgrade from static mode, retry recovery when the display comes
        // back. This is the only desktop-image write allowed on macOS 26+.
        if useAerial, let legacy {
            recoverDesktopImages(on: displays)
            // Don't install behind our old static pictures. A stale record
            // on a second display must not block an Aerial on the first one.
            if recoveryNotice != nil, displays.allSatisfy(legacy.isShowingSnapshot) {
                if pending != nil { cancelPending() }
                status = nil
                return
            }
        }

        if target.input == installed {
            if pending != nil { cancelPending() }
            if failure == target.input { return }
            failure = nil
            waitingForWeb = false
            lastError = nil
            if let still = installedStill {
                applyLegacyStill(still, for: target, on: displays)
            } else {
                status = statusAfterCommit(target.item.name)
            }
            return
        }
        if pending == target.input || failure == target.input { return }
        let previous = worker
        cancelPending()
        let ticket = generation
        pending = target.input
        failure = nil
        waitingForWeb = false
        lastError = nil
        status = "正在准备“\(target.item.name)”的锁屏画面…"
        worker = Task { [weak self] in
            // A cancelled renderer/exporter may take a moment to drain.
            // Never allow a newer task to encode or commit concurrently.
            await previous?.value
            guard let self else { return }
            defer {
                if self.generation == ticket {
                    self.pending = nil
                    self.worker = nil
                }
            }
            do {
                guard self.isCurrent(ticket, input: target.input) else { return }
                try await Task.sleep(for: .milliseconds(400))
                guard self.isCurrent(ticket, input: target.input) else { return }
                // Check prerequisites before decoding anything.
                if self.useAerial { try self.aerial.checkDownloads() }
                if self.nextInstall > .now {
                    self.status = "已合并连续切换，等待同步“\(target.item.name)”…"
                    try await ContinuousClock().sleep(until: self.nextInstall)
                }
                // The old system caches every new image path. For queue
                // playback, additionally cap new stills at one per six hours.
                if self.target()?.isQueued == true, self.legacyQueueIsCoolingDown {
                    // A later queue tick can try again. Don't leave a six-hour
                    // sleeping job to wake into a different presentation mode.
                    self.status = "静态锁屏已限频，下次轮播切换时会重新检查。"
                    return
                }
                guard self.isCurrent(ticket, input: target.input),
                      let current = self.target(), let workspace = self.workspace else { return }
                if !self.useAerial {
                    // Read only. A smaller app cache does not mean the OS
                    // stopped retaining its own renders of old snapshots.
                    if case .measured(let bytes, _) = try await self.measureLegacyCache(),
                       bytes >= 1_073_741_824 {
                        guard self.isCurrent(ticket, input: target.input) else { return }
                        self.status = "系统图片缓存已达 1 GiB，已暂停静态锁屏更新。整理缓存后可手动重试。"
                        self.lastError = "WallpaperMac 不会自动删除 macOS 的共享缓存。"
                        self.failure = target.input
                        return
                    }
                }
                guard self.isCurrent(ticket, input: target.input) else { return }
                try await self.prepareAndCommit(current, workspace: workspace, ticket: ticket)
            } catch {
                guard self.isCurrent(ticket, input: target.input) else { return }
                self.failure = target.input
                if case LockScreenSyncError.webNotReady = error {
                    self.waitingForWeb = true
                    self.status = error.localizedDescription
                    self.lastError = "网页加载完成后会自动同步，也可手动重试。"
                } else if error as? AerialSlotStore.Failure == .changed {
                    do { try self.aerial.restore() } catch { /* retain the recovery journal */ }
                    self.installed = nil
                    self.fail(error)
                } else {
                    self.status = self.installed == nil ? nil : "同步失败，保留上次锁屏画面。"
                    self.lastError = error.localizedDescription
                }
            }
        }
    }

    private func prepareAndCommit(_ target: Target, workspace: LockScreenWorkspace, ticket: UUID) async throws {
        let size = target.input.size
        let image: CGImage?
        switch target.item.type {
        case .image:
            image = await LockScreenMedia.read(target.source, size: size)
            guard image != nil else { throw LockScreenSyncError.imageUnavailable(target.item.name) }
        case .web:
            image = try await webFrame(for: target, ticket: ticket)
        case .video:
            image = useAerial ? nil : try await LockScreenMedia.videoFrame(target.source, size: size)
        case .scene:
            image = useAerial ? nil : try await LockScreenMedia.sceneFrame(target.item, size: size, fitMode: target.input.fitMode)
        }
        guard isCurrent(ticket, input: target.input) else { return }
        if useAerial {
            let directory = try workspace.makeWorkDirectory()
            defer {
                do { try workspace.removeWorkDirectory(directory) }
                catch { NSLog("WallpaperMac lock screen workspace cleanup: %@", error.localizedDescription) }
            }
            let output = try await prepareMovie(target.item, size, target.input.fitMode, image, directory)
            guard isCurrent(ticket, input: target.input) else { return }
            mayManageAerial = true
            do { try aerial.install(output) }
            catch {
                installed = nil
                do { try aerial.restore() } catch { throw error }
                throw error
            }
            installed = target.input
            nextInstall = .now.advanced(by: installSpacing)
            status = statusAfterCommit(target.item.name)
        } else if let image {
            let data = try await LockScreenMedia.jpeg(image)
            guard isCurrent(ticket, input: target.input), let current = self.target() else { return }
            let still = try workspace.storeStill(data)
            applyLegacyStill(still, for: current, on: context?.displays() ?? [])
        }
    }

    private var legacyQueueIsCoolingDown: Bool {
        guard let last = lastLegacyQueueInstall else { return false }
        return now().timeIntervalSince(last) < queueSpacing
    }

    private func webFrame(for target: Target, ticket: UUID) async throws -> CGImage {
        // Page-ready notifications don't force a second export. Give the
        // initial navigation time to finish, then wait for its notification.
        for attempt in 0..<15 {
            guard isCurrent(ticket, input: target.input),
                  let displayID = self.target()?.displayID else { throw CancellationError() }
            if let raw = try await context?.snapshot(displayID),
               let image = raw.cgImage(forProposedRect: nil, context: nil, hints: nil) { return image }
            if attempt != 14 { try await Task.sleep(for: .milliseconds(300)) }
        }
        throw LockScreenSyncError.webNotReady(target.item.name)
    }

    private func applyLegacyStill(_ still: URL, for target: Target, on displays: [DisplayService.Display]) {
        guard let legacy else { return }
        let ids = displays.map(\.id)
        // Do not reassert an already-set still on Space changes, page-ready
        // notifications, or repeated applies. A manual system change wins.
        if appliedLegacyStill?.url != still || appliedLegacyStill?.displays != ids {
            let result = legacy.show(still, on: displays)
            if result.written > 0 {
                nextInstall = .now.advanced(by: installSpacing)
                if target.isQueued {
                    let date = now()
                    lastLegacyQueueInstall = date
                    defaults.set(date, forKey: SettingsKey.lockScreenLastLegacyQueueWrite)
                }
            }
            // On partial success, retry missing displays from the same
            // file without re-encoding or waiting out the queue cooldown.
            if result.written > 0 || result.failures.isEmpty {
                installedStill = still
                installed = target.input
            }
            pruneStills()
            guard result.failures.isEmpty else {
                appliedLegacyStill = nil
                failure = target.input
                status = nil
                lastError = result.failures.joined(separator: "\n")
                return
            }
            appliedLegacyStill = (still, ids)
        }
        // A different library item may resolve to the same immutable file.
        installed = target.input
        lastError = nil
        status = statusAfterCommit(target.item.name)
    }

    private func pruneStills() {
        var paths = legacy?.referencedStillPaths ?? []
        if let installedStill { paths.insert(installedStill.standardizedFileURL.path) }
        do { try workspace?.removeUnusedStills(keeping: paths) }
        catch { NSLog("WallpaperMac lock screen still cleanup: %@", error.localizedDescription) }
    }

    private func statusAfterCommit(_ name: String) -> String {
        useAerial ? "已写入 Apple 航拍 · \(name)" : "已同步静态画面 · \(name)"
    }

    private func isCurrent(_ ticket: UUID, input: Input) -> Bool {
        !Task.isCancelled && enabled && !terminating && !blocked && generation == ticket && target()?.input == input
    }

    private func fail(_ error: Error) {
        blocked = true
        status = nil
        lastError = error.localizedDescription
    }

    private func cancelPending() {
        generation = UUID()
        pending = nil
        worker?.cancel()
    }

    private func recoverDesktopImages(on displays: [DisplayService.Display]) {
        guard let legacy else { return }
        let result = legacy.restore(on: displays)
        let problem = result.failures.isEmpty ? nil : result.failures.joined(separator: "\n")
        if useAerial {
            if recoveryNotice != problem { recoveryNotice = problem }
        } else if !blocked {
            lastError = problem
        }
    }

    private func restoreCurrentOutput(on displays: [DisplayService.Display]) {
        if pending != nil { cancelPending() }
        if useAerial && mayManageAerial {
            do {
                try aerial.restore()
                mayManageAerial = false
            } catch { fail(error) }
        }
        recoverDesktopImages(on: displays)
        installed = nil
        installedStill = nil
        appliedLegacyStill = nil
        pruneStills()
        failure = nil
        waitingForWeb = false
    }

    @discardableResult
    func stopPreparingForTermination() -> Task<Void, Never>? {
        terminating = true
        cancelPending()
        return worker
    }

    @discardableResult
    func restoreOriginalWallpapers() -> Int {
        stopPreparingForTermination()
        defer { context = nil } // Ignore late AppKit notifications during termination.
        guard workspace != nil else { return 0 }
        if mayManageAerial {
            do { try aerial.restore() } catch { NSLog("WallpaperMac lock screen restore: %@", error.localizedDescription) }
        }
        let restored = legacy?.restore(on: context?.displays() ?? []).restored ?? 0
        installedStill = nil
        pruneStills()
        return restored
    }
}
