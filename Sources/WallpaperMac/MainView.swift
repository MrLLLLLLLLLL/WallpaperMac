import AppKit
import Combine
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import WallpaperMacCore

enum SidebarDestination: Hashable {
    case workshop
    case all
    case images
    case videos
    case scenes
    case web
    case favorites
    case recent
    case ungrouped
    case group(UUID)
    case displaysOverview
    case display(String)
    case queue(UUID)

    func libraryQueryDestination(groups: [WallpaperGroup]) -> WallpaperLibraryQueryDestination {
        switch self {
        case .workshop: .workshop
        case .all: .all
        case .images: .images
        case .videos: .videos
        case .scenes: .scenes
        case .web: .web
        case .favorites: .favorites
        case .recent: .recent
        case .ungrouped: .ungrouped(knownGroupIDs: Set(groups.map(\.id)))
        case .group(let id): .group(id)
        case .displaysOverview: .displaysOverview
        case .display(let id): .display(id)
        case .queue(let id): .queue(id)
        }
    }

    var isLibraryWorkspace: Bool {
        switch self {
        case .all, .images, .videos, .scenes, .web, .favorites, .recent, .ungrouped, .group:
            return true
        case .workshop, .displaysOverview, .display, .queue:
            return false
        }
    }

    var isDisplayWorkspace: Bool {
        switch self {
        case .displaysOverview, .display:
            return true
        default:
            return false
        }
    }

    var isQueueWorkspace: Bool {
        if case .queue = self { return true }
        return false
    }
}

enum LibraryLayout: String, CaseIterable, Identifiable {
    case grid
    case list

    var id: String { rawValue }
    var icon: String { self == .grid ? "square.grid.2x2" : "list.bullet" }
}

struct DisplayRow: Identifiable, Equatable {
    let id: String
    let name: String
    let isConnected: Bool
    let applicationState: ApplicationState
}

struct ImportSummary: Identifiable {
    let id = UUID()
    let importedCount: Int
    let failures: [String]

    var title: String {
        failures.isEmpty ? "导入完成" : (importedCount > 0 ? "部分导入完成" : "导入失败")
    }

    var message: String {
        var lines: [String] = []
        if importedCount > 0 {
            lines.append("已成功导入 \(importedCount) 项壁纸。")
        }
        if !failures.isEmpty {
            lines.append("失败项目：")
            lines.append(contentsOf: failures)
        }
        return lines.joined(separator: "\n")
    }
}


struct MainView: View {
    @ObservedObject var model: LibraryViewModel

    init(model: LibraryViewModel) {
        self.model = model
    }
    @ObservedObject private var themeStore = ThemeStore.shared
    @AppStorage(SettingsKey.onboardingCompleted) private var onboardingCompleted = false
    @State private var isCompactInspectorPresented = false

