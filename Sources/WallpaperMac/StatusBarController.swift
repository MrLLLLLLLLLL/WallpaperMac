import AppKit
import Combine
import WallpaperMacCore

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private var isPlaybackPaused = false
    private let togglePlaybackItem = NSMenuItem()
    private let toggleMuteItem = NSMenuItem()
    private let updateItem = NSMenuItem()
    private let hideHiddenItem = NSMenuItem()
    private var hotKeyObservation: AnyCancellable?
    private var updatePhaseObservation: AnyCancellable?
    private let showMainWindow: () -> Void
    private let showSettings: () -> Void
    private let showUpdates: () -> Void
    private let openLibrary: () -> Void
    private let quitApplication: () -> Void

    private let updateDot = NSView()

    init(
        showMainWindow: @escaping () -> Void,
        showSettings: @escaping () -> Void,
        showUpdates: @escaping () -> Void,
        openLibrary: @escaping () -> Void,
        quitApplication: @escaping () -> Void
    ) {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.showMainWindow = showMainWindow
        self.showSettings = showSettings
        self.showUpdates = showUpdates
        self.openLibrary = openLibrary
        self.quitApplication = quitApplication
        super.init()
        configureStatusItem()
        configureMenu()
        observeUpdateState()
    }

    private func configureStatusItem() {
        statusItem.length = NSStatusItem.variableLength
        statusItem.isVisible = true

        guard let button = statusItem.button else { return }
        if let logo = AppArtwork.logo.copy() as? NSImage {
            logo.size = NSSize(width: 20, height: 20)
            logo.isTemplate = false
            button.image = logo
            button.imagePosition = .imageLeading
        }
        button.title = "WM"
        button.imageScaling = .scaleProportionallyDown
        button.toolTip = "WallpaperMac"
        button.setAccessibilityLabel("WallpaperMac")
        // The update indicator is independent of the original artwork.
        updateDot.isHidden = true
        updateDot.wantsLayer = true
        updateDot.layer?.backgroundColor = NSColor.systemRed.cgColor
        updateDot.layer?.cornerRadius = 2.5
        updateDot.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(updateDot)
        NSLayoutConstraint.activate([
            updateDot.widthAnchor.constraint(equalToConstant: 5),
            updateDot.heightAnchor.constraint(equalToConstant: 5),
            updateDot.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -1),
            updateDot.topAnchor.constraint(equalTo: button.topAnchor, constant: 2)
        ])
    }

    private func configureMenu() {
        let showItem = NSMenuItem(title: "打开 WallpaperMac", action: #selector(showMainWindowAction), keyEquivalent: "")
        showItem.target = self
        menu.addItem(showItem)

        // Hidden until a check finds a newer release. Lives in the menu so a
        // background check never steals focus or opens a dialog.
        updateItem.title = "发现新版本"
        updateItem.action = #selector(showUpdateSettingsAction)
        updateItem.target = self
        updateItem.isHidden = true
        menu.addItem(updateItem)
        menu.addItem(.separator())

        togglePlaybackItem.title = "暂停动态壁纸"
        togglePlaybackItem.action = #selector(togglePlaybackAction)
        togglePlaybackItem.target = self
        menu.addItem(togglePlaybackItem)

        toggleMuteItem.title = "静音视频与网页"
        toggleMuteItem.action = #selector(toggleMuteAction)
        toggleMuteItem.target = self
        menu.addItem(toggleMuteItem)

        configureHideHiddenItem()

        menu.addItem(.separator())
        let libraryItem = NSMenuItem(title: "打开壁纸库", action: #selector(openLibraryAction), keyEquivalent: "")
        libraryItem.target = self
        menu.addItem(libraryItem)

        let settingsItem = NSMenuItem(title: "打开设置…", action: #selector(showSettingsAction), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "退出 WallpaperMac", action: #selector(quitApplicationAction), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        menu.delegate = self
        statusItem.menu = menu

        NotificationCenter.default.addObserver(
            forName: .wallpaperMacPlaybackStateChanged,
            object: nil,
            queue: .main
        ) { [weak self] note in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let playing = (note.userInfo?["isPlaying"] as? Bool) ?? true
                self.isPlaybackPaused = !playing
                self.refreshPlaybackMenuTitle()
            }
        }
    }

    private func configureHideHiddenItem() {
        hideHiddenItem.title = "关闭隐藏壁纸"
        hideHiddenItem.action = #selector(hideHiddenWallpapersAction)
        hideHiddenItem.target = self
        menu.addItem(hideHiddenItem)
        let service = GlobalHotKeyService.shared
        hotKeyObservation = service.$currentShortcut
            .combineLatest(service.$isHotKeyRegistered, service.$lastRegistrationResult)
            .sink { [weak self] shortcut, isRegistered, result in
                Task { @MainActor [weak self] in
                    self?.applyHotKey(shortcut, isRegistered: isRegistered, result: result)
                }
            }
    }

    private func applyHotKey(
        _ shortcut: HotKeyShortcut,
        isRegistered: Bool,
        result: HotKeyRegistrationResult?
    ) {
        hideHiddenItem.keyEquivalent = isRegistered ? shortcut.menuKeyEquivalent : ""
        var modifiers: NSEvent.ModifierFlags = []
        if shortcut.modifiers & HotKeyShortcut.commandModifier != 0 { modifiers.insert(.command) }
        if shortcut.modifiers & HotKeyShortcut.shiftModifier != 0 { modifiers.insert(.shift) }
        if shortcut.modifiers & HotKeyShortcut.optionModifier != 0 { modifiers.insert(.option) }
        if shortcut.modifiers & HotKeyShortcut.controlModifier != 0 { modifiers.insert(.control) }
        hideHiddenItem.keyEquivalentModifierMask = isRegistered ? modifiers : []
        if isRegistered {
            hideHiddenItem.toolTip = "关闭隐藏壁纸（\(shortcut.displayString)）"
        } else {
            hideHiddenItem.toolTip = result?.message ?? "全局快捷键当前不可用"
        }
    }

    private func observeUpdateState() {
        updatePhaseObservation = UpdateService.shared.$phase
            .sink { [weak self] phase in
                Task { @MainActor [weak self] in
                    self?.applyUpdatePhase(phase)
                }
            }
    }

    private func applyUpdatePhase(_ phase: UpdateService.Phase) {
        switch phase {
        case .available(let update):
            updateItem.title = "发现新版本 \(update.version)…"
            updateItem.isHidden = false
            showUpdateBadge(version: update.version)
        case .downloading(let update, _):
            updateItem.title = "正在下载更新 \(update.version)…"
            updateItem.isHidden = false
            showUpdateBadge(version: update.version)
        case .installing(let update):
            updateItem.title = "正在安装更新 \(update.version)…"
            updateItem.isHidden = false
            showUpdateBadge(version: update.version)
        case .failed:
            updateItem.title = "更新失败，查看详情…"
            updateItem.isHidden = false
            updateDot.isHidden = false
            statusItem.button?.toolTip = "WallpaperMac 更新失败"
            statusItem.button?.setAccessibilityLabel("WallpaperMac，更新失败")
        case .idle, .upToDate:
            updateItem.isHidden = true
            clearUpdateBadge()
        }
    }

    private func showUpdateBadge(version: String) {
        updateDot.isHidden = false
        statusItem.button?.toolTip = "WallpaperMac：发现新版本 \(version)"
        statusItem.button?.setAccessibilityLabel("WallpaperMac，发现新版本 \(version)")
    }

    private func clearUpdateBadge() {
        updateDot.isHidden = true
        statusItem.button?.toolTip = "WallpaperMac"
        statusItem.button?.setAccessibilityLabel("WallpaperMac")
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshPlaybackMenuTitle()
    }

    private func refreshPlaybackMenuTitle() {
        togglePlaybackItem.title = isPlaybackPaused ? "恢复动态壁纸" : "暂停动态壁纸"
    }

    @objc private func showMainWindowAction() {
        showMainWindow()
    }

    @objc private func showUpdateSettingsAction() {
        showUpdates()
    }

    @objc private func togglePlaybackAction() {
        NotificationCenter.default.post(name: .wallpaperMacStatusTogglePlayback, object: nil)
    }

    @objc private func toggleMuteAction() {
        NotificationCenter.default.post(name: .wallpaperMacStatusToggleMute, object: nil)
    }

    @objc private func hideHiddenWallpapersAction() {
        NotificationCenter.default.post(name: .wallpaperMacStatusHideHiddenWallpapers, object: nil)
    }

    @objc private func openLibraryAction() {
        openLibrary()
    }

    @objc private func showSettingsAction() {
        showSettings()
    }

    @objc private func quitApplicationAction() {
        quitApplication()
    }
}

extension Notification.Name {
    static let wallpaperMacStatusTogglePlayback = Notification.Name("WallpaperMacStatusTogglePlayback")
    static let wallpaperMacStatusToggleMute = Notification.Name("WallpaperMacStatusToggleMute")
    static let wallpaperMacStatusHideHiddenWallpapers = Notification.Name("WallpaperMacStatusHideHiddenWallpapers")
    static let wallpaperMacPlaybackStateChanged = Notification.Name("WallpaperMacPlaybackStateChanged")
}
