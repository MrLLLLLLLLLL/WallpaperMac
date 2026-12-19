import AppKit
import WallpaperMacCore

extension Notification.Name {
    /// Posted by WallpaperManager after a display starts presenting a new item
    /// and after a web page finishes its first real navigation.
    static let wallpaperMacAppliedWallpaperChanged = Notification.Name("WallpaperMacAppliedWallpaperChanged")
}

private enum LockScreenSyncError: LocalizedError {
    case noStaticImage(String)
    case snapshotUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .noStaticImage(let name): return "“\(name)”暂时没有可用于锁屏的静态图片。"
        case .snapshotUnavailable(let name): return "“\(name)”的页面尚未生成可用快照，请等待页面加载完成。"
        }
    }
}

/// Static desktop images are per display. The optional macOS 26 Aerial
/// backend has a single system-wide output and its own recovery journal.
@MainActor
final class LockScreenWallpaperService: ObservableObject {
    static let shared = LockScreenWallpaperService(
        defaults: .standard,
        support: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0],
        refreshAerial: LockScreenAerial.reloadSystemAerials
    )

    struct Context {
        let items: () -> [WallpaperItem]
        let displays: () -> [DisplayService.Display]
        let appliedWallpaperIDs: () -> [String: UUID]
        let libraryURL: () -> URL?
        let snapshot: (String) async throws -> NSImage?
        /// Optional test seams. Production leaves both nil and uses NSWorkspace.
        let desktopImageURL: ((NSScreen) -> URL?)?
        let setDesktopImageURL: ((URL, NSScreen) throws -> Void)?

        init(
            items: @escaping () -> [WallpaperItem],
            displays: @escaping () -> [DisplayService.Display],
            appliedWallpaperIDs: @escaping () -> [String: UUID],
            libraryURL: @escaping () -> URL?,
            snapshot: @escaping (String) async throws -> NSImage?,
            desktopImageURL: ((NSScreen) -> URL?)? = nil,
            setDesktopImageURL: ((URL, NSScreen) throws -> Void)? = nil
        ) {
            self.items = items
            self.displays = displays
            self.appliedWallpaperIDs = appliedWallpaperIDs
            self.libraryURL = libraryURL
            self.snapshot = snapshot
            self.desktopImageURL = desktopImageURL
            self.setDesktopImageURL = setDesktopImageURL
        }
    }

    /// Errors are kept per display: one successful screen must not hide a
    /// failure on another screen.
    @Published private(set) var errorsByDisplay: [String: String] = [:]
    var lastError: String? {
        let messages = errorsByDisplay.values.sorted()
        return messages.isEmpty ? nil : messages.joined(separator: "\n")
    }

    @Published private(set) var aerialStatus: String?
    private var context: Context?
    private let defaults: UserDefaults
    private let support: URL
    private let aerial: LockScreenAerial
    private var enabled: Bool { defaults.bool(forKey: SettingsKey.lockScreenSyncEnabled) }
    private var usesAerial: Bool {
        enabled && LockScreenAerial.supported && defaults.bool(forKey: SettingsKey.lockScreenAerialEnabled)
    }
    private var pendingTasks: [String: Task<Void, Never>] = [:]
    private var appliedStills: [String: UUID] = [:]
    private var aerialConflict = false
    private var originalDesktopImages: [String: String]
    private var originalOptions: [String: [String: NSNumber]]
    private var lastSyncedDesktopImages: [String: String]
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    init(defaults: UserDefaults, support: URL, refreshAerial: @escaping () -> Void) {
        self.defaults = defaults
        self.support = support
        aerial = LockScreenAerial(support: support, refresh: refreshAerial)
        originalDesktopImages = defaults.dictionary(forKey: SettingsKey.originalDesktopImages) as? [String: String] ?? [:]
        originalOptions = defaults.dictionary(forKey: SettingsKey.originalDesktopOptions) as? [String: [String: NSNumber]] ?? [:]
        lastSyncedDesktopImages = defaults.dictionary(forKey: SettingsKey.lastSyncedDesktopImages) as? [String: String] ?? [:]
        let center = NotificationCenter.default
        observers.append((center, center.addObserver(
            forName: .wallpaperMacAppliedWallpaperChanged, object: nil, queue: .main
        ) { [weak self] note in
            guard let displayID = note.userInfo?["displayID"] as? String,
                  let itemID = note.userInfo?["itemID"] as? UUID else { return }
            Task { @MainActor [weak self] in
                guard let self, self.context?.appliedWallpaperIDs()[displayID] == itemID else { return }
                self.synchronizeAll(changedDisplay: displayID)
            }
        }))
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
        updatePreference()
    }

    func updatePreference() {
        cancelPending()
        errorsByDisplay.removeAll()
        aerialConflict = false
        restoreAerial()
        if usesAerial { _ = restoreStaticImages() }
        synchronizeAll()
    }

    private func cancelPending() {
        pendingTasks.values.forEach { $0.cancel() }
        pendingTasks.removeAll()
    }

    private func restoreAerial() {
        aerialStatus = nil
        do {
            try aerial.restore()
        } catch {
            aerialConflict = true
            errorsByDisplay["aerial"] = error.localizedDescription
        }
    }

    private func pixelSize(_ display: DisplayService.Display) -> CGSize {
        let screen = display.screen
        return CGSize(width: screen.frame.width * screen.backingScaleFactor,
                      height: screen.frame.height * screen.backingScaleFactor)
    }

    private func aerialTarget() -> (DisplayService.Display, WallpaperItem)? {
        guard let context else { return nil }
        // DisplayService retains NSScreen.screens order (menu-bar display first).
        let applied = context.appliedWallpaperIDs()
        let items = context.items()
        for display in context.displays() {
            if let id = applied[display.id], let item = items.first(where: { $0.id == id }) {
                return (display, item)
            }
        }
        return nil
    }

    func synchronizeAll(changedDisplay: String? = nil) {
        guard let context else { return }
        guard enabled else {
            if !lastSyncedDesktopImages.isEmpty { _ = restoreStaticImages() }
            return
        }
        if usesAerial {
            guard !aerialConflict else { return }
            guard let (display, item) = aerialTarget() else {
                restoreAerial()
                return
            }
            aerial.schedule(item: item, displayID: display.id, size: pixelSize(display),
                            force: changedDisplay == display.id, still: { [weak self] in
                guard let self else { throw CancellationError() }
                if item.lockScreenOverrideURL != nil || item.type == .image || item.type == .web {
                    return try await self.stillImage(for: item, display: display)
                }
                return nil
            }, isCurrent: { [weak self] in
                guard let self, self.usesAerial, let (target, current) = self.aerialTarget() else { return false }
                return target.id == display.id && current.id == item.id
            }, report: { [weak self] status, error in
                self?.aerialStatus = status
                self?.errorsByDisplay["aerial"] = error?.localizedDescription
                if error as? AerialSlotStore.Failure == .changed { self?.aerialConflict = true }
            })
            return
        }
        let applied = context.appliedWallpaperIDs()
        let items = context.items()
        let displays = context.displays()
        let active = Set(displays.map(\.id)).intersection(applied.keys)
        for id in Set(pendingTasks.keys).subtracting(active) {
            pendingTasks.removeValue(forKey: id)?.cancel()
        }
        _ = restoreStaticImages(excluding: active)
        for display in displays where changedDisplay == nil || display.id == changedDisplay {
            guard let id = applied[display.id], let item = items.first(where: { $0.id == id }) else { continue }
            let key = display.id
            if changedDisplay == nil, appliedStills[key] == item.id,
               let last = lastSyncedDesktopImages[key], currentURL(display.screen)?.path == last {
                continue
            }
            pendingTasks[key]?.cancel()
            pendingTasks[key] = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                guard let self else { return }
                await self.applyStill(item, to: display)
                if !Task.isCancelled { self.pendingTasks[key] = nil }
            }
        }
    }

    private func currentURL(_ screen: NSScreen) -> URL? {
        if let read = context?.desktopImageURL { return read(screen) }
        return NSWorkspace.shared.desktopImageURL(for: screen)
    }

    private func setImage(_ url: URL, for display: DisplayService.Display, restoring: Bool = false) throws {
        if let write = context?.setDesktopImageURL {
            try write(url, display.screen)
            return
        }
        let saved = restoring ? originalOptions[display.id] : nil
        let options: [NSWorkspace.DesktopImageOptionKey: Any] = [
            .imageScaling: saved?["scaling"] ?? NSNumber(value: NSImageScaling.scaleProportionallyUpOrDown.rawValue),
            .allowClipping: saved?["clipping"] ?? NSNumber(value: true)
        ]
        try NSWorkspace.shared.setDesktopImageURL(url, for: display.screen, options: options)
    }

    private func applyStill(_ item: WallpaperItem, to display: DisplayService.Display) async {
        let id = display.id
        func current() -> Bool {
            !Task.isCancelled && enabled && !usesAerial && context?.appliedWallpaperIDs()[id] == item.id
                && context?.displays().contains(where: { $0.id == id }) == true
        }
        guard current() else { return }
        do {
            let url: URL
            if item.lockScreenOverrideURL == nil, item.type == .image || item.type == .scene,
               let existing = LockScreenResourceResolver.existingImageURL(for: item) {
                url = existing
            } else {
                let image = try await stillImage(for: item, display: display)
                guard current() else { return }
                url = snapshotDirectory(for: display).appendingPathComponent("still-\(UUID()).png")
                try await LockScreenMedia.write(image, to: url)
            }
            guard current() else { removeGeneratedStill(url, for: display); return }
            let previous = currentURL(display.screen)
            guard previous?.standardizedFileURL != url.standardizedFileURL else {
                errorsByDisplay[id] = nil
                return
            }
            // Capture immediately before the first write. Ownership is checked again
            // on restore, so a later manual change in System Settings always wins.
            if let previous, previous.path != lastSyncedDesktopImages[id] {
                originalDesktopImages[id] = previous.path
                let options = NSWorkspace.shared.desktopImageOptions(for: display.screen) ?? [:]
                originalOptions[id] = [
                    "scaling": options[.imageScaling] as? NSNumber,
                    "clipping": options[.allowClipping] as? NSNumber
                ].compactMapValues { $0 }
            }
            let old = lastSyncedDesktopImages[id]
            lastSyncedDesktopImages[id] = url.path
            persistDesktopImageHistory()
            do { try setImage(url, for: display) } catch {
                lastSyncedDesktopImages[id] = old
                persistDesktopImageHistory()
                removeGeneratedStill(url, for: display)
                throw error
            }
            appliedStills[id] = item.id
            if let old, old != originalDesktopImages[id] {
                removeGeneratedStill(URL(fileURLWithPath: old), for: display)
            }
            errorsByDisplay[id] = nil
        } catch {
            if current() { errorsByDisplay[id] = "\(display.name)：\(error.localizedDescription)" }
        }
    }

    private func stillImage(for item: WallpaperItem, display: DisplayService.Display) async throws -> CGImage {
        if let override = item.lockScreenOverrideURL {
            guard let image = await LockScreenMedia.read(override) else { throw LockScreenSyncError.noStaticImage(item.name) }
            return image
        }
        if item.type == .web {
            guard let image = try await context?.snapshot(display.id),
                  let frame = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                throw LockScreenSyncError.snapshotUnavailable(item.name)
            }
            return frame
        }
        if item.type == .video,
           let frame = try? await LockScreenMedia.videoFrame(item.playbackURL ?? item.sourceURL, size: pixelSize(display)) {
            return frame
        }
        var source = LockScreenResourceResolver.existingImageURL(for: item)
        if source == nil, let library = context?.libraryURL(),
           let enriched = await WallpaperResourceMetadataService.enrich(item: item, libraryURL: library) {
            source = LockScreenResourceResolver.existingImageURL(for: enriched)
        }
        guard let source, let image = await LockScreenMedia.read(source) else {
            throw LockScreenSyncError.noStaticImage(item.name)
        }
        return image
    }

    private func persistDesktopImageHistory() {
        defaults.set(originalDesktopImages, forKey: SettingsKey.originalDesktopImages)
        defaults.set(originalOptions, forKey: SettingsKey.originalDesktopOptions)
        defaults.set(lastSyncedDesktopImages, forKey: SettingsKey.lastSyncedDesktopImages)
    }

    @discardableResult
    func restoreOriginalWallpapers() -> Int {
        cancelPending()
        restoreAerial()
        let count = restoreStaticImages()
        context = nil // Do not reschedule from AppKit notifications during termination.
        return count
    }

    private func restoreStaticImages(excluding active: Set<String> = []) -> Int {
        guard !lastSyncedDesktopImages.isEmpty, let context else { return 0 }
        var restored = 0
        for display in context.displays() where !active.contains(display.id) {
            let id = display.id
            guard let synced = lastSyncedDesktopImages[id], let current = currentURL(display.screen) else { continue }
            if current.standardizedFileURL == URL(fileURLWithPath: synced).standardizedFileURL {
                guard let path = originalDesktopImages[id], FileManager.default.fileExists(atPath: path) else {
                    errorsByDisplay[id] = "\(display.name)：未找到原桌面图片，已保留恢复记录。"
                    continue
                }
                do {
                    try setImage(URL(fileURLWithPath: path), for: display, restoring: true)
                    restored += 1
                } catch {
                    errorsByDisplay[id] = "\(display.name)：\(error.localizedDescription)"
                    continue
                }
            }
            removeGeneratedStill(URL(fileURLWithPath: synced), for: display)
            appliedStills[id] = nil
            lastSyncedDesktopImages[id] = nil
            originalDesktopImages[id] = nil
            originalOptions[id] = nil
            errorsByDisplay[id] = nil
        }
        persistDesktopImageHistory()
        return restored
    }

    private func snapshotDirectory(for display: DisplayService.Display) -> URL {
        let safeID = display.id.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
        return support.appendingPathComponent("WallpaperMac/LockScreen/\(safeID)", isDirectory: true)
    }

    private func removeGeneratedStill(_ url: URL, for display: DisplayService.Display) {
        guard url.deletingLastPathComponent().standardizedFileURL == snapshotDirectory(for: display).standardizedFileURL,
              url.pathExtension == "png", url.lastPathComponent.hasPrefix("still-"),
              UUID(uuidString: String(url.deletingPathExtension().lastPathComponent.dropFirst(6))) != nil else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