    var body: some View {
        Group {
            if onboardingCompleted {
                mainWorkspace
                    .id(themeStore.activeTheme.id)
            } else {
                OnboardingView(model: model) {
                    onboardingCompleted = true
                }
                .id(themeStore.activeTheme.id)
            }
        }
        .environment(\.thumbnailRevision, model.thumbnailRevision)
        .preferredColorScheme(themeStore.activeTheme.colorScheme)
        .tint(AppTheme.Palette.accent)
        .background(AppTheme.Palette.canvas)
        .sheet(isPresented: $model.isImporting) {
            ImportSheet(model: model)
        }
        .sheet(isPresented: $model.isWebURLImportPresented) {
            WebWallpaperURLImportSheet { model.importWebWallpaper($0) }
        }
        .sheet(isPresented: $model.isNewGroupSheetPresented, onDismiss: {
            model.discardPendingGroupAssignment()
        }) {
            NewGroupSheet { name in
                model.createGroup(named: name)
            }
        }
        .sheet(isPresented: $model.isQueueEditorPresented) {
            if let displayID = model.queueEditorDisplayID,
               let display = model.displayService.displays.first(where: { $0.id == displayID }) {
                QueueEditorView(model: model, display: display)
            } else {
                Text("显示器当前不可用")
                    .padding(32)
            }
        }
        .sheet(isPresented: $model.isNewQueueSheetPresented) {
            NewQueueSheet { name in
                if let queue = model.createQueue(named: name) {
                    model.destination = .queue(queue.id)
                }
            }
        }
        .sheet(item: $model.hiddenAuthRequest) { request in
            HiddenWallpaperAuthSheet(model: model, request: request)
        }
        .sheet(isPresented: $isCompactInspectorPresented) {
            InspectorView(model: model)
                .frame(width: 380, height: 560)
                .background(AppTheme.Palette.panel)
        }
        .confirmationDialog("删除壁纸记录？", isPresented: $model.isDeleteConfirmationPresented, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                model.removeWallpapers(ids: model.pendingDeleteIDs)
                model.pendingDeleteIDs.removeAll()
            }
            Button("取消", role: .cancel) {
                model.pendingDeleteIDs.removeAll()
            }
        } message: {
            Text("应用库副本会被删除；外部文件引用只删除 WallpaperMac 中的记录，不会删除原文件。")
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: 10) {
                if let warning = model.queuePersistenceWarning {
                    HStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(AppTheme.Palette.warning)
                        Text(warning)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                        Button(model.wallpaperManager.isQueuePersistenceBlocked ? "重试加载" : "重试保存") {
                            model.retryQueuePersistence()
                        }
                            .buttonStyle(.borderless)
                            .foregroundStyle(AppTheme.Palette.accent)
                    }
                    .font(.callout)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.horizontal, 24)
                }
                if let toast = model.toastMessage {
                    HStack(spacing: 12) {
                        Text(toast)
                        if model.canUndoToast {
                            Button("撤销") { model.undoLastAction() }
                                .buttonStyle(.borderless)
                                .foregroundStyle(AppTheme.Palette.accent)
                        }
                    }
                    .font(.callout)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 18)
                }
            }
        }
        .alert("操作失败", isPresented: Binding(
            get: { model.lastError != nil },
            set: { if !$0 { model.lastError = nil } }
        )) {
            Button("好") { model.lastError = nil }
        } message: {
            Text(model.lastError ?? "未知错误")
        }
        .alert(item: $model.importSummary) { summary in
            Alert(
                title: Text(summary.title),
                message: Text(summary.message),
                dismissButton: .default(Text("好"))
            )
        }
        // Existing installations skip onboarding, so the onboarding view's
        // onAppear hook is not reached. Prepare and persist the library on every
        // launch instead of only on first-run.
        .onAppear { model.prepareLibrary() }
        .onReceive(NotificationCenter.default.publisher(for: .wallpaperMacShowDisplaysOverview)) { _ in
            model.destination = .displaysOverview
        }
    }

    private var mainWorkspace: some View {
        GeometryReader { proxy in
            let showsInspector = model.destination.isLibraryWorkspace
                && proxy.size.width >= MainWindowMetrics.expandedInspectorBreakpoint
            HStack(spacing: 0) {
                PrimaryNavigationRailView(model: model)
                    .frame(width: MainWindowMetrics.navigationWidth)
                ThemeVerticalHairline()

                if model.destination != .workshop {
                    SidebarView(model: model)
                        .frame(width: MainWindowMetrics.sidebarWidth)
                    ThemeVerticalHairline()
                }

                ZStack {
                    WorkspaceContentView(
                        model: model,
                        compactDetailsAction: model.destination.isLibraryWorkspace && !showsInspector
                            ? { isCompactInspectorPresented = true }
                            : nil
                    )
                    .opacity(model.destination == .workshop ? 0 : 1)
                    .allowsHitTesting(model.destination != .workshop)
                    .accessibilityHidden(model.destination == .workshop)

                    SteamWorkshopBrowseSheet(
                        model: model,
                        isActive: model.destination == .workshop
                    )
                    .opacity(model.destination == .workshop ? 1 : 0)
                    .allowsHitTesting(model.destination == .workshop)
                    .accessibilityHidden(model.destination != .workshop)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if showsInspector {
                    ThemeVerticalHairline()
                    InspectorView(model: model)
                        .frame(width: MainWindowMetrics.inspectorWidth)
                }
            }
            .background(AppTheme.Palette.canvas)
        }
        .disabled(model.isMigratingLibrary)
        .overlay {
            if model.isMigratingLibrary {
                ZStack {
                    Color.black.opacity(0.28).ignoresSafeArea()
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.large)
                        Text("正在迁移壁纸库…")
                            .font(.headline)
                        Text("正在复制索引、素材和缩略图，请勿退出应用。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(28)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }
        }
        .confirmationDialog(
            "壁纸库迁移完成",
            isPresented: Binding(
                get: { model.libraryMigrationCompletion != nil },
                set: { if !$0 { model.libraryMigrationCompletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("保留旧库", role: .cancel) {
                model.libraryMigrationCompletion = nil
            }
            Button("删除旧库", role: .destructive) {
                if let completion = model.libraryMigrationCompletion {
                    model.deleteOldLibrary(at: completion.oldURL)
                }
                model.libraryMigrationCompletion = nil
            }
        } message: {
            if let completion = model.libraryMigrationCompletion {
                Text("新位置：\(completion.newURL.path)\n旧库仍保存在：\(completion.oldURL.path)。是否删除旧库？")
            }
        }
    }
}

private struct OnboardingView: View {
    @ObservedObject var model: LibraryViewModel
    let finish: () -> Void
    @State private var step = 0
    @AppStorage(SettingsKey.launchAtLogin) private var launchAtLogin = false
    @AppStorage(SettingsKey.pauseOnBattery) private var pauseOnBattery = false
    @AppStorage(SettingsKey.pauseInFullScreen) private var pauseInFullScreen = false

    var body: some View {
        HStack(spacing: 0) {
            onboardingSidebar
                .frame(width: 220)
            ThemeVerticalHairline()
            VStack(spacing: 0) {
                header
                ThemeHairline()
                GeometryReader { proxy in
                    ScrollView {
                        VStack(spacing: 0) {
                            Spacer(minLength: 24)
                            HStack(alignment: .top, spacing: 18) {
                                Image(systemName: icon)
                                    .font(.system(size: 44, weight: .light))
                                    .foregroundStyle(AppTheme.Palette.accent)
                                    .frame(width: 54, alignment: .leading)
                                VStack(alignment: .leading, spacing: 16) {
                                    Text(message)
                                        .font(AppTheme.Typography.body)
                                        .foregroundStyle(AppTheme.Palette.textSecondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                    content
                                        .frame(maxWidth: 760, alignment: .leading)
                                }
                            }
                            .frame(maxWidth: 820, alignment: .leading)
                            .padding(.horizontal, 28)
                            Spacer(minLength: 24)
                        }
                        .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .center)
                    }
                }
                ThemeHairline()
                footer
            }
        }
        .background(AppTheme.Palette.canvas)
        .onAppear { model.prepareLibrary() }
        .onChange(of: launchAtLogin) { enabled in
            do {
                try LoginItemService.setEnabled(enabled)
            } catch {
                model.lastError = "登录项设置失败：\(error.localizedDescription)"
            }
        }
    }

    private var onboardingSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text("WallpaperMac")
                    .font(AppTheme.Typography.display(19))
                    .foregroundStyle(AppTheme.Palette.text)
                Text("首次设置")
                    .font(AppTheme.Typography.caption)
                    .foregroundStyle(AppTheme.Palette.textTertiary)
            }
            .padding(.horizontal, 16)
            .frame(height: MainWindowMetrics.libraryHeaderHeight, alignment: .center)

            ThemeHairline()

            VStack(spacing: 2) {
                ForEach(Array(stepTitles.enumerated()), id: \.offset) { index, item in
                    OnboardingStepRow(
                        index: index,
                        title: item,
                        isSelected: step == index
                    ) {
                        step = index
                    }
                }
            }
            .padding(8)

            Spacer()
            Text("第 \(step + 1) / 4 步")
                .font(AppTheme.Typography.mono(9.5))
                .foregroundStyle(AppTheme.Palette.textTertiary)
                .padding(16)
        }
        .background(AppTheme.Palette.sidebar)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(AppTheme.Typography.pageTitle)
                .foregroundStyle(AppTheme.Palette.text)
            Spacer()
            Text(stepTitles[step])
                .font(AppTheme.Typography.mono(9.5))
                .foregroundStyle(AppTheme.Palette.textTertiary)
        }
        .padding(.horizontal, 24)
        .frame(height: MainWindowMetrics.libraryHeaderHeight)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if step > 0 {
                Button("上一步") { step -= 1 }
                    .buttonStyle(QuietButtonStyle())
            }
            Spacer()
            Button(step == 3 ? "完成并进入壁纸库" : "继续") {
                if step == 3 {
                    NotificationCenter.default.post(name: .wallpaperMacSettingsChanged, object: nil)
                    model.prepareLibrary()
                    finish()
                } else {
                    step += 1
                }
            }
            .buttonStyle(AccentActionButtonStyle())
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
    }

    private var stepTitles: [String] {
        ["欢迎", "壁纸库", "后台行为", "权限检查"]
    }

    private var icon: String {
        switch step {
        case 0: return "rectangle.stack.badge.play"
        case 1: return "folder.badge.plus"
        case 2: return "gearshape.2"
        default: return model.libraryPermissionState.writable ? "checkmark.shield" : "exclamationmark.shield"
        }
    }

    private var title: String {
        switch step {
        case 0: return "欢迎使用 WallpaperMac"
        case 1: return "选择壁纸库存储位置"
        case 2: return "设置后台行为"
        default: return "检查应用权限"
        }
    }

    private var message: String {
        switch step {
        case 0: return "用图片、视频、本地 HTML 项目或在线网址打造 macOS 壁纸。本地素材保存在壁纸库，在线网页需要网络连接。"
        case 1: return "选择一个长期稳定、拥有读写权限的文件夹。托管副本会复制到这里，外部引用则只保存原文件位置。"
        case 2: return "这些选项可以随时在设置中修改。动态壁纸默认静音，避免意外播放声音。"
        default: return "WallpaperMac 会检查壁纸库的读写权限。无法自动获得权限时仍可继续，但受影响的导入或维护操作会提示处理。"
        }
    }

    @ViewBuilder
    private var content: some View {
        switch step {
        case 0:
            HStack(spacing: 12) {
                OnboardingFeature(title: "图片", icon: "photo")
                OnboardingFeature(title: "视频", icon: "film")
                OnboardingFeature(title: "网页 / 网址", icon: "safari")
            }
        case 1:
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Image(systemName: "folder")
                    Text(model.libraryURL.path)
                        .font(.caption)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    Spacer()
                    Button("选择文件夹") { model.chooseNewLibraryURL() }
                }
                Text("当前目录会自动创建 Assets 和索引文件，不会添加演示壁纸。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(16)
            .themeInsetSurface()
        case 2:
            VStack(spacing: 0) {
                OnboardingToggleRow(
                    title: "登录时启动",
                    detail: "登录 macOS 后自动打开 WallpaperMac。",
                    isOn: $launchAtLogin
                )
                ThemeHairline()
                OnboardingToggleRow(
                    title: "使用电池时暂停动态壁纸",
                    detail: "节省电量，接入电源后恢复。",
                    isOn: $pauseOnBattery
                )
                ThemeHairline()
                OnboardingToggleRow(
                    title: "全屏应用时暂停动态壁纸",
                    detail: "只暂停全屏窗口所在的显示器。",
                    isOn: $pauseInFullScreen
                )
            }
            .padding(14)
            .themeInsetSurface()
        default:
            let permission = model.libraryPermissionState
            VStack(alignment: .leading, spacing: 10) {
                PermissionRow(title: "读取壁纸库", granted: permission.readable)
                PermissionRow(title: "写入壁纸库", granted: permission.writable)
                if !permission.writable {
                    Text("当前壁纸库不可写。请选择一个你有读写权限的长期存储位置。")
                        .font(.caption)
                        .foregroundStyle(AppTheme.Palette.warning)
                    Button("更换壁纸库位置…") { model.chooseNewLibraryURL() }
                        .buttonStyle(AccentActionButtonStyle(compact: true))
                }
            }
            .padding(16)
            .themeInsetSurface()
        }
    }
}

private struct OnboardingStepRow: View {
    let index: Int
    let title: String
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(isSelected ? AppTheme.Palette.accent : Color.clear)
                    .frame(width: 2, height: 15)
                Text(String(format: "%02d", index + 1))
                    .font(AppTheme.Typography.mono(9, weight: .medium))
                    .foregroundStyle(isSelected ? AppTheme.Palette.accent : AppTheme.Palette.textTertiary)
                    .frame(width: 18, alignment: .leading)
                Text(title)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? AppTheme.Palette.text : AppTheme.Palette.textSecondary)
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

private struct OnboardingToggleRow: View {
    let title: String
    let detail: String
    @Binding var isOn: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(AppTheme.Typography.body)
                    .foregroundStyle(AppTheme.Palette.text)
                Text(detail)
                    .font(AppTheme.Typography.micro)
                    .foregroundStyle(AppTheme.Palette.textTertiary)
            }
            Spacer(minLength: 8)
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(AppTheme.Palette.accent)
        }
        .padding(.vertical, 9)
    }
}

private struct OnboardingFeature: View {
    let title: String
    let icon: String
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .light))
                .foregroundStyle(AppTheme.Palette.accent)
            Text(title)
                .font(AppTheme.Typography.body)
                .foregroundStyle(AppTheme.Palette.text)
        }
        .frame(maxWidth: .infinity)
        .padding(16)
        .themeInsetSurface()
    }
}

