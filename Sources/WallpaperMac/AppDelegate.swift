import AppKit
import WallpaperMacCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var mainWindowController: MainWindowController?
    private var settingsWindowController: SettingsWindowController?
    private var statusBarController: StatusBarController?
    private var terminationTask: Task<Void, Never>?
    private var terminationPrepared = false
    private var didPromptScenePermission = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        configureMainMenu()
        // Apply the saved app appearance before any window is created so the
        // titlebar is drawn in the theme's color scheme from the start.
        _ = ThemeStore.shared
        GlobalHotKeyService.shared.register {
            NotificationCenter.default.post(name: .wallpaperMacStatusHideHiddenWallpapers, object: nil)
        }
        UpdateInstaller.removeStaleInstallerBackupsIfUnlocked(targetAppURL: Bundle.main.bundleURL)
        WallpaperVideoCompatibilityService.removeLegacyPlaybackCache()
        statusBarController = StatusBarController(
            showMainWindow: { [weak self] in self?.showMainWindow() },
            showSettings: { [weak self] in self?.showSettingsWindow() },
            openLibrary: { [weak self] in self?.openLibrary() },
            quitApplication: { [weak self] in self?.requestApplicationTermination() }
        )
        showMainWindow()

        // A freshly installed build must acknowledge the installer before any
        // modal UI can block the launch; otherwise a stale failure alert would
        // make the installer believe the new build never became healthy.
        do {
            _ = try UpdateHealthHandshake.acknowledge(arguments: CommandLine.arguments)
        } catch {
            NSLog("WallpaperMac update health acknowledgement failed: \(error.localizedDescription)")
        }

        // Consume any failure left behind by the detached installer. Record it
        // now, but defer the modal until the launch has completed so it cannot
        // delay the health acknowledgement above.
        if let failure = UpdateInstallJournal.takeFailure() {
            // Do not automatically reinstall the same version after a
            // detached-install failure. The journal's failure is shown to the
            // user, while the next daily check may discover a different one.
            if let version = failure.version {
                UserDefaults.standard.set(version, forKey: SettingsKey.automaticUpdateBlockedVersion)
            }
            Task { @MainActor [weak self] in
                self?.presentInstallFailure(failure)
            }
        }

        // Daily checks and optional unattended installs run for the whole
        // menu-bar session, independent of the settings UI.
        UpdateService.shared.updateAutomaticPreferences()
        LockScreenWallpaperService.shared.updatePreference()

        NotificationCenter.default.addObserver(
            forName: .wallpaperMacScenePermissionNeeded,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.presentScenePermissionPrompt()
            }
        }

        // Local loopback server for web wallpapers (file:// breaks WebGL and
        // fetch). Failure
        // degrades to file:// loading everywhere via url(forItem:) == nil.
        do {
            try LocalWallpaperServer.shared.start()
        } catch {
            NSLog("WallpaperMac local wallpaper server did not start: \(error.localizedDescription)")
        }

        // Runtime-test hook: a distributed notification carries view-local
        // coordinates; re-post locally so WallpaperContentView can synthesize
        // NSEvents when the window server blocks injected clicks.
        DistributedNotificationCenter.default.addObserver(
            forName: .wallpaperMacWebNavSelfTestDistributed,
            object: nil,
            queue: .main
        ) { note in
            NotificationCenter.default.post(
                name: .wallpaperMacWebNavSelfTestClick,
                object: nil,
                userInfo: note.userInfo
            )
        }
    }

    private func configureMainMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        appMenuItem.title = "WallpaperMac"

        let appMenu = NSMenu()
        let settingsItem = NSMenuItem(
            title: "设置…",
            action: #selector(showSettingsWindowAction(_:)),
            keyEquivalent: ","
        )
        settingsItem.target = self
        settingsItem.keyEquivalentModifierMask = [.command]
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "退出 WallpaperMac",
            action: #selector(quitApplicationAction(_:)),
            keyEquivalent: "q"
        )
        quitItem.target = self
        quitItem.keyEquivalentModifierMask = [.command]
        appMenu.addItem(quitItem)

        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let fileMenuItem = NSMenuItem()
        fileMenuItem.title = "文件"
        let fileMenu = NSMenu(title: "文件")
        let importItem = NSMenuItem(
            title: "导入壁纸…",
            action: #selector(importWallpapersAction(_:)),
            keyEquivalent: "o"
        )
        importItem.target = self
        importItem.keyEquivalentModifierMask = [.command]
        fileMenu.addItem(importItem)
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        // AppKit routes standard text editing key equivalents through the
        // main menu. Without an Edit menu, ⌘C/⌘V/⌘X/⌘A never reach the
        // first responder, so every SwiftUI TextField in the app silently
        // loses clipboard and selection shortcuts.
        let editMenuItem = NSMenuItem()
        editMenuItem.title = "编辑"
        let editMenu = NSMenu(title: "编辑")
        let editCommands: [(String, String, String)] = [
            ("撤销", "undo:", "z"),
            ("重做", "redo:", "Z"),
            ("剪切", "cut:", "x"),
            ("复制", "copy:", "c"),
            ("粘贴", "paste:", "v"),
            ("全选", "selectAll:", "a")
        ]
        for (title, action, keyEquivalent) in editCommands {
            let item = NSMenuItem(
                title: title,
                action: Selector(action),
                keyEquivalent: keyEquivalent
            )
            item.keyEquivalentModifierMask = [.command]
            editMenu.addItem(item)
        }
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let findMenuItem = NSMenuItem()
        findMenuItem.title = "查找"
        let findMenu = NSMenu(title: "查找")
        let searchItem = NSMenuItem(
            title: "搜索当前工作区…",
            action: #selector(focusSearchAction(_:)),
            keyEquivalent: "f"
        )
        searchItem.target = self
        searchItem.keyEquivalentModifierMask = [.command]
        findMenu.addItem(searchItem)
        findMenuItem.submenu = findMenu
        mainMenu.addItem(findMenuItem)

        NSApp.mainMenu = mainMenu
    }

    @objc private func showSettingsWindowAction(_ sender: Any?) {
        showSettingsWindow()
    }

    @objc private func importWallpapersAction(_ sender: Any?) {
        showMainWindow()
        mainWindowController?.beginWallpaperImport()
    }

    @objc private func focusSearchAction(_ sender: Any?) {
        showMainWindow()
        mainWindowController?.focusSearch()
    }

    @objc private func quitApplicationAction(_ sender: Any?) {
        requestApplicationTermination()
    }

    func requestApplicationTermination() {
        guard terminationTask == nil else { return }
        mainWindowController?.dismissWorkshopBrowseForTermination()

        terminationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .milliseconds(100))
            for _ in 0..<40 {
                if !NSApp.windows.contains(where: { $0.attachedSheet != nil }) { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            self.endAttachedSheets()
            try? await Task.sleep(for: .milliseconds(50))
            // Finish asynchronously while AppKit is still accepting events.
            // An unresponsive filesystem cannot hold the application forever.
            let deadline = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard let self, self.terminationTask != nil else { return }
                NSLog("WallpaperMac: playback persistence timed out during shutdown")
                self.terminationTask?.cancel()
                self.finishTermination()
            }
            do {
                try await self.mainWindowController?.flushForTermination()
            } catch {
                NSLog("WallpaperMac: shutdown persistence failed: %@", error.localizedDescription)
            }
            deadline.cancel()
            if !Task.isCancelled { self.finishTermination() }
        }
    }

    private func finishTermination() {
        terminationPrepared = true
        terminationTask = nil
        NSApp.terminate(nil)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard terminationPrepared else {
            requestApplicationTermination()
            return .terminateCancel
        }
        terminationPrepared = false
        return .terminateNow
    }

    private func endAttachedSheets() {
        func endSheets(attachedTo window: NSWindow) {
            guard let sheet = window.attachedSheet else { return }
            endSheets(attachedTo: sheet)
            window.endSheet(sheet, returnCode: .cancel)
        }

        for window in NSApp.windows where window.sheetParent == nil {
            endSheets(attachedTo: window)
        }
    }

    private func presentInstallFailure(_ failure: UpdateInstallFailure) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "更新未完成"
        let targetVersion = failure.version ?? "新版本"
        var details = "更新到 \(targetVersion) 未完成：\(failure.message)\n"
        if let installedVersion = UpdateInstaller.installedVersion(at: Bundle.main.bundleURL) {
            if let failedVersion = failure.version, installedVersion == failedVersion {
                details += "当前安装的是 \(installedVersion)，但未能确认安装后的首次启动是否正常。"
            } else {
                details += "当前仍使用已安装版本 \(installedVersion)。"
            }
        } else {
            details += "当前仍使用已安装版本。"
        }
        if let logPath = failure.logPath, !logPath.isEmpty {
            details += "\n\n安装日志：\(logPath)"
        }
        alert.informativeText = details
        alert.addButton(withTitle: "好")
        if let logPath = failure.logPath, !logPath.isEmpty {
            alert.addButton(withTitle: "打开安装日志")
        }
        let response = alert.runModal()
        if response == .alertSecondButtonReturn,
           let logPath = failure.logPath,
           !logPath.isEmpty {
            NSWorkspace.shared.open(URL(fileURLWithPath: logPath))
        }
    }

    func showMainWindow() {
        if mainWindowController == nil {
            mainWindowController = MainWindowController()
        }
        mainWindowController?.showWindow(nil)
        mainWindowController?.window?.makeKeyAndOrderFront(nil)
        activateApplication()
    }

    /// Shows the main window and opens the Workshop browse sheet through the
    /// controller-owned model, avoiding any async notification race.
    func showSteamWorkshopBrowse() {
        showMainWindow()
        mainWindowController?.presentSteamWorkshopBrowse()
    }

    func showSettingsWindow(category: SettingsCategory? = nil) {
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController()
        }
        if let category {
            NotificationCenter.default.post(name: .wallpaperMacSettingsSelectCategory, object: category.rawValue)
        }
        settingsWindowController?.showWindow(nil)
        settingsWindowController?.window?.makeKeyAndOrderFront(nil)
        activateApplication()
    }

    private func presentScenePermissionPrompt() {
        guard !didPromptScenePermission, !SceneDesktopInteraction.shared.hasPermission else { return }
        didPromptScenePermission = true
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "要启用桌面空白处的点击和拖动吗？"
        alert.informativeText = "部分 X-ray 壁纸可直接跟随鼠标移动。授权辅助功能后，应用可以识别桌面空白处的点击和拖动。你也可以稍后在“设置 → 交互”中验证权限。"
        alert.addButton(withTitle: "验证并授权")
        alert.addButton(withTitle: "稍后")
        if alert.runModal() == .alertFirstButtonReturn {
            showSettingsWindow(category: .interaction)
            _ = SceneDesktopInteraction.shared.verifyPermission(promptIfNeeded: true)
        }
    }

    /// A direct-exec launched copy can start behind the previously active app.
    /// Prefer the modern cooperative activation API when it is available.
    private func activateApplication() {
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// The configured library directory (settings override or default).
    private static func libraryRootURL() -> URL {
        let defaults = UserDefaults.standard
        let defaultPath = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("WallpaperMac", isDirectory: true)
            .appendingPathComponent("Library", isDirectory: true)
            .path
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/WallpaperMac/Library", isDirectory: true)
                .path
        let path = defaults.string(forKey: SettingsKey.libraryPath) ?? defaultPath
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private func openLibrary() {
        NSWorkspace.shared.open(Self.libraryRootURL())
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Stop the loopback wallpaper server first: no new requests while the
        // app is tearing down, and existing web views are going away anyway.
        LocalWallpaperServer.shared.stop()
        // Restore the system images that were in place before lock-screen sync.
        // This is separate from disabling the preference: quitting restores,
        // while disabling only stops future writes.
        let restoredImages = LockScreenWallpaperService.shared.restoreOriginalWallpapers()
        if restoredImages > 0 {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.75))
        }
    }
}
