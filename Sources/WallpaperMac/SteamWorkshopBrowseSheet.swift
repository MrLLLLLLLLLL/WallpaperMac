import SwiftUI
import AppKit
import WallpaperMacCore

private enum WorkshopBrowseCardSize: String, CaseIterable, Identifiable {
    case small
    case medium
    case large

    var id: String { rawValue }

    var title: String {
        switch self {
        case .small: return "小"
        case .medium: return "中"
        case .large: return "大"
        }
    }

    var minimumWidth: CGFloat {
        switch self {
        case .small: return 122
        case .medium: return 170
        case .large: return 232
        }
    }

    var maximumWidth: CGFloat {
        switch self {
        case .small: return 180
        case .medium: return 228
        case .large: return 320
        }
    }

    var columnSpacing: CGFloat {
        switch self {
        case .small: return 10
        case .medium: return 12
        case .large: return 14
        }
    }

    var rowSpacing: CGFloat {
        switch self {
        case .small: return 12
        case .medium: return 14
        case .large: return 16
        }
    }
}

/// Wraps static Workshop tag chips across multiple rows in the narrow detail
/// inspector without clipping long labels.
private struct WorkshopTagFlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        arrange(width: proposal.width, subviews: subviews).size
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        let width = proposal.width ?? bounds.width
        let result = arrange(width: width, subviews: subviews)
        for (index, frame) in result.frames.enumerated() {
            subviews[index].place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(frame.size)
            )
        }
    }

    private func arrange(
        width: CGFloat?,
        subviews: Subviews
    ) -> (size: CGSize, frames: [CGRect]) {
        let limit = width ?? .infinity
        let measurementWidth = limit.isFinite ? limit : nil
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maximumRowWidth: CGFloat = 0

        for subview in subviews {
            let measured = subview.sizeThatFits(
                ProposedViewSize(width: measurementWidth, height: nil)
            )
            if x > 0 && x + measured.width > limit {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            frames.append(
                CGRect(x: x, y: y, width: measured.width, height: measured.height)
            )
            x += measured.width + spacing
            rowHeight = max(rowHeight, measured.height)
            maximumRowWidth = max(maximumRowWidth, x - spacing)
        }

        let resolvedWidth = limit.isFinite ? limit : maximumRowWidth
        return (
            CGSize(width: resolvedWidth, height: y + rowHeight),
            frames
        )
    }
}

/// Browse Wallpaper Engine Workshop wallpapers by type, then download and
/// import supported items. A saved Steam login enables direct Community queries.
struct SteamWorkshopBrowseSheet: View {
    @Environment(\.locale) private var systemLocale
    @ObservedObject var model: LibraryViewModel
    let isActive: Bool

    @AppStorage(SettingsKey.workshopBrowseLanguage)
    private var workshopBrowseLanguageRawValue = WorkshopBrowseLanguage.system.rawValue
    @AppStorage(SettingsKey.workshopBrowseCardSize)
    private var workshopCardSizeRawValue = WorkshopBrowseCardSize.small.rawValue
    @AppStorage(SettingsKey.workshopDownloadRetryLimit)
    private var workshopDownloadRetryLimit = WorkshopDownloadRetryPolicy.defaultRetryLimit
    @State private var searchText = ""
    @FocusState private var isSearchFocused: Bool
    // Presets can also have a normal type and are controlled independently.
    @State private var selectedKindFilters: Set<WorkshopKind> = []
    @State private var showPresets = false
    @State private var hiddenPresetLookup = false
    @State private var selectedAgeRatings: Set<WorkshopAgeRating> = []
    @State private var selectedTags: Set<String> = []
    @State private var selectedResolutionTags: Set<String> = []
    @State private var availableWorkshopTags: Set<String> = []
    @State private var isTypeSectionExpanded = true
    @State private var isAgeSectionExpanded = true
    @State private var isResolutionSectionExpanded = false
    @State private var isTagsSectionExpanded = false
    @State private var tagSearchText = ""
    @State private var resolutionSearchText = ""
    @State private var sort: WorkshopBrowseSort = .trending
    @State private var page = 1
    @State private var resultsScrollTrigger = 0
    @State private var items: [WorkshopBrowseItem] = []
    @State private var hasNext = false
    @State private var isLoading = false
    @State private var isLoadingDetails = false
    @State private var hasStartedSearchForActivation = false
    @State private var loadError: String?
    @State private var isNetworkLoadError = false
    @State private var reachedEndOfResults = false
    @State private var browseTask: Task<Void, Never>?
    @State private var prefetchTask: Task<Void, Never>?
    @State private var browseRequestID = UUID()
    @State private var lastSuccessfulPage = 1
    @State private var showDownloadLogin = false
    @State private var showCommunityLogin = false
    @ObservedObject var workshopSession = SteamWorkshopSession.shared
    /// Set when the login sheet finishes: success continues the pending download;
    /// cancel/close only dismisses the login sheet, leaving browse open.
    @State private var loginSheetCompleted = false
    @State private var pendingDownloadItem: WorkshopBrowseItem?
    /// Recovery retries only after an explicit login success, never a stale session marker.
    @State private var isSessionRecoveryLogin = false
    @State private var selected: WorkshopBrowseItem?
    @State private var fullDescription: (id: String, text: String)?
    @State private var downloadProgress: WorkshopDownloadProgress?
    @State private var isDownloading = false
    @State private var isCheckingDownloadLogin = false
    // An item can leave the queue and be added again before old callbacks arrive.
    @State private var loginAttempt = UUID()
    @State private var downloadAttempt = UUID()
    @State private var retryAttempt = UUID()
    @State private var isDownloadCancelling = false
    @State private var downloadFailures: [String: DownloadFailurePresentation] = [:]
    @State private var cancelledDownloadItemIDs: Set<String> = []
    @State private var downloadRetryPolicy = WorkshopDownloadRetryPolicy()
    @State private var activeDownloadItem: WorkshopBrowseItem?
    @State private var downloadQueue = WorkshopDownloadQueue()
    @State private var pausedDownloadItemID: String?
    @State private var queueNeedsLogin = false
    @State private var isDownloadQueueExpanded = false
    @State private var downloadTask: Task<Void, Never>?
    @State private var automaticRetryTask: Task<Void, Never>?
    @State private var automaticRetryItemID: String?
    @State private var stagingCleanupAfterCancellation: Set<String> = []
    @State private var isClosing = false
    @State private var searchDebounce: Task<Void, Never>?
    @State private var isCompactDetailPresented = false
    @State private var pendingNavigationDestination: SidebarDestination?

    private enum DownloadRecovery: Equatable {
        case relogin
        case retry
        case networkAndRetry
        case none
    }

    private struct DownloadFailurePresentation {
        let title: String
        let message: String
        let recovery: DownloadRecovery
    }

    private let loginService = SteamLoginService()

    private var workshopCardSize: WorkshopBrowseCardSize {
        WorkshopBrowseCardSize(rawValue: workshopCardSizeRawValue) ?? .small
    }

    private var configuredDownloadRetryLimit: Int {
        min(10, max(0, workshopDownloadRetryLimit))
    }

    private var automaticallySkippedDownloadIDs: Set<String> {
        Set(downloadQueue.items.compactMap { item in
            downloadRetryPolicy.isAutomaticallySkipped(item.id) ? item.id : nil
        })
    }

    private var nextRunnableDownloadItem: WorkshopBrowseItem? {
        downloadQueue.firstPending(excluding: automaticallySkippedDownloadIDs)
    }

    private var activeFilterCount: Int {
        (selectedKindFilters == Self.defaultKindFilters ? 0 : 1)
            + (showPresets ? 1 : 0)
            + selectedAgeRatings.count + selectedTags.count + selectedResolutionTags.count
            + (sort == .trending ? 0 : 1)
    }

    private static let defaultKindFilters: Set<WorkshopKind> = []

    private var hasTagFilterSelection: Bool {
        !selectedTags.isEmpty || !selectedResolutionTags.isEmpty
    }

    private var currentQuery: WorkshopBrowseQuery {
        WorkshopBrowseQuery(
            search: searchText.trimmingCharacters(in: .whitespacesAndNewlines),
            sort: sort,
            page: page,
            excludedKinds: [],
            kindFilters: selectedKindFilters,
            ageRatings: selectedAgeRatings,
            matchingAnyTags: selectedTags.union(selectedResolutionTags),
            showPresets: showPresets
        )
    }

    private var workshopBrowseLanguage: WorkshopBrowseLanguage {
        (WorkshopBrowseLanguage(rawValue: workshopBrowseLanguageRawValue) ?? .system)
            .resolved(using: systemLocale)
    }

    private func filterText(_ simplifiedChinese: String, _ english: String) -> String {
        workshopBrowseLanguage == .simplifiedChinese ? simplifiedChinese : english
    }

    private var hasPendingDownloadWork: Bool {
        isDownloading || isCheckingDownloadLogin || pendingDownloadItem != nil || !downloadQueue.isEmpty
    }