private struct PermissionRow: View {
    let title: String
    let granted: Bool
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(granted ? AppTheme.Palette.applied : AppTheme.Palette.warning)
            Text(title)
                .font(AppTheme.Typography.body)
                .foregroundStyle(AppTheme.Palette.text)
            Spacer()
            Text(granted ? "可用" : "待处理")
                .font(AppTheme.Typography.caption)
                .foregroundStyle(AppTheme.Palette.textTertiary)
        }
    }
}

private struct NewGroupSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    let createAction: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("新建分组")
                .font(.title2.weight(.semibold))
            Text("用分组整理壁纸，分组不会复制或移动原始资源。")
                .font(.callout)
                .foregroundStyle(.secondary)
            TextField("分组名称", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(create)
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("创建", action: create)
                    .buttonStyle(.borderedProminent)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 360)
    }

    private func create() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        createAction(trimmed)
        dismiss()
    }
}

private struct QueueEditorView: View {
    @ObservedObject var model: LibraryViewModel
    let display: DisplayService.Display
    @Environment(\.dismiss) private var dismiss
    @State private var wallpaperIDs: [UUID]
    @State private var intervalSeconds: Double
    @State private var transition: WallpaperTransitionEffect
    @State private var isEnabled: Bool

    init(model: LibraryViewModel, display: DisplayService.Display) {
        self.model = model
        self.display = display
        let queue = model.wallpaperManager.queue(for: display.id)
            ?? DisplayPlaybackQueue(displayID: display.id, displayName: display.name)
        _wallpaperIDs = State(initialValue: queue.wallpaperIDs)
        _intervalSeconds = State(initialValue: queue.normalizedIntervalSeconds)
        _transition = State(initialValue: queue.transition)
        _isEnabled = State(initialValue: queue.isEnabled)
    }

    private var queueItems: [WallpaperItem] {
        wallpaperIDs.compactMap { id in model.wallpapers.first(where: { $0.id == id }) }
    }

    private var hasHiddenMembers: Bool {
        guard !model.showsHiddenWallpapers else { return false }
        return queueItems.contains(where: \.isHidden)
    }

    private var displayedQueueItems: [WallpaperItem] {
        queueItems.filter { model.isWallpaperVisible($0) }
    }

    private var availableItems: [WallpaperItem] {
        model.wallpapers.filter { item in
            model.isWallpaperVisible(item)
                && item.availability == .available
                && !wallpaperIDs.contains(item.id)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("播放队列")
                        .font(.title2.weight(.semibold))
                    Text(display.name)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("启用", isOn: $isEnabled)
                    .toggleStyle(.switch)
            }

            GroupBox("队列壁纸") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("拖动项目可调整播放顺序")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }

                    if hasHiddenMembers {
                        Label("队列包含隐藏壁纸，解锁后可编辑成员；播放时会自动跳过。", systemImage: "eye.slash")
                            .font(.caption)
                            .foregroundStyle(AppTheme.Palette.warning)
                    }

                    if displayedQueueItems.isEmpty {
                        Text(hasHiddenMembers ? "当前没有可显示的队列成员。" : "队列为空，请添加至少一项可用壁纸。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 8)
                    } else {
                        List {
                            ForEach(Array(displayedQueueItems.enumerated()), id: \.element.id) { index, item in
                                HStack(spacing: 8) {
                                    Image(systemName: iconName(for: item))
                                        .foregroundStyle(.secondary)
                                    Text(item.name)
                                        .lineLimit(1)
                                    Spacer()
                                    Button {
                                        swapQueueItems(at: index, with: index - 1)
                                    } label: {
                                        Image(systemName: "chevron.up")
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(hasHiddenMembers || index == 0)
                                    .help("上移")
                                    Button {
                                        swapQueueItems(at: index, with: index + 1)
                                    } label: {
                                        Image(systemName: "chevron.down")
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(hasHiddenMembers || index == displayedQueueItems.count - 1)
                                    .help("下移")
                                    Button {
                                        wallpaperIDs.removeAll { $0 == item.id }
                                    } label: {
                                        Image(systemName: "minus.circle")
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(hasHiddenMembers)
                                    .help("移出队列")
                                }
                            }
                            .onMove { offsets, destination in
                                guard !hasHiddenMembers else { return }
                                moveQueueItems(from: offsets, to: destination)
                            }
                        }
                        .listStyle(.inset)
                        .frame(minHeight: 120, maxHeight: 220)
                    }

                    Menu {
                        if availableItems.isEmpty {
                            Text("没有可添加的壁纸")
                        } else {
                            ForEach(availableItems) { item in
                                Button {
                                    wallpaperIDs.append(item.id)
                                } label: {
                                    Label(item.name, systemImage: iconName(for: item))
                                }
                            }
                        }
                    } label: {
                        Label("添加壁纸", systemImage: "plus")
                    }
                    .disabled(hasHiddenMembers)
                }
                .padding(.vertical, 4)
            }

            GroupBox("切换策略") {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("每项停留")
                        Spacer()
                        Stepper(value: $intervalSeconds, in: 1...86_400, step: 1) {
                            Text("\(Int(intervalSeconds)) 秒")
                                .monospacedDigit()
                                .frame(minWidth: 76, alignment: .trailing)
                        }
                    }
                    Picker("切换效果", selection: $transition) {
                        ForEach(WallpaperTransitionEffect.allCases, id: \.self) { effect in
                            Text(effect.title).tag(effect)
                        }
                    }
                    .pickerStyle(.menu)
                    Text("切换间隔支持 1 秒至 86400 秒；队列中的失效资源会自动跳过。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("保存") { save() }
                    .buttonStyle(.borderedProminent)
                    .disabled(isEnabled && wallpaperIDs.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 520, height: 560)
        .groupBoxStyle(ThemeGroupBoxStyle())
    }

    private func moveQueueItems(from offsets: IndexSet, to destination: Int) {
        // The list shows only resolved items; wallpaperIDs may still contain
        // placeholders for deleted wallpapers. Translate visible offsets onto
        // wallpaperIDs so a reorder cannot silently drop those rows.
        let visibleIDs = queueItems.map(\.id)
        let wallpaperIndices = visibleIDs.compactMap { id in wallpaperIDs.firstIndex(of: id) }
        guard wallpaperIndices.count == visibleIDs.count else { return }
        let source = IndexSet(offsets.compactMap { offset -> Int? in
            guard wallpaperIndices.indices.contains(offset) else { return nil }
            return wallpaperIndices[offset]
        })
        let dest: Int = {
            if wallpaperIndices.indices.contains(destination) {
                return wallpaperIndices[destination]
            }
            return wallpaperIDs.count
        }()
        var ids = wallpaperIDs
        ids.move(fromOffsets: source, toOffset: dest)
        wallpaperIDs = ids
    }

    private func swapQueueItems(at index: Int, with otherIndex: Int) {
        let visibleIDs = queueItems.map(\.id)
        guard visibleIDs.indices.contains(index), visibleIDs.indices.contains(otherIndex) else { return }
        guard let first = wallpaperIDs.firstIndex(of: visibleIDs[index]),
              let second = wallpaperIDs.firstIndex(of: visibleIDs[otherIndex]) else { return }
        wallpaperIDs.swapAt(first, second)
    }

    private func save() {
        model.saveQueue(
            for: display,
            wallpaperIDs: wallpaperIDs,
            intervalSeconds: intervalSeconds,
            transition: transition,
            isEnabled: isEnabled
        )
        dismiss()
    }

    private func iconName(for item: WallpaperItem) -> String {
        switch item.type {
        case .image: return "photo"
        case .video: return "film"
        case .web: return "safari"
        case .scene: return "cube.transparent"
        }
    }
}

private struct PrimaryNavigationRailView: View {
    @ObservedObject var model: LibraryViewModel

    var body: some View {
        VStack(spacing: 8) {
            Image(nsImage: AppArtwork.logo)
                .renderingMode(.original)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: 42, height: 42)
                .padding(.top, 8)
                .help("WallpaperMac")

            navigationItem("壁纸库", icon: "square.grid.2x2", isSelected: model.destination.isLibraryWorkspace) {
                model.navigate(to: .all)
            }
            navigationItem("创意工坊", icon: "shippingbox", isSelected: model.destination == .workshop) {
                model.openWorkshopWorkspace()
            }

            ThemeHairline()
                .padding(.horizontal, 12)
                .padding(.vertical, 4)

            navigationItem("显示器", icon: "display.2", isSelected: model.destination.isDisplayWorkspace) {
                model.navigate(to: .displaysOverview)
            }
            navigationItem("队列", icon: "list.bullet.rectangle", isSelected: model.destination.isQueueWorkspace) {
                if let queue = model.queueLibrary.first(where: \.isDefault) ?? model.queueLibrary.first {
                    model.navigate(to: .queue(queue.id))
                } else {
                    model.beginCreateQueue()
                }
            }

            Spacer(minLength: 8)

            NavigationUpdateButton()

            ThemeIconButton(systemName: "gearshape", help: "设置") {
                (NSApp.delegate as? AppDelegate)?.showSettingsWindow()
            }
            .frame(width: 38, height: 38)
            .padding(.bottom, 6)
        }
        .frame(maxHeight: .infinity)
        .background(AppTheme.Palette.sidebar)
    }

    private func navigationItem(
        _ title: String,
        icon: String,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: isSelected ? .semibold : .regular))
                    .frame(height: 19)
                Text(title)
                    .font(.system(size: 10.5, weight: isSelected ? .semibold : .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
            }
            .foregroundStyle(isSelected ? AppTheme.Palette.text : AppTheme.Palette.textSecondary)
            .frame(width: 64, height: 54)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isSelected ? AppTheme.Palette.accentWash : .clear)
            )
            .overlay(alignment: .leading) {
                if isSelected {
                    Capsule()
                        .fill(AppTheme.Palette.accent)
                        .frame(width: 2, height: 26)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityValue(isSelected ? "已选中" : "")
    }
}

