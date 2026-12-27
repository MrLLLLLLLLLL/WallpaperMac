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

/// Independent display inputs, one serial media encoder and one recovery lease.
/// macOS 26+ uses the selected Apple Aerial on each display. Older OSes use stills.
/// Never fall back to writing desktop pictures on a modern OS.
@MainActor
final class LockScreenWallpaperService: ObservableObject {
    static let shared = LockScreenWallpaperService(
        defaults: .standard,
        support: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0],
        refreshAerial: LockScreenAerial.reloadSystemAerials,
        // App-level regression launches may share the user's defaults. They
        // must never start a real cleanup timer. Isolated probes inject their
        // own controller and operate solely on synthetic fixtures.
        cacheController: ProcessInfo.processInfo.environment["WALLPAPERMAC_TEST_DISABLE_AUTO_CLEANUP"] == "1" ? nil : .shared
    )

    struct Context {
        let item: (UUID) -> WallpaperItem?
        let displays: () -> [DisplayService.Display]
        let applied: () -> [String: UUID]
        let fitMode: () -> WallpaperFitMode
        let isQueued: (String) -> Bool
        let showsHidden: () -> Bool
        let snapshot: (String) async throws -> NSImage?
    }

    private struct Input: Equatable {
        let id: UUID
        let slot: UUID?
        let hidden: Bool
        let type: WallpaperType
        let source: URL
        let size: CGSize
        let fitMode: WallpaperFitMode
        let properties: [String: WorkshopJSONValue]
        let defaults: [String: WorkshopJSONValue]
    }

    /// macOS keys Aerial BMPs by slot, display geometry and source mtime.
    /// Reuse a date only for the same public, file-backed rendition. Never
    /// retain a movie, path or persisted history just to reuse a system BMP.
    private struct AerialRevision: Equatable {
        let item: UUID
        let slot: UUID
        let type: WallpaperType
        let size: CGSize
        let fit: WallpaperFitMode
        let device: dev_t
        let inode: ino_t
        let bytes: Int64
        let modified: Int
        let modifiedNanos: Int
        let changed: Int
        let changedNanos: Int

        static func read(_ input: Input) async -> Self? {
            guard let slot = input.slot, !input.hidden, input.type == .video || input.type == .image,
                  input.source.isFileURL else { return nil }
            var file = stat()
            guard lstat(input.source.path, &file) == 0, file.st_mode & S_IFMT == S_IFREG else { return nil }
            return Self(item: input.id, slot: slot, type: input.type, size: input.size, fit: input.fitMode,
                        device: file.st_dev, inode: file.st_ino, bytes: file.st_size,
                        modified: file.st_mtimespec.tv_sec, modifiedNanos: file.st_mtimespec.tv_nsec,
                        changed: file.st_ctimespec.tv_sec, changedNanos: file.st_ctimespec.tv_nsec)
        }
    }

    private var cacheDates: [(revision: AerialRevision, date: Date)] = []

    private struct Target {
        let item: WallpaperItem
        let display: DisplayService.Display
        var displayID: String { display.id }
        var title: String { input.hidden ? "隐藏壁纸" : item.name }
        let input: Input
        let isQueued: Bool
    }

    private struct Request {
        let id = UUID()
        let target: Target
        let due: ContinuousClock.Instant
    }

    private struct Issue {
        let input: Input
        let message: String
        var waitingForWeb = false
        var quotaReached = false
    }

    @Published private(set) var hiddenMode = false
    @Published private(set) var setupNotice: String?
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
    private let cacheController: LockScreenCacheController?
    private var legacyLimit: Int64 {
        guard let policy = cacheController?.policy, policy.enabled else { return LockScreenCachePolicy.gibibyte }
        return policy.limits.maximumBytes
    }
    private let prepareMovie: (WallpaperItem, CGSize, WallpaperFitMode, CGImage?, URL) async throws -> URL
    private var legacy: LockScreenLegacyDesktop?
    private var workspace: LockScreenWorkspace?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var worker: Task<Void, Never>?
    private var wake: Task<Void, Never>?
    private var active: Request?
    private var pending: [String: Request] = [:]
    private var installed: [String: Input] = [:]
    private var failures: [String: Issue] = [:]
    private var nextInstall: [String: ContinuousClock.Instant] = [:]
    private var lastLegacyQueueInstall: [String: Date]
    private var unrecoveredSlots: Set<UUID> = []
    private var blocked = false
    private var terminating = false
    private var allowsHidden: Bool {
        context?.showsHidden() == true && defaults.bool(forKey: SettingsKey.lockScreenIncludeHidden)
    }
    private var syncKey: String { SettingsKey.lockScreenSyncEnabled(useAerial: useAerial) }
    private var enabled: Bool { defaults.bool(forKey: syncKey) }

    init(
        defaults: UserDefaults,
        support: URL,
        refreshAerial: @escaping () -> Void,
        cacheController: LockScreenCacheController? = nil,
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
        self.cacheController = cacheController
        self.lastLegacyQueueInstall = defaults.dictionary(forKey: SettingsKey.lockScreenLastQueueWrites) as? [String: Date] ?? [:]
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
                    if webReady, self.failures[displayID]?.waitingForWeb == true {
                        self.failures[displayID] = nil
                    }
                    self.synchronizeAll()
                }
            }))
        }
        for (source, name) in [(center, NSApplication.didChangeScreenParametersNotification),
                               (center, NSApplication.didBecomeActiveNotification),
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
        cacheController?.onMeasurement = { [weak self] summary in
            guard let self, !self.useAerial, self.failures.values.contains(where: { $0.quotaReached }) else { return }
            let usage = self.cacheController?.policy.enabled == true ? summary.combined : summary.image
            guard let bytes = usage.allocatedBytes, bytes < self.legacyLimit else { return }
            self.failures = self.failures.filter { !$0.value.quotaReached }
            self.synchronizeAll()
        }
        cacheController?.start()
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
        failures.removeAll()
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
        // Recover per slot in withdrawObsoleteOutputs. A damaged or removed
        // download must not prevent recovery and playback on another screen.
        unrecoveredSlots = try aerial.recoveryIDs()
        self.legacy = legacy
        self.workspace = workspace
        return workspace
    }

    private func target(_ display: DisplayService.Display, item: WallpaperItem, slot: UUID?, context: Context) -> Target {
        let frame = display.screen.frame
        let scale = display.screen.backingScaleFactor
        let size = LockScreenMedia.boundedSize(CGSize(width: frame.width * scale, height: frame.height * scale))
        let source = item.playbackURL ?? (item.type == .video ? item.sourceURL : item.entryURL ?? item.sourceURL)
        let fit = item.effectiveFitMode(global: context.fitMode())
        let web = item.type == .web
        let usesProperties = item.type == .scene || web
        let needsSize = item.type != .video || !useAerial
        return Target(
            item: item,
            display: display,
            input: Input(
                id: item.id, slot: slot, hidden: item.isHidden, type: item.type, source: source,
                size: needsSize ? size : .zero,
                fitMode: (item.type == .video || web) ? .fill : fit,
                properties: usesProperties ? item.workshopProperties ?? [:] : [:],
                defaults: usesProperties ? item.workshopPropertyDefaults ?? [:] : [:]
            ),
            isQueued: !useAerial && context.isQueued(display.id)
        )
    }

    private struct Plan {
        var targets: [String: Target] = [:]
        var held: Set<String> = []
        var messages: [String: String] = [:]
        var notices: [String] = []
        var errors: [String] = []
    }

    private func makePlan(_ displays: [DisplayService.Display], context: Context) -> Plan {
        var plan = Plan()
        guard enabled else { return plan }
        let applied = context.applied()
        var selection: AerialDisplaySelection?
        var downloads: Set<UUID> = []
        if useAerial, displays.contains(where: { applied[$0.id] != nil }) {
            do {
                downloads = try aerial.downloads()
                if downloads.isEmpty {
                    plan.errors.append(AerialSlotStore.Failure.noDownload.localizedDescription)
                } else {
                    selection = try? aerial.selections()
                }
            } catch {
                plan.errors.append("无法读取 Apple 航拍目录。\(error.localizedDescription)")
            }
        }
        var owners: [UUID: String] = [:]
        for display in displays {
            let id = display.id
            guard let itemID = applied[id], let item = context.item(itemID) else {
                plan.messages[id] = "未应用壁纸"
                continue
            }
            guard item.availability == .available else {
                plan.messages[id] = "壁纸资源不可用"
                continue
            }
            let excluded = item.isHidden && !allowsHidden
            if excluded {
                plan.messages[id] = hiddenMode ? "未开启“同步隐藏壁纸”" : "隐藏壁纸已锁定"
            }
            var slot: UUID?
            if useAerial {
                guard legacy?.isShowingSnapshot(on: display) != true else { continue }
                guard !downloads.isEmpty else { continue }
                switch selection?.choice(for: display.identity.uuid) {
                case .movie(let asset):
                    guard downloads.contains(asset) else {
                        plan.notices.append("\(display.name) 所选的航拍尚未下载完成。")
                        continue
                    }
                    if let owner = owners[asset] {
                        plan.notices.append("\(display.name) 与 \(owner) 共用同一航拍，当前跟随 \(owner)。要独立同步，请为两屏选择不同的航拍。")
                        continue
                    }
                    slot = asset
                case .other:
                    let current = access.get(display.screen)?.standardizedFileURL
                    let stale = current.map { $0.path.hasPrefix(root.path + "/") && !FileManager.default.fileExists(atPath: $0.path) } == true
                    let reason = stale ? "仍指向失效的旧锁屏图片" : "未选用 Apple 航拍"
                    plan.notices.append("\(display.name) \(reason)，请为此屏单独选用一款航拍。")
                    continue
                case .unknown, nil:
                    plan.notices.append("无法识别 \(display.name) 的系统墙纸，请选用固定的 Apple 航拍并重试。")
                    continue
                }
            }
            if excluded {
                // Keep the last public picture on this display during private
                // playback. A newly hidden item must be withdrawn immediately.
                if let previous = installed[id], !previous.hidden, previous.slot == slot,
                   context.item(previous.id)?.isHidden == false {
                    plan.held.insert(id)
                    plan.messages[id] = "未开启“同步隐藏壁纸”，保留上次公开画面"
                } else { continue }
            } else {
                plan.targets[id] = target(display, item: item, slot: slot, context: context)
            }
            if let slot { owners[slot] = display.name }
        }
        return plan
    }

    func synchronizeAll() {
        guard let context, !terminating else { return }
        if hiddenMode != context.showsHidden() { hiddenMode = context.showsHidden() }
        guard !blocked else { return }
        let displays = context.displays()
        if workspace == nil {
            // A disabled installation may still have recovery work after a crash.
            let wasConfigured = FileManager.default.fileExists(atPath: root.path)
                || !((defaults.dictionary(forKey: SettingsKey.lastSyncedDesktopImages) ?? [:]).isEmpty)
            guard enabled || wasConfigured else { return }
            do { _ = try acquireWorkspace() }
            catch {
                aerial.flushChanges()
                blocked = true
                status = nil
                lastError = error.localizedDescription
                return
            }
        }
        if useAerial {
            // This is the only desktop-image write permitted on modern macOS.
            let issues = legacy?.restore(on: displays).failures ?? []
            recoveryNotice = issues.isEmpty ? nil : issues.joined(separator: "\n")
        }
        var plan = makePlan(displays, context: context)
        withdrawObsoleteOutputs(&plan, displays: displays, context: context)
        pending = pending.filter { id, job in
            guard let target = plan.targets[id] else { return false }
            return target.input == job.target.input && target.isQueued == job.target.isQueued
        }
        failures = failures.filter { id, issue in issue.input == plan.targets[id]?.input }
        for display in displays {
            let id = display.id
            guard let target = plan.targets[id] else { continue }
            if let issue = failures[id] {
                plan.errors.append("\(display.name) · \(issue.message)")
                if issue.waitingForWeb { plan.messages[id] = "正在等待网页加载完成" }
                if issue.quotaReached {
                    plan.messages[id] = "系统墙纸缓存已达 \(LockScreenCachePolicy.number(legacyLimit)) GiB，暂停更新"
                }
            } else if installed[id] == target.input {
                plan.messages[id] = (useAerial ? "已写入 Apple 航拍" : "已同步静态画面") + " · \(target.title)"
            } else if target.isQueued, legacyQueueIsCoolingDown(id) {
                plan.messages[id] = "静态锁屏已限频，下次轮播切换时会重新检查。"
            } else {
                if pending[id] == nil {
                    let due = max(ContinuousClock.now.advanced(by: .milliseconds(400)), nextInstall[id] ?? .now)
                    pending[id] = Request(target: target, due: due)
                }
                plan.messages[id] = (nextInstall[id] ?? .now) > .now
                    ? "已合并连续切换，等待同步“\(target.title)”…"
                    : "正在准备“\(target.title)”的锁屏画面…"
            }
        }
        let lines = displays.compactMap { display in plan.messages[display.id].map { "\(display.name) · \($0)" } }
        status = lines.isEmpty ? nil : lines.joined(separator: "\n")
        setupNotice = plan.notices.isEmpty ? nil : plan.notices.joined(separator: "\n")
        lastError = plan.errors.isEmpty ? nil : plan.errors.joined(separator: "\n")
        schedule()
    }

    private func withdrawObsoleteOutputs(_ plan: inout Plan, displays: [DisplayService.Display], context: Context) {
        var restore: Set<UUID> = unrecoveredSlots
        for (id, previous) in installed {
            if plan.held.contains(id) { continue }
            // Never wait out a throttle or an export to withdraw private media.
            if let next = plan.targets[id], previous.slot == next.input.slot,
               (!previous.hidden || next.input.hidden), context.item(previous.id)?.isHidden == previous.hidden {
                continue
            }
            if let slot = previous.slot { restore.insert(slot) }
            installed[id] = nil
        }
        for slot in restore {
            do {
                try aerial.restore(only: slot)
                unrecoveredSlots.remove(slot)
            } catch {
                unrecoveredSlots.insert(slot)
                plan.errors.append(error.localizedDescription)
                plan.targets = plan.targets.filter { $0.value.input.slot != slot }
            }
        }
        if !restore.isEmpty { aerial.flushChanges() }
        if !useAerial {
            // Keep the journal for detached displays so it can be recovered
            // before a later sync. A manual replacement always wins.
            let inactive = displays.filter { installed[$0.id] == nil }
            for display in inactive {
                guard let result = legacy?.restore(on: [display]), !result.failures.isEmpty else { continue }
                plan.errors.append(contentsOf: result.failures)
                plan.targets[display.id] = nil
            }
            pruneStills()
        }
    }

    private func legacyQueueIsCoolingDown(_ displayID: String) -> Bool {
        // 0.3.10 used one timestamp for every display.
        let shared = defaults.object(forKey: SettingsKey.lockScreenLastLegacyQueueWrite) as? Date
        guard let last = [lastLegacyQueueInstall[displayID], shared].compactMap({ $0 }).max() else { return false }
        return now().timeIntervalSince(last) < queueSpacing
    }

    /// Expensive exports run one at a time. A queue tick on one screen cannot
    /// cancel work for another or make it wait behind that screen's cooldown.
    private func schedule() {
        wake?.cancel()
        wake = nil
        if let active {
            if pending[active.target.displayID]?.id != active.id { worker?.cancel() }
            return
        }
        guard let next = pending.values.min(by: { $0.due < $1.due }) else {
            aerial.flushChanges()
            return
        }
        if next.due > .now {
            if next.due > ContinuousClock.now.advanced(by: .milliseconds(100)) { aerial.flushChanges() }
            wake = Task { [weak self] in
                do { try await ContinuousClock().sleep(until: next.due) } catch { return }
                self?.schedule()
            }
            return
        }
        active = next
        worker = Task { [weak self] in
            guard let self else { return }
            let target = next.target
            let id = target.displayID
            defer {
                self.active = nil
                self.worker = nil
                if self.pending[id]?.id == next.id { self.pending[id] = nil }
                self.synchronizeAll()
            }
            do {
                guard self.isCurrent(next), let workspace = self.workspace else { return }
                if !self.useAerial, try await self.legacyCacheAtLimit() {
                    guard self.isCurrent(next) else { return }
                    self.failures[id] = Issue(input: target.input, message: "系统墙纸缓存降到上限以下后将重试。", quotaReached: true)
                    self.cacheController?.checkAutomatically()
                    return
                }
                guard self.isCurrent(next) else { return }
                try await self.prepareAndCommit(next, workspace: workspace)
            } catch {
                guard self.isCurrent(next) else { return }
                let waiting: Bool
                if case LockScreenSyncError.webNotReady = error { waiting = true } else { waiting = false }
                // A framework error may include the private source's path.
                let reason = target.input.hidden ? "无法同步隐藏壁纸，请检查资源后重试。" : error.localizedDescription
                self.failures[id] = Issue(input: target.input, message: reason, waitingForWeb: waiting)
            }
        }
    }

    private func legacyCacheAtLimit() async throws -> Bool {
        if let cacheController, cacheController.policy.enabled {
            let plan = try await LockScreenCacheCleanup.scan(under: cacheController.home, protecting: [])
            return plan.summary.reached(legacyLimit)
        }
        return (try await measureLegacyCache().allocatedBytes ?? 0) >= legacyLimit
    }

    private func isCurrent(_ request: Request) -> Bool {
        let target = request.target
        guard !Task.isCancelled, enabled, !terminating, !blocked,
              pending[target.displayID]?.id == request.id, let context,
              context.applied()[target.displayID] == target.item.id,
              let item = context.item(target.item.id), item.availability == .available,
              item.isHidden == target.input.hidden, !item.isHidden || allowsHidden,
              let display = context.displays().first(where: { $0.id == target.displayID }) else { return false }
        return self.target(display, item: item, slot: target.input.slot, context: context).input == target.input
    }

    private func prepareAndCommit(_ request: Request, workspace: LockScreenWorkspace) async throws {
        let target = request.target
        let id = target.displayID
        let size = target.input.size
        let revision = await AerialRevision.read(target.input)
        let image: CGImage?
        switch target.item.type {
        case .image:
            image = await LockScreenMedia.read(target.input.source, size: size)
            guard image != nil else { throw LockScreenSyncError.imageUnavailable(target.title) }
        case .web:
            image = try await webFrame(for: request)
        case .video:
            image = useAerial ? nil : try await LockScreenMedia.videoFrame(target.input.source, size: size)
        case .scene:
            image = useAerial ? nil : try await LockScreenMedia.sceneFrame(target.item, size: size, fitMode: target.input.fitMode)
        }
        guard isCurrent(request) else { return }
        if let slot = target.input.slot {
            let directory = try workspace.makeWorkDirectory()
            defer {
                do { try workspace.removeWorkDirectory(directory) }
                catch { NSLog("WallpaperMac lock screen workspace cleanup: %@", error.localizedDescription) }
            }
            let output = try await prepareMovie(target.item, size, target.input.fitMode, image, directory)
            let stable = revision == (await AerialRevision.read(target.input)) ? revision : nil
            // The user can change the selected Aerial during a long render.
            guard isCurrent(request), let context,
                  makePlan(context.displays(), context: context).targets[id]?.input == target.input else { return }
            let date = stable.map { version in cacheDates.first { $0.revision == version }?.date ?? Date() }
            do { try aerial.install(output, in: slot, cacheDate: date) }
            catch {
                installed[id] = nil
                unrecoveredSlots.insert(slot)
                throw error
            }
            if let stable, let date {
                cacheDates.removeAll { $0.revision == stable }
                if cacheDates.count >= 256 { cacheDates.removeFirst() }
                cacheDates.append((stable, date))
            }
            cacheController?.wallpaperDidChange()
        } else if let image, !useAerial, let legacy {
            let data = try await LockScreenMedia.jpeg(image)
            guard isCurrent(request) else { return }
            let still = try workspace.storeStill(data)
            let result = legacy.show(still, on: target.display, requireRestorableOriginal: target.input.hidden)
            if result.written { cacheController?.wallpaperDidChange() }
            if result.written && target.isQueued {
                lastLegacyQueueInstall[id] = now()
                defaults.set(lastLegacyQueueInstall, forKey: SettingsKey.lockScreenLastQueueWrites)
            }
            if let reason = result.failure {
                failures[id] = Issue(input: target.input, message: reason)
                guard result.written else { return }
            }
        } else { return }
        installed[id] = target.input
        nextInstall[id] = .now.advanced(by: installSpacing)
    }

    private func webFrame(for request: Request) async throws -> CGImage {
        for attempt in 0..<15 {
            guard isCurrent(request) else { throw CancellationError() }
            if let raw = try await context?.snapshot(request.target.displayID),
               let image = raw.cgImage(forProposedRect: nil, context: nil, hints: nil) { return image }
            if attempt != 14 { try await Task.sleep(for: .milliseconds(300)) }
        }
        throw LockScreenSyncError.webNotReady(request.target.title)
    }

    private func pruneStills() {
        do { try workspace?.removeUnusedStills(keeping: legacy?.referencedStillPaths ?? []) }
        catch { NSLog("WallpaperMac lock screen still cleanup: %@", error.localizedDescription) }
    }

    @discardableResult
    func stopPreparingForTermination() -> Task<Void, Never>? {
        terminating = true
        cacheController?.shutdown()
        pending.removeAll()
        wake?.cancel()
        worker?.cancel()
        return worker
    }

    @discardableResult
    func restoreOriginalWallpapers() -> Int {
        stopPreparingForTermination()
        defer { context = nil }
        guard workspace != nil else { return 0 }
        do { try aerial.restore() } catch { NSLog("WallpaperMac lock screen restore: %@", error.localizedDescription) }
        aerial.flushChanges()
        let restored = legacy?.restore(on: context?.displays() ?? []).restored ?? 0
        pruneStills()
        return restored
    }
}