    var body: some View {
        GeometryReader { proxy in
            let compactLayout = proxy.size.width < 1_220
            VStack(spacing: 0) {
                header(isCompactLayout: compactLayout)
                VStack(alignment: .leading, spacing: 10) {
                    searchBar
                    filterBar
                    if activeFilterCount > 0 {
                        activeFilterStrip
                    }
                }
                .padding(.horizontal, compactLayout ? 14 : 20)
                .padding(.vertical, 10)

                ThemeHairline()

                HStack(spacing: 0) {
                    filterSidebar
                        .frame(width: proxy.size.width < 980 ? 184 : 220)
                    ThemeVerticalHairline()
                    resultsWorkspace
                    if !compactLayout {
                        ThemeVerticalHairline()
                        detailInspector
                    } else if isCompactDetailPresented {
                        ThemeVerticalHairline()
                        compactDetailPanel
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(AppTheme.Palette.canvas)
            .animation(.easeInOut(duration: 0.18), value: isCompactDetailPresented)
        }
        .tint(AppTheme.Palette.accent)
        .frame(
            minWidth: isActive ? 840 : 0,
            idealWidth: isActive ? 1280 : nil,
            maxWidth: .infinity,
            minHeight: isActive ? 540 : 0,
            idealHeight: isActive ? 760 : nil,
            maxHeight: .infinity
        )
        .task(id: isActive) {
            if isActive {
                if workshopSession.usingPublicFallback {
                    isClosing = false
                    workshopSession.resetClient()
                } else {
                    activateBrowse()
                }
            } else {
                deactivateBrowse()
            }
        }
        .onChange(of: model.workshopShutdownRequest) { _ in
            stopWorkshopWork()
        }
        .onChange(of: workshopSession.revision) { _ in
            // Neither old selections nor cached tags should survive a change
            // of account. The download queue is independent of browsing.
            deactivateBrowse()
            items = []
            selected = nil
            availableWorkshopTags = []
            isCompactDetailPresented = false
            if workshopSession.clearing { showCommunityLogin = false }
            if isActive && !isClosing && !workshopSession.clearing { activateBrowse() }
        }
        .onChange(of: model.workshopNavigationRequest) { _ in
            guard let destination = model.takePendingWorkshopDestination() else { return }
            requestCloseBrowse(to: destination)
        }
        .onDisappear {
            stopWorkshopWork()
        }
        .sheet(isPresented: $showCommunityLogin) {
            SteamCommunityLoginSheet(session: workshopSession)
        }
        .sheet(isPresented: $showDownloadLogin, onDismiss: {
            let attempt = loginAttempt
            guard !isClosing, pendingDownloadItem != nil, !isCheckingDownloadLogin else { return }
            Task { @MainActor in
                guard !isClosing, attempt == loginAttempt else { return }
                let succeeded = loginSheetCompleted
                let wasRecovery = isSessionRecoveryLogin
                loginSheetCompleted = false
                isSessionRecoveryLogin = false
                if wasRecovery {
                    // Session-expiry recovery: only an explicit login success
                    // may retry. A stale isLoggedIn must not trigger it, and
                    // cancel/orphaned dismissal keeps the error view visible.
                    if succeeded, let item = pendingDownloadItem {
                        pendingDownloadItem = nil
                        retryDownload(item)
                    } else {
                        let item = pendingDownloadItem
                        pendingDownloadItem = nil
                        if let item,
                           !downloadRetryPolicy.isAutomaticallySkipped(item.id) {
                            pausedDownloadItemID = item.id
                        }
                    }
                    return
                }
                if succeeded, let item = pendingDownloadItem {
                    pendingDownloadItem = nil
                    retryDownload(item)
                } else {
                    // Cancel or failed login: keep the browse sheet open and
                    // clear only the pending download.
                    pendingDownloadItem = nil
                    downloadProgress = nil
                    queueNeedsLogin = nextRunnableDownloadItem != nil
                }
            }
        }) {
            SteamLoginSheet(
                onLoggedIn: {
                    loginSheetCompleted = true
                },
                onCancelled: {
                    loginSheetCompleted = false
                }
            )
        }
    }

    // MARK: - Header / search / filters

    private func header(isCompactLayout: Bool) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Steam 创意工坊")
                    .font(AppTheme.Typography.display(20))
                    .foregroundStyle(AppTheme.Palette.text)
                Text(workshopSession.source == .steamCommunity &&
                     (workshopSession.state == .signedOut || workshopSession.state == .expired)
                     ? "Steam 社区 · 公开结果 · 第 \(page) 页"
                     : "Wallpaper Engine · 第 \(page) 页")
                    .font(AppTheme.Typography.caption)
                    .foregroundStyle(AppTheme.Palette.textSecondary)
            }
            Spacer()
            communityControls
            if isLoading || isLoadingDetails {
                ProgressView()
                    .controlSize(.small)
                    .help("正在更新结果")
            }
            if isCompactLayout, selected != nil {
                Button {
                    isCompactDetailPresented = true
                } label: {
                    Label("详情", systemImage: "sidebar.right")
                }
                .buttonStyle(QuietButtonStyle(compact: true))
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 16)
        .padding(.bottom, 12)
    }

    @ViewBuilder
    private var communityControls: some View {
        if workshopSession.usingPublicFallback {
            Button("公开结果 · 重试社区查询") { workshopSession.resetClient() }
                .buttonStyle(QuietButtonStyle(compact: true))
                .help("Steam 社区查询暂不可用，已改用公开结果。")
        }
        if workshopSession.clearing || (workshopSession.state == .checking && !workshopSession.usingPublicFallback) {
            Text(workshopSession.clearing ? "正在退出社区…" : "正在检查社区登录…")
                .font(.caption)
                .foregroundStyle(AppTheme.Palette.textSecondary)
        } else if workshopSession.state == .signedIn || workshopSession.state == .checking {
            Menu {
                Button("退出社区登录") { Task { await workshopSession.signOut() } }
            } label: {
                Label(workshopSession.state == .signedIn ? "Steam 社区已登录" : "社区登录待验证", systemImage: "person.crop.circle")
            }
            .fixedSize()
            .help("使用 Steam 社区账号查询。退出社区登录不影响 SteamCMD 下载。")
        } else {
            Button(workshopSession.state == .expired ? "重新登录 Steam 社区" : "登录 Steam 社区") {
                prefetchTask?.cancel()
                showCommunityLogin = true
            }
            .buttonStyle(QuietButtonStyle(compact: true))
            .help("SteamCMD 下载登录与社区登录相互独立。登录社区后可按账号偏好查询壁纸。")
        }
    }

    private var compactDetailPanel: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button {
                    isCompactDetailPresented = false
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(QuietButtonStyle(compact: true))
                .help("关闭详情")
                .accessibilityLabel("关闭详情")
            }
            .padding(.horizontal, 10)
            .frame(height: 40)
            .background(AppTheme.Palette.panel)
            ThemeHairline()
            detailInspector
                .frame(maxHeight: .infinity)
        }
        .frame(width: 310)
        .frame(maxHeight: .infinity)
        .background(AppTheme.Palette.panel)
        .shadow(color: .black.opacity(0.28), radius: 16, x: -8, y: 0)
        .transition(.move(edge: .trailing))
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("按名称搜索，或粘贴工坊链接 / ID", text: $searchText)
                .textFieldStyle(.plain)
                .accessibilityLabel("搜索创意工坊")
                .focused($isSearchFocused)
                .onReceive(NotificationCenter.default.publisher(for: .wallpaperMacFocusSearch)) { _ in
                    if isActive { isSearchFocused = true }
                }
                .onSubmit { applyFilters() }
                .onChange(of: searchText) { _ in
                    // Debounced live search: pasted links are handled on submit.
                    let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                    searchDebounce?.cancel()
                    guard WorkshopLink.parse(trimmed) == nil else { return }
                    if trimmed.isEmpty {
                        applyFilters()
                        return
                    }
                    searchDebounce = Task {
                        try? await Task.sleep(for: .milliseconds(400))
                        guard !Task.isCancelled else { return }
                        await MainActor.run { applyFilters() }
                    }
                }
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(AppTheme.Palette.raised, in: RoundedRectangle(cornerRadius: 7))
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .stroke(AppTheme.Palette.hairline, lineWidth: 1)
        }
    }

    private var filterBar: some View {
        HStack(spacing: 10) {
            Picker(filterText("排序", "Sort"), selection: $sort) {
                ForEach(WorkshopBrowseSort.allCases) { s in
                    Text(workshopBrowseLanguage.sortTitle(s)).tag(s)
                }
            }
            .pickerStyle(.menu)
            .frame(minWidth: 110, maxWidth: 150)
            .onChange(of: sort) { _ in applyFilters() }

            Menu {
                ForEach(WorkshopBrowseCardSize.allCases) { size in
                    Button {
                        workshopCardSizeRawValue = size.rawValue
                    } label: {
                        if size == workshopCardSize {
                            Label(size.title, systemImage: "checkmark")
                        } else {
                            Text(size.title)
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(filterText("预览大小", "Preview size"))
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                    Text(workshopCardSize.title)
                        .foregroundStyle(AppTheme.Palette.text)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(AppTheme.Palette.textTertiary)
                }
                .font(.caption.weight(.medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(AppTheme.Palette.raised, in: RoundedRectangle(cornerRadius: 5))
                .overlay {
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(AppTheme.Palette.hairline, lineWidth: 1)
                }
            }
            .menuStyle(.borderlessButton)
            .help("调整创意工坊壁纸卡片大小")
            .accessibilityLabel("预览大小")

            Spacer()

            if isLoading || isLoadingDetails {
                ProgressView().controlSize(.small)
            } else {
                Button {
                    // Revalidate the session and bypass the previous page cache.
                    workshopSession.resetClient()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .help(filterText("刷新", "Refresh"))
            }
        }
    }

    private var resolutionTagOptions: [String] {
        availableWorkshopTags.union(selectedResolutionTags)
            .filter { WorkshopResolutionGroup.classify($0) != nil }
            .filter { tag in
                resolutionSearchText.isEmpty
                    || tag.localizedCaseInsensitiveContains(resolutionSearchText)
                    || workshopBrowseLanguage.localizedTagTitle(tag).localizedCaseInsensitiveContains(resolutionSearchText)
            }
            .sorted {
                workshopBrowseLanguage.localizedTagTitle($0)
                    .localizedStandardCompare(workshopBrowseLanguage.localizedTagTitle($1)) == .orderedAscending
            }
    }

    private var allWorkshopTagOptions: [String] {
        WorkshopBrowseTaxonomy.filterableTags(
            discoveredTags: availableWorkshopTags,
            selectedTags: selectedTags
        )
    }

    private var filterTagOptions: [String] {
        allWorkshopTagOptions
            .filter { tag in
                tagSearchText.isEmpty
                    || tag.localizedCaseInsensitiveContains(tagSearchText)
                    || workshopBrowseLanguage.localizedTagTitle(tag).localizedCaseInsensitiveContains(tagSearchText)
            }
            .sorted {
                let lhsTitle = workshopBrowseLanguage.localizedTagTitle($0)
                let rhsTitle = workshopBrowseLanguage.localizedTagTitle($1)
                let order = lhsTitle.localizedStandardCompare(rhsTitle)
                return order == .orderedSame ? $0.localizedStandardCompare($1) == .orderedAscending : order == .orderedAscending
            }
    }

    private var filterSidebar: some View {
        VStack(spacing: 0) {
            HStack {
                Text(filterText("筛选", "Filters"))
                    .font(.headline)
                    .foregroundStyle(AppTheme.Palette.text)
                Spacer(minLength: 4)
                if activeFilterCount > 0 {
                    Button(filterText("清除", "Clear")) { clearAllFilters() }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(AppTheme.Palette.accent)
                        .help(filterText("清除全部筛选条件", "Clear all filters"))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            ThemeHairline()

            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    filterSection(
                        filterText("类型", "Type"),
                        selectedCount: selectedKindFilters.count + (showPresets ? 1 : 0),
                        isExpanded: $isTypeSectionExpanded
                    ) {
                        Text(filterText("类型可多选，预设默认隐藏", "Select any type. Presets are hidden by default."))
                            .font(AppTheme.Typography.micro)
                            .foregroundStyle(AppTheme.Palette.textTertiary)
                        ForEach([WorkshopKind.video, .web, .scene], id: \.self) { kind in
                            let title = workshopBrowseLanguage.kindTitle(kind, unsupported: "", using: systemLocale)
                            sidebarOption(
                                title,
                                isSelected: selectedKindFilters.contains(kind),
                                accessibilityLabel: filterText("工坊类型筛选：\(title)", "Workshop type filter: \(title)")
                            ) {
                                toggleKindFilter(kind)
                            }
                        }
                        sidebarOption(
                            filterText("显示预设", "Show presets"),
                            isSelected: showPresets,
                            accessibilityLabel: filterText("工坊类型筛选：显示预设", "Workshop type filter: Show presets"),
                            action: togglePresets
                        )
                    }

                    ThemeHairline()

                    filterSection(
                        filterText("年龄分级", "Age rating"),
                        selectedCount: selectedAgeRatings.count,
                        isExpanded: $isAgeSectionExpanded
                    ) {
                        ForEach(WorkshopAgeRating.allCases) { rating in
                            sidebarOption(workshopBrowseLanguage.ageRatingTitle(rating), isSelected: selectedAgeRatings.contains(rating)) {
                                toggleAgeRating(rating)
                            }
                        }
                    }

                    ThemeHairline()

                    filterSection(
                        filterText("分辨率", "Resolution"),
                        selectedCount: selectedResolutionTags.count,
                        isExpanded: $isResolutionSectionExpanded,
                        subtitle: filterText("任一项匹配", "Any match")
                    ) {
                        searchField(
                            placeholder: filterText("搜索分辨率", "Search resolutions"),
                            accessibilityLabel: filterText("搜索工坊分辨率", "Search Workshop resolutions"),
                            text: $resolutionSearchText
                        )
                        if resolutionTagOptions.isEmpty {
                            Text(isLoadingDetails
                                 ? filterText("正在读取分辨率…", "Loading resolutions…")
                                 : filterText("当前结果没有可筛选分辨率", "No resolution tags in these results"))
                                .font(AppTheme.Typography.micro)
                                .foregroundStyle(AppTheme.Palette.textTertiary)
                                .padding(.vertical, 3)
                        } else {
                            ForEach(resolutionTagOptions, id: \.self) { tag in
                                sidebarOption(
                                    workshopBrowseLanguage.localizedTagTitle(tag),
                                    isSelected: selectedResolutionTags.contains(tag)
                                ) {
                                    toggleResolutionTag(tag)
                                }
                            }
                        }
                    }

                    ThemeHairline()

                    filterSection(
                        filterText("标签", "Tags"),
                        selectedCount: selectedTags.count,
                        isExpanded: $isTagsSectionExpanded,
                        subtitle: filterText("任一项匹配", "Any match")
                    ) {
                        searchField(
                            placeholder: filterText("搜索标签", "Search tags"),
                            accessibilityLabel: filterText("搜索工坊标签", "Search Workshop tags"),
                            text: $tagSearchText
                        )
                        if filterTagOptions.isEmpty {
                            Text(filterText("没有匹配的标签", "No tags match this search"))
                                .font(AppTheme.Typography.micro)
                                .foregroundStyle(AppTheme.Palette.textTertiary)
                                .padding(.vertical, 3)
                        } else {
                            ForEach(filterTagOptions, id: \.self) { tag in
                                sidebarOption(
                                    tagFilterLabel(tag),
                                    isSelected: selectedTags.contains(tag)
                                ) {
                                    toggleTag(tag)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
            }
            .scrollIndicators(.automatic)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppTheme.Palette.panel)
    }

    private func filterSection<Content: View>(
        _ title: String,
        selectedCount: Int,
        isExpanded: Binding<Bool>,
        subtitle: String? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    isExpanded.wrappedValue.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded.wrappedValue ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(AppTheme.Palette.textTertiary)
                        .frame(width: 12)
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                    if let subtitle {
                        Text(subtitle)
                            .font(AppTheme.Typography.micro)
                            .foregroundStyle(AppTheme.Palette.textTertiary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if selectedCount > 0 {
                        Text("\(selectedCount)")
                            .font(AppTheme.Typography.micro.weight(.semibold))
                            .foregroundStyle(AppTheme.Palette.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(AppTheme.Palette.accent.opacity(0.12), in: Capsule())
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(isExpanded.wrappedValue ? filterText("已展开", "Expanded") : filterText("已折叠", "Collapsed"))

            if isExpanded.wrappedValue {
                content()
            }
        }
    }

    private func sidebarOption(
        _ title: String,
        isSelected: Bool,
        accessibilityLabel: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isSelected ? AppTheme.Palette.accent : AppTheme.Palette.textTertiary)
                    .frame(width: 14)
                Text(title)
                    .font(.caption)
                    .foregroundStyle(isSelected ? AppTheme.Palette.text : AppTheme.Palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .padding(.horizontal, 5)
            .frame(height: 25)
            .background(
                isSelected ? AppTheme.Palette.accent.opacity(0.10) : .clear,
                in: RoundedRectangle(cornerRadius: 4)
            )
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(accessibilityLabel ?? title)
        .accessibilityValue(isSelected ? filterText("已选", "Selected") : filterText("未选", "Not selected"))
    }

    private func searchField(
        placeholder: String,
        accessibilityLabel: String,
        text: Binding<String>
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10))
                .foregroundStyle(AppTheme.Palette.textTertiary)
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .font(.caption)
                .accessibilityLabel(accessibilityLabel)
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(AppTheme.Palette.raised, in: RoundedRectangle(cornerRadius: 5))
    }

    private var activeFilterStrip: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    if selectedKindFilters != Self.defaultKindFilters {
                        if selectedKindFilters.isEmpty {
                            filterChip(filterText("全部类型", "All types")) {
                                selectedKindFilters = Self.defaultKindFilters
                                applyFilters()
                            }
                        } else {
                            ForEach([WorkshopKind.video, .web, .scene].filter { selectedKindFilters.contains($0) }, id: \.self) { kind in
                                filterChip(
                                    workshopBrowseLanguage.kindTitle(kind, unsupported: "", using: systemLocale)
                                ) {
                                    toggleKindFilter(kind)
                                }
                            }
                        }
                    }
                    if showPresets {
                        filterChip(filterText("显示预设", "Show presets"), onRemove: togglePresets)
                    }
                    ForEach(WorkshopAgeRating.allCases.filter { selectedAgeRatings.contains($0) }) { rating in
                        filterChip(workshopBrowseLanguage.ageRatingTitle(rating)) { toggleAgeRating(rating) }
                    }
                    ForEach(selectedResolutionTags.sorted(), id: \.self) { tag in
                        filterChip(resolutionOptionTitle(tag)) { toggleResolutionTag(tag) }
                    }
                    ForEach(selectedTags.sorted(), id: \.self) { tag in
                        filterChip(tagFilterLabel(tag)) { toggleTag(tag) }
                    }
                    if sort != .trending {
                        filterChip(workshopBrowseLanguage.sortTitle(sort)) {
                            sort = .trending
                            applyFilters()
                        }
                    }
                }
            }
            .scrollIndicators(.hidden)
            .frame(maxHeight: 24)

            Button(filterText("清除全部", "Clear all")) { clearAllFilters() }
                .buttonStyle(.link)
                .font(.caption)
                .fixedSize()
        }
    }

    private func filterChip(_ label: String, onRemove: @escaping () -> Void) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.caption)
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(AppTheme.Palette.accent.opacity(0.15)))
        .foregroundStyle(AppTheme.Palette.accent)
    }

    private func tagFilterLabel(_ tag: String) -> String {
        let title = workshopBrowseLanguage.localizedTagTitle(tag)
        let sameTitleCount = allWorkshopTagOptions
            .filter { workshopBrowseLanguage.localizedTagTitle($0) == title }
            .count
        return sameTitleCount > 1 ? "\(title) · \(tag)" : title
    }

    // MARK: - Results

    private var resultsWorkspace: some View {
        VStack(spacing: 0) {
            if (isLoading || isLoadingDetails) && !items.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(isLoading ? "正在读取工坊列表…" : "正在补充条目详情…")
                        .font(.caption)
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                    Spacer()
                }
                .padding(.vertical, 8)
            }
            if let loadError {
                loadErrorBanner(loadError)
                    .padding(.bottom, 10)
            } else if reachedEndOfResults {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle")
                    Text("已到最后一页，保留了当前结果。")
                    Spacer(minLength: 0)
                }
                .font(.caption)
                .foregroundStyle(AppTheme.Palette.textSecondary)
                .padding(10)
                .background(AppTheme.Palette.raised, in: RoundedRectangle(cornerRadius: 6))
                .padding(.bottom, 10)
            }
            if hasPendingDownloadWork {
                downloadQueuePanel
                    .padding(.bottom, 8)
            }
            resultsBody
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var downloadQueuePanel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: pausedDownloadItemID == nil ? "arrow.down.circle" : "pause.circle.fill")
                    .foregroundStyle(pausedDownloadItemID == nil ? AppTheme.Palette.accent : AppTheme.Palette.warning)
                Text("下载队列")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AppTheme.Palette.text)
                Text("\(downloadQueue.count + (isDownloading ? 1 : 0)) 项")
                    .font(.caption)
                    .foregroundStyle(AppTheme.Palette.textSecondary)
                if pausedDownloadItemID != nil {
                    Text("已暂停")
                        .font(AppTheme.Typography.micro.weight(.semibold))
                        .foregroundStyle(AppTheme.Palette.warning)
                } else if queueNeedsLogin {
                    Text("需要登录")
                        .font(AppTheme.Typography.micro.weight(.semibold))
                        .foregroundStyle(AppTheme.Palette.warning)
                } else if automaticRetryItemID != nil {
                    Text("自动重试中")
                        .font(AppTheme.Typography.micro.weight(.semibold))
                        .foregroundStyle(AppTheme.Palette.warning)
                } else if !automaticallySkippedDownloadIDs.isEmpty {
                    Text("已跳过 \(automaticallySkippedDownloadIDs.count) 项")
                        .font(AppTheme.Typography.micro.weight(.semibold))
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                }
                Spacer(minLength: 4)
                if !downloadQueue.isEmpty {
                    Button("清空待下载") {
                        clearPendingDownloadQueue()
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(AppTheme.Palette.textSecondary)
                    .help("移除所有尚未开始的项目")
                }
                Button(isDownloadQueueExpanded ? "收起" : "展开") {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        isDownloadQueueExpanded.toggle()
                    }
                }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(AppTheme.Palette.accent)
                .accessibilityLabel(isDownloadQueueExpanded ? "收起下载队列" : "展开下载队列")
                .accessibilityValue(isDownloadQueueExpanded ? "已展开" : "已折叠")
                .help("队列按加入顺序逐项下载；失败后按设置自动重试，达到上限后保留项目并继续。")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            if isDownloadQueueExpanded {
                ThemeHairline()
                ScrollView {
                    VStack(spacing: 0) {
                        if isDownloading, let activeDownloadItem {
                            activeDownloadQueueRow(activeDownloadItem)
                            if !downloadQueue.isEmpty { ThemeHairline() }
                        }

                        ForEach(downloadQueue.items, id: \.id) { item in
                            downloadQueueItemRow(
                                item,
                                position: downloadQueuePosition(for: item) ?? 1
                            )
                            if item.id != downloadQueue.items.last?.id { ThemeHairline() }
                        }

                        if downloadQueue.isEmpty,
                           !isDownloading,
                           let pendingDownloadItem {
                            pendingDownloadQueueRow(pendingDownloadItem)
                        }
                    }
                }
                .frame(maxHeight: 210)
                .scrollIndicators(.automatic)
            }
        }
        .background(AppTheme.Palette.raised, in: RoundedRectangle(cornerRadius: 7))
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .stroke(AppTheme.Palette.hairline, lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
    }

    private func activeDownloadQueueRow(_ item: WorkshopBrowseItem) -> some View {
        let progress = downloadProgress ?? WorkshopDownloadProgress(stage: .preparing)
        let retryCount = downloadRetryPolicy.retryCount(for: item.id)
        let attemptTitle = retryCount == 0 ? downloadStageTitle(progress) : "自动重试第 \(retryCount) 次 · \(downloadStageTitle(progress))"
        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(AppTheme.Palette.text)
                        .lineLimit(1)
                    Text("第 1 / \(downloadQueue.count + 1) 项 · \(attemptTitle)")
                        .font(AppTheme.Typography.micro)
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Button(isDownloadCancelling ? "正在取消…" : "取消") {
                    cancelDownload()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isDownloadCancelling)
                .accessibilityLabel("取消下载 \(item.title)")
            }
            ProgressView(value: progress.fraction)
                .tint(AppTheme.Palette.accent)
                .accessibilityLabel("\(item.title) 下载进度，\(downloadProgressSummary(progress))")
            Text("\(downloadProgressDetail(progress)) · \(downloadProgressSummary(progress))")
                .font(AppTheme.Typography.micro)
                .foregroundStyle(AppTheme.Palette.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
    }

    private func downloadQueueItemRow(_ item: WorkshopBrowseItem, position: Int) -> some View {
        let failure = downloadFailures[item.id]
        let isPaused = pausedDownloadItemID == item.id
        let isCheckingLogin = isCheckingDownloadLogin && pendingDownloadItem?.id == item.id
        let needsLogin = queueNeedsLogin && nextRunnableDownloadItem?.id == item.id

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: failure != nil ? "exclamationmark.triangle.fill" : (isPaused ? "pause.circle.fill" : "clock"))
                    .foregroundStyle(failure != nil ? AppTheme.Palette.danger : (isPaused ? AppTheme.Palette.warning : AppTheme.Palette.accent))
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(AppTheme.Palette.text)
                        .lineLimit(1)
                    Text(queueItemStatus(item, position: position, failure: failure, isCheckingLogin: isCheckingLogin, isPaused: isPaused))
                        .font(AppTheme.Typography.micro)
                        .foregroundStyle(failure == nil ? AppTheme.Palette.textSecondary : AppTheme.Palette.danger)
                        .lineLimit(1)
                }
            }

            if let failure {
                Text(failure.message)
                    .font(AppTheme.Typography.micro)
                    .foregroundStyle(AppTheme.Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if needsLogin {
                    Button("登录并继续队列") { beginQueuedDownloadLogin(for: item) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                } else {
                    queueFailureActions(failure, item: item)
                }
            } else if needsLogin {
                Button("登录并开始队列") { beginQueuedDownloadLogin(for: item) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            } else {
                HStack {
                    Spacer()
                    Button("移除") { removeQueuedDownload(item) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel("从下载队列移除 \(item.title)")
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private func queueItemStatus(
        _ item: WorkshopBrowseItem,
        position: Int,
        failure: DownloadFailurePresentation?,
        isCheckingLogin: Bool,
        isPaused: Bool
    ) -> String {
        if downloadRetryPolicy.isAutomaticallySkipped(item.id) {
            return "已跳过 · 保留在队列中"
        }
        if automaticRetryItemID == item.id {
            return "自动重试第 \(downloadRetryPolicy.retryCount(for: item.id))/\(configuredDownloadRetryLimit) 次即将开始"
        }
        if isCheckingLogin { return "正在检查 Steam 登录状态…" }
        if queueNeedsLogin && nextRunnableDownloadItem?.id == item.id { return "等待 Steam 登录" }
        if let failure { return "\(failure.title) · 队列已暂停" }
        if isPaused { return "队列已暂停" }
        if pausedDownloadItemID != nil { return "等待前项重试或跳过后继续" }
        if automaticRetryItemID != nil { return "等待自动重试完成后继续" }
        return "排队第 \(position) / \(downloadQueue.count + (isDownloading ? 1 : 0)) 项 · 依次下载"
    }

    @ViewBuilder
    private func queueFailureActions(_ failure: DownloadFailurePresentation, item: WorkshopBrowseItem) -> some View {
        if automaticRetryItemID == item.id {
            HStack(spacing: 6) {
                Button("立即重试") { retryDownload(item) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                if failure.recovery == .networkAndRetry {
                    Button("网络设置", action: openNetworkSettings)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                Button("取消下载") { removeQueuedDownload(item) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        } else if downloadRetryPolicy.isAutomaticallySkipped(item.id) {
            HStack(spacing: 6) {
                Button(failure.recovery == .relogin ? "重新登录并重试" : "手动重试") {
                    if failure.recovery == .relogin {
                        beginDownloadRecoveryLogin(for: item)
                    } else {
                        retryDownload(item)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(failure.recovery == .relogin && (isDownloading || isCheckingDownloadLogin))
                if failure.recovery == .networkAndRetry {
                    Button("网络设置", action: openNetworkSettings)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                Button("取消下载") { removeQueuedDownload(item) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel("取消并从队列移除 \(item.title)")
            }
        } else {
            switch failure.recovery {
            case .relogin:
                HStack(spacing: 6) {
                    Button("重新登录并重试") { beginDownloadRecoveryLogin(for: item) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    Button("跳过并继续") { skipFailedDownload(item) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            case .retry:
                HStack(spacing: 6) {
                    Button("重试并继续") { retryDownload(item) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    Button("跳过并继续") { skipFailedDownload(item) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            case .networkAndRetry:
                HStack(spacing: 6) {
                    Button("重试并继续") { retryDownload(item) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    Button("网络设置", action: openNetworkSettings)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    Button("跳过") { skipFailedDownload(item) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            case .none:
                Button("跳过并继续队列") { skipFailedDownload(item) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }

    private func pendingDownloadQueueRow(_ item: WorkshopBrowseItem) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AppTheme.Palette.text)
                    .lineLimit(1)
                Text("正在检查 Steam 登录状态…")
                    .font(AppTheme.Typography.micro)
                    .foregroundStyle(AppTheme.Palette.textSecondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
    }

    private func loadErrorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "wifi.exclamationmark")
                .foregroundStyle(AppTheme.Palette.warning)
                .padding(.top, 2)
            Text(message)
                .font(.caption)
                .foregroundStyle(AppTheme.Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if isNetworkLoadError {
                Button("网络设置", action: openNetworkSettings)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            Button {
                reload(preservingSelection: true)
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.plain)
            .help("重试")
            .accessibilityLabel("重试")
        }
        .padding(10)
        .background(AppTheme.Palette.raised, in: RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder
    private var resultsBody: some View {
        if items.isEmpty && (isLoading || isLoadingDetails || (isActive && !hasStartedSearchForActivation)) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在加载创意工坊…")
                    .font(.callout)
                    .foregroundStyle(AppTheme.Palette.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .padding(.vertical, 40)
        } else if items.isEmpty {
            emptyState
        } else {
            gridAndPager
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: loadError == nil ? "square.stack.3d.up.slash" : "wifi.exclamationmark")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(AppTheme.Palette.textTertiary)
            Text(emptyStateMessage)
                .font(.callout.weight(.medium))
            if hiddenPresetLookup {
                Button(filterText("显示预设", "Show presets"), action: togglePresets)
                    .buttonStyle(.borderedProminent)
            } else if loadError == nil && hasNext {
                Button("下一页") {
                    page += 1
                    reload()
                }
                .buttonStyle(.borderedProminent)
            } else if loadError == nil && activeFilterCount > 0 {
                Button("清除筛选", action: clearAllFilters)
                .buttonStyle(.bordered)
            } else if loadError != nil {
                Button("重试") { reload() }
                    .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .padding(.vertical, 36)
    }

    private var emptyStateMessage: String {
        guard loadError == nil else { return "暂时无法加载结果" }
        if hiddenPresetLookup {
            return filterText("这是一张预设壁纸，当前已隐藏。", "This preset is currently hidden.")
        }
        if hasTagFilterSelection {
            return hasNext
                ? "本页没有匹配所选任一分辨率或标签的项目"
                : "没有符合所选分辨率或标签的项目"
        }

        let kinds = [WorkshopKind.video, .web, .scene]
            .filter { selectedKindFilters.contains($0) }
            .map { workshopBrowseLanguage.kindTitle($0, unsupported: "", using: systemLocale) }
        let typeDescription = kinds.isEmpty ? "任意类型" : kinds.joined(separator: "、")
        return hasNext
            ? "本页没有符合类型筛选（\(typeDescription)）的项目"
            : "没有符合类型筛选（\(typeDescription)）的项目"
    }

    private var gridAndPager: some View {
        VStack(spacing: 8) {
            ScrollViewReader { scrollProxy in
                ScrollView {
                    Color.clear
                        .frame(height: 0)
                        .id("workshop-results-top")
                    LazyVGrid(
                        columns: [GridItem(
                            .adaptive(minimum: workshopCardSize.minimumWidth, maximum: workshopCardSize.maximumWidth),
                            spacing: workshopCardSize.columnSpacing
                        )],
                        spacing: workshopCardSize.rowSpacing
                    ) {
                        ForEach(items) { item in
                            browseTile(item)
                        }
                    }
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onChange(of: resultsScrollTrigger) { _ in
                    withAnimation(.easeOut(duration: 0.15)) {
                        scrollProxy.scrollTo("workshop-results-top", anchor: .top)
                    }
                }
            }

            HStack {
                Button {
                    page = max(1, page - 1)
                    reload()
                } label: {
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(.plain)
                .help("上一页")
                .accessibilityLabel("上一页")
                .disabled(page <= 1 || isLoading)

                Text("第 \(page) 页")
                    .font(.caption.monospaced())
                    .foregroundStyle(AppTheme.Palette.text)
                    .frame(minWidth: 22)

                Button {
                    page += 1
                    reload()
                } label: {
                    Image(systemName: "chevron.right")
                }
                .buttonStyle(.plain)
                .help("下一页")
                .accessibilityLabel("下一页")
                .disabled(!hasNext || isLoading)

                Spacer()
                Text("\(items.count) 项")
                    .font(.caption)
                    .foregroundStyle(AppTheme.Palette.textSecondary)
            }
            .frame(height: 30)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func browseTile(_ item: WorkshopBrowseItem) -> some View {
        let isSelected = selected?.id == item.id
        let itemProgress = isDownloading && activeDownloadItem?.id == item.id ? downloadProgress : nil
        let queuePosition = downloadQueuePosition(for: item)
        return ZStack(alignment: .topTrailing) {
            Button {
                selected = item
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    workshopPreview(item.previewURL, downloadProgress: itemProgress)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(
                                    isSelected ? AppTheme.Palette.accent : AppTheme.Palette.hairline,
                                    lineWidth: isSelected ? 2 : 1
                                )
                        )
                        .overlay(alignment: .topTrailing) {
                            if itemProgress == nil, let rating = item.ageRating, rating != .everyone {
                                Text(rating == .mature ? "R-18" : "PG-13")
                                    .font(.system(size: 8, weight: .bold))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(.black.opacity(0.65)))
                                    .foregroundStyle(.white)
                                    .padding(5)
                            }
                        }
                        .overlay(alignment: .topLeading) {
                            if isDownloaded(item) {
                                Label("已下载", systemImage: "checkmark")
                                    .font(.system(size: 9, weight: .semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 4)
                                    .background(.black.opacity(0.72), in: Capsule())
                                    .foregroundStyle(AppTheme.Palette.applied)
                                    .padding(5)
                            } else if let queuePosition {
                                Label("队列 \(queuePosition)", systemImage: "clock")
                                    .font(.system(size: 9, weight: .semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 4)
                                    .background(.black.opacity(0.76), in: Capsule())
                                    .foregroundStyle(AppTheme.Palette.accent)
                                    .padding(5)
                            }
                        }

                    Text(!item.metadataLoaded && item.title == item.id ? "正在读取名称…" : item.title)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(AppTheme.Palette.text)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, minHeight: 30, alignment: .topLeading)
                    HStack(spacing: 6) {
                        if item.isPreset {
                            Label(filterText("预设", "Preset"), systemImage: "slider.horizontal.3")
                                .font(AppTheme.Typography.micro.weight(.semibold))
                                .foregroundStyle(AppTheme.Palette.textSecondary)
                                .fixedSize()
                        } else if item.metadataLoaded {
                            kindBadge(item.kind)
                                .fixedSize()
                        } else {
                            Text("读取详情…")
                                .font(AppTheme.Typography.micro)
                                .foregroundStyle(AppTheme.Palette.textTertiary)
                        }
                        if item.metadataLoaded, let size = item.fileSizeBytes, size > 0 {
                            Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                                .font(AppTheme.Typography.micro)
                                .foregroundStyle(AppTheme.Palette.textTertiary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                    }
                    Group {
                        if downloadFailures[item.id] != nil {
                            Label("下载失败 · 选择此项查看原因", systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(AppTheme.Palette.danger)
                        } else if let queuePosition {
                            Label(
                                pausedDownloadItemID == item.id ? "队列已暂停" : "排队第 \(queuePosition) 项",
                                systemImage: pausedDownloadItemID == item.id ? "pause.circle" : "clock"
                            )
                            .foregroundStyle(pausedDownloadItemID == item.id ? AppTheme.Palette.warning : AppTheme.Palette.accent)
                        } else if cancelledDownloadItemIDs.contains(item.id) {
                            Label("已取消 · 选择此项可重试", systemImage: "xmark.circle")
                                .foregroundStyle(AppTheme.Palette.textSecondary)
                        }
                    }
                    .font(AppTheme.Typography.micro)
                    .lineLimit(1)
                    .frame(height: 13, alignment: .leading)
                }
            }
            .buttonStyle(.plain)

            if itemProgress != nil {
                Button(action: cancelDownload) {
                    Image(systemName: isDownloadCancelling ? "hourglass" : "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 22, height: 22)
                        .background(.black.opacity(0.78), in: Circle())
                }
                .buttonStyle(.plain)
                .padding(7)
                .disabled(isDownloadCancelling)
                .help("取消此项下载")
                .accessibilityLabel("取消此项下载")
                .zIndex(1)
            }
        }
    }

    private func kindBadge(_ kind: WorkshopKind) -> some View {
        let (text, symbol, color): (String, String, Color) = switch kind {
        case .video: ("视频", "play.rectangle", AppTheme.Palette.textSecondary)
        case .web: ("网页", "globe", AppTheme.Palette.textSecondary)
        case .scene: ("场景", "cube.transparent", AppTheme.Palette.warning)
        case .application: ("应用", "app", AppTheme.Palette.danger)
        case .unknown: ("未知", "questionmark.circle", AppTheme.Palette.textSecondary)
        }
        return Label(text, systemImage: symbol)
            .font(AppTheme.Typography.micro.weight(.semibold))
            .foregroundStyle(color)
    }

    private func isDownloaded(_ item: WorkshopBrowseItem) -> Bool {
        model.isWorkshopDownloaded(item)
    }

    private func workshopPreview(
        _ url: URL?,
        cornerRadius: CGFloat = 6,
        downloadProgress: WorkshopDownloadProgress? = nil
    ) -> some View {
        GeometryReader { geometry in
            ZStack {
                AppTheme.Palette.raised
                if let url {
                    WorkshopPreviewImage(url: url)
                } else {
                    Image(systemName: "photo")
                        .foregroundStyle(AppTheme.Palette.textTertiary)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
            .overlay(alignment: .bottom) {
                if let downloadProgress {
                    workshopTileProgress(downloadProgress)
                        .padding(6)
                }
            }
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }

    private func workshopTileProgress(_ progress: WorkshopDownloadProgress) -> some View {
        HStack(spacing: 7) {
            WorkshopCircularProgress(fraction: progress.fraction)
                .frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(downloadTileStage(progress))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(progress.receivedBytes.flatMap { received in
                    progress.expectedBytes.map { "\(formattedBytes(received)) / \(formattedBytes($0))" }
                } ?? downloadProgressDetail(progress))
                    .font(.system(size: 8, weight: .regular, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(downloadTileStage(progress))，\(progress.fraction.map { "\(Int($0 * 100))%" } ?? "处理中")")
    }

    private func downloadTileStage(_ progress: WorkshopDownloadProgress) -> String {
        switch progress.stage {
        case .preparing: return "准备中"
        case .installingSteamCMD: return "准备下载组件"
        case .downloading: return "下载中"
        case .checkingProject: return "检查文件"
        case .importing: return "导入资料库"
        }
    }

    private func kindNote(_ item: WorkshopBrowseItem) -> String {
        if item.isPreset {
            return "预设依赖原壁纸，仅供浏览，无法单独下载。"
        }
        switch item.kind {
        case .web:
            return "网页壁纸将下载完整项目并导入壁纸库，使用内置网页播放器播放。"
        case .scene:
            return "普通场景壁纸会由内置的原生场景播放器加载。"
        case .application:
            return "应用壁纸是 Windows 程序，无法在 macOS 运行。"
        default:
            return "该条目暂不可导入。"
        }
    }

    // MARK: - Detail inspector

    private var detailInspector: some View {
        Group {
            if let selected {
                itemDetails(selected)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "rectangle.inset.filled.and.cursorarrow")
                        .font(.system(size: 25, weight: .light))
                        .foregroundStyle(AppTheme.Palette.textTertiary)
                    Text("壁纸详情")
                        .font(.headline)
                        .foregroundStyle(AppTheme.Palette.text)
                    Text("选择一项查看预览和下载信息")
                        .font(.caption)
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 310)
        .background(AppTheme.Palette.panel)
    }

    private func itemDetails(_ item: WorkshopBrowseItem) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    workshopPreview(item.previewURL)

                    Text(item.title)
                        .font(.headline)
                        .foregroundStyle(AppTheme.Palette.text)
                        .fixedSize(horizontal: false, vertical: true)
                        .lineLimit(4)

                    HStack(spacing: 10) {
                        kindBadge(item.kind)
                        if let rating = item.ageRating {
                            Text(workshopBrowseLanguage.ageRatingTitle(rating))
                                .font(.caption)
                                .foregroundStyle(AppTheme.Palette.textSecondary)
                        }
                    }

                    if !item.metadataLoaded {
                        HStack(spacing: 7) {
                            ProgressView().controlSize(.small)
                            Text("正在读取下载信息…")
                                .font(.caption)
                                .foregroundStyle(AppTheme.Palette.textSecondary)
                        }
                    }

                    detailTagSection(item)

                    VStack(alignment: .leading, spacing: 7) {
                        Text("工坊 ID")
                            .font(.caption)
                            .foregroundStyle(AppTheme.Palette.textTertiary)
                        Text(item.id)
                            .font(AppTheme.Typography.mono(11))
                            .foregroundStyle(AppTheme.Palette.textSecondary)
                            .textSelection(.enabled)
                    }

                    if let size = item.fileSizeBytes, size > 0 {
                        Label(ByteCountFormatter.string(fromByteCount: size, countStyle: .file), systemImage: "internaldrive")
                            .font(.caption)
                            .foregroundStyle(AppTheme.Palette.textSecondary)
                    }

                    let description = fullDescription.flatMap { $0.id == item.id ? $0.text : nil } ?? item.itemDescription
                    if !description.isEmpty {
                        Text(readableDescription(description))
                            .font(.callout)
                            .foregroundStyle(AppTheme.Palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }

                    if !item.isImportable {
                        Label(kindNote(item), systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(AppTheme.Palette.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(16)
            }

            ThemeHairline()
            VStack(alignment: .leading, spacing: 10) {
                if isCheckingDownloadLogin, pendingDownloadItem?.id == item.id {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在检查 Steam 登录状态…")
                            .font(.caption)
                            .foregroundStyle(AppTheme.Palette.textSecondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                } else if isDownloading, activeDownloadItem?.id == item.id {
                    downloadProgressBody
                } else if let failure = downloadFailures[item.id] {
                    downloadFailureBody(failure, item: item)
                } else if cancelledDownloadItemIDs.contains(item.id) {
                    downloadCancelledBody(for: item)
                } else if let pendingDownloadItem {
                    if pendingDownloadItem.id == item.id {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在检查 Steam 登录状态…")
                                .font(.caption)
                                .foregroundStyle(AppTheme.Palette.textSecondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                    } else {
                        pendingItemAction(item, waitingFor: pendingDownloadItem)
                    }
                } else if let queuePosition = downloadQueue.position(of: item.id) {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("排队第 \(queuePosition) 项", systemImage: "clock")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(AppTheme.Palette.accent)
                        if queueNeedsLogin, nextRunnableDownloadItem?.id == item.id {
                            Button("登录并开始队列") { beginQueuedDownloadLogin(for: item) }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                        } else {
                            Button("移出下载队列") { removeQueuedDownload(item) }
                                .buttonStyle(.plain)
                                .font(.caption)
                                .foregroundStyle(AppTheme.Palette.textSecondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else if isDownloaded(item) {
                    Label("已在资料库", systemImage: "checkmark.circle.fill")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(AppTheme.Palette.applied)
                        .frame(maxWidth: .infinity, alignment: .center)
                } else if item.metadataLoaded && item.isImportable {
                    Button {
                        download(item)
                    } label: {
                        Label(downloadActionTitle, systemImage: "arrow.down.to.line")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
            }
            .padding(16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: item.id) { await expandDescriptionIfNeeded(for: item) }
    }

    /// Community listings can truncate descriptions at 256 characters.
    /// Fetch only the selected item's full text, keeping the listing usable.
    @MainActor
    private func expandDescriptionIfNeeded(for item: WorkshopBrowseItem) async {
        guard isActive, workshopSession.source == .steamCommunity,
              WorkshopLink.parse(searchText) == nil, fullDescription?.id != item.id,
              item.itemDescription.isEmpty || item.itemDescription.unicodeScalars.count >= 256 else { return }
        let requestID = browseRequestID
        guard let browser = try? await client(for: requestID),
              let details = try? await browser.lookup(itemID: item.id, showPresets: showPresets),
              !Task.isCancelled, browseRequestID == requestID, selected?.id == item.id,
              !details.itemDescription.isEmpty else { return }
        fullDescription = (item.id, details.itemDescription)
    }

    private var downloadActionTitle: String {
        isDownloading || isCheckingDownloadLogin || !downloadQueue.isEmpty
            ? "加入下载队列"
            : "开始下载并导入"
    }

    private func pendingItemAction(
        _ item: WorkshopBrowseItem,
        waitingFor pendingItem: WorkshopBrowseItem
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("正在准备另一项下载", systemImage: "arrow.down.circle")
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.Palette.text)
            Text(pendingItem.title)
                .font(.caption)
                .foregroundStyle(AppTheme.Palette.textSecondary)
                .lineLimit(1)
            if item.metadataLoaded && item.isImportable && !isDownloaded(item) {
                Button { download(item) } label: {
                    Label("加入下载队列", systemImage: "text.badge.plus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func detailTagSection(_ item: WorkshopBrowseItem) -> some View {
        let tags = uniqueDetailTags(item.tags)
        return VStack(alignment: .leading, spacing: 7) {
            Text("标签")
                .font(.caption)
                .foregroundStyle(AppTheme.Palette.textTertiary)

            if tags.isEmpty {
                Text(item.metadataLoaded ? "暂无标签" : "正在读取标签…")
                    .font(.caption)
                    .foregroundStyle(AppTheme.Palette.textSecondary)
            } else {
                WorkshopTagFlowLayout(spacing: 6) {
                    ForEach(tags, id: \.self) { tag in
                        detailTagChip(tag)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("标签")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func detailTagChip(_ tag: String) -> some View {
        let title = workshopBrowseLanguage.localizedTagTitle(tag)
        return Text(title)
            .font(.caption)
            .foregroundStyle(AppTheme.Palette.textSecondary)
            .lineLimit(2)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(AppTheme.Palette.raised, in: Capsule())
            .overlay {
                Capsule()
                    .stroke(AppTheme.Palette.hairline, lineWidth: 1)
            }
            .accessibilityLabel(title)
    }

    private func uniqueDetailTags(_ tags: [String]) -> [String] {
        var seen = Set<String>()
        return tags.filter { tag in
            let key = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty else { return false }
            return seen.insert(key).inserted
        }
    }

    private func readableDescription(_ source: String) -> String {
        var text = source
        let replacements: [(String, String)] = [
            (#"\[url=([^\]]+)\](.*?)\[/url\]"#, "$2 ($1)"),
            (#"\[/?h[1-6]\]"#, "\n"),
            (#"\[/?(?:list|olist)(?:=[^\]]*)?\]"#, ""),
            (#"\[\*\]"#, "• "),
            (#"\[/?(?:b|i|u|s|strike|spoiler|quote|code)\]"#, ""),
            (#"\[img\].*?\[/img\]"#, ""),
            (#"\[/?(?:center|left|right)\]"#, "")
        ]
        for (pattern, replacement) in replacements {
            text = text.replacingOccurrences(
                of: pattern,
                with: replacement,
                options: [.regularExpression, .caseInsensitive]
            )
        }
        let lines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        return lines.reduce(into: [String]()) { output, line in
            if line.isEmpty {
                if output.last?.isEmpty == false { output.append("") }
            } else {
                output.append(line)
            }
        }
        .joined(separator: "\n")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Download progress

    private var downloadProgressBody: some View {
        let progress = downloadProgress ?? WorkshopDownloadProgress(stage: .preparing)
        return VStack(alignment: .leading, spacing: 8) {
            Label(
                isDownloadCancelling ? "正在停止下载…" : "\(downloadStageTitle(progress)) · \(downloadProgressDetail(progress))",
                systemImage: isDownloadCancelling ? "hourglass" : "arrow.down.circle"
            )
            .font(.caption)
            .foregroundStyle(AppTheme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            ProgressView(value: progress.fraction)
                .tint(AppTheme.Palette.accent)
                .accessibilityLabel("下载进度，\(downloadProgressSummary(progress))")
            HStack {
                Text(downloadProgressSummary(progress))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(AppTheme.Palette.textSecondary)
                Spacer()
                Button(isDownloadCancelling ? "正在取消…" : "取消下载") {
                    cancelDownload()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isDownloadCancelling)
            }
        }
        .padding(.vertical, 2)
    }

    private func downloadStageTitle(_ progress: WorkshopDownloadProgress) -> String {
        switch progress.stage {
        case .preparing:
            return "准备下载"
        case .installingSteamCMD:
            return "准备下载组件"
        case .downloading:
            return "下载工坊壁纸"
        case .checkingProject:
            return "检查壁纸文件"
        case .importing:
            return "导入资料库"
        }
    }

    private func downloadProgressDetail(_ progress: WorkshopDownloadProgress) -> String {
        if let detail = progress.detail { return detail }
        if progress.stage == .installingSteamCMD, let packageName = progress.packageName {
            return "SteamCMD 组件 · \(packageName)"
        }
        switch progress.stage {
        case .preparing: return "正在检查下载环境"
        case .installingSteamCMD: return "正在准备 Steam 下载组件"
        case .downloading: return "正在从 Steam 获取内容"
        case .checkingProject: return "正在验证入口文件与资源"
        case .importing: return "正在复制文件并更新资料库"
        }
    }

    private func formattedBytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private func downloadProgressSummary(_ progress: WorkshopDownloadProgress) -> String {
        let percentage = progress.fraction.map { "\(Int(($0 * 100).rounded()))%" }
        if let receivedBytes = progress.receivedBytes, let expectedBytes = progress.expectedBytes {
            let byteCount = "\(formattedBytes(receivedBytes)) / \(formattedBytes(expectedBytes))"
            return percentage.map { "\($0) · \(byteCount)" } ?? byteCount
        }
        return percentage ?? "正在处理"
    }

    private func downloadFailureBody(
        _ failure: DownloadFailurePresentation,
        item: WorkshopBrowseItem
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(failure.title, systemImage: "exclamationmark.triangle.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(AppTheme.Palette.danger)
            Text(item.title)
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.Palette.text)
                .lineLimit(2)
            Text(failure.message)
                .font(.caption)
                .foregroundStyle(AppTheme.Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if queueNeedsLogin && nextRunnableDownloadItem?.id == item.id {
                Button("登录并继续队列") { beginQueuedDownloadLogin(for: item) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            } else if automaticRetryItemID == item.id || downloadRetryPolicy.isAutomaticallySkipped(item.id) {
                queueFailureActions(failure, item: item)
            } else {
                switch failure.recovery {
                case .relogin:
                    Button("重新登录并重试") {
                        beginDownloadRecoveryLogin(for: item)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                case .retry:
                    Button("重试下载") { retryDownload(item) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                case .networkAndRetry:
                    HStack(spacing: 8) {
                        Button("重试下载") { retryDownload(item) }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        Button("网络设置", action: openNetworkSettings)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                case .none:
                    EmptyView()
                }
                Button("跳过此项并继续队列") { skipFailedDownload(item) }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(AppTheme.Palette.accent)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func downloadCancelledBody(for item: WorkshopBrowseItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("下载已取消", systemImage: "xmark.circle")
                .font(.callout.weight(.semibold))
                .foregroundStyle(AppTheme.Palette.textSecondary)
            Text("如果 SteamCMD 已保存有效的未完成数据，重新加入队列后会尝试续传。")
                .font(AppTheme.Typography.micro)
                .foregroundStyle(AppTheme.Palette.textSecondary)
            Text(item.title)
                .font(.caption)
                .foregroundStyle(AppTheme.Palette.text)
                .lineLimit(2)
            HStack(spacing: 8) {
                Button("重新加入队列") { retryDownload(item) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                Button("返回详情") { resetDownloadUI(for: item) }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(AppTheme.Palette.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Actions

    private func applyFilters() {
        page = 1
        lastSuccessfulPage = 1
        hasNext = false
        // Keep paging consistent within a search, but don't let a failed
        // Community lookup force every future search into guest mode.
        if workshopSession.usingPublicFallback {
            workshopSession.resetClient()
        } else {
            reload()
        }
    }

    private func togglePresets() {
        showPresets.toggle()
        applyFilters()
    }

    private func toggleAgeRating(_ rating: WorkshopAgeRating) {
        if selectedAgeRatings.contains(rating) {
            selectedAgeRatings.remove(rating)
        } else {
            selectedAgeRatings.insert(rating)
        }
        applyFilters()
    }

    private func toggleKindFilter(_ kind: WorkshopKind) {
        guard [.video, .web, .scene].contains(kind) else { return }
        if selectedKindFilters.contains(kind) {
            selectedKindFilters.remove(kind)
        } else {
            selectedKindFilters.insert(kind)
        }
        applyFilters()
    }

    private func toggleTag(_ tag: String) {
        if selectedTags.contains(tag) {
            selectedTags.remove(tag)
        } else {
            selectedTags.insert(tag)
        }
        applyFilters()
    }

    private func toggleResolutionTag(_ tag: String) {
        if selectedResolutionTags.contains(tag) {
            selectedResolutionTags.remove(tag)
        } else {
            selectedResolutionTags.insert(tag)
        }
        applyFilters()
    }

    private func resolutionOptionTitle(_ tag: String) -> String {
        guard let group = WorkshopResolutionGroup.classify(tag) else {
            return workshopBrowseLanguage.localizedTagTitle(tag)
        }
        return group == .exactDimensions
            ? workshopBrowseLanguage.localizedTagTitle(tag)
            : workshopBrowseLanguage.resolutionGroupTitle(group)
    }

    private func clearAllFilters() {
        selectedKindFilters = Self.defaultKindFilters
        showPresets = false
        selectedAgeRatings.removeAll()
        selectedTags.removeAll()
        selectedResolutionTags.removeAll()
        tagSearchText = ""
        resolutionSearchText = ""
        sort = .trending
        applyFilters()
    }

    private func rememberFilterTags(from items: [WorkshopBrowseItem]) {
        availableWorkshopTags.formUnion(items.flatMap(\.tags))
    }

    @MainActor
    private func client(for requestID: UUID) async throws -> WorkshopBrowseClient {
        let loggedIn = await loginService.isLoggedIn
        guard !Task.isCancelled, browseRequestID == requestID else { throw CancellationError() }
        return workshopSession.client(steamLoggedIn: loggedIn)
    }

    private func reload(preservingSelection: Bool = false) {
        searchDebounce?.cancel()
        searchDebounce = nil
        hiddenPresetLookup = false
        fullDescription = nil
        if !showPresets {
            items.removeAll(where: \.isPreset)
            if selected?.isPreset == true {
                selected = nil
                isCompactDetailPresented = false
            }
        }
        if !preservingSelection { isCompactDetailPresented = false }
        let queryText = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        // Pasted link / bare id jumps straight to that item.
        if let link = WorkshopLink.parse(queryText) {
            loadSingle(link.itemID)
            return
        }
        browseTask?.cancel()
        prefetchTask?.cancel()
        resultsScrollTrigger &+= 1
        let requestID = UUID()
        browseRequestID = requestID
        isLoading = true
        isLoadingDetails = false
        clearLoadError()
        reachedEndOfResults = false
        if !preservingSelection { selected = nil }
        let query = currentQuery
        browseTask = Task { @MainActor in
            do {
                let browseClient = try await client(for: requestID)
                let listing = try await browseClient.browseListing(for: query)
                guard !Task.isCancelled, browseRequestID == requestID else { return }
                if listing.items.isEmpty, !listing.hasNext, query.page > 1 {
                    page = lastSuccessfulPage
                    hasNext = false
                    reachedEndOfResults = true
                    isLoading = false
                    isLoadingDetails = false
                    return
                }
                // Do not display placeholders before their tags are known.
                items = []
                hasNext = listing.hasNext
                page = query.page
                lastSuccessfulPage = query.page
                isLoading = false
                isLoadingDetails = !listing.items.isEmpty
                if !preservingSelection { selected = nil }
                let result = try await browseClient.loadDetails(for: listing, query: query)
                guard !Task.isCancelled, browseRequestID == requestID else { return }
                rememberFilterTags(from: result.items)
                items = result.items
                isLoadingDetails = false
                if let selected,
                   let refreshed = result.items.first(where: { $0.id == selected.id }) {
                    self.selected = refreshed
                }
                if !listing.items.isEmpty, listing.hasNext || query.page > 1 {
                    startNeighborPrefetch(using: browseClient, around: query, requestID: requestID)
                }
            } catch is CancellationError {
                return
            } catch let error as WorkshopBrowseClient.BrowseError {
                guard !Task.isCancelled, browseRequestID == requestID else { return }
                if workshopSession.fallBackIfNeeded(error) { return }
                isLoading = false
                isLoadingDetails = false
                if case .emptyPage = error {
                    if query.page > 1 {
                        page = lastSuccessfulPage
                        reachedEndOfResults = true
                    } else {
                        items = []
                    }
                    hasNext = false
                    clearLoadError()
                } else {
                    if query.page != lastSuccessfulPage { page = lastSuccessfulPage }
                    setLoadError(error)
                }
            } catch {
                guard !Task.isCancelled, browseRequestID == requestID else { return }
                isLoading = false
                isLoadingDetails = false
                if query.page != lastSuccessfulPage { page = lastSuccessfulPage }
                setLoadError(error)
            }
        }
    }

    private func startNeighborPrefetch(using browseClient: WorkshopBrowseClient, around query: WorkshopBrowseQuery, requestID: UUID) {
        prefetchTask?.cancel()
        prefetchTask = Task {
            await browseClient.prefetch(around: query, radius: 3)
            let neighboringTags = await browseClient.cachedTags(around: query, radius: 3)
            guard !Task.isCancelled, browseRequestID == requestID else { return }
            availableWorkshopTags.formUnion(neighboringTags)
        }
    }

    private func clearLoadError() {
        loadError = nil
        isNetworkLoadError = false
    }

    private func setLoadError(_ error: Error) {
        loadError = error.localizedDescription
        isNetworkLoadError = false
        if let browseError = error as? WorkshopBrowseClient.BrowseError,
           case .network = browseError {
            isNetworkLoadError = true
        } else if let metadataError = error as? WorkshopMetadataError,
                  case .network = metadataError {
            isNetworkLoadError = true
        }
    }

    private func openNetworkSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }

    private func loadSingle(_ id: String) {
        browseTask?.cancel()
        prefetchTask?.cancel()
        resultsScrollTrigger &+= 1
        let requestID = UUID()
        browseRequestID = requestID
        isLoading = true
        isLoadingDetails = false
        clearLoadError()
        reachedEndOfResults = false
        selected = nil
        items = []
        hasNext = false
        page = 1
        lastSuccessfulPage = 1
        let includePresets = showPresets
        browseTask = Task { @MainActor in
            do {
                let browseClient = try await client(for: requestID)
                let item = try await browseClient.lookup(itemID: id, showPresets: includePresets)
                guard !Task.isCancelled, browseRequestID == requestID else { return }
                rememberFilterTags(from: [item])
                items = [item]
                selected = item
                isLoading = false
                isLoadingDetails = false
            } catch is CancellationError {
                return
            } catch WorkshopBrowseClient.BrowseError.presetHidden {
                guard !Task.isCancelled, browseRequestID == requestID else { return }
                hiddenPresetLookup = true
                isLoading = false
                isCompactDetailPresented = false
            } catch {
                guard !Task.isCancelled, browseRequestID == requestID else { return }
                if workshopSession.fallBackIfNeeded(error) { return }
                isLoading = false
                isLoadingDetails = false
                setLoadError(error)
            }
        }
    }

    private func download(_ item: WorkshopBrowseItem) {
        guard !isClosing, item.metadataLoaded, item.isImportable, !isDownloaded(item) else { return }
        selected = item
        guard activeDownloadItem?.id != item.id,
              pendingDownloadItem?.id != item.id,
              !downloadQueue.contains(item.id) else { return }
        cancelAutomaticRetry(for: item.id)
        downloadRetryPolicy.reset(for: item.id)
        downloadFailures[item.id] = nil
        cancelledDownloadItemIDs.remove(item.id)
        downloadQueue.enqueue(item)
        guard pausedDownloadItemID == nil, !queueNeedsLogin else { return }
        startNextQueuedDownload()
    }

    private func startNextQueuedDownload() {
        guard !isClosing,
              !isDownloading,
              !isCheckingDownloadLogin,
              pendingDownloadItem == nil,
              pausedDownloadItemID == nil,
              automaticRetryTask == nil,
              automaticRetryItemID == nil,
              !queueNeedsLogin else { return }

        while let item = nextRunnableDownloadItem, isDownloaded(item) {
            downloadQueue.remove(item.id)
            downloadFailures[item.id] = nil
            downloadRetryPolicy.reset(for: item.id)
        }
        guard let item = nextRunnableDownloadItem else { return }

        let attempt = UUID()
        loginAttempt = attempt
        pendingDownloadItem = item
        isCheckingDownloadLogin = true
        Task { @MainActor in
            let loggedIn = await loginService.isLoggedIn
            guard !isClosing, loginAttempt == attempt, pendingDownloadItem?.id == item.id else { return }
            isCheckingDownloadLogin = false
            if loggedIn {
                pendingDownloadItem = nil
                downloadQueue.remove(item.id)
                startDownload(item)
            } else {
                // Gate only the first item; the rest of the FIFO remains queued.
                loginSheetCompleted = false
                isSessionRecoveryLogin = false
                showDownloadLogin = true
            }
        }
    }

    private func startDownload(_ item: WorkshopBrowseItem) {
        guard !isClosing, downloadTask == nil else { return }
        let attempt = UUID()
        downloadAttempt = attempt
        activeDownloadItem = item
        isDownloading = true
        isCheckingDownloadLogin = false
        isDownloadCancelling = false
        downloadFailures[item.id] = nil
        cancelledDownloadItemIDs.remove(item.id)
        downloadProgress = WorkshopDownloadProgress(stage: .preparing)
        pendingDownloadItem = nil
        downloadTask = Task { @MainActor in
            do {
                let result = try await model.downloadSteamWorkshopItem(
                    itemID: item.id,
                    username: UserDefaults.standard.string(forKey: SteamSessionStore.usernameDefaultsKey) ?? "",
                    password: "", // session cache: empty password, SteamCMD reuses HOME login
                    steamGuardCode: nil,
                    tags: item.metadataLoaded ? item.tags : nil
                ) { progress in
                    Task { @MainActor in
                        guard !isClosing, downloadAttempt == attempt, isDownloading, activeDownloadItem?.id == item.id else { return }
                        downloadProgress = progress
                    }
                }
                guard downloadAttempt == attempt else { return }
                // The store may already have committed when cancellation arrived.
                stagingCleanupAfterCancellation.remove(item.id)
                isDownloading = false
                isDownloadCancelling = false
                downloadProgress = nil
                downloadTask = nil
                pendingDownloadItem = nil
                guard !isClosing else {
                    activeDownloadItem = nil
                    return
                }
                switch result {
                case .video, .sceneProject, .webProject:
                    activeDownloadItem = nil
                    downloadFailures[item.id] = nil
                    downloadRetryPolicy.reset(for: item.id)
                    startNextQueuedDownload()
                case .unsupported(let reason):
                    activeDownloadItem = nil
                    downloadRetryPolicy.reset(for: item.id)
                    downloadQueue.enqueueFirst(item)
                    pausedDownloadItemID = item.id
                    downloadFailures[item.id] = DownloadFailurePresentation(
                        title: "暂不支持导入",
                        message: reason.userMessage,
                        recovery: .none
                    )
                }
            } catch is CancellationError {
                guard downloadAttempt == attempt else { return }
                finishDownloadCancellation()
            } catch let error as SteamCMDSession.SessionError where error == .cancelled {
                guard downloadAttempt == attempt else { return }
                finishDownloadCancellation()
            } catch {
                guard downloadAttempt == attempt else { return }
                if Task.isCancelled {
                    finishDownloadCancellation()
                } else {
                    finishDownloadFailure(item, error: error)
                }
            }
        }
    }

    private func cancelDownload() {
        guard isDownloading, !isDownloadCancelling else { return }
        isDownloadCancelling = true
        downloadTask?.cancel()
    }

    private func finishDownloadCancellation() {
        let finishedItemID = activeDownloadItem?.id
        if let itemID = finishedItemID {
            cancelledDownloadItemIDs.insert(itemID)
            downloadRetryPolicy.reset(for: itemID)
        }
        isDownloading = false
        isDownloadCancelling = false
        downloadProgress = nil
        downloadTask = nil
        pendingDownloadItem = nil
        activeDownloadItem = nil
        if let finishedItemID,
           stagingCleanupAfterCancellation.remove(finishedItemID) != nil {
            discardStaging(for: [finishedItemID])
        }
        if !isClosing {
            startNextQueuedDownload()
        }
    }

    private func scheduleAutomaticRetry(for item: WorkshopBrowseItem, retryNumber: Int) {
        cancelAutomaticRetry()
        let attempt = UUID()
        retryAttempt = attempt
        automaticRetryItemID = item.id
        let delaySeconds = min(30, 1 << min(max(0, retryNumber), 5))
        automaticRetryTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: UInt64(delaySeconds) * 1_000_000_000)
            } catch {
                return
            }
            guard !isClosing, !Task.isCancelled, retryAttempt == attempt,
                  automaticRetryItemID == item.id, downloadQueue.contains(item.id) else { return }
            automaticRetryTask = nil
            automaticRetryItemID = nil
            startNextQueuedDownload()
        }
    }

    private func cancelAutomaticRetry(for itemID: String? = nil) {
        guard let scheduledItemID = automaticRetryItemID,
              itemID == nil || itemID == scheduledItemID else { return }
        automaticRetryTask?.cancel()
        automaticRetryTask = nil
        automaticRetryItemID = nil
    }

    private func finishDownloadFailure(_ item: WorkshopBrowseItem, error: Error) {
        isDownloading = false
        isDownloadCancelling = false
        downloadProgress = nil
        downloadTask = nil
        pendingDownloadItem = nil
        activeDownloadItem = nil
        guard !isClosing else { return }
        downloadQueue.enqueueFirst(item)
        downloadFailures[item.id] = downloadFailurePresentation(for: error)
        pausedDownloadItemID = nil
        queueNeedsLogin = false

        switch downloadRetryPolicy.recordFailure(
            for: item.id,
            maximumRetries: configuredDownloadRetryLimit
        ) {
        case .retry(let number):
            scheduleAutomaticRetry(for: item, retryNumber: number)
        case .skipAfterExhaustion:
            cancelAutomaticRetry(for: item.id)
            startNextQueuedDownload()
        }
    }

    private func retryDownload(_ item: WorkshopBrowseItem) {
        selected = item
        cancelAutomaticRetry(for: item.id)
        downloadRetryPolicy.reset(for: item.id)
        downloadFailures[item.id] = nil
        cancelledDownloadItemIDs.remove(item.id)
        if downloadQueue.contains(item.id) {
            downloadQueue.enqueueFirst(item)
            if pausedDownloadItemID == item.id { pausedDownloadItemID = nil }
            if queueNeedsLogin, nextRunnableDownloadItem?.id == item.id { queueNeedsLogin = false }
            startNextQueuedDownload()
        } else {
            download(item)
        }
    }

    private func beginDownloadRecoveryLogin(for item: WorkshopBrowseItem) {
        cancelAutomaticRetry(for: item.id)
        if !downloadRetryPolicy.isAutomaticallySkipped(item.id) {
            pausedDownloadItemID = item.id
        }
        loginAttempt = UUID()
        pendingDownloadItem = item
        isSessionRecoveryLogin = true
        loginSheetCompleted = false
        showDownloadLogin = true
    }

    private func beginQueuedDownloadLogin(for item: WorkshopBrowseItem) {
        guard nextRunnableDownloadItem?.id == item.id else { return }
        loginAttempt = UUID()
        pendingDownloadItem = item
        isSessionRecoveryLogin = false
        loginSheetCompleted = false
        showDownloadLogin = true
    }

    private func skipFailedDownload(_ item: WorkshopBrowseItem) {
        downloadQueue.remove(item.id)
        discardStaging(for: [item.id])
        cancelAutomaticRetry(for: item.id)
        downloadRetryPolicy.reset(for: item.id)
        downloadFailures[item.id] = nil
        if pausedDownloadItemID == item.id { pausedDownloadItemID = nil }
        if downloadQueue.isEmpty || nextRunnableDownloadItem == nil { queueNeedsLogin = false }
        startNextQueuedDownload()
    }

    private func removeQueuedDownload(_ item: WorkshopBrowseItem) {
        downloadQueue.remove(item.id)
        if activeDownloadItem?.id == item.id {
            stagingCleanupAfterCancellation.insert(item.id)
            cancelDownload()
        } else {
            discardStaging(for: [item.id])
        }
        cancelAutomaticRetry(for: item.id)
        downloadRetryPolicy.reset(for: item.id)
        downloadFailures[item.id] = nil
        cancelledDownloadItemIDs.remove(item.id)
        if pendingDownloadItem?.id == item.id {
            pendingDownloadItem = nil
            loginAttempt = UUID()
            isCheckingDownloadLogin = false
            showDownloadLogin = false
        }
        if pausedDownloadItemID == item.id {
            pausedDownloadItemID = nil
        }
        if downloadQueue.isEmpty || nextRunnableDownloadItem == nil { queueNeedsLogin = false }
        startNextQueuedDownload()
    }

    private func clearPendingDownloadQueue() {
        discardStaging(for: downloadQueue.items.map(\.id))
        for item in downloadQueue.items {
            downloadFailures[item.id] = nil
            downloadRetryPolicy.reset(for: item.id)
            cancelledDownloadItemIDs.remove(item.id)
        }
        cancelAutomaticRetry()
        if let pendingDownloadItem, downloadQueue.contains(pendingDownloadItem.id) {
            self.pendingDownloadItem = nil
            loginAttempt = UUID()
            isCheckingDownloadLogin = false
            showDownloadLogin = false
        }
        downloadQueue.removeAll()
        pausedDownloadItemID = nil
        queueNeedsLogin = false
    }

    private func downloadQueuePosition(for item: WorkshopBrowseItem) -> Int? {
        if activeDownloadItem?.id == item.id { return 1 }
        guard let pendingPosition = downloadQueue.position(of: item.id) else { return nil }
        return pendingPosition + (activeDownloadItem == nil ? 0 : 1)
    }

    private func requestCloseBrowse(to destination: SidebarDestination) {
        pendingNavigationDestination = destination
        leaveWorkshop()
    }

    private func leaveWorkshop() {
        if let destination = pendingNavigationDestination {
            pendingNavigationDestination = nil
            model.destination = destination
        } else {
            model.returnFromWorkshopWorkspace()
        }
    }

    private func activateBrowse() {
        isClosing = false
        hasStartedSearchForActivation = true
        reload()
    }

    private func deactivateBrowse() {
        browseRequestID = UUID()
        fullDescription = nil
        searchDebounce?.cancel()
        searchDebounce = nil
        browseTask?.cancel()
        browseTask = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        hasStartedSearchForActivation = false
        isLoading = false
        isLoadingDetails = false
    }

    private func stopWorkshopWork() {
        isClosing = true
        loginAttempt = UUID()
        showDownloadLogin = false
        searchDebounce?.cancel()
        browseTask?.cancel()
        prefetchTask?.cancel()
        cancelAutomaticRetry()
        isCheckingDownloadLogin = false
        pendingDownloadItem = nil
        discardStaging(for: downloadQueue.items.map(\.id))
        downloadQueue.removeAll()
        downloadRetryPolicy.resetAll()
        pausedDownloadItemID = nil
        queueNeedsLogin = false
        if isDownloading, let activeItemID = activeDownloadItem?.id {
            stagingCleanupAfterCancellation.insert(activeItemID)
        }
        cancelDownload()
    }

    private func discardStaging(for itemIDs: [String]) {
        let uniqueIDs = Set(itemIDs).sorted()
        guard !uniqueIDs.isEmpty else { return }
        Task { @MainActor in
            for itemID in uniqueIDs {
                await model.discardSteamWorkshopStaging(itemID: itemID)
            }
        }
    }

    private func resetDownloadUI(for item: WorkshopBrowseItem) {
        downloadFailures[item.id] = nil
        cancelledDownloadItemIDs.remove(item.id)
    }

    private func downloadFailurePresentation(for error: Error) -> DownloadFailurePresentation {
        if let failure = error as? SteamCMDFailure {
            switch failure {
            case .sessionExpired, .invalidPassword, .steamGuardRejected, .twoFactorRejected, .missingSteamGuardCode:
                return .init(
                    title: "Steam 登录需要更新",
                    message: "重新登录 Steam 后会自动重试这项下载。",
                    recovery: .relogin
                )
            case .network, .timeout:
                return .init(
                    title: "无法连接 Steam",
                    message: "检查网络或代理设置后，再重试下载；SteamCMD 会尝试使用已保留的下载进度。",
                    recovery: .networkAndRetry
                )
            case .noSubscription:
                return .init(
                    title: "账号未拥有 Wallpaper Engine",
                    message: "请使用拥有 Wallpaper Engine 的 Steam 账号下载工坊内容。",
                    recovery: .none
                )
            case .itemUnavailable:
                return .init(
                    title: "工坊条目不可用",
                    message: "作者可能已删除或隐藏此项目，也可能是链接不正确。",
                    recovery: .none
                )
            case .rateLimited:
                return .init(
                    title: "Steam 请求过于频繁",
                    message: "稍等片刻再试，避免连续请求被限制。",
                    recovery: .retry
                )
            case .loggedInButDownloadFailed, .exitedBeforeCompletion, .unknown:
                return .init(
                    title: "下载未完成",
                    message: "Steam 没有完成这项下载。可以重试；若反复失败，请检查登录状态和网络。",
                    recovery: .retry
                )
            }
        }
        if let reason = error as? WorkshopUnsupportedReason {
            return .init(title: "无法导入这项壁纸", message: reason.userMessage, recovery: .none)
        }
        if let error = error as? SteamCMDInstaller.InstallError {
            switch error {
            case .network, .httpStatus:
                return .init(
                    title: "无法下载 Steam 组件",
                    message: "检查网络或代理设置后，再重试下载。",
                    recovery: .networkAndRetry
                )
            case .checksumMismatch:
                return .init(
                    title: "Steam 组件校验失败",
                    message: "组件未通过完整性检查，WallpaperMac 已停止安装。请重新尝试。",
                    recovery: .retry
                )
            case .malformedManifest, .extractionFailed, .missingExecutable, .notInstallable:
                return .init(
                    title: "Steam 下载组件不可用",
                    message: "无法准备 Steam 下载环境。重试仍失败时，请更新 WallpaperMac 后再试。",
                    recovery: .retry
                )
            }
        }
        if let error = error as? SteamCMDSession.SessionError {
            switch error {
            case .timedOut:
                return .init(
                    title: "Steam 连接超时",
                    message: "检查网络或代理设置后，再重试下载；SteamCMD 会尝试使用已保留的下载进度。",
                    recovery: .networkAndRetry
                )
            case .launchFailed:
                return .init(
                    title: "无法启动 Steam 下载组件",
                    message: "请重试；若问题持续，请重新启动 WallpaperMac。",
                    recovery: .retry
                )
            case .cancelled:
                return .init(title: "下载已取消", message: "", recovery: .none)
            }
        }
        if let urlError = error as? URLError,
           [.notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed, .timedOut].contains(urlError.code) {
            return .init(
                title: "网络连接中断",
                message: "检查网络或代理设置后，再重试下载。",
                recovery: .networkAndRetry
            )
        }
        return .init(
            title: "下载或导入失败",
            message: "请重试这项下载。若问题持续，请检查 Steam 登录状态和磁盘空间。",
            recovery: .retry
        )
    }
}

private struct WorkshopCircularProgress: View {
    let fraction: Double?

    var body: some View {
        ZStack {
            Circle()
                .stroke(.white.opacity(0.3), lineWidth: 2.5)
            if let fraction {
                Circle()
                    .trim(from: 0, to: min(1, max(0, fraction)))
                    .stroke(
                        AppTheme.Palette.accent,
                        style: StrokeStyle(lineWidth: 2.5, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                Text("\(Int(min(1, max(0, fraction)) * 100))")
                    .font(.system(size: 7, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
            } else {
                ProgressView()
                    .controlSize(.mini)
                    .tint(.white)
            }
        }
        .accessibilityHidden(true)
    }
}