private struct NavigationUpdateButton: View {
    @ObservedObject private var service = UpdateService.shared

    var body: some View {
        if case .available(let update) = service.phase {
            Button {
                (NSApp.delegate as? AppDelegate)?.showUpdateSettings()
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: "arrow.down.circle.fill").font(.system(size: 17))
                    Text("有更新").font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(AppTheme.Palette.accent)
                .frame(width: 64, height: 46)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("查看 WallpaperMac \(update.version) 的更新说明")
            .accessibilityLabel("查看 \(update.version) 更新说明")
        }
    }
}

private struct SidebarView: View {
    @ObservedObject var model: LibraryViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(contextTitle)
                    .font(AppTheme.Typography.display(19))
                    .foregroundStyle(AppTheme.Palette.text)
                Spacer()
                if model.destination.isLibraryWorkspace {
                    Text(verbatim: "\(visibleItems.count)")
                        .font(AppTheme.Typography.mono(10))
                        .foregroundStyle(AppTheme.Palette.textTertiary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 14)

            ThemeHairline()

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    contextNavigation
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 10)
            }

            if model.destination.isLibraryWorkspace {
                Spacer(minLength: 8)
                ThemeHairline()
                HStack(spacing: 6) {
                    Image(systemName: model.showsHiddenWallpapers ? "eye" : "eye.slash")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(model.showsHiddenWallpapers ? AppTheme.Palette.accent : AppTheme.Palette.textTertiary)
                        .frame(width: 14)
                    Text("显示隐藏壁纸")
                        .font(AppTheme.Typography.caption)
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                    Spacer(minLength: 4)
                    if model.hiddenPasswordIsSet {
                        Button {
                            model.requestChangeHiddenPassword()
                        } label: {
                            Image(systemName: "key.horizontal")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(AppTheme.Palette.textTertiary)
                                .frame(width: 22, height: 22)
                        }
                        .buttonStyle(.plain)
                        .help("修改隐藏壁纸密码")
                        .accessibilityLabel("修改隐藏壁纸密码")
                    }
                    Toggle("显示隐藏壁纸", isOn: Binding(
                        get: { model.showsHiddenWallpapers },
                        set: { model.requestSetShowsHiddenWallpapers($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .tint(AppTheme.Palette.accent)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .help("隐藏壁纸默认不显示；打开需要密码")
                .accessibilityLabel("显示隐藏壁纸")

                ThemeHairline()
                    .padding(.horizontal, 10)

                HStack(spacing: 6) {
                    ThemeIconButton(systemName: "folder", help: "迁移壁纸库") {
                        model.chooseLibraryForMigration()
                    }
                    Text(model.libraryURL.lastPathComponent)
                        .font(AppTheme.Typography.caption)
                        .foregroundStyle(AppTheme.Palette.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(model.libraryURL.path)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
        }
        .background(AppTheme.Palette.sidebar)
    }

    @ViewBuilder
    private var contextNavigation: some View {
        if model.destination.isLibraryWorkspace {
            sectionHeader("筛选")
            SidebarRow(title: "全部壁纸", icon: "square.grid.2x2", isSelected: model.destination == .all, trailing: "\(visibleItems.count)") {
                model.destination = .all
            }
            SidebarRow(title: "图片", icon: "photo", isSelected: model.destination == .images, trailing: "\(count(of: .image))") { model.destination = .images }
            SidebarRow(title: "视频", icon: "film", isSelected: model.destination == .videos, trailing: "\(count(of: .video))") { model.destination = .videos }
            SidebarRow(title: "场景", icon: "cube.transparent", isSelected: model.destination == .scenes, trailing: "\(count(of: .scene))") { model.destination = .scenes }
            SidebarRow(title: "网页", icon: "safari", isSelected: model.destination == .web, trailing: "\(count(of: .web))") { model.destination = .web }
            SidebarRow(title: "收藏", icon: "star", isSelected: model.destination == .favorites, trailing: "\(visibleItems.filter(\.isFavorite).count)") { model.destination = .favorites }
            SidebarRow(title: "最近使用", icon: "clock", isSelected: model.destination == .recent) { model.destination = .recent }

            sectionHeader("分组") {
                Button { model.beginCreateGroup(for: []) } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(AppTheme.Palette.textSecondary)
                .help("新建分组")
            }
            let groupIDs = Set(model.groups.map(\.id))
            SidebarRow(
                title: WallpaperGroup.ungroupedName,
                icon: "tray",
                isSelected: model.destination == .ungrouped,
                trailing: "\(visibleItems.filter { $0.isUngrouped(in: groupIDs) }.count)"
            ) {
                model.destination = .ungrouped
            }
            ForEach(model.groups) { group in
                SidebarRow(
                    title: group.displayName,
                    icon: "folder",
                    isSelected: model.destination == .group(group.id),
                    trailing: "\(groupCount(group.id))"
                ) {
                    model.destination = .group(group.id)
                }
            }
        } else if model.destination.isDisplayWorkspace {
            sectionHeader("已连接显示器")
            SidebarRow(
                title: "总览",
                icon: "rectangle.grid.2x2",
                isSelected: model.destination == .displaysOverview,
                trailing: "\(model.displayRows.count)"
            ) {
                model.destination = .displaysOverview
            }
            ForEach(model.displayRows) { display in
                SidebarRow(
                    title: display.name,
                    icon: display.isConnected ? "display" : "display.trianglebadge.exclamationmark",
                    isSelected: model.destination == .display(display.id),
                    trailing: display.isConnected ? nil : "断开",
                    trailingColor: AppTheme.Palette.warning,
                    statusDot: display.isConnected ? AppTheme.Palette.applied : AppTheme.Palette.warning
                ) {
                    model.destination = .display(display.id)
                }
            }
        } else if model.destination.isQueueWorkspace {
            sectionHeader("队列") {
                Button { model.beginCreateQueue() } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(AppTheme.Palette.textSecondary)
                .help("新建播放队列")
            }
            ForEach(model.queueLibrary) { queue in
                SidebarRow(
                    title: queue.name,
                    icon: queueIcon(queue),
                    isSelected: model.destination == .queue(queue.id),
                    trailing: "\(visibleWallpaperCount(queue))"
                ) {
                    model.destination = .queue(queue.id)
                }
            }
        }
    }

    private var visibleItems: [WallpaperItem] {
        model.wallpapers.filter { model.isWallpaperVisible($0) }
    }

    private var contextTitle: String {
        if model.destination.isDisplayWorkspace { return "显示器" }
        if model.destination.isQueueWorkspace { return "播放队列" }
        return "壁纸库"
    }

    private func count(of type: WallpaperType) -> Int {
        visibleItems.filter { $0.type == type }.count
    }

    private func groupCount(_ groupID: UUID) -> Int {
        visibleItems.filter { $0.groupID == groupID }.count
    }

    private func visibleWallpaperCount(_ queue: PlaybackQueue) -> Int {
        queue.wallpaperIDs.filter { id in
            model.wallpapers.first(where: { $0.id == id }).map(model.isWallpaperVisible) ?? false
        }.count
    }

    private func queueIcon(_ queue: PlaybackQueue) -> String {
        if queue.isDefault { return "star" }
        return model.queueKind(queue) == .hidden ? "eye.slash" : "list.bullet.rectangle"
    }

    private func sectionHeader<Accessory: View>(
        _ title: String,
        @ViewBuilder accessory: () -> Accessory = { EmptyView() }
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ThemeHairline()
                .padding(.horizontal, 4)
                .padding(.top, 14)
            HStack(spacing: 8) {
                Text(title)
                    .font(AppTheme.Typography.section)
                    .tracking(0.6)
                    .foregroundStyle(AppTheme.Palette.textTertiary)
                Spacer(minLength: 0)
                accessory()
            }
            .padding(.horizontal, 8)
            .padding(.top, 10)
            .padding(.bottom, 4)
        }
    }
}

private struct SidebarRow: View {
    let title: String
    let icon: String
    let isSelected: Bool
    var trailing: String? = nil
    var trailingColor: Color = AppTheme.Palette.textTertiary
    var statusDot: Color? = nil
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(isSelected ? AppTheme.Palette.accent : Color.clear)
                    .frame(width: 2, height: 15)
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isSelected ? AppTheme.Palette.accent : AppTheme.Palette.textSecondary)
                    .frame(width: 16)
                Text(title)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? AppTheme.Palette.text : AppTheme.Palette.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let statusDot {
                    Circle()
                        .fill(statusDot)
                        .frame(width: 4, height: 4)
                }
                if let trailing {
                    Text(trailing)
                        .font(AppTheme.Typography.mono(9.5))
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? AppTheme.Palette.accent : trailingColor)
                }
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

private struct WorkspaceContentView: View {
    @ObservedObject var model: LibraryViewModel
    var compactDetailsAction: (() -> Void)?

    var body: some View {
        switch model.destination {
        case .displaysOverview:
            DisplaysOverviewView(model: model)
        case .display(let displayID):
            DisplayWorkspaceView(model: model, displayID: displayID)
        case .queue(let queueID):
            QueueWorkspaceView(model: model, queueID: queueID)
        case .workshop:
            EmptyView()
        default:
            LibraryContentView(model: model, compactDetailsAction: compactDetailsAction)
        }
    }
}

private struct LibraryContentView: View {
    @ObservedObject var model: LibraryViewModel
    var compactDetailsAction: (() -> Void)? = nil
    @State private var isDropTargeted = false
    @State private var showingBatchRemoveConfirmation = false

    private func gridColumns(_ layout: WallpaperLibraryGridLayout) -> [GridItem] {
        Array(
            repeating: GridItem(
                .fixed(CGFloat(layout.tileWidth)),
                spacing: CGFloat(layout.horizontalSpacing)
            ),
            count: layout.columns
        )
    }

    var body: some View {
        libraryBody
    }

    @ViewBuilder
    private var libraryBody: some View {
        VStack(spacing: 0) {
            libraryHeader

            ThemeHairline()
            LibraryTagFilterBar(model: model)
            ThemeHairline()

            if model.filteredWallpapers.isEmpty {
                EmptyLibraryView(
                    hasItems: !model.wallpapers.isEmpty,
                    importAction: { model.importWallpapers() },
                    importURLAction: { model.isWebURLImportPresented = true },
                    importWorkshopAction: { model.openWorkshopWorkspace() },
                    clearFiltersAction: { model.clearLibraryFilters() }
                )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { proxy in
                    Group {
                        if model.layout == .grid {
                            let layout = WallpaperLibraryPageLayout.grid(
                                availableWidth: Double(proxy.size.width),
                                availableHeight: Double(proxy.size.height)
                            )
                            ScrollView {
                                LazyVGrid(
                                    columns: gridColumns(layout),
                                    spacing: CGFloat(layout.verticalSpacing)
                                ) {
                                    ForEach(model.visibleWallpapers) { item in
                                        WallpaperCard(
                                            item: item,
                                            isSelected: model.isSelectionMode
                                                ? model.selectedWallpaperIDs.contains(item.id)
                                                : item.id == model.selectedWallpaperID,
                                            selectionMode: model.isSelectionMode,
                                            appliedDisplays: model.appliedDisplayNames(for: item)
                                        ) {
                                            if model.isSelectionMode {
                                                model.toggleSelection(for: item)
                                            } else {
                                                model.selectedWallpaperID = item.id
                                            }
                                        } favoriteAction: {
                                            model.toggleFavorite(item)
                                        }
                                        .contextMenu {
                                            WallpaperContextMenu(model: model, item: item)
                                        }
                                    }
                                }
                                .padding(CGFloat(WallpaperLibraryPageLayout.contentPadding))
                            }
                        } else {
                            List(model.visibleWallpapers) { item in
                                WallpaperListRow(
                                    item: item,
                                    isSelected: model.isSelectionMode
                                        ? model.selectedWallpaperIDs.contains(item.id)
                                        : item.id == model.selectedWallpaperID,
                                    selectionMode: model.isSelectionMode,
                                    appliedDisplays: model.appliedDisplayNames(for: item)
                                ) {
                                    if model.isSelectionMode {
                                        model.toggleSelection(for: item)
                                    } else {
                                        model.selectedWallpaperID = item.id
                                    }
                                } favoriteAction: {
                                    model.toggleFavorite(item)
                                }
                                .contextMenu {
                                    WallpaperContextMenu(model: model, item: item)
                                }
                            }
                            .listStyle(.inset)
                            .scrollContentBackground(.hidden)
                            .background(AppTheme.Palette.canvas)
                        }
                    }
                    .onAppear { updatePagination(for: proxy.size) }
                    .onChange(of: proxy.size) { size in
                        updatePagination(for: size)
                    }
                    .onChange(of: model.layout) { _ in
                        updatePagination(for: proxy.size)
                    }
                }
            }

            if !model.filteredWallpapers.isEmpty {
                ThemeHairline()
                paginationBar
            }
        }
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: $isDropTargeted) { providers in
            model.importDroppedFiles(from: providers)
            return true
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .stroke(AppTheme.Palette.accent, style: StrokeStyle(lineWidth: 2, dash: [8]))
                    .padding(10)
                    .overlay {
                        Text("松开以导入壁纸")
                            .font(.headline)
                            .padding(14)
                            .background(.regularMaterial, in: Capsule())
                    }
            }
        }
        .confirmationDialog("删除选中的壁纸？", isPresented: $showingBatchRemoveConfirmation, titleVisibility: .visible) {
            Button("删除", role: .destructive) { model.removeSelectedWallpapers() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("应用库副本会被删除；外部文件引用只删除 WallpaperMac 中的记录，不会删除原文件。")
        }
    }

    private var libraryHeader: some View {
        GeometryReader { proxy in
            let compact = proxy.size.width < 870
            HStack(spacing: compact ? 8 : 10) {
                headerTitle(compact: compact)
                Spacer(minLength: 8)
                if model.isSelectionMode {
                    selectionModeControls
                } else if compact {
                    compactBrowseControls
                } else {
                    fullBrowseControls
                }
            }
            .padding(.horizontal, compact ? 16 : 20)
            .frame(width: proxy.size.width, height: MainWindowMetrics.libraryHeaderHeight)
        }
        .frame(height: MainWindowMetrics.libraryHeaderHeight)
    }

    private func headerTitle(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(AppTheme.Typography.pageTitle)
                .foregroundStyle(AppTheme.Palette.text)
                .lineLimit(1)
            Text(headerSubtitle(compact: compact))
                .font(AppTheme.Typography.caption)
                .monospacedDigit()
                .foregroundStyle(AppTheme.Palette.textSecondary)
                .lineLimit(1)
        }
        .frame(width: compact ? 120 : 130, alignment: .leading)
    }

    private func headerSubtitle(compact: Bool) -> String {
        if model.isSelectionMode {
            return "已选 \(model.selectedWallpaperIDs.count) / \(model.filteredWallpapers.count) 项"
        }
        let page = max(model.totalPageCount, 1)
        if compact {
            return "\(model.filteredWallpapers.count) 项　\(model.currentPage)/\(page) 页"
        }
        return "\(model.filteredWallpapers.count) 个资源　第 \(model.currentPage) / \(page) 页"
    }

    @ViewBuilder
    private var selectionModeControls: some View {
        Button("全选") { model.selectAllFiltered() }
            .buttonStyle(.borderless)
            .font(AppTheme.Typography.caption)
            .foregroundStyle(AppTheme.Palette.textSecondary)
        Button("清空") { model.clearSelection() }
            .buttonStyle(.borderless)
            .font(AppTheme.Typography.caption)
            .foregroundStyle(AppTheme.Palette.textSecondary)
        Menu {
            Button(WallpaperGroup.ungroupedName) { model.assignSelected(to: nil) }
            if !model.groups.isEmpty {
                Divider()
                ForEach(model.groups) { group in
                    Button(group.displayName) { model.assignSelected(to: group.id) }
                }
            }
            Divider()
            Button("新建分组…") { model.beginCreateGroup(for: model.selectedWallpaperIDs) }
        } label: {
            Label("分组", systemImage: "folder")
                .font(AppTheme.Typography.caption)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        Button("删除", role: .destructive) {
            showingBatchRemoveConfirmation = true
        }
        .buttonStyle(QuietButtonStyle(compact: true))
        .tint(AppTheme.Palette.danger)
        .disabled(model.selectedWallpaperIDs.isEmpty)
        .fixedSize()
        Button("完成") {
            model.clearSelection()
            model.isSelectionMode = false
        }
        .buttonStyle(AccentActionButtonStyle(compact: true))
        .fixedSize()
    }

    @ViewBuilder
    private var fullBrowseControls: some View {
        ThemeSearchField(placeholder: "搜索壁纸", text: $model.searchText, width: 150)
        filterMenu {
            ThemeMenuLabel(title: "筛选", systemImage: "line.3.horizontal.decrease.circle")
        }
        sortMenu {
            ThemeMenuLabel(title: model.sortOrder.title, systemImage: "arrow.up.arrow.down")
        }
        ThemeViewModeSwitch(layout: $model.layout)
        Button { model.isSelectionMode = true } label: {
            Label("批量管理", systemImage: "checklist")
                .font(AppTheme.Typography.caption)
        }
        .buttonStyle(.borderless)
        .foregroundStyle(AppTheme.Palette.textSecondary)
        .fixedSize()
        addWallpaperMenu(compact: false)
    }

    @ViewBuilder
    private var compactBrowseControls: some View {
        ThemeSearchField(placeholder: "搜索", text: $model.searchText, width: 130)
        filterMenu {
            ThemeMenuLabel(title: nil, systemImage: "line.3.horizontal.decrease.circle")
        }
        sortMenu {
            ThemeMenuLabel(title: nil, systemImage: "arrow.up.arrow.down")
        }
        ThemeViewModeSwitch(layout: $model.layout)
        if model.selectedWallpaper != nil, let compactDetailsAction {
            ThemeIconButton(systemName: "sidebar.right", help: "查看壁纸详情") {
                compactDetailsAction()
            }
        }
        ThemeIconButton(systemName: "checklist", help: "批量管理") {
            model.isSelectionMode = true
        }
        addWallpaperMenu(compact: true)
    }

    private func addWallpaperMenu(compact: Bool) -> some View {
        Menu {
            Button("导入文件或文件夹") { model.importWallpapers() }
            Button("导入网址") { model.isWebURLImportPresented = true }
            Button("浏览 Steam 创意工坊…") { model.openWorkshopWorkspace() }
        } label: {
            if compact {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(AppTheme.Palette.canvas)
                    .frame(width: 24, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(AppTheme.Palette.accent)
                    )
            } else {
                HStack(spacing: 5) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                    Text("添加壁纸")
                        .font(.system(size: 12, weight: .semibold))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7, weight: .semibold))
                        .opacity(0.7)
                }
                .foregroundStyle(AppTheme.Palette.canvas)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: AppTheme.Metrics.controlCorner, style: .continuous)
                        .fill(AppTheme.Palette.accent)
                )
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("添加壁纸")
    }

    private func filterMenu<MenuLabel: View>(@ViewBuilder label: () -> MenuLabel) -> some View {
        Menu {
            Picker("类型", selection: $model.selectedType) {
                Text("全部类型").tag(nil as WallpaperType?)
                Text("图片").tag(WallpaperType?.some(.image))
                Text("视频").tag(WallpaperType?.some(.video))
                Text("网页").tag(WallpaperType?.some(.web))
                Text("场景").tag(WallpaperType?.some(.scene))
            }
            Divider()
            Picker("状态", selection: $model.statusFilter) {
                ForEach(WallpaperStatusFilter.allCases) { filter in
                    Text(filter.title).tag(filter)
                }
            }
        } label: {
            label()
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("筛选类型和状态")
    }

    private func sortMenu<MenuLabel: View>(@ViewBuilder label: () -> MenuLabel) -> some View {
        Menu {
            Picker("排序", selection: $model.sortOrder) {
                ForEach(WallpaperSortOrder.allCases) { order in
                    Text(order.title).tag(order)
                }
            }
        } label: {
            label()
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("排序：\(model.sortOrder.title)")
    }

    private func updatePagination(for size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        switch model.layout {
        case .grid:
            let layout = WallpaperLibraryPageLayout.grid(
                availableWidth: Double(size.width),
                availableHeight: Double(size.height)
            )
            model.updatePaginationPageSize(layout.pageSize)
        case .list:
            model.updatePaginationPageSize(
                WallpaperLibraryPageLayout.listPageSize(availableHeight: Double(size.height))
            )
        }
    }

    private var paginationBar: some View {
        HStack(spacing: 10) {
            Text("本页 \(model.visibleWallpapers.count) 项")
                .font(AppTheme.Typography.mono(9.5))
                .foregroundStyle(AppTheme.Palette.textSecondary)
                .frame(minWidth: 72, alignment: .leading)

            Spacer()

            Button {
                model.goToPage(1)
            } label: {
                Image(systemName: "backward.end")
                    .font(.system(size: 9, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(AppTheme.Palette.textSecondary)
            .disabled(model.currentPage <= 1)
            .help("第一页")

            Button {
                model.goToPage(model.currentPage - 1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 9, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(AppTheme.Palette.textSecondary)
            .disabled(model.currentPage <= 1)
            .help("上一页")

            ForEach(model.pageNumbers, id: \.self) { page in
                PageNumberButton(
                    page: page,
                    isCurrent: page == model.currentPage,
                    action: { model.goToPage(page) }
                )
            }

            Button {
                model.goToPage(model.currentPage + 1)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(AppTheme.Palette.textSecondary)
            .disabled(model.currentPage >= model.totalPageCount)
            .help("下一页")

            Button {
                model.goToPage(model.totalPageCount)
            } label: {
                Image(systemName: "forward.end")
                    .font(.system(size: 9, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(AppTheme.Palette.textSecondary)
            .disabled(model.currentPage >= model.totalPageCount)
            .help("最后一页")

            Spacer()

            Text("第 \(model.currentPage) / \(model.totalPageCount) 页")
                .font(AppTheme.Typography.mono(9.5))
                .foregroundStyle(AppTheme.Palette.textSecondary)
                .frame(minWidth: 72, alignment: .trailing)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(AppTheme.Palette.panel.opacity(0.7))
    }

    private var title: String {
        switch model.destination {
        case .workshop: return "创意工坊"
        case .all: return "全部壁纸"
        case .images: return "图片"
        case .videos: return "视频"
        case .scenes: return "场景"
        case .web: return "网页"
        case .favorites: return "收藏"
        case .recent: return "最近使用"
        case .ungrouped: return WallpaperGroup.ungroupedName
        case .group(let id): return model.groups.first(where: { $0.id == id })?.displayName ?? "分组"
        case .displaysOverview: return "显示器"
        case .display(let id): return model.displayRows.first(where: { $0.id == id })?.name ?? "显示器"
        case .queue(let id): return model.queueLibrary.first(where: { $0.id == id })?.name ?? "播放队列"
        }
    }
}

private struct PageNumberButton: View {
    let page: Int
    let isCurrent: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text("\(page)")
                .font(AppTheme.Typography.mono(10, weight: isCurrent ? .semibold : .regular))
                .frame(width: 26, height: 24)
                .foregroundStyle(isCurrent ? AppTheme.Palette.accent : AppTheme.Palette.textSecondary)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isCurrent ? AppTheme.Palette.accentWash : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .stroke(
                            isCurrent ? AppTheme.Palette.accent.opacity(0.45) : Color.clear,
                            lineWidth: 1
                        )
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("第 \(page) 页")
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}

private struct WallpaperListRow: View {
    let item: WallpaperItem
    let isSelected: Bool
    let selectionMode: Bool
    let appliedDisplays: [String]
    let selectAction: () -> Void
    let favoriteAction: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            if isSelected {
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(AppTheme.Palette.accent)
                    .frame(width: 2, height: 32)
            }
            if selectionMode {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(
                        isSelected
                            ? AppTheme.Palette.accent
                            : AppTheme.Palette.textSecondary
                    )
            }
            ThumbnailView(item: item)
                .frame(width: 110, height: 68)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .stroke(AppTheme.Palette.hairline, lineWidth: 1)
                )
            VStack(alignment: .leading, spacing: 3) {
                Text(item.name)
                    .font(AppTheme.Typography.bodyMedium)
                    .foregroundStyle(AppTheme.Palette.text)
                    .lineLimit(1)
                HStack(spacing: 5) {
                    Image(systemName: iconName)
                        .font(.system(size: 9, weight: .medium))
                    Text(typeName)
                        .font(AppTheme.Typography.micro)
                    if let detailText {
                        Text(detailText)
                            .font(AppTheme.Typography.mono(9))
                            .foregroundStyle(AppTheme.Palette.textTertiary)
                    }
                }
                .foregroundStyle(AppTheme.Palette.textSecondary)
                statusLine
            }
            Spacer(minLength: 8)
            Button(action: favoriteAction) {
                Image(systemName: item.isFavorite ? "star.fill" : "star")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(
                        item.isFavorite
                            ? AppTheme.Palette.accent
                            : AppTheme.Palette.textSecondary
                    )
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help(item.isFavorite ? "取消收藏" : "收藏壁纸")
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 4)
        .contentShape(Rectangle())
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(isSelected ? AppTheme.Palette.accentWash : Color.clear)
        )
        .onTapGesture(perform: selectAction)
    }

    @ViewBuilder
    private var statusLine: some View {
        if item.availability != .available {
            Label(availabilityLabel(item.availability), systemImage: "exclamationmark.triangle.fill")
                .font(AppTheme.Typography.micro)
                .foregroundStyle(AppTheme.Palette.danger)
        } else if item.isHidden {
            Label("已隐藏", systemImage: "eye.slash")
                .font(AppTheme.Typography.micro)
                .foregroundStyle(AppTheme.Palette.warning)
        } else if !appliedDisplays.isEmpty {
            HStack(spacing: 4) {
                ThemeStatusDot(color: AppTheme.Palette.applied, size: 4)
                Text(appliedDisplays.joined(separator: "、"))
                    .font(AppTheme.Typography.micro)
                    .foregroundStyle(AppTheme.Palette.applied)
                    .lineLimit(1)
            }
        } else {
            Text(sourceLabel)
                .font(AppTheme.Typography.micro)
                .foregroundStyle(AppTheme.Palette.textTertiary)
        }
    }

    private var detailText: String? {
        if let width = item.metadata?.pixelWidth,
           let height = item.metadata?.pixelHeight,
           width > 0, height > 0 {
            return "\(width)×\(height)"
        }
        if let fileExtension = item.metadata?.fileExtension, !fileExtension.isEmpty {
            return fileExtension.uppercased()
        }
        return nil
    }

    private var sourceLabel: String {
        if !item.sourceURL.isFileURL { return "远程网址" }
        if item.entryURL != nil { return "HTML 项目" }
        return item.storageMode == .managedCopy ? "应用库副本" : "外部引用"
    }

    private var iconName: String {
        switch item.type { case .image: return "photo"; case .video: return "film"; case .web: return "safari"; case .scene: return "cube.transparent" }
    }

    private var typeName: String {
        switch item.type { case .image: return "图片"; case .video: return "视频"; case .web: return "网页"; case .scene: return "场景" }
    }

    private func availabilityLabel(_ availability: WallpaperAvailability) -> String {
        switch availability {
        case .available: return "可用"
        case .importing: return "导入中"
        case .missing: return "已失效"
        case .unsupported: return "不支持"
        case .permissionDenied: return "无权限"
        }
    }
}

private struct WallpaperCard: View {
    let item: WallpaperItem
    let isSelected: Bool
    let selectionMode: Bool
    let appliedDisplays: [String]
    let selectAction: () -> Void
    let favoriteAction: () -> Void
    @State private var isHovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .topTrailing) {
                WallpaperPreviewFrame {
                    ThumbnailView(item: item)
                }
                .clipShape(RoundedRectangle(cornerRadius: AppTheme.Metrics.cardCorner, style: .continuous))
                .themeCardBorder(isSelected: isSelected, isHovering: isHovering)
                .overlay(alignment: .topLeading) {
                    if selectionMode {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(
                                isSelected
                                    ? AppTheme.Palette.accent
                                    : AppTheme.Palette.text.opacity(0.85)
                            )
                            .background(
                                Circle()
                                    .fill(AppTheme.Palette.canvas.opacity(0.7))
                                    .frame(width: 20, height: 20)
                            )
                            .padding(8)
                    }
                }
                Button(action: favoriteAction) {
                    Image(systemName: item.isFavorite ? "star.fill" : "star")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(
                            item.isFavorite
                                ? AppTheme.Palette.accent
                                : AppTheme.Palette.textSecondary
                        )
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(AppTheme.Palette.canvas.opacity(0.72)))
                        .overlay(Circle().stroke(AppTheme.Palette.hairline, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .padding(8)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(item.name)
                    .font(AppTheme.Typography.bodyMedium)
                    .foregroundStyle(AppTheme.Palette.text)
                    .lineLimit(1)
                HStack(spacing: 4) {
                    Image(systemName: iconName)
                        .font(.system(size: 9, weight: .medium))
                    Text(typeName)
                        .font(AppTheme.Typography.micro)
                    Spacer(minLength: 4)
                    if let detailText {
                        Text(detailText)
                            .font(AppTheme.Typography.mono(9))
                            .foregroundStyle(AppTheme.Palette.textTertiary)
                            .lineLimit(1)
                    }
                }
                .foregroundStyle(AppTheme.Palette.textSecondary)
                statusLine
            }
            // Reserve a stable text block so every card has the same height
            // and the dynamic page capacity matches what is actually visible.
            .frame(
                height: CGFloat(WallpaperLibraryPageLayout.cardTextHeight),
                alignment: .topLeading
            )
            .padding(.top, CGFloat(WallpaperLibraryPageLayout.cardTextSpacing))
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: selectAction)
        .onHover { isHovering = $0 }
    }

    @ViewBuilder
    private var statusLine: some View {
        if item.availability != .available {
            Label(availabilityLabel(item.availability), systemImage: "exclamationmark.triangle.fill")
                .font(AppTheme.Typography.micro)
                .foregroundStyle(AppTheme.Palette.danger)
                .lineLimit(1)
        } else if item.isHidden {
            Label("已隐藏", systemImage: "eye.slash")
                .font(AppTheme.Typography.micro)
                .foregroundStyle(AppTheme.Palette.warning)
        } else if !appliedDisplays.isEmpty {
            HStack(spacing: 4) {
                ThemeStatusDot(color: AppTheme.Palette.applied, size: 4)
                Text(appliedDisplays.joined(separator: "、"))
                    .font(AppTheme.Typography.micro)
                    .foregroundStyle(AppTheme.Palette.applied)
                    .lineLimit(1)
            }
        } else {
            EmptyView()
        }
    }

    private var detailText: String? {
        if let width = item.metadata?.pixelWidth,
           let height = item.metadata?.pixelHeight,
           width > 0, height > 0 {
            return "\(width)×\(height)"
        }
        if let fileExtension = item.metadata?.fileExtension, !fileExtension.isEmpty {
            return fileExtension.uppercased()
        }
        switch item.type {
        case .web: return item.sourceURL.isFileURL ? "HTML" : "URL"
        case .scene: return "Scene"
        default: return nil
        }
    }

    private func availabilityLabel(_ availability: WallpaperAvailability) -> String {
        switch availability {
        case .available: return "可用"
        case .importing: return "导入中"
        case .missing: return "已失效"
        case .unsupported: return "不支持"
        case .permissionDenied: return "无权限"
        }
    }

    private var iconName: String {
        switch item.type { case .image: return "photo"; case .video: return "film"; case .web: return "safari"; case .scene: return "cube.transparent" }
    }

    private var typeName: String {
        switch item.type { case .image: return "图片"; case .video: return "视频"; case .web: return "网页"; case .scene: return "场景" }
    }
}

struct WallpaperPreviewFrame<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        // Use a geometry-bearing color as the sizing source. Applying
        // aspectRatio directly to ThumbnailView lets a portrait thumbnail
        // contribute its intrinsic height and can make the preview vertical.
        Color.black
            .frame(maxWidth: .infinity)
            .aspectRatio(CGFloat(WallpaperPreviewLayout.aspectRatio), contentMode: .fit)
            .overlay {
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .clipped()
    }
}

private struct ThumbnailRevisionKey: EnvironmentKey {
    static let defaultValue = 0
}

private extension EnvironmentValues {
    var thumbnailRevision: Int {
        get { self[ThumbnailRevisionKey.self] }
        set { self[ThumbnailRevisionKey.self] = newValue }
    }
}

struct ThumbnailView: View {
    let item: WallpaperItem
    @Environment(\.displayScale) private var displayScale
    @Environment(\.thumbnailRevision) private var revision
    @State private var preview: (id: String, image: CGImage)?

    var body: some View {
        GeometryReader { geometry in
            let targetSize = CGSize(
                width: max(0, geometry.size.width * displayScale),
                height: max(0, geometry.size.height * displayScale)
            )
            let request = previewRequestID(targetPixelSize: targetSize)
            ZStack {
                if let preview, preview.id == request {
                    Image(decorative: preview.image, scale: displayScale, orientation: .up)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    LinearGradient(
                        colors: [AppTheme.Palette.raised, AppTheme.Palette.panel],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    Image(systemName: iconName)
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(AppTheme.Palette.textTertiary)
                    if item.type != .image {
                        Text(item.type == .video ? "视频" : (item.type == .scene ? "Scene" : (item.sourceURL.isFileURL ? "HTML" : "URL")))
                            .font(AppTheme.Typography.caption)
                            .foregroundStyle(AppTheme.Palette.textTertiary)
                            .padding(.top, 58)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task(id: request) {
                guard targetSize.width >= 1,
                      targetSize.height >= 1,
                      item.availability == .available,
                      let url = previewURL else {
                    preview = nil
                    return
                }
                preview = nil
                let image = await ThumbnailCache.shared.image(at: url, targetPixelSize: targetSize)
                guard !Task.isCancelled else { return }
                preview = image.map { (request, $0) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
        .clipped()
    }

    private var previewURL: URL? {
        guard item.availability == .available else { return nil }
        if let thumbnailURL = item.thumbnailURL {
            return thumbnailURL
        }
        return item.type == .image ? item.sourceURL : nil
    }

    private func previewRequestID(targetPixelSize: CGSize) -> String {
        let url = previewURL?.path ?? "unavailable"
        return "\(revision)|\(item.id.uuidString)|\(url)|\(item.availability.rawValue)|\(item.metadata?.fileSizeBytes ?? -1)|\(Int(ceil(max(targetPixelSize.width, targetPixelSize.height))))"
    }

    private var iconName: String {
        switch item.type { case .image: return "photo"; case .video: return "film"; case .web: return "safari"; case .scene: return "cube.transparent" }
    }
}

private struct WebWallpaperURLImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    let onImport: (URL) -> Void

    private var candidateURL: URL? {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              WebWallpaperURL.isValid(url) else { return nil }
        return url
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("添加网页壁纸")
                .font(.title2.weight(.semibold))
            TextField("https://example.com", text: $address)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("网页地址")
            Text("支持 HTTP 和 HTTPS。网址以明文保存在壁纸库中，网页会运行网站脚本；请勿使用含敏感令牌的网址，只添加可信网站。")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("添加") {
                    guard let candidateURL else { return }
                    onImport(candidateURL)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(candidateURL == nil)
            }
        }
        .padding(24)
        .frame(width: 460)
    }
}

private struct ImportSheet: View {
    @ObservedObject var model: LibraryViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var selectedEntry: URL?
    @State private var selectedStorageMode: StorageMode = .managedCopy

    private var candidates: [URL] { model.pendingWebEntryCandidates }

    private var webProject: URL? {
        let webProjects = model.pendingImportCandidates.compactMap { candidate -> URL? in
            guard candidate.type == .web, candidate.url.isExistingDirectory else { return nil }
            return candidate.url
        }
        guard webProjects.count == 1 else { return nil }
        return webProjects.first
    }

    private func importType(for url: URL) -> WallpaperType? {
        model.pendingImportCandidates.first(where: { $0.url == url })?.type
    }

    private func importCandidate(for url: URL) -> WallpaperImportCandidate? {
        model.pendingImportCandidates.first(where: { $0.url == url })
    }

    private var requiresEntrySelection: Bool {
        webProject != nil && candidates.count > 1
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("导入壁纸")
                .font(.title2.weight(.semibold))
            Text("确认素材、存储策略和网页入口后再开始导入。")
                .font(.callout)
                .foregroundStyle(.secondary)

            GroupBox("扫描结果") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(model.pendingImportURLs, id: \.self) { url in
                        HStack(spacing: 8) {
                            let type = importType(for: url)
                            Image(systemName: icon(for: type))
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(url.lastPathComponent)
                                    .font(.callout)
                                    .lineLimit(1)
                                Text(typeDescription(for: type))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if let candidate = importCandidate(for: url) {
                                    Text("范围：\(candidate.scopeURL.path)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                    if let count = candidate.fileCount, let bytes = candidate.estimatedBytes {
                                        Text("\(count) 个文件 · \(ByteCountFormatter().string(fromByteCount: bytes))")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            Spacer()
                            if model.isImportInspectionInProgress {
                                ProgressView()
                                    .controlSize(.small)
                            } else if type == nil {
                                Text("不支持")
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.Palette.danger)
                            } else {
                                Text("待导入")
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.Palette.applied)
                            }
                        }
                    }
                }
                .padding(.vertical, 4)
            }

            Text("单个 HTML 只处理所选文件；需要相对 CSS、JS 或其他资源时，请显式导入整个项目目录。")
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker("存储策略", selection: $selectedStorageMode) {
                Text("复制到应用库").tag(StorageMode.managedCopy)
                Text("引用原文件").tag(StorageMode.externalReference)
            }
            .pickerStyle(.radioGroup)
            Text(selectedStorageMode == .managedCopy
                 ? "应用会将素材复制到当前壁纸库，原文件移动后仍可正常使用。"
                 : "应用直接引用原文件，文件移动或删除后需要重新定位。")
                .font(.caption)
                .foregroundStyle(.secondary)

            if requiresEntrySelection {
                GroupBox("网页入口") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("这个项目包含多个 HTML 文件，请选择启动时加载的入口页面。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Picker("入口文件", selection: $selectedEntry) {
                            ForEach(candidates, id: \.self) { candidate in
                                Text(relativePath(candidate)).tag(Optional(candidate))
                            }
                        }
                        .labelsHidden()
                    }
                    .padding(.vertical, 4)
                }
            }

            HStack {
                Spacer()
                Button("取消") {
                    model.cancelImport()
                    dismiss()
                }
                Button("开始导入") {
                    model.importURLs(model.pendingImportURLs, entryURL: selectedEntry, storageMode: selectedStorageMode)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.pendingImportURLs.isEmpty || model.isImportInspectionInProgress || (requiresEntrySelection && selectedEntry == nil))
            }
        }
        .padding(24)
        .frame(width: 560)
        .groupBoxStyle(ThemeGroupBoxStyle())
        .onAppear {
            selectedStorageMode = model.storageMode
            selectedEntry = candidates.first
        }
        .onChange(of: candidates) { values in
            guard selectedEntry == nil else { return }
            selectedEntry = values.first
        }
    }

    private func icon(for type: WallpaperType?) -> String {
        switch type {
        case .image: return "photo"
        case .video: return "film"
        case .web: return "safari"
        case .scene: return "cube.transparent"
        case .none: return "questionmark.folder"
        }
    }

    private func typeDescription(for type: WallpaperType?) -> String {
        switch type {
        case .image: return "图片壁纸"
        case .video: return "视频壁纸"
        case .web: return "本地网页壁纸"
        case .scene: return "场景壁纸（播放主要媒体图层）"
        case .none: return "正在扫描…"
        }
    }

    private func relativePath(_ url: URL) -> String {
        guard let projectURL = webProject else { return url.lastPathComponent }
        let base = projectURL.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(base + "/") else { return url.lastPathComponent }
        return String(path.dropFirst(base.count + 1))
    }
}

private struct EmptyLibraryView: View {
    let hasItems: Bool
    let importAction: () -> Void
    let importURLAction: () -> Void
    var importWorkshopAction: (() -> Void)? = nil
    var clearFiltersAction: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 18) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(
                        AppTheme.Palette.hairline,
                        style: StrokeStyle(lineWidth: 1, dash: [5, 4])
                    )
                    .frame(width: 250, height: 140)
                Image(systemName: hasItems ? "magnifyingglass" : "plus")
                    .font(.system(size: 24, weight: .light))
                    .foregroundStyle(
                        hasItems
                            ? AppTheme.Palette.textTertiary
                            : AppTheme.Palette.accent
                    )
            }
            VStack(spacing: 6) {
                Text(hasItems ? "没有匹配的壁纸" : "壁纸库还是空的")
                    .font(AppTheme.Typography.display(21))
                    .foregroundStyle(AppTheme.Palette.text)
                Text(hasItems
                     ? "尝试修改搜索条件或筛选器"
                     : "拖入图片、视频或本地 HTML 项目，开始创建你的壁纸库")
                    .font(AppTheme.Typography.caption)
                    .foregroundStyle(AppTheme.Palette.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
            }
            if !hasItems {
                Menu {
                    Button("导入文件或文件夹", action: importAction)
                    Button("导入网址", action: importURLAction)
                    if let importWorkshopAction {
                        Button("浏览 Steam 创意工坊…", action: importWorkshopAction)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .semibold))
                        Text("添加第一张壁纸")
                            .font(.system(size: 12, weight: .semibold))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 7, weight: .semibold))
                            .opacity(0.7)
                    }
                    .foregroundStyle(AppTheme.Palette.canvas)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: AppTheme.Metrics.controlCorner, style: .continuous)
                            .fill(AppTheme.Palette.accent)
                    )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            } else if let clearFiltersAction {
                Button("清除筛选", action: clearFiltersAction)
                    .buttonStyle(QuietButtonStyle())
            }
        }
        .padding(40)
    }
}
