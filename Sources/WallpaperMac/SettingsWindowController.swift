import AppKit
import Combine
import SwiftUI
import WallpaperMacCore

private final class SettingsNavigation: ObservableObject {
    @Published var category: SettingsCategory = .general
    @Published var updateRequest = 0
}

@MainActor
final class SettingsWindowController: NSWindowController {
    private var themeCancellable: AnyCancellable?
    private let navigation = SettingsNavigation()

    init(updateService: UpdateService) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 700),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "WallpaperMac 设置"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isRestorable = false
        window.center()
        let initialTheme = ThemeStore.shared.activeTheme
        window.appearance = NSAppearance(named: initialTheme.colorScheme == .light ? .aqua : .darkAqua)
        window.contentView = NSHostingView(rootView: SettingsView(updateService: updateService, navigation: navigation))
        super.init(window: window)
        applyThemeAppearance(ThemeStore.shared.activeTheme)
        themeCancellable = ThemeStore.shared.$activeTheme
            .receive(on: RunLoop.main)
            .sink { [weak self] theme in
                self?.applyThemeAppearance(theme)
            }
    }

    func showUpdates() {
        navigation.category = .startup
        navigation.updateRequest += 1
    }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        applyThemeAppearance(ThemeStore.shared.activeTheme)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.applyThemeAppearance(ThemeStore.shared.activeTheme)
        }
    }

    private func applyThemeAppearance(_ theme: AppThemeDefinition) {
        window?.appearance = NSAppearance(named: theme.colorScheme == .light ? .aqua : .darkAqua)
        window?.backgroundColor = NSColor(theme.palette.canvas)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private struct SettingsView: View {
    static var defaultLibraryURL: URL {
        let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return applicationSupport
            .appendingPathComponent("WallpaperMac", isDirectory: true)
            .appendingPathComponent("Library", isDirectory: true)
    }

    @AppStorage(SettingsKey.libraryPath) private var libraryPath = SettingsView.defaultLibraryURL.path
    @AppStorage(SettingsKey.storageMode) private var storageMode = StorageMode.managedCopy.rawValue
    @AppStorage(SettingsKey.muted) private var muted = true
    @AppStorage(SettingsKey.loops) private var loops = true
    @AppStorage(SettingsKey.pauseOnBattery) private var pauseOnBattery = false
    @AppStorage(SettingsKey.pauseInFullScreen) private var pauseInFullScreen = false
    @AppStorage(SettingsKey.fitMode) private var fitMode = WallpaperFitMode.fill.rawValue
    @AppStorage(SettingsKey.launchAtLogin) private var launchAtLogin = false
    @AppStorage(SettingsKey.autoCheckUpdates) private var autoCheckUpdates = true
    @AppStorage(SettingsKey.autoInstallUpdates) private var autoInstallUpdates = false
    @State private var confirmLockScreenSync = false
    @State private var confirmHiddenSync = false
    @AppStorage(SettingsKey.lockScreenIncludeHidden) private var lockScreenIncludeHidden = false
    @AppStorage(SettingsKey.lockScreenSyncEnabled(useAerial: LockScreenAerial.supported))
    private var lockScreenSyncEnabled = false
    @AppStorage(SettingsKey.workshopBrowseLanguage)
    private var workshopBrowseLanguage = WorkshopBrowseLanguage.system.rawValue
    @AppStorage(SettingsKey.workshopDownloadRetryLimit)
    private var workshopDownloadRetryLimit = WorkshopDownloadRetryPolicy.defaultRetryLimit
    @AppStorage(WorkshopPreviewCache.limitMegabytesDefaultsKey)
    private var workshopPreviewCacheLimitMB = WorkshopPreviewCache.defaultLimitMegabytes
    @ObservedObject private var lockScreenService = LockScreenWallpaperService.shared
    @State private var launchAtLoginError: String?
    @State private var isSyncingLoginToggle = false
    @ObservedObject var updateService: UpdateService
    @ObservedObject var navigation: SettingsNavigation
    @ObservedObject private var themeStore = ThemeStore.shared
    private var category: SettingsCategory { navigation.category }
    @State private var hideHiddenHotKey = HotKeyShortcut.defaultHideHidden
    @State private var hotKeyMessage: String?
    @State private var isRecordingHotKey = false
    @State private var steamLoggedIn = false
    @State private var steamUsername: String = UserDefaults.standard.string(forKey: SteamSessionStore.usernameDefaultsKey) ?? ""
    @State private var steamLoginError: String?
    @State private var isSteamLoginPresented = false
    @State private var workshopPreviewCacheSnapshot = WorkshopPreviewCache.Snapshot(
        usedBytes: 0,
        itemCount: 0,
        maximumBytes: Int64(WorkshopPreviewCache.defaultLimitMegabytes) * 1_048_576
    )
    @State private var isClearingWorkshopPreviewCache = false
    @State private var workshopPreviewCacheError: String?
    private let steamLoginService = SteamLoginService()

    private var applicationVersionInfo: ApplicationVersionInfo {
        ApplicationVersionInfo(
            infoDictionary: Bundle.main.infoDictionary ?? [:],
            fallbackVersion: ApplicationVersionInfo.developmentFallbackVersion
        )
    }

    var body: some View {
        HStack(spacing: 0) {
            settingsSidebar
                .frame(width: 180)
            ThemeVerticalHairline()
            VStack(spacing: 0) {
                updateBanner
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        contentHeader
                        content
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .id(navigation.updateRequest)
            }
        }
        .id(themeStore.activeTheme.id)
        .frame(minWidth: 720, minHeight: 560)
        .background(AppTheme.Palette.canvas)
        .tint(AppTheme.Palette.accent)
        .preferredColorScheme(themeStore.activeTheme.colorScheme)
        .onAppear {
            // Reflect external login-item changes without re-applying them.
            isSyncingLoginToggle = true
            launchAtLogin = LoginItemService.isEnabled
            isSyncingLoginToggle = false
            hideHiddenHotKey = GlobalHotKeyService.shared.selectedShortcut
            hotKeyMessage = GlobalHotKeyService.shared.lastRegistrationResult?.message
            Task {
                await WorkshopPreviewCache.shared.setMaximumBytes(
                    Int64(workshopPreviewCacheLimitMB) * 1_048_576
                )
                workshopPreviewCacheSnapshot = await WorkshopPreviewCache.shared.snapshot()
            }
        }
        .onChange(of: libraryPath) { _ in notifySettingsChanged() }
        .onChange(of: storageMode) { _ in notifySettingsChanged() }
        .onChange(of: muted) { _ in notifySettingsChanged() }
        .onChange(of: loops) { _ in notifySettingsChanged() }
        .onChange(of: pauseOnBattery) { _ in notifySettingsChanged() }
        .onChange(of: pauseInFullScreen) { _ in notifySettingsChanged() }
        .onChange(of: fitMode) { _ in notifySettingsChanged() }
        .onChange(of: autoCheckUpdates) { enabled in
            if !enabled { autoInstallUpdates = false }
            updateService.updateAutomaticPreferences()
        }
        .onChange(of: autoInstallUpdates) { enabled in
            // Auto-install includes automatic checks; enabling it never leaves
            // a contradictory "install automatically but never check" state.
            if enabled { autoCheckUpdates = true }
            updateService.updateAutomaticPreferences()
        }
        .onChange(of: lockScreenSyncEnabled) { _ in
            lockScreenService.updatePreference()
        }
        .onChange(of: lockScreenIncludeHidden) { _ in
            lockScreenService.updatePreference()
        }
        .onChange(of: workshopPreviewCacheLimitMB) { megabytes in
            Task {
                await WorkshopPreviewCache.shared.setMaximumBytes(Int64(megabytes) * 1_048_576)
                workshopPreviewCacheSnapshot = await WorkshopPreviewCache.shared.snapshot()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: WorkshopPreviewCache.didChangeNotification)) { _ in
            Task { @MainActor in
                workshopPreviewCacheSnapshot = await WorkshopPreviewCache.shared.snapshot()
            }
        }
        .onChange(of: isRecordingHotKey) { recording in
            GlobalHotKeyService.shared.isRecordingHotKey = recording
        }
        .onChange(of: category) { _ in
            isRecordingHotKey = false
        }
        .onDisappear {
            isRecordingHotKey = false
            GlobalHotKeyService.shared.isRecordingHotKey = false
        }
        .onChange(of: launchAtLogin) { enabled in
            guard !isSyncingLoginToggle else { return }
            updateLaunchAtLogin(enabled)
        }
    }

    private var settingsSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("设置")
                    .font(AppTheme.Typography.display(18))
                    .foregroundStyle(AppTheme.Palette.text)
                Spacer()
            }
            .padding(.horizontal, 16)
            .frame(height: 72)

            ThemeHairline()

            VStack(spacing: 2) {
                ForEach(SettingsCategory.allCases) { item in
                    SettingsCategoryRow(category: item, isSelected: category == item) {
                        navigation.category = item
                    }
                }
            }
            .padding(8)

            Spacer()

            Text("WallpaperMac \(applicationVersionInfo.version)")
                .font(AppTheme.Typography.mono(9))
                .foregroundStyle(AppTheme.Palette.textTertiary)
                .padding(16)
        }
        .background(AppTheme.Palette.sidebar)
    }

    private var contentHeader: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(category.title)
                .font(AppTheme.Typography.display(24))
                .foregroundStyle(AppTheme.Palette.text)
            Text(category.subtitle)
                .font(AppTheme.Typography.caption)
                .foregroundStyle(AppTheme.Palette.textSecondary)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch category {
        case .general:
            settingsSection("壁纸库") {
                VStack(alignment: .leading, spacing: 8) {
                    Text(libraryPath)
                        .font(AppTheme.Typography.mono(9))
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    HStack(spacing: 8) {
                        Button("选择壁纸库…") { chooseExistingLibrary() }
                            .buttonStyle(QuietButtonStyle(compact: true))
                        Button("迁移壁纸库…") { chooseLibraryFolder() }
                            .buttonStyle(AccentActionButtonStyle(compact: true))
                        Button("打开") {
                            NSWorkspace.shared.open(URL(fileURLWithPath: libraryPath))
                        }
                        .buttonStyle(QuietButtonStyle(compact: true))
                    }
                }
                ThemeHairline()
                settingsPickerRow(
                    "默认导入方式",
                    description: "复制到应用库会保留独立副本；引用原文件只保存位置。"
                ) {
                    Picker("默认导入方式", selection: $storageMode) {
                        Text("复制到应用库").tag(StorageMode.managedCopy.rawValue)
                        Text("引用原文件").tag(StorageMode.externalReference.rawValue)
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }
            }

            settingsSection("显示器") {
                HStack(spacing: 10) {
                    Image(systemName: "display.2")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(AppTheme.Palette.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("每块显示器独立应用壁纸")
                            .font(AppTheme.Typography.body)
                            .foregroundStyle(AppTheme.Palette.text)
                        Text("在主窗口的显示器工作区分配壁纸与队列，断开的显示器会保留原记录。")
                            .font(AppTheme.Typography.micro)
                            .foregroundStyle(AppTheme.Palette.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Button("打开显示器总览") {
                        (NSApp.delegate as? AppDelegate)?.showMainWindow()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            NotificationCenter.default.post(name: .wallpaperMacShowDisplaysOverview, object: nil)
                        }
                    }
                    .buttonStyle(QuietButtonStyle(compact: true))
                }
            }

        case .appearance:
            settingsSection("主题") {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 240), spacing: 12)],
                    spacing: 12
                ) {
                    ForEach(AppThemeDefinition.all) { theme in
                        ThemePreviewCard(
                            theme: theme,
                            isSelected: themeStore.activeTheme.id == theme.id
                        ) {
                            themeStore.select(theme)
                        }
                    }
                }
                Text("主题会立即应用并保存在本机；浅色主题会同时切换窗口和系统控件外观。")
                    .font(AppTheme.Typography.micro)
                    .foregroundStyle(AppTheme.Palette.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

        case .playback:
            settingsSection("默认播放") {
                settingsToggle("视频和网页默认静音", description: "避免动态壁纸意外播放声音。", binding: $muted)
                ThemeHairline()
                settingsToggle("循环播放", description: "动态壁纸播放结束后从头开始。", binding: $loops)
                ThemeHairline()
                settingsPickerRow("全局适配方式", description: fitModeDescription) {
                    Picker("全局适配方式", selection: $fitMode) {
                        ForEach(WallpaperFitMode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode.rawValue)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }
            }

            settingsSection("节能与全屏") {
                settingsToggle("使用电池时暂停动态壁纸", description: "接入电源后恢复播放。", binding: $pauseOnBattery)
                ThemeHairline()
                settingsToggle("全屏应用时暂停动态壁纸", description: "只暂停全屏窗口所在的显示器。", binding: $pauseInFullScreen)
            }

        case .interaction:
            settingsSection("场景壁纸") {
                SceneInteractionPermissionView()
                if #available(macOS 14.2, *) {
                    ThemeHairline()
                    SceneAudioPermissionView()
                }
            }

            settingsSection("锁屏壁纸") {
                settingsToggle(
                    "同步当前壁纸到锁屏",
                    description: LockScreenAerial.supported
                        ? "要独立同步，请在系统“墙纸”中关闭“在所有空间中显示”，为每块屏幕选用不同的 Apple 航拍，并开启“显示为屏幕保护程序”。"
                        : "各屏幕使用自己的静态画面。每块屏幕的轮播每 6 小时最多同步一次，系统图片缓存达到 1 GiB 时暂停更新。开启自动清理后改用下方设置的总上限。",
                    binding: Binding(get: { lockScreenSyncEnabled }, set: { enabled in
                        if enabled {
                            confirmLockScreenSync = true
                        } else {
                            lockScreenSyncEnabled = false
                            lockScreenIncludeHidden = false
                        }
                    })
                )
                .confirmationDialog("开启锁屏同步？", isPresented: $confirmLockScreenSync, titleVisibility: .visible) {
                    Button("开启同步") { lockScreenSyncEnabled = true }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text(LockScreenAerial.supported
                         ? "将备份并临时替换各显示器选用的 Apple 航拍视频。共用航拍的屏幕会显示同一画面，桌面和屏幕保护程序也可能显示同步内容。关闭同步或正常退出时尝试恢复。网页快照可能包含私人内容。"
                         : "将把各显示器当前壁纸的静态画面设置为对应的系统桌面图片。关闭同步或正常退出时尝试恢复。网页快照可能包含私人内容。")
                }
                if lockScreenSyncEnabled {
                    settingsToggle(
                        "同步隐藏壁纸",
                        description: lockScreenService.hiddenMode
                            ? "仅在隐藏模式已解锁时生效。关闭后撤回隐藏画面，未开启时尽量保留上次公开画面。"
                            : "请先在壁纸库解锁隐藏模式。退出隐藏模式时会撤回已同步的隐藏画面。",
                        binding: Binding(get: { lockScreenIncludeHidden }, set: { enabled in
                            if enabled { confirmHiddenSync = true } else { lockScreenIncludeHidden = false }
                        })
                    )
                    .disabled(!lockScreenService.hiddenMode && !lockScreenIncludeHidden)
                    .confirmationDialog("允许隐藏壁纸出现在锁屏上？", isPresented: $confirmHiddenSync, titleVisibility: .visible) {
                        Button("允许同步隐藏壁纸") {
                            if lockScreenService.hiddenMode { lockScreenIncludeHidden = true }
                        }
                        Button("取消", role: .cancel) {}
                    } message: {
                        Text("以后每次解锁隐藏模式，隐藏壁纸都可能显示在锁屏、系统桌面、屏幕保护程序或共用同一航拍的其他屏幕上。任何人无需密码即可看到，系统也可能保留缓存。")
                    }
                }
                if let status = lockScreenService.status {
                    Text(status)
                        .font(AppTheme.Typography.micro)
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let notice = lockScreenService.setupNotice {
                    Text(notice)
                        .font(AppTheme.Typography.micro)
                        .foregroundStyle(AppTheme.Palette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let notice = lockScreenService.recoveryNotice {
                    Text("\(notice)\n请在系统“墙纸”中为这些屏幕重新选图，再点“重试”。如需同步锁屏，请选用 Apple 航拍。")
                        .font(AppTheme.Typography.micro)
                        .foregroundStyle(AppTheme.Palette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let error = lockScreenService.lastError {
                    Text(error)
                        .font(AppTheme.Typography.micro)
                        .foregroundStyle(AppTheme.Palette.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    if LockScreenAerial.supported || lockScreenService.lastError != nil {
                        Button("打开系统墙纸设置") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.Wallpaper-Settings.extension") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .buttonStyle(QuietButtonStyle(compact: true))
                    }
                    if lockScreenService.lastError != nil || lockScreenService.recoveryNotice != nil || lockScreenService.setupNotice != nil {
                        Button("重试") { lockScreenService.updatePreference() }
                            .buttonStyle(QuietButtonStyle(compact: true))
                    }
                }
                ThemeHairline()
                LockScreenCacheUsageView()
            }

            settingsSection("快捷键") {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "command")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("关闭隐藏壁纸")
                            .font(AppTheme.Typography.body)
                            .foregroundStyle(AppTheme.Palette.text)
                        Text("在系统范围内立即重新隐藏隐藏壁纸；重新显示仍需密码。")
                            .font(AppTheme.Typography.micro)
                            .foregroundStyle(AppTheme.Palette.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Text(hideHiddenHotKey.displayString)
                        .font(AppTheme.Typography.mono(10, weight: .semibold))
                        .foregroundStyle(AppTheme.Palette.accent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(AppTheme.Palette.accentWash)
                        )
                }
                HStack(spacing: 8) {
                    Button(isRecordingHotKey ? "正在等待按键…" : "自定义快捷键…") {
                        hotKeyMessage = nil
                        isRecordingHotKey = true
                    }
                    .buttonStyle(AccentActionButtonStyle(compact: true))
                    .disabled(isRecordingHotKey)
                    Button("恢复默认") { applyHideHiddenHotKey(.defaultHideHidden) }
                        .buttonStyle(QuietButtonStyle(compact: true))
                    if isRecordingHotKey {
                        Button("取消") { isRecordingHotKey = false }
                            .buttonStyle(QuietButtonStyle(compact: true))
                    }
                }
                if isRecordingHotKey {
                    HStack(spacing: 8) {
                        HotKeyRecorderView(
                            onRecord: { shortcut in applyHideHiddenHotKey(shortcut) },
                            onCancel: { isRecordingHotKey = false }
                        )
                        .frame(width: 1, height: 1)
                        .opacity(0.01)
                        Text("请按下新快捷键，需包含 ⌃、⌥ 或 ⌘ 中至少一个。系统快捷键会先预检，注册失败会保留原快捷键。")
                            .font(AppTheme.Typography.micro)
                            .foregroundStyle(AppTheme.Palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Text("提示：macOS 无法枚举所有第三方应用的普通全局热键；若出现双重响应，请更换组合。")
                    .font(AppTheme.Typography.micro)
                    .foregroundStyle(AppTheme.Palette.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                if let hotKeyMessage {
                    Text(hotKeyMessage)
                        .font(AppTheme.Typography.micro)
                        .foregroundStyle(hotKeyMessage == "快捷键已更新。" ? AppTheme.Palette.applied : AppTheme.Palette.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

        case .steam:
            settingsSection("下载账号") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        ThemeStatusDot(
                            color: steamLoggedIn ? AppTheme.Palette.applied : AppTheme.Palette.textTertiary,
                            size: 5
                        )
                        Text(steamLoggedIn
                             ? "已登录：\(steamUsername.isEmpty ? "（未知账号）" : steamUsername)"
                             : "未登录")
                            .font(AppTheme.Typography.body)
                            .foregroundStyle(AppTheme.Palette.text)
                        Spacer()
                        if steamLoggedIn || steamLoginError != nil {
                            Button("退出登录") {
                                Task { await steamLogout() }
                            }
                            .buttonStyle(QuietButtonStyle(compact: true))
                        } else {
                            Button("登录…") {
                                isSteamLoginPresented = true
                            }
                            .buttonStyle(AccentActionButtonStyle(compact: true))
                        }
                    }
                    Text("登录后优先通过 Steam 社区查询壁纸。若要按账号偏好浏览，请在创意工坊右上角登录 Steam 社区。退出下载账号也会清除本应用的社区登录。")
                        .font(AppTheme.Typography.micro)
                        .foregroundStyle(AppTheme.Palette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("下载需要拥有 Wallpaper Engine 的 Steam 账号。密码只通过标准输入交给 SteamCMD，应用不保存密码。登录成功后由 SteamCMD 在本机缓存会话。")
                        .font(AppTheme.Typography.micro)
                        .foregroundStyle(AppTheme.Palette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let steamLoginError {
                        Text(steamLoginError)
                            .font(AppTheme.Typography.micro)
                            .foregroundStyle(AppTheme.Palette.danger)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Button("打开创意工坊浏览…") {
                        (NSApp.delegate as? AppDelegate)?.showSteamWorkshopBrowse()
                    }
                    .buttonStyle(QuietButtonStyle(compact: true))
                }
            }
            .sheet(isPresented: $isSteamLoginPresented, onDismiss: {
                Task { await refreshSteamLoginState() }
            }) {
                SteamLoginSheet(onLoggedIn: nil, onCancelled: nil)
            }
            .onAppear { Task { await refreshSteamLoginState() } }

            settingsSection("下载队列") {
                settingsPickerRow(
                    "最大自动重试次数",
                    description: "重试次数不含首次下载，默认 3 次。达到上限后跳过并保留该项，可手动重试或取消；设为 0 可关闭自动重试。"
                ) {
                    Picker("最大自动重试次数", selection: $workshopDownloadRetryLimit) {
                        ForEach(0...10, id: \.self) { retries in
                            Text(retries == 0 ? "不自动重试" : "\(retries) 次")
                                .tag(retries)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                }
            }

            settingsSection("浏览语言") {
                settingsPickerRow(
                    "筛选语言",
                    description: "跟随系统时，中文系统显示简体中文，其他系统显示英文；常见标签会翻译，未知标签保留原文。"
                ) {
                    Picker("筛选语言", selection: $workshopBrowseLanguage) {
                        ForEach(WorkshopBrowseLanguage.allCases) { language in
                            Text(language.settingsTitle).tag(language.rawValue)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                }
            }

            settingsSection("预览缓存") {
                VStack(alignment: .leading, spacing: 12) {
                    Text("已浏览的创意工坊预览会保存在本机，达到上限时自动移除最久未使用的图片。")
                        .font(AppTheme.Typography.micro)
                        .foregroundStyle(AppTheme.Palette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text("缓存上限")
                        .font(AppTheme.Typography.body)
                        .foregroundStyle(AppTheme.Palette.text)
                    Picker("缓存上限", selection: $workshopPreviewCacheLimitMB) {
                        ForEach([64, 128, 256, 512], id: \.self) { megabytes in
                            Text("\(megabytes) MB").tag(megabytes)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    HStack {
                        Label("当前占用", systemImage: "internaldrive")
                            .font(AppTheme.Typography.body)
                            .foregroundStyle(AppTheme.Palette.text)
                        Spacer()
                        Text("\(byteCountText(workshopPreviewCacheSnapshot.usedBytes)) / \(workshopPreviewCacheLimitMB) MB")
                            .font(AppTheme.Typography.mono(11))
                            .foregroundStyle(AppTheme.Palette.textSecondary)
                    }
                    ProgressView(value: cacheUsageFraction)
                        .tint(AppTheme.Palette.accent)
                        .accessibilityLabel("预览缓存占用")
                    HStack {
                        Text("\(workshopPreviewCacheSnapshot.itemCount) 张预览图")
                            .font(AppTheme.Typography.micro)
                            .foregroundStyle(AppTheme.Palette.textTertiary)
                        Spacer()
                        Button {
                            clearWorkshopPreviewCache()
                        } label: {
                            Label("清空缓存", systemImage: "trash")
                        }
                        .buttonStyle(QuietButtonStyle(compact: true))
                        .disabled(isClearingWorkshopPreviewCache || workshopPreviewCacheSnapshot.itemCount == 0)
                    }
                    if isClearingWorkshopPreviewCache {
                        ProgressView("正在清空缓存…")
                            .controlSize(.small)
                    }
                    if let workshopPreviewCacheError {
                        Text(workshopPreviewCacheError)
                            .font(AppTheme.Typography.micro)
                            .foregroundStyle(AppTheme.Palette.danger)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

        case .startup:
            settingsSection("软件更新") {
                updateSectionContent
                ThemeHairline()
                settingsToggle(
                    "自动检查更新",
                    description: "运行时约每 5 分钟检查一次，启动、唤醒或网络恢复时补查。发现新版本后在菜单栏和主窗口提示。",
                    binding: $autoCheckUpdates
                )
                ThemeHairline()
                UpdateNotificationToggle(checksEnabled: autoCheckUpdates) {
                    updateService.updateNotificationPreference()
                }
                ThemeHairline()
                settingsToggle(
                    "自动下载并安装更新",
                    description: "同时开启自动检查。新版本通过校验后会自动安装并重启应用。",
                    binding: $autoInstallUpdates
                )
            }

            settingsSection("启动") {
                settingsToggle("登录时启动", description: "登录 macOS 后自动打开 WallpaperMac。", binding: $launchAtLogin)
                HStack(spacing: 8) {
                    ThemeStatusDot(
                        color: LoginItemService.isEnabled ? AppTheme.Palette.applied : AppTheme.Palette.textTertiary,
                        size: 5
                    )
                    Text("系统登录项：\(LoginItemService.statusDescription)")
                        .font(AppTheme.Typography.micro)
                        .foregroundStyle(AppTheme.Palette.textTertiary)
                }
                if let launchAtLoginError {
                    Text(launchAtLoginError)
                        .font(AppTheme.Typography.micro)
                        .foregroundStyle(AppTheme.Palette.danger)
                }
            }

        case .about:
            settingsSection("关于 WallpaperMac") {
                HStack(spacing: 14) {
                    Image(nsImage: AppArtwork.logo)
                        .renderingMode(.original)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 52, height: 52)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("WallpaperMac")
                            .font(AppTheme.Typography.display(19))
                            .foregroundStyle(AppTheme.Palette.text)
                        Text(applicationVersionInfo.displayText)
                            .font(AppTheme.Typography.caption)
                            .foregroundStyle(AppTheme.Palette.textSecondary)
                    }
                    Spacer()
                }
                ThemeHairline()
                Text("原生 macOS 壁纸引擎，使用 SwiftUI 与 AppKit 构建。项目以 MIT 协议发布。")
                    .font(AppTheme.Typography.micro)
                    .foregroundStyle(AppTheme.Palette.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                if let url = URL(string: "https://github.com/MrLLLLLLLLLL/WallpaperMac") {
                    Link("打开 GitHub 项目", destination: url)
                        .font(AppTheme.Typography.caption)
                        .foregroundStyle(AppTheme.Palette.accent)
                }
            }
        }
    }

    @MainActor
    private func refreshSteamLoginState() async {
        steamLoggedIn = await steamLoginService.isLoggedIn
        if let name = await steamLoginService.savedUsername {
            steamUsername = name
        }
    }

    @MainActor
    private func steamLogout() async {
        do {
            try await steamLoginService.logout()
            steamUsername = ""
            steamLoginError = nil
        } catch {
            steamLoginError = error.localizedDescription
        }
        await refreshSteamLoginState()
    }

    private func settingsSection<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ThemeSectionHeader(title: title)
            VStack(alignment: .leading, spacing: 12) {
                content()
            }
            .padding(14)
            .themeInsetSurface()
        }
    }

    private func settingsToggle(
        _ title: String,
        description: String? = nil,
        binding: Binding<Bool>
    ) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(AppTheme.Typography.body)
                    .foregroundStyle(AppTheme.Palette.text)
                if let description {
                    Text(description)
                        .font(AppTheme.Typography.micro)
                        .foregroundStyle(AppTheme.Palette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Toggle(title, isOn: binding)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(AppTheme.Palette.accent)
        }
    }

    private func settingsPickerRow<Content: View>(
        _ title: String,
        description: String? = nil,
        @ViewBuilder picker: () -> Content
    ) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(AppTheme.Typography.body)
                    .foregroundStyle(AppTheme.Palette.text)
                if let description {
                    Text(description)
                        .font(AppTheme.Typography.micro)
                        .foregroundStyle(AppTheme.Palette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            picker()
                .frame(width: 180)
        }
    }

    @ViewBuilder
    private var updateSectionContent: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("当前版本 \(applicationVersionInfo.version)")
                    .font(AppTheme.Typography.bodyMedium)
                    .foregroundStyle(AppTheme.Palette.text)
                if let last = updateService.lastCheckDate {
                    Text("上次检查 \(last.formatted(date: .abbreviated, time: .shortened))")
                        .font(AppTheme.Typography.micro)
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                }
            }
            Spacer()
            InstalledReleaseNotesButton(version: applicationVersionInfo.version)
            if updateService.isChecking {
                ProgressView()
                    .controlSize(.small)
                Text("正在检查…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Button("检查更新") { updateService.scheduleCheck(.manual) }
                    .buttonStyle(QuietButtonStyle(compact: true))
                    .disabled(updateService.isBusy)
            }
        }
        if let message = updateService.checkMessage {
            Text(message)
                .font(AppTheme.Typography.caption)
                .foregroundStyle(AppTheme.Palette.warning)
                .fixedSize(horizontal: false, vertical: true)
        }
        switch updateService.phase {
        case .idle:
            EmptyView()
        case .upToDate:
            Label("已是最新版本", systemImage: "checkmark.circle")
                .font(.caption)
                .foregroundStyle(AppTheme.Palette.applied)
        case .available(let update):
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text("发现新版本 \(update.version)")
                        .font(AppTheme.Typography.display(17))
                        .foregroundStyle(AppTheme.Palette.text)
                    Spacer()
                    if let size = update.downloadSizeBytes {
                        Text("更新包大小 \(byteCountText(size))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if let publishedAt = update.publishedAt {
                    Text(publishedAt.formatted(date: .abbreviated, time: .omitted))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button("立即更新") { updateService.installUpdate(update) }
                        .buttonStyle(AccentActionButtonStyle(compact: true))
                        .disabled(updateService.isBusy || !update.hasVerificationAssets)
                    Button("明天提醒我") {
                        updateService.dismissPrompt()
                    }
                    .buttonStyle(QuietButtonStyle(compact: true))
                    Spacer()
                    Link("在 GitHub 查看 ↗", destination: update.releasePageURL)
                        .font(AppTheme.Typography.caption)
                }
                Text(update.hasVerificationAssets
                     ? "更新包校验通过后将自动安装并重启应用。"
                     : "发布文件尚未齐全，暂时无法安装。请稍后再检查更新。")
                    .font(AppTheme.Typography.micro)
                    .foregroundStyle(AppTheme.Palette.textSecondary)
                if !update.releaseNotes.isEmpty {
                    ReleaseNotesView(notes: update.notes)
                }
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(AppTheme.Palette.accent.opacity(0.08))
            )
        case .downloading(let update, let progress):
            VStack(alignment: .leading, spacing: 6) {
                Text("正在下载 \(update.version)")
                    .font(.headline)
                if let progress {
                    if let fraction = progress.fractionCompleted {
                        ProgressView(value: fraction)
                    } else {
                        ProgressView()
                            .controlSize(.small)
                    }
                    HStack(spacing: 6) {
                        Text(downloadAmountText(progress))
                        if let speed = progress.bytesPerSecond, speed > 0 {
                            Text("·")
                            Text(speedText(speed))
                        }
                        Spacer()
                        if let fraction = progress.fractionCompleted {
                            Text("\(Int((fraction * 100).rounded()))%")
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                } else {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text("正在连接下载服务器…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Text("下载完成后会自动校验并安装，应用将重启。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .installing(let update):
            HStack {
                ProgressView()
                    .controlSize(.small)
                Text("正在安装 \(update.version)，应用即将退出…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .failed(_, let message):
            HStack(alignment: .top) {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(AppTheme.Palette.danger)
                Spacer()
                if updateService.canRetryDownload {
                    Button("重试更新") { updateService.retryDownload() }
                        .disabled(updateService.isBusy)
                }
            }
        }
    }

    private func applyHideHiddenHotKey(_ shortcut: HotKeyShortcut) {
        let result = GlobalHotKeyService.shared.updateShortcut(shortcut)
        switch result {
        case .success:
            // Only persist a shortcut Carbon actually accepted. A failed
            // attempt leaves both the active and stored shortcut unchanged.
            hideHiddenHotKey = shortcut
            shortcut.save(to: .standard, key: SettingsKey.hideHiddenHotKey)
            hotKeyMessage = "快捷键已更新。"
            isRecordingHotKey = false
        case .invalid, .conflict, .failure:
            hotKeyMessage = result.message
        }
    }

    private func byteCountText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    private var cacheUsageFraction: Double {
        let limit = max(1, workshopPreviewCacheSnapshot.maximumBytes)
        return min(1, Double(workshopPreviewCacheSnapshot.usedBytes) / Double(limit))
    }

    @MainActor
    private func clearWorkshopPreviewCache() {
        isClearingWorkshopPreviewCache = true
        workshopPreviewCacheError = nil
        Task {
            do {
                try await WorkshopPreviewCache.shared.clear()
            } catch {
                workshopPreviewCacheError = error.localizedDescription
            }
            workshopPreviewCacheSnapshot = await WorkshopPreviewCache.shared.snapshot()
            isClearingWorkshopPreviewCache = false
        }
    }

    private func downloadAmountText(_ progress: UpdateDownloadProgress) -> String {
        if let total = progress.totalBytes, total > 0 {
            return "\(byteCountText(progress.bytesReceived)) / \(byteCountText(total))"
        }
        return byteCountText(progress.bytesReceived)
    }

    private func speedText(_ bytesPerSecond: Double) -> String {
        let rate = Int64(max(0, bytesPerSecond).rounded())
        return "\(byteCountText(rate))/s"
    }


    /// Avoid duplicating the prompt when the full update page is visible.
    @ViewBuilder
    private var updateBanner: some View {
        if category != .startup, case .available(let update) = updateService.phase {
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(AppTheme.Palette.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("发现新版本 \(update.version)")
                        .font(.headline)
                    Text(updateBannerSubtitle(update))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("查看更新") {
                    navigation.category = .startup
                    navigation.updateRequest += 1
                }
                .buttonStyle(AccentActionButtonStyle(compact: true))
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(AppTheme.Palette.accent.opacity(0.10))
            ThemeHairline()
        }
    }

    private func updateBannerSubtitle(_ update: AvailableUpdate) -> String {
        if let size = update.downloadSizeBytes {
            return "更新包大小 \(byteCountText(size))，安装后应用将重启"
        }
        return "安装后应用将重启"
    }

    private func chooseLibraryFolder() {
        NotificationCenter.default.post(name: .wallpaperMacRequestLibraryMigration, object: nil)
    }

    private func chooseExistingLibrary() {
        NotificationCenter.default.post(name: .wallpaperMacRequestLibrarySelection, object: nil)
    }

    @MainActor
    private func updateLaunchAtLogin(_ enabled: Bool) {
        do {
            try LoginItemService.setEnabled(enabled)
            launchAtLoginError = nil
            UserDefaults.standard.set(enabled, forKey: SettingsKey.launchAtLogin)
            notifySettingsChanged()
        } catch {
            launchAtLogin = LoginItemService.isEnabled
            launchAtLoginError = "登录项设置失败：\(error.localizedDescription)"
        }
    }

    private var fitModeDescription: String {
        switch WallpaperFitMode(rawValue: fitMode) ?? .fill {
        case .fill:
            return "填充：保持比例并铺满屏幕，超出边缘的部分会裁剪。"
        case .fit:
            return "适应：保持比例并完整显示，空白区域保留背景色。"
        case .stretch:
            return "拉伸：分别调整宽度和高度，可能改变原始比例。"
        case .tile:
            return "平铺：按原始尺寸重复排列素材；仅适用于图片和视频，网页仍按视口排版。"
        }
    }

    private func notifySettingsChanged() {
        NotificationCenter.default.post(name: .wallpaperMacSettingsChanged, object: nil)
    }
}

enum SettingsCategory: String, CaseIterable, Identifiable {
    case general
    case appearance
    case playback
    case interaction
    case steam
    case startup
    case about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "通用"
        case .appearance: return "外观"
        case .playback: return "播放"
        case .interaction: return "交互"
        case .steam: return "Steam 工坊"
        case .startup: return "启动与更新"
        case .about: return "关于"
        }
    }

    var subtitle: String {
        switch self {
        case .general: return "壁纸库位置、导入方式与显示器入口"
        case .appearance: return "六套基于一天光线的界面主题"
        case .playback: return "静音、循环、适配与节能策略"
        case .interaction: return "场景鼠标交互、锁屏壁纸与快捷键"
        case .steam: return "工坊账号、筛选语言与预览缓存"
        case .startup: return "登录项与软件更新"
        case .about: return "版本、构建与项目信息"
        }
    }

    var icon: String {
        switch self {
        case .general: return "slider.horizontal.3"
        case .appearance: return "circle.lefthalf.filled"
        case .playback: return "play.circle"
        case .interaction: return "cursorarrow.click"
        case .steam: return "gamecontroller"
        case .startup: return "arrow.triangle.2.circlepath"
        case .about: return "info.circle"
        }
    }
}

private struct SettingsCategoryRow: View {
    let category: SettingsCategory
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(isSelected ? AppTheme.Palette.accent : Color.clear)
                    .frame(width: 2, height: 15)
                Image(systemName: category.icon)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isSelected ? AppTheme.Palette.accent : AppTheme.Palette.textSecondary)
                    .frame(width: 16)
                Text(category.title)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? AppTheme.Palette.text : AppTheme.Palette.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.leading, 4)
            .padding(.trailing, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(
                        isSelected
                            ? AppTheme.Palette.accentWash
                            : (isHovering ? AppTheme.Palette.raised.opacity(0.55) : Color.clear)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

private struct ThemePreviewCard: View {
    let theme: AppThemeDefinition
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                ThemeMiniPreview(theme: theme)
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(theme.name)
                            .font(AppTheme.Typography.display(15))
                            .foregroundStyle(theme.palette.text)
                        Text(theme.subtitle)
                            .font(AppTheme.Typography.micro)
                            .foregroundStyle(theme.palette.textSecondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 4)
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(theme.palette.accent)
                    }
                }
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(theme.palette.panel)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(
                        isSelected ? theme.palette.accent : theme.palette.hairline,
                        lineWidth: isSelected ? 1.5 : 1
                    )
            )
        }
        .buttonStyle(.plain)
        .help("切换到\(theme.name)")
    }
}

private struct ThemeMiniPreview: View {
    let theme: AppThemeDefinition

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(theme.palette.canvas)
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 5) {
                    RoundedRectangle(cornerRadius: 1, style: .continuous)
                        .fill(theme.palette.accent)
                        .frame(width: 20, height: 2)
                    ForEach(0..<5, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 1, style: .continuous)
                            .fill(theme.palette.hairline)
                            .frame(width: 22, height: 2)
                    }
                    Spacer(minLength: 0)
                }
                .padding(8)
                .frame(width: 40)
                .background(theme.palette.sidebar)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 1, style: .continuous)
                            .fill(theme.palette.text.opacity(0.7))
                            .frame(width: 48, height: 3)
                        Spacer(minLength: 0)
                        Circle()
                            .fill(theme.palette.accent)
                            .frame(width: 4, height: 4)
                    }
                    HStack(spacing: 5) {
                        miniCard
                        miniCard
                        miniCard
                    }
                    Spacer(minLength: 0)
                }
                .padding(8)
            }
        }
        .frame(height: 88)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(theme.palette.hairline, lineWidth: 1)
        )
    }

    private var miniCard: some View {
        RoundedRectangle(cornerRadius: 2, style: .continuous)
            .fill(theme.palette.panel)
            .frame(maxWidth: .infinity)
            .frame(height: 28)
            .overlay(
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .stroke(theme.palette.hairline, lineWidth: 0.5)
            )
            .overlay(alignment: .bottomLeading) {
                RoundedRectangle(cornerRadius: 0.5, style: .continuous)
                    .fill(theme.palette.accent)
                    .frame(width: 10, height: 1.5)
                    .padding(4)
            }
    }
}

enum SettingsKey {
    static let libraryPath = "WallpaperMac.libraryPath"
    static let storageMode = "WallpaperMac.storageMode"
    static let muted = "WallpaperMac.muted"
    static let loops = "WallpaperMac.loops"
    static let pauseOnBattery = "WallpaperMac.pauseOnBattery"
    static let pauseInFullScreen = "WallpaperMac.pauseInFullScreen"
    static let fitMode = "WallpaperMac.fitMode"
    // Read only when upgrading web entries that predate per-wallpaper interaction.
    static let legacyWebWallpaperInteractionEnabled = "WallpaperMac.webWallpaperInteractionEnabled"
    static let hideHiddenHotKey = "WallpaperMac.hideHiddenHotKey"
    static let launchAtLogin = "WallpaperMac.launchAtLogin"
    static let onboardingCompleted = "WallpaperMac.onboardingCompleted"
    static let autoCheckUpdates = "WallpaperMac.autoCheckUpdates"
    static let autoInstallUpdates = "WallpaperMac.autoInstallUpdates"
    static let updateNotifications = "WallpaperMac.updateNotifications"
    static let updateSchedule = "WallpaperMac.updateSchedule"
    static let updateReminder = "WallpaperMac.updateReminder"
    static let appearanceTheme = "WallpaperMac.appearanceTheme"
    static let lastUpdateCheckDate = "WallpaperMac.lastUpdateCheckDate"
    static let lastAutomaticUpdateAttemptDate = "WallpaperMac.lastAutomaticUpdateAttemptDate"
    static let originalDesktopOptions = "WallpaperMac.originalDesktopOptions"
    // Permission to write a desktop picture on macOS 13–15 must not turn
    // into permission to replace downloaded Aerials after an OS upgrade.
    static func lockScreenSyncEnabled(useAerial: Bool) -> String {
        useAerial ? "WallpaperMac.lockScreenFollowDesktopEnabled" : "WallpaperMac.lockScreenSyncEnabled"
    }
    static let lockScreenCachePolicy = "WallpaperMac.lockScreenCachePolicy"
    static let lockScreenIncludeHidden = "WallpaperMac.lockScreenIncludeHidden"
    static let lockScreenLastQueueWrites = "WallpaperMac.lockScreenLastQueueWrites"
    static let lockScreenLastLegacyQueueWrite = "WallpaperMac.lockScreenLastLegacyQueueWrite"
    static let originalDesktopImages = "WallpaperMac.originalDesktopImages"
    static let lastSyncedDesktopImages = "WallpaperMac.lastSyncedDesktopImages"
    static let automaticUpdateBlockedVersion = "WallpaperMac.automaticUpdateBlockedVersion"
    static let steamWorkshopAccount = "WallpaperMac.steamWorkshopAccount"
    static let workshopBrowseLanguage = "WallpaperMac.workshopBrowseLanguage"
    static let workshopBrowseCardSize = "WallpaperMac.workshopBrowseCardSize"
    static let workshopDownloadRetryLimit = "WallpaperMac.workshopDownloadRetryLimit"
}

extension Notification.Name {
    static let wallpaperMacSettingsChanged = Notification.Name("WallpaperMacSettingsChanged")
    static let wallpaperMacRequestLibraryMigration = Notification.Name("WallpaperMacRequestLibraryMigration")
    static let wallpaperMacRequestLibrarySelection = Notification.Name("WallpaperMacRequestLibrarySelection")
    static let wallpaperMacShowDisplaysOverview = Notification.Name("WallpaperMacShowDisplaysOverview")
    /// Test-only: in-process click synthesis when window-server injection is blocked.
    static let wallpaperMacWebNavSelfTestClick = Notification.Name("WallpaperMacWebNavSelfTestClick")
    static let wallpaperMacWebNavSelfTestDistributed = Notification.Name("WallpaperMacWebNavSelfTestClick")
}
