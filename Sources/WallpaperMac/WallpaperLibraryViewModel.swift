import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers
import WallpaperMacCore

private func validateNoSymbolicLinks(in directory: URL) throws {
    guard let enumerator = FileManager.default.enumerator(
        at: directory,
        includingPropertiesForKeys: [.isSymbolicLinkKey],
        options: []
    ) else {
        throw NSError(
            domain: "WallpaperMac.WorkshopProperties",
            code: 4,
            userInfo: [NSLocalizedDescriptionKey: "无法读取所选文件夹。"]
        )
    }
    for case let child as URL in enumerator {
        if try child.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
            throw NSError(
                domain: "WallpaperMac.WorkshopProperties",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "所选文件夹包含符号链接，不能安全复制。"]
            )
        }
    }
}

@MainActor
final class LibraryViewModel: ObservableObject {
    struct LibraryMigrationCompletion: Identifiable {
        let id = UUID()
        let oldURL: URL
        let newURL: URL
        let fileCount: Int
        let byteCount: Int64
    }

    @Published private(set) var wallpapers: [WallpaperItem] = [] {
        didSet { invalidateLibraryQuery() }
    }
    @Published private(set) var visibleWallpapers: [WallpaperItem] = []
    @Published private(set) var pendingWebInteractions: [UUID: Bool] = [:]
    @Published private(set) var currentPage = 1
    @Published private(set) var pageSize = WallpaperLibraryPagination.defaultPageSize
    @Published private(set) var groups: [WallpaperGroup] = []
    @Published var selectedWallpaperID: UUID?
    @Published var selectedWallpaperIDs: Set<UUID> = []
    @Published var isSelectionMode = false
    @Published var isNewGroupSheetPresented = false
    @Published var isQueueEditorPresented = false
    @Published var queueEditorDisplayID: String?
    @Published var isNewQueueSheetPresented = false
    @Published var pendingDeleteIDs: Set<UUID> = []
    @Published var isDeleteConfirmationPresented = false
    @Published var toastMessage: String?
    @Published var destination: SidebarDestination = .all { didSet { resetPagination() } }
    @Published var searchText = "" { didSet { resetPagination() } }
    @Published var selectedType: WallpaperType? { didSet { resetPagination() } }
    @Published private(set) var selectedTags: Set<String> = [] { didSet { resetPagination() } }
    @Published private(set) var isUpdatingTags = false
    @Published private(set) var tagEnrichmentError: String?
    @Published var statusFilter: WallpaperStatusFilter = .all { didSet { resetPagination() } }
    @Published var sortOrder: WallpaperSortOrder = .recentlyAdded { didSet { resetPagination() } }
    @Published var layout: LibraryLayout = .grid
    @Published var lastError: String?
    /// Mirrors WallpaperManager.queueLoadError/queueSaveError so the UI can
    /// surface that queue persistence is disabled instead of failing silently.
    @Published private(set) var queuePersistenceWarning: String?
    /// Changes when a lock-screen override or a web-ready snapshot changes, so
    /// the inspector can refresh its preview without rebuilding the library.
    @Published private(set) var lockScreenPreviewVersion = 0
    @Published private(set) var libraryURL: URL
    @Published var storageMode: StorageMode
    @Published var playbackPolicy: PlaybackPolicy
    @Published var isImporting = false
    @Published var isWebURLImportPresented = false
    @Published private(set) var workshopShutdownRequest = 0
    @Published private(set) var workshopNavigationRequest = 0
    @Published var pendingImportURLs: [URL] = []
    @Published private(set) var pendingImportCandidates: [WallpaperImportCandidate] = []
    @Published private(set) var pendingWebEntryCandidates: [URL] = []
    @Published private(set) var isImportInspectionInProgress = false
    @Published var importSummary: ImportSummary?
    @Published var showsHiddenWallpapers = false {
        didSet {
            pruneTagSelection()
            resetPagination()
        }
    }
    @Published private(set) var hiddenPasswordIsSet = false
    @Published var hiddenAuthRequest: HiddenWallpaperAuthRequest?
    @Published var hiddenAuthError: String?
    @Published var isMigratingLibrary = false
    @Published var libraryMigrationCompletion: LibraryMigrationCompletion?

    private(set) var store: WallpaperStore
    private var storeWorker: WallpaperStoreWorker
    let displayService = DisplayService()
    let wallpaperManager = WallpaperManager()
    private var settingsObserver: NSObjectProtocol?
    private var migrationRequestObserver: NSObjectProtocol?
    private var librarySelectionRequestObserver: NSObjectProtocol?
    private var statusBarObservers: [NSObjectProtocol] = []
    private var observationCancellables = Set<AnyCancellable>()
    private let libraryAccess: WallpaperLibraryAccess
    private var shouldCreateMissingLibraryDirectory: Bool
    private var pendingGroupAssignmentIDs: Set<UUID> = []
    private var groupCreationSucceeded = false
    private var pendingQueueAssignmentIDs: Set<UUID> = []
    private var undoOperation: (() -> Void)?
    /// True only while the visible toast carries a real undo action.
    var canUndoToast: Bool { undoOperation != nil }
    private var activeToastID: UUID?
    private var metadataEnrichmentTask: Task<Void, Never>?
    private var tagEnrichmentTask: Task<Void, Never>?
    private var attemptedWorkshopTagIDs: Set<String> = []
    private let workshopTagClient: WorkshopMetadataClient
    private var metadataEnrichmentGeneration = 0
    private(set) var thumbnailRevision = 0
    private var libraryLoadTask: Task<Void, Never>?
    private var libraryLoadGeneration = 0
    private var libraryRevision = 0
    private var displayQueryRevision = 0
    private var cachedLibraryQueryKey: LibraryQueryKey?
    private var cachedFilteredWallpapers: [WallpaperItem]?
    private var cachedTagOptionsRevision: Int?
    private var cachedTagOptionsVisibility: Bool?
    private var cachedTagOptions: [WallpaperTagOption] = []
    private var lastDisplayQueryState: DisplayQueryState?
    /// Rotated whenever the library root changes. Async mutations capture the
    /// session they started in and must not publish results into a newer one.
    private var librarySessionID = UUID()

    private struct LibraryQueryKey: Equatable {
        let libraryRevision: Int
        let displayQueryRevision: Int
        let destination: SidebarDestination
        let searchText: String
        let selectedType: WallpaperType?
        let statusFilter: WallpaperStatusFilter
        let selectedTags: Set<String>
        let sortOrder: WallpaperSortOrder
        let showsHiddenWallpapers: Bool
    }

    private struct DisplayQueryState: Equatable {
        let appliedIDs: Set<UUID>
        let assignmentsByDisplay: [String: UUID]
    }

    private var workshopDownloadIndex: WorkshopDownloadMatcher.Index?

    func isWorkshopDownloaded(_ item: WorkshopBrowseItem) -> Bool {
        if workshopDownloadIndex == nil {
            workshopDownloadIndex = WorkshopDownloadMatcher.Index(library: wallpapers)
        }
        return workshopDownloadIndex?.contains(item) == true
    }

    private func invalidateLibraryQuery() {
        workshopDownloadIndex = nil
        libraryRevision &+= 1
        cachedLibraryQueryKey = nil
        cachedFilteredWallpapers = nil
        cachedTagOptionsRevision = nil
        cachedTagOptionsVisibility = nil
    }

    private func currentFilteredWallpapers() -> [WallpaperItem] {
        let key = LibraryQueryKey(
            libraryRevision: libraryRevision,
            displayQueryRevision: displayQueryRevision,
            destination: destination,
            searchText: searchText,
            selectedType: selectedType,
            statusFilter: statusFilter,
            selectedTags: selectedTags,
            sortOrder: sortOrder,
            showsHiddenWallpapers: showsHiddenWallpapers
        )
        if cachedLibraryQueryKey == key, let cachedFilteredWallpapers {
            return cachedFilteredWallpapers
        }
        let state = currentDisplayQueryState()
        let filtered = WallpaperLibraryQuery.evaluate(
            items: wallpapers,
            destination: destination.libraryQueryDestination(groups: groups),
            searchText: searchText,
            selectedType: selectedType,
            statusFilter: statusFilter,
            selectedTags: selectedTags,
            sortOrder: sortOrder,
            showsHiddenWallpapers: showsHiddenWallpapers,
            appliedWallpaperIDs: state.appliedIDs,
            assignmentsByDisplay: state.assignmentsByDisplay
        )
        cachedLibraryQueryKey = key
        cachedFilteredWallpapers = filtered
        return filtered
    }

    private func currentTagOptions() -> [WallpaperTagOption] {
        if cachedTagOptionsRevision == libraryRevision,
           cachedTagOptionsVisibility == showsHiddenWallpapers {
            return cachedTagOptions
        }
        let options = WallpaperTagFilter.options(in: wallpapers, showsHiddenWallpapers: showsHiddenWallpapers)
        cachedTagOptionsRevision = libraryRevision
        cachedTagOptionsVisibility = showsHiddenWallpapers
        cachedTagOptions = options
        return options
    }

    private func currentDisplayQueryState() -> DisplayQueryState {
        DisplayQueryState(
            appliedIDs: Set(wallpaperManager.appliedWallpaperIDs.values),
            assignmentsByDisplay: wallpaperManager.displayAssignments.reduce(into: [String: UUID]()) {
                $0[$1.id] = $1.wallpaperID
            }
        )
    }

    private func invalidateDisplayQueryIfNeeded() {
        let state = currentDisplayQueryState()
        let previous = lastDisplayQueryState
        lastDisplayQueryState = state
        var needsRefresh = (statusFilter == .applied || statusFilter == .unapplied) && previous?.appliedIDs != state.appliedIDs
        if case .display(let id) = destination {
            needsRefresh = needsRefresh || previous?.assignmentsByDisplay[id] != state.assignmentsByDisplay[id]
        }
        guard needsRefresh else { return }
        displayQueryRevision &+= 1
        cachedLibraryQueryKey = nil
        cachedFilteredWallpapers = nil
        refreshVisibleWallpapers()
    }

    private func isCurrentLibrarySession(_ session: UUID) -> Bool {
        session == librarySessionID
    }

    private var workshopReturnDestination: SidebarDestination = .all
    private var pendingWorkshopDestination: SidebarDestination?

    func openWorkshopWorkspace() {
        if destination != .workshop {
            workshopReturnDestination = destination
        }
        destination = .workshop
    }

    func returnFromWorkshopWorkspace() {
        destination = workshopReturnDestination == .workshop ? .all : workshopReturnDestination
    }

    func navigate(to destination: SidebarDestination) {
        guard self.destination != destination else { return }
        if self.destination == .workshop {
            pendingWorkshopDestination = destination
            workshopNavigationRequest += 1
        } else {
            self.destination = destination
        }
    }

    func takePendingWorkshopDestination() -> SidebarDestination? {
        defer { pendingWorkshopDestination = nil }
        return pendingWorkshopDestination
    }

    func shutdownWorkshopWorkspace() {
        workshopShutdownRequest += 1
        destination = .all
    }

    init(
        libraryURL initialLibraryURL: URL? = nil,
        configurationDirectory: URL? = nil,
        workshopTagClient: WorkshopMetadataClient = WorkshopMetadataClient()
    ) {
        self.workshopTagClient = workshopTagClient
        let defaults = UserDefaults.standard
        let defaultLibraryURL = Self.defaultLibraryURL
        let configuredPath = defaults.string(forKey: SettingsKey.libraryPath)
        let access = WallpaperLibraryAccess(configurationDirectory: configurationDirectory ?? Self.configurationDirectory)
        libraryAccess = access
        let resolvedURL = initialLibraryURL
            ?? access.restore(defaultURL: defaultLibraryURL, persistedPath: configuredPath)
        shouldCreateMissingLibraryDirectory = configuredPath == nil
            || resolvedURL.standardizedFileURL == defaultLibraryURL.standardizedFileURL
        libraryURL = resolvedURL
        if configuredPath == nil {
            defaults.set(resolvedURL.path, forKey: SettingsKey.libraryPath)
        }
        store = WallpaperStore(libraryURL: resolvedURL)
        storeWorker = WallpaperStoreWorker(libraryURL: resolvedURL)
        hiddenPasswordIsSet = (try? store.hiddenWallpaperLock()) != nil
        storageMode = StorageMode(rawValue: defaults.string(forKey: SettingsKey.storageMode) ?? "") ?? .managedCopy
        playbackPolicy = PlaybackPolicy(
            isMuted: defaults.object(forKey: SettingsKey.muted) as? Bool ?? true,
            loops: defaults.object(forKey: SettingsKey.loops) as? Bool ?? true,
            pauseOnBattery: defaults.object(forKey: SettingsKey.pauseOnBattery) as? Bool ?? false,
            pauseInFullScreenApps: defaults.object(forKey: SettingsKey.pauseInFullScreen) as? Bool ?? false,
            fitMode: WallpaperFitMode(rawValue: defaults.string(forKey: SettingsKey.fitMode) ?? "") ?? .fill
        )
        wallpaperManager.configure(store: store, policy: playbackPolicy)
        settingsObserver = NotificationCenter.default.addObserver(
            forName: .wallpaperMacSettingsChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.applySettingsFromDefaults()
            }
        }
        migrationRequestObserver = NotificationCenter.default.addObserver(
            forName: .wallpaperMacRequestLibraryMigration,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.chooseLibraryForMigration()
            }
        }
        librarySelectionRequestObserver = NotificationCenter.default.addObserver(
            forName: .wallpaperMacRequestLibrarySelection,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.chooseExistingLibrary()
            }
        }
        let center = NotificationCenter.default
        statusBarObservers = [
            center.addObserver(forName: .wallpaperMacStatusTogglePlayback, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.toggleAllPlayback() }
            },
            center.addObserver(forName: .wallpaperMacStatusToggleMute, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.toggleAllMute() }
            },
            center.addObserver(forName: .wallpaperMacStatusHideHiddenWallpapers, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.hideHiddenWallpapersFromShortcut() }
            },
            center.addObserver(forName: .wallpaperMacAppliedWallpaperChanged, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.lockScreenPreviewVersion += 1
                }
            }
        ]
        reload(afterLoad: restoreWallpaperAssignments)
        wallpaperManager.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.invalidateDisplayQueryIfNeeded()
                self.objectWillChange.send()
            }
            .store(in: &observationCancellables)
        wallpaperManager.$queueLoadError
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshQueuePersistenceWarning() }
            .store(in: &observationCancellables)
        wallpaperManager.$queueSaveError
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshQueuePersistenceWarning() }
            .store(in: &observationCancellables)
        refreshQueuePersistenceWarning()
        displayService.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.invalidateDisplayQueryIfNeeded()
                self?.normalizeDestinationForConnectedDisplays()
                self?.objectWillChange.send()
            }
            .store(in: &observationCancellables)
        // A clear, disconnect or hidden-library switch can remove an applied item
        // without another wallpaper being presented in its place.
        wallpaperManager.$appliedWallpaperIDs
            .map { Set($0.keys) }
            .removeDuplicates()
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { _ in LockScreenWallpaperService.shared.synchronizeAll() }
            .store(in: &observationCancellables)
        LockScreenWallpaperService.shared.configure(
            context: LockScreenWallpaperService.Context(
                items: { [weak self] in self?.wallpapers ?? [] },
                displays: { [weak self] in self?.displayService.displays ?? [] },
                appliedWallpaperIDs: { [weak self] in self?.wallpaperManager.appliedWallpaperIDs ?? [:] },
                libraryURL: { [weak self] in self?.libraryURL },
                snapshot: { [weak self] displayID in
                    try await self?.wallpaperManager.lockScreenSnapshot(for: displayID)
                }
            )
        )
    }

    private func refreshQueuePersistenceWarning() {
        if let saveError = wallpaperManager.queueSaveError {
            queuePersistenceWarning = saveError
        } else if wallpaperManager.isQueuePersistenceBlocked {
            queuePersistenceWarning = wallpaperManager.queueLoadError
                ?? "队列文件损坏，已暂停保存以保护原数据。"
        } else {
            queuePersistenceWarning = nil
        }
    }

    /// Re-reads queue files after the user repaired them and reports whether
    /// persistence is available again. Only meaningful when writes are blocked
    /// (load failure) — a save failure must NOT reload, or it would replace the
    /// unsaved in-memory edits with the stale on-disk state.
    func retryQueuePersistence() {
        guard wallpaperManager.isQueuePersistenceBlocked else { return }
        let recovered = wallpaperManager.retryLoadingQueues()
        refreshQueuePersistenceWarning()
        if recovered {
            showToast("队列已恢复保存。")
        } else {
            lastError = "队列文件仍然无法读取，请检查 playback-queues.json 与 display-playback-bindings.json 后再重试。"
        }
    }

    private func queueOperationBlockedError() -> String? {
        guard wallpaperManager.isQueuePersistenceBlocked else { return nil }
        return wallpaperManager.queueLoadError
            ?? "队列文件损坏，已暂停保存以保护原数据；请先修复或重试加载。"
    }

    private func normalizeDestinationForConnectedDisplays() {        switch destination {
        case .display(let displayID):
            if !displayService.displays.contains(where: { $0.id == displayID }) {
                destination = .displaysOverview
            }
        case .queue(let queueID):
            if !queueLibrary.contains(where: { $0.id == queueID }) {
                destination = .all
            }
        default:
            break
        }
    }

    deinit {
        if let settingsObserver {
            NotificationCenter.default.removeObserver(settingsObserver)
        }
        if let migrationRequestObserver {
            NotificationCenter.default.removeObserver(migrationRequestObserver)
        }
        if let librarySelectionRequestObserver {
            NotificationCenter.default.removeObserver(librarySelectionRequestObserver)
        }
        statusBarObservers.forEach(NotificationCenter.default.removeObserver)
        metadataEnrichmentTask?.cancel()
        libraryLoadTask?.cancel()
        tagEnrichmentTask?.cancel()
    }

    static var configurationDirectory: URL {
        let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return applicationSupport
            .appendingPathComponent("WallpaperMac", isDirectory: true)
            .appendingPathComponent("Configuration", isDirectory: true)
    }

    static var defaultLibraryURL: URL {
        let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return applicationSupport
            .appendingPathComponent("WallpaperMac", isDirectory: true)
            .appendingPathComponent("Library", isDirectory: true)
    }

    var libraryPermissionState: (readable: Bool, writable: Bool) {
        let fm = FileManager.default
        let path = libraryURL.path
        let parent = libraryURL.deletingLastPathComponent()
        let readable = fm.fileExists(atPath: path) ? fm.isReadableFile(atPath: path) : fm.isReadableFile(atPath: parent.path)
        let writable = fm.fileExists(atPath: path) ? fm.isWritableFile(atPath: path) : fm.isWritableFile(atPath: parent.path)
        return (readable, writable)
    }

    func prepareLibrary() {
        do {
            if !FileManager.default.fileExists(atPath: libraryURL.path), !shouldCreateMissingLibraryDirectory {
                lastError = "壁纸库目录不可用：\(libraryURL.path)。请重新选择壁纸库位置，原有壁纸记录不会被删除。"
                return
            }
            try FileManager.default.createDirectory(at: libraryURL, withIntermediateDirectories: true)
            try libraryAccess.persist(url: libraryURL)
            UserDefaults.standard.set(libraryURL.path, forKey: SettingsKey.libraryPath)
            reload(afterLoad: restoreWallpaperAssignments)
        } catch {
            lastError = error.localizedDescription
        }
    }

    var selectedWallpaper: WallpaperItem? {
        guard let selectedWallpaperID,
              let item = wallpapers.first(where: { $0.id == selectedWallpaperID }) else { return nil }
        if case .queue(let queueID) = destination,
           !queueLibrary.contains(where: { $0.id == queueID && $0.wallpaperIDs.contains(item.id) }) { return nil }
        if item.isHidden && !showsHiddenWallpapers { return nil }
        return item
    }

    func isWallpaperVisible(_ item: WallpaperItem) -> Bool {
        showsHiddenWallpapers || !item.isHidden
    }

    var displayRows: [DisplayRow] {
        let assignments = UniquedDictionary.build(wallpaperManager.displayAssignments.map { ($0.id, $0) }, label: "display assignments")
        // Disconnected displays keep their assignments and queue state in the
        // background. They are not actionable in the UI until they reconnect.
        return displayService.displays.map { display in
            DisplayRow(
                id: display.id,
                name: display.name,
                isConnected: true,
                applicationState: assignments[display.id]?.applicationState ?? .idle
            )
        }
    }

    var filteredWallpapers: [WallpaperItem] {
        currentFilteredWallpapers()
    }

    var availableTagOptions: [WallpaperTagOption] {
        currentTagOptions()
    }

    func toggleTag(_ option: WallpaperTagOption) {
        if selectedTags.contains(option.id) {
            selectedTags.remove(option.id)
        } else {
            guard availableTagOptions.contains(where: { $0.id == option.id }) else { return }
            selectedTags.insert(option.id)
        }
    }

    func clearTagFilter() { selectedTags = [] }

    func clearLibraryFilters() {
        searchText = ""
        selectedType = nil
        statusFilter = .all
        clearTagFilter()
    }

    private func pruneTagSelection() {
        let valid = selectedTags.intersection(availableTagOptions.map(\.id))
        if valid != selectedTags { selectedTags = valid }
    }

    /// Reconciles persisted display assignments after each completed library load.
    ///
    /// A launch normally triggers more than one `prepareLibrary()` call while SwiftUI
    /// builds the root view. Keeping restoration inside the successful reload callback
    /// prevents a later reload from cancelling the only task responsible for starting
    /// persisted display queues.
    private func restoreWallpaperAssignments() {
        wallpaperManager.restoreAssignments(
            to: displayService.displays,
            policy: playbackPolicy,
            items: wallpapers
        )
    }

    func reload(afterLoad: (() -> Void)? = nil) {
        metadataEnrichmentTask?.cancel()
        metadataEnrichmentGeneration += 1
        libraryLoadGeneration += 1
        let metadataGeneration = metadataEnrichmentGeneration
        let loadGeneration = libraryLoadGeneration
        let session = librarySessionID
        let worker = storeWorker
        libraryLoadTask?.cancel()
        libraryLoadTask = Task { [weak self] in
            do {
                let snapshot = try await worker.loadLibrary(
                    legacyWebInteractionEnabled: UserDefaults.standard.bool(forKey: SettingsKey.legacyWebWallpaperInteractionEnabled)
                )
                guard !Task.isCancelled,
                      let self,
                      self.libraryLoadGeneration == loadGeneration,
                      self.isCurrentLibrarySession(session) else { return }
                self.thumbnailRevision &+= 1
                self.applyLibrarySnapshot(snapshot)
                self.startMetadataEnrichment(for: snapshot.items, generation: metadataGeneration)
                afterLoad?()
            } catch {
                guard !Task.isCancelled,
                      let self,
                      self.libraryLoadGeneration == loadGeneration,
                      self.isCurrentLibrarySession(session) else { return }
                self.lastError = error.localizedDescription
                self.visibleWallpapers = []
            }
        }
    }

    private func applyLibrarySnapshot(_ snapshot: WallpaperLibrarySnapshot) {
        wallpapers = snapshot.items
        groups = snapshot.groups
        pruneTagSelection()
        resetPagination()
        let validIDs: Set<UUID>
        switch destination {
        case .group, .ungrouped: validIDs = Set(filteredWallpapers.map(\.id))
        default: validIDs = Set(wallpapers.map(\.id))
        }
        selectedWallpaperIDs.formIntersection(validIDs)
        if let selectedWallpaperID, !validIDs.contains(selectedWallpaperID) {
            self.selectedWallpaperID = nil
        }
        pruneHiddenSelection()
        startTagEnrichment()
    }

    private func pruneHiddenSelection() {
        guard !showsHiddenWallpapers else { return }
        let hiddenIDs = Set(wallpapers.filter(\.isHidden).map(\.id))
        selectedWallpaperIDs.subtract(hiddenIDs)
        if let selectedWallpaperID, hiddenIDs.contains(selectedWallpaperID) {
            self.selectedWallpaperID = nil
        }
    }

    private func applyMutationSnapshot(_ snapshot: WallpaperLibrarySnapshot, enrichMetadata: Bool = true) {
        metadataEnrichmentTask?.cancel()
        metadataEnrichmentGeneration += 1
        let generation = metadataEnrichmentGeneration
        applyLibrarySnapshot(snapshot)
        guard enrichMetadata else { return }
        startMetadataEnrichment(for: snapshot.items, generation: generation)
    }

    var totalPageCount: Int {
        WallpaperLibraryPagination.pageCount(
            totalCount: filteredWallpapers.count,
            pageSize: pageSize
        )
    }

    var pageNumbers: [Int] {
        let total = totalPageCount
        guard total > 0 else { return [] }
        let windowSize = min(5, total)
        let halfWindow = windowSize / 2
        var start = max(1, currentPage - halfWindow)
        let end = min(total, start + windowSize - 1)
        start = max(1, end - windowSize + 1)
        return Array(start...end)
    }

    func goToPage(_ pageNumber: Int) {
        currentPage = WallpaperLibraryPagination.normalizedPage(
            pageNumber,
            totalCount: filteredWallpapers.count,
            pageSize: pageSize
        )
        refreshVisibleWallpapers()
        selectedWallpaperID = nil
    }

    /// Updates the page capacity from the visible content area. The first
    /// visible wallpaper stays on screen when a resize changes the capacity.
    func updatePaginationPageSize(_ newSize: Int) {
        let clamped = max(1, newSize)
        guard clamped != pageSize else { return }
        let anchorID = visibleWallpapers.first?.id
        pageSize = clamped
        if let anchorID,
           let index = filteredWallpapers.firstIndex(where: { $0.id == anchorID }) {
            currentPage = index / clamped + 1
        }
        refreshVisibleWallpapers()
    }

    private func resetPagination() {
        currentPage = 1
        refreshVisibleWallpapers()
    }

    private func refreshVisibleWallpapers() {
        currentPage = WallpaperLibraryPagination.normalizedPage(
            currentPage,
            totalCount: filteredWallpapers.count,
            pageSize: pageSize
        )
        visibleWallpapers = WallpaperLibraryPagination.page(
            from: filteredWallpapers,
            pageNumber: currentPage,
            pageSize: pageSize
        )
    }

    private func startMetadataEnrichment(for items: [WallpaperItem], generation: Int) {
        let libraryURL = self.libraryURL
        let session = librarySessionID
        let worker = storeWorker
        let visible = visibleWallpapers
        metadataEnrichmentTask = Task(priority: .utility) { [weak self] in
            do {
                let batches = await WallpaperResourceMetadataService.batches(items: items, visible: visible)
                for batch in batches {
                    let patches = await WallpaperResourceMetadataService.patches(for: batch, libraryURL: libraryURL)
                    guard !Task.isCancelled, let self, self.metadataEnrichmentGeneration == generation,
                          self.isCurrentLibrarySession(session) else { return }
                    guard !patches.isEmpty else { continue }
                    let updated = try await worker.updateMetadata(patches)
                    guard !Task.isCancelled, self.metadataEnrichmentGeneration == generation,
                          self.isCurrentLibrarySession(session) else { return }
                    guard !updated.isEmpty else { continue }
                    let changes = Dictionary(updated.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
                    var merged = self.wallpapers
                    for index in merged.indices {
                        guard let item = changes[merged[index].id],
                              item.sourceURL == merged[index].sourceURL, item.entryURL == merged[index].entryURL else { continue }
                        merged[index].metadata = item.metadata
                        merged[index].thumbnailURL = item.thumbnailURL
                        if item.type == .video || item.type == .scene {
                            self.wallpaperManager.updateDuration(for: item.id, duration: item.metadata?.durationSeconds)
                        }
                    }
                    self.wallpapers = merged
                    self.refreshVisibleWallpapers()
                }
            } catch {
                guard !Task.isCancelled, let self, self.metadataEnrichmentGeneration == generation,
                      self.isCurrentLibrarySession(session) else { return }
                self.lastError = "保存资源信息失败：\(error.localizedDescription)"
            }
        }
    }

    func retryTagEnrichment() {
        guard tagEnrichmentTask == nil else { return }
        attemptedWorkshopTagIDs = []
        tagEnrichmentError = nil
        startTagEnrichment()
    }

    private func startTagEnrichment() {
        guard tagEnrichmentTask == nil else { return }
        let candidates = wallpapers.filter { item in
            guard item.tags == nil, let id = item.workshopItemID else { return false }
            return !attemptedWorkshopTagIDs.contains(id) && !id.isEmpty
                && id.count <= 20 && id.allSatisfy { $0.isASCII && $0.isNumber }
        }
        let ids = Array(Set(candidates.compactMap(\.workshopItemID))).sorted()
        guard !ids.isEmpty else { return }
        attemptedWorkshopTagIDs.formUnion(ids)
        isUpdatingTags = true
        let session = librarySessionID
        let worker = storeWorker
        let client = workshopTagClient
        tagEnrichmentTask = Task { [weak self] in
            var incomplete = false
            do {
                for offset in stride(from: 0, to: ids.count, by: 50) {
                    try Task.checkCancellation()
                    let batch = Array(ids[offset..<min(offset + 50, ids.count)])
                    let metadata = try await client.fetchBatch(itemIDs: batch)
                    try Task.checkCancellation()
                    guard let self, self.isCurrentLibrarySession(session) else { return }
                    var tagsByID: [String: [String]] = [:]
                    for row in metadata where row.isWallpaperEngineItem {
                        tagsByID[row.itemID] = row.tags
                    }
                    if batch.contains(where: { tagsByID[$0] == nil }) { incomplete = true }
                    var patches: [UUID: WallpaperStore.TagPatch] = [:]
                    for item in candidates {
                        guard let id = item.workshopItemID, let tags = tagsByID[id] else { continue }
                        patches[item.id] = .init(tags: tags, sourceURL: item.sourceURL, workshopItemID: id)
                    }
                    let updated = try await worker.updateTags(patches)
                    try Task.checkCancellation()
                    guard self.isCurrentLibrarySession(session) else { return }
                    // Merge only tags; user edits may have landed while the
                    // worker was saving the network response.
                    guard !updated.isEmpty else { continue }
                    let changes = Dictionary(updated.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
                    var merged = self.wallpapers
                    for index in merged.indices {
                        guard let item = changes[merged[index].id], item.sourceURL == merged[index].sourceURL,
                              item.workshopItemID == merged[index].workshopItemID else { continue }
                        merged[index].tags = item.tags
                    }
                    self.wallpapers = merged
                    self.refreshVisibleWallpapers()
                }
                guard let self, self.isCurrentLibrarySession(session) else { return }
                self.tagEnrichmentError = incomplete ? "部分工坊壁纸暂时无法取得标签，可稍后重试。" : nil
            } catch {
                guard !Task.isCancelled, let self, self.isCurrentLibrarySession(session) else { return }
                self.tagEnrichmentError = "工坊标签暂时无法获取，已有标签仍可使用。"
            }
            guard let self, self.isCurrentLibrarySession(session) else { return }
            self.isUpdatingTags = false
            self.tagEnrichmentTask = nil
            self.startTagEnrichment()
        }
    }

    func toggleSelection(for item: WallpaperItem) {
        if selectedWallpaperIDs.contains(item.id) {
            selectedWallpaperIDs.remove(item.id)
        } else {
            selectedWallpaperIDs.insert(item.id)
        }
    }

    func selectAllFiltered() {
        selectedWallpaperIDs.formUnion(filteredWallpapers.map(\.id))
    }

    func clearSelection() {
        selectedWallpaperIDs.removeAll()
    }

    func createGroup(named name: String) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }
        guard trimmedName != WallpaperGroup.ungroupedName,
              !groups.contains(where: { $0.name.caseInsensitiveCompare(trimmedName) == .orderedSame }) else {
            lastError = "已经存在同名分组。"
            return
        }
        let group = WallpaperGroup(name: trimmedName)
        let assignmentIDs = pendingGroupAssignmentIDs
        let worker = storeWorker
        let session = librarySessionID
        Task { [weak self] in
            do {
                let snapshot = try await worker.createGroup(group, assigning: assignmentIDs)
                guard let self, self.isCurrentLibrarySession(session) else { return }
                self.groupCreationSucceeded = true
                self.pendingGroupAssignmentIDs.removeAll()
                self.applyMutationSnapshot(snapshot, enrichMetadata: false)
            } catch {
                guard let self, self.isCurrentLibrarySession(session) else { return }
                self.lastError = error.localizedDescription
            }
        }
    }

    func beginCreateGroup(for ids: Set<UUID>) {
        pendingGroupAssignmentIDs = ids
        groupCreationSucceeded = false
        isNewGroupSheetPresented = true
    }

    /// Drops a cancelled selection so the next group created from the sidebar
    /// does not silently absorb wallpapers from an earlier dismissed sheet.
    /// A successful create flips the flag before dismissing, so its in-flight
    /// assignment IDs are preserved until the worker snapshot lands.
    func discardPendingGroupAssignment() {
        if groupCreationSucceeded {
            groupCreationSucceeded = false
        } else {
            pendingGroupAssignmentIDs = []
        }
    }

    func assignSelected(to groupID: UUID?) {
        assignWallpapers(selectedWallpaperIDs, to: groupID)
    }

    func assignWallpapers(_ ids: Set<UUID>, to groupID: UUID?) {
        let selectedIDs = Set(wallpapers.lazy.map(\.id)).intersection(ids)
        guard !selectedIDs.isEmpty else { return }
        let worker = storeWorker
        let session = librarySessionID
        Task { [weak self] in
            do {
                let snapshot = try await worker.assign(itemsWithIDs: selectedIDs, to: groupID)
                guard let self, self.isCurrentLibrarySession(session) else { return }
                self.applyMutationSnapshot(snapshot, enrichMetadata: false)
            } catch {
                guard let self, self.isCurrentLibrarySession(session) else { return }
                self.lastError = error.localizedDescription
            }
        }
    }

    func removeSelectedWallpapers() {
        let selectedItems = wallpapers.filter { selectedWallpaperIDs.contains($0.id) }
        guard !selectedItems.isEmpty else { return }
        let removedIDs = Set(selectedItems.map(\.id))
        let worker = storeWorker
        let session = librarySessionID
        Task { [weak self] in
            do {
                let snapshot = try await worker.remove(items: selectedItems)
                guard let self, self.isCurrentLibrarySession(session) else { return }
                // Commit the index first. Only after it succeeds do we ask the
                // player to drop references, so a failed delete cannot leave a
                // half-removed queue/assignment state behind.
                LocalWallpaperServer.shared.unregister(
                    wallpaperIDs: Set(removedIDs.map(\.uuidString))
                )
                self.wallpaperManager.removeWallpaperIDs(removedIDs)
                self.selectedWallpaperIDs.subtract(removedIDs)
                if let selectedWallpaperID, removedIDs.contains(selectedWallpaperID) {
                    self.selectedWallpaperID = nil
                }
                self.applyMutationSnapshot(snapshot, enrichMetadata: false)
            } catch {
                guard let self, self.isCurrentLibrarySession(session) else { return }
                self.lastError = error.localizedDescription
            }
        }
    }

    func openQueueEditor(for displayID: String) {
        queueEditorDisplayID = displayID
        isQueueEditorPresented = true
    }

    /// Opens the library queue bound to the display's current mode. Falls back
    /// to the legacy per-display editor when no library queue is bound.
    func openQueue(for displayID: String) {
        if let queueID = wallpaperManager.effectiveQueueID(for: displayID) {
            destination = .queue(queueID)
        } else {
            openQueueEditor(for: displayID)
        }
    }

    func saveQueue(
        for display: DisplayService.Display,
        wallpaperIDs: [UUID],
        intervalSeconds: Double,
        transition: WallpaperTransitionEffect,
        isEnabled: Bool
    ) {
        let queueID = wallpaperManager.boundQueue(for: display.id)?.id ?? PlaybackQueue.defaultQueue.id
        var queue = wallpaperManager.queue(with: queueID) ?? .defaultQueue
        // Editor saves are a full replace: the list on screen is the source of
        // truth for both membership and order.
        queue.replaceWallpaperIDs(wallpaperIDs, markingSortMode: .custom)
        queue.defaultIntervalSeconds = intervalSeconds
        queue.transition = transition
        if !wallpaperManager.updateQueue(queue, items: wallpapers) {
            lastError = queueOperationBlockedError() ?? "保存队列失败，请重试。"
            return
        }
        if isEnabled && !wallpaperIDs.isEmpty {
            wallpaperManager.setActiveQueue(queueID, for: display, policy: playbackPolicy, items: wallpapers)
        } else {
            wallpaperManager.stopQueue(displayID: display.id)
        }
    }

    func importWallpapers() {
        let panel = NSOpenPanel()
        panel.title = "添加壁纸"
        panel.message = "选择图片、视频或本地网页项目"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image, .movie, .html]
        guard panel.runModal() == .OK else { return }
        beginImport(panel.urls)
    }

    func cancelImport() {
        isImporting = false
        isImportInspectionInProgress = false
        pendingImportURLs = []
        pendingImportCandidates = []
        pendingWebEntryCandidates = []
    }

    func beginImport(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        pendingImportURLs = urls
        pendingImportCandidates = []
        pendingWebEntryCandidates = []
        isImportInspectionInProgress = true
        isImporting = true
        let worker = storeWorker
        let session = librarySessionID
        Task { [weak self] in
            let inspection = await worker.inspectImportURLs(urls)
            guard let self,
                  self.isCurrentLibrarySession(session),
                  self.pendingImportURLs == urls else { return }
            self.pendingImportCandidates = inspection.candidates
            self.pendingWebEntryCandidates = inspection.webEntryCandidates
            self.isImportInspectionInProgress = false
        }
    }

    func importURLs(_ urls: [URL], entryURL: URL? = nil, storageMode: StorageMode? = nil) {
        let selectedStorageMode = storageMode ?? self.storageMode
        let worker = storeWorker
        let session = librarySessionID
        Task { [weak self] in
            do {
                let result = try await worker.importItems(at: urls, entryURL: entryURL, storageMode: selectedStorageMode)
                guard let self, self.isCurrentLibrarySession(session) else { return }
                self.isImporting = false
                self.isImportInspectionInProgress = false
                self.pendingImportURLs = []
                self.pendingImportCandidates = []
                self.pendingWebEntryCandidates = []
                self.applyMutationSnapshot(result.snapshot)
                self.selectedWallpaperID = result.importedIDs.last
                self.lastError = nil
                if !result.importedIDs.isEmpty || !result.failures.isEmpty {
                    self.importSummary = ImportSummary(importedCount: result.importedIDs.count, failures: result.failures)
                }
            } catch {
                guard let self, self.isCurrentLibrarySession(session) else { return }
                self.isImporting = false
                self.isImportInspectionInProgress = false
                self.lastError = error.localizedDescription
            }
        }
    }

    func importWebWallpaper(_ url: URL) {
        let worker = storeWorker
        let session = librarySessionID
        Task { [weak self] in
            do {
                let result = try await worker.importWebURL(url)
                guard let self, self.isCurrentLibrarySession(session) else { return }
                self.applyMutationSnapshot(result.snapshot, enrichMetadata: false)
                self.selectedWallpaperID = result.importedIDs.first
                self.importSummary = ImportSummary(importedCount: 1, failures: [])
            } catch {
                guard let self, self.isCurrentLibrarySession(session) else { return }
                self.lastError = error.localizedDescription
            }
        }
    }

    // MARK: - Steam Workshop import

    private lazy var steamWorkshopCoordinator = WorkshopDownloadCoordinator()

    private var activeWorkshopDownloads: Set<String> = []

    func discardSteamWorkshopStaging(itemID: String) async {
        guard !activeWorkshopDownloads.contains(itemID) else { return }
        let context = WorkshopDownloadCoordinator.Context(
            rootDirectory: WorkshopDownloadCoordinator.defaultRootDirectory(),
            credentials: nil
        )
        await steamWorkshopCoordinator.cleanupStaging(itemID: itemID, context: context)
    }

    /// Downloads, validates, and imports one Workshop item.
    func downloadSteamWorkshopItem(
        itemID: String,
        username: String,
        password: String,
        steamGuardCode: String?,
        tags: [String]? = nil,
        onProgress: @escaping @Sendable (WorkshopDownloadProgress) -> Void
    ) async throws -> WorkshopImportPlan {
        // Hold the original library and the staging directory until import commits.
        // A delayed cleanup from an older sheet must never remove a new download.
        try Task.checkCancellation()
        guard !isMigratingLibrary, activeWorkshopDownloads.insert(itemID).inserted else { throw CancellationError() }
        defer { activeWorkshopDownloads.remove(itemID) }
        let worker = storeWorker
        let session = librarySessionID
        let context = WorkshopDownloadCoordinator.Context(
            rootDirectory: WorkshopDownloadCoordinator.defaultRootDirectory(),
            credentials: .init(
                username: username,
                password: password,
                steamGuardCode: steamGuardCode
            )
        )

        let plan = try await steamWorkshopCoordinator.downloadAndPlan(
            itemID: itemID,
            context: context
        ) { phase in
            switch phase {
            case .preparingSteamCMD:
                onProgress(.init(stage: .preparing))
            case .installingSteamCMD(let state):
                switch state {
                case .downloading(let name, let received, let expected):
                    onProgress(.init(
                        stage: .installingSteamCMD,
                        packageName: name,
                        receivedBytes: received,
                        expectedBytes: expected
                    ))
                case .extracting(let name):
                    onProgress(.init(
                        stage: .installingSteamCMD,
                        packageName: name,
                        detail: "正在解压下载组件"
                    ))
                case .checking:
                    onProgress(.init(stage: .installingSteamCMD, detail: "正在检查下载组件"))
                case .committing:
                    onProgress(.init(stage: .installingSteamCMD, detail: "正在完成组件安装"))
                default:
                    onProgress(.init(stage: .installingSteamCMD, detail: "正在准备下载组件"))
                }
            case .downloading(let status, let fraction):
                onProgress(.init(stage: .downloading, detail: status, fraction: fraction))
            case .planning:
                onProgress(.init(stage: .checkingProject))
            }
        }

        guard plan.isSupported else { return plan }

        do {
            try Task.checkCancellation()
            guard !isMigratingLibrary, isCurrentLibrarySession(session) else { throw CancellationError() }
            onProgress(.init(stage: .importing))
            let imported = try await worker.importWorkshopItem(plan, itemID: itemID, tags: tags)
            guard let importedID = imported.importedIDs.first else {
                throw NSError(
                    domain: "WallpaperMac.WorkshopImport",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "工坊壁纸没有导入到壁纸库。"]
                )
            }
            if isCurrentLibrarySession(session) {
                applyMutationSnapshot(imported.snapshot)
                selectedWallpaperID = importedID
            }
            await steamWorkshopCoordinator.cleanupStaging(itemID: itemID, context: context)
            return plan
        } catch {
            if let refreshed = try? await worker.snapshot(), isCurrentLibrarySession(session) {
                applyMutationSnapshot(refreshed)
            }
            await steamWorkshopCoordinator.cleanupStaging(itemID: itemID, context: context)
            throw error
        }
    }

    func importDroppedFiles(from providers: [NSItemProvider]) {
        let collector = DropURLCollector(providerCount: providers.count)
        let session = librarySessionID
        for (index, provider) in providers.enumerated() {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { [weak self] data, error in
                guard error == nil else {
                    collector.submit(nil, at: index)
                    Task { @MainActor [weak self] in
                        guard let self, self.isCurrentLibrarySession(session) else { return }
                        if let urls = collector.drain() {
                            self.beginImport(urls)
                        }
                    }
                    return
                }
                let url: URL?
                if let data = data as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let nsURL = data as? NSURL {
                    url = nsURL as URL
                } else if let string = data as? String {
                    url = URL(fileURLWithPath: string)
                } else {
                    url = nil
                }
                collector.submit(url, at: index)
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrentLibrarySession(session) else { return }
                    if let urls = collector.drain() {
                        self.beginImport(urls)
                    }
                }
            }
        }
        // Watchdog: an NSItemProvider that never calls back would otherwise
        // leave the whole drop silently hanging. After the grace period, force
        // only the *missing* slots to finish so the collected URLs still
        // import and the user gets a partial-failure notice instead of
        // nothing. isComplete() guards the normal case: a drop that already
        // finished must not be re-drained or misreported as a timeout, and a
        // complete-but-not-yet-drained drop must not be stolen.
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self, self.isCurrentLibrarySession(session) else { return }
            if collector.isComplete() {
                if let urls = collector.drain() {
                    self.beginImport(urls)
                }
                return
            }
            collector.forceFinishMissing()
            if let urls = collector.drain() {
                self.beginImport(urls)
                self.lastError = "部分拖拽文件读取失败或超时，仅导入了已读取的文件。"
            } else {
                self.lastError = "部分拖拽文件读取失败或超时，未能导入。"
            }
        }
    }

    private func switchLibrary(to url: URL, notify: Bool = false) {
        guard !isMigratingLibrary else { return }
        let session = librarySessionID
        isMigratingLibrary = true
        Task { [weak self] in
            guard let self else { return }
            defer {
                self.isMigratingLibrary = false
                if self.isCurrentLibrarySession(session) { self.wallpaperManager.resumeLibrary() }
            }
            do {
                try await self.wallpaperManager.drainLibrary()
                guard self.isCurrentLibrarySession(session), self.setLibraryURL(url) else { return }
                if notify { self.showToast("已切换壁纸库") }
            } catch {
                self.lastError = "无法保存当前壁纸库：\(error.localizedDescription)"
            }
        }
    }

    private func setLibraryURL(_ url: URL) -> Bool {
        let normalizedURL = url.standardizedFileURL
        guard !Self.isTemporaryLibraryURL(normalizedURL) else {
            lastError = "不能使用临时目录作为壁纸库：\(normalizedURL.path)。临时目录可能在关机或重启后被系统清理，请选择文稿、图片或其他长期保存的位置。"
            return false
        }
        do {
            try FileManager.default.createDirectory(at: normalizedURL, withIntermediateDirectories: true)
            try libraryAccess.persist(url: normalizedURL)
        } catch {
            lastError = "无法保存壁纸库位置：\(error.localizedDescription)"
            return false
        }
        libraryURL = normalizedURL
        shouldCreateMissingLibraryDirectory = false
        // Invalidate every in-flight mutation from the previous library before
        // swapping workers, and clear the old library's UI state so it cannot
        // be used to delete/apply items in the new one.
        librarySessionID = UUID()
        pendingWebInteractions.removeAll()
        ThumbnailCache.shared.removeAll()
        metadataEnrichmentTask?.cancel()
        libraryLoadTask?.cancel()
        tagEnrichmentTask?.cancel()
        tagEnrichmentTask = nil
        attemptedWorkshopTagIDs = []
        isUpdatingTags = false
        tagEnrichmentError = nil
        selectedTags = []
        wallpapers = []
        groups = []
        visibleWallpapers = []
        selectedWallpaperIDs.removeAll()
        selectedWallpaperID = nil
        pendingImportURLs = []
        pendingImportCandidates = []
        pendingWebEntryCandidates = []
        isImporting = false
        isImportInspectionInProgress = false
        pendingDeleteIDs = []
        pendingGroupAssignmentIDs = []
        pendingQueueAssignmentIDs = []
        isNewGroupSheetPresented = false
        isQueueEditorPresented = false
        queueEditorDisplayID = nil
        isDeleteConfirmationPresented = false
        undoOperation = nil
        toastMessage = nil
        activeToastID = nil
        lastError = nil
        showsHiddenWallpapers = false
        hiddenPasswordIsSet = false
        hiddenAuthRequest = nil
        hiddenAuthError = nil
        store = WallpaperStore(libraryURL: libraryURL)
        storeWorker = WallpaperStoreWorker(libraryURL: libraryURL)
        hiddenPasswordIsSet = (try? store.hiddenWallpaperLock()) != nil
        UserDefaults.standard.set(libraryURL.path, forKey: SettingsKey.libraryPath)
        wallpaperManager.configure(store: store, policy: playbackPolicy)
        reload(afterLoad: restoreWallpaperAssignments)
        return true
    }

    private static func isTemporaryLibraryURL(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        let temporaryPath = FileManager.default.temporaryDirectory.standardizedFileURL.path
        return path == "/tmp"
            || path.hasPrefix("/tmp/")
            || path == "/private/tmp"
            || path.hasPrefix("/private/tmp/")
            || path == "/var/tmp"
            || path.hasPrefix("/var/tmp/")
            || path == "/private/var/tmp"
            || path.hasPrefix("/private/var/tmp/")
            || path == temporaryPath
            || path.hasPrefix(temporaryPath + "/")
    }

    func chooseNewLibraryURL() {
        let panel = NSOpenPanel()
        panel.title = "选择壁纸库位置"
        panel.message = "壁纸库索引和副本将保存到这个文件夹"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = libraryURL.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        switchLibrary(to: url)
    }

    func chooseLibraryForMigration() {
        guard !isMigratingLibrary else { return }
        guard !isImporting, !isImportInspectionInProgress else {
            lastError = "请先完成当前导入，再迁移壁纸库。"
            return
        }
        let panel = NSOpenPanel()
        panel.title = "迁移壁纸库"
        panel.message = "选择一个空文件夹或新建文件夹。当前壁纸库会完整复制到新位置，完成后可决定是否删除旧库。"
        panel.prompt = "迁移到这里"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = libraryURL.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        migrateLibrary(to: url)
    }

    func chooseExistingLibrary() {
        guard !isMigratingLibrary else { return }
        guard !isImporting, !isImportInspectionInProgress else {
            lastError = "请先完成当前导入，再切换壁纸库。"
            return
        }
        let panel = NSOpenPanel()
        panel.title = "选择壁纸库"
        panel.message = "选择一个已有的 WallpaperMac 壁纸库文件夹。应用会切换到该库，不会迁移或删除当前库。"
        panel.prompt = "选择壁纸库"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = libraryURL.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let hasSecurityScope = url.startAccessingSecurityScopedResource()
        defer {
            if hasSecurityScope {
                url.stopAccessingSecurityScopedResource()
            }
        }
        selectExistingLibrary(at: url)
    }

    func selectExistingLibrary(at url: URL) {
        guard !isMigratingLibrary else { return }
        guard !isImporting, !isImportInspectionInProgress else {
            lastError = "请先完成当前导入，再切换壁纸库。"
            return
        }
        let normalizedURL = url.standardizedFileURL
        guard !Self.isTemporaryLibraryURL(normalizedURL) else {
            lastError = "不能使用临时目录作为壁纸库：\(normalizedURL.path)。请选择长期保存的位置。"
            return
        }
        guard normalizedURL != libraryURL.standardizedFileURL else { return }
        guard let validationError = Self.existingLibraryValidationError(at: normalizedURL) else {
            switchLibrary(to: normalizedURL, notify: true)
            return
        }
        lastError = validationError
    }

    private static func existingLibraryValidationError(at url: URL) -> String? {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return "所选位置不是现有文件夹：\(url.path)"
        }
        guard fileManager.isReadableFile(atPath: url.path) else {
            return "无法读取所选文件夹：\(url.path)"
        }

        let libraryMarkers = [
            "wallpapers.json",
            "wallpapers.json.bak",
            "Assets",
            "Thumbnails",
            "playback-queues.json",
            "display-playback-bindings.json",
            "display-assignments.json",
            "display-profiles.json",
            "wallpaper-groups.json",
            "hidden-wallpapers-lock.json",
            "display-queues.migrated"
        ]
        guard libraryMarkers.contains(where: { fileManager.fileExists(atPath: url.appendingPathComponent($0).path) }) else {
            return "所选文件夹中没有找到 WallpaperMac 壁纸库数据。请选择包含 wallpapers.json 或 Assets 等库文件的文件夹。"
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for indexName in ["wallpapers.json", "wallpapers.json.bak"] {
            let indexURL = url.appendingPathComponent(indexName)
            guard fileManager.fileExists(atPath: indexURL.path) else { continue }
            do {
                let data = try Data(contentsOf: indexURL)
                _ = try decoder.decode([WallpaperItem].self, from: data)
            } catch {
                return "无法读取壁纸库索引 \(indexName)：\(error.localizedDescription)"
            }
            break
        }
        return nil
    }

    func migrateLibrary(to destination: URL) {
        guard !isMigratingLibrary else { return }
        let source = libraryURL.standardizedFileURL
        let destination = destination.standardizedFileURL
        guard !Self.isTemporaryLibraryURL(destination) else {
            lastError = "不能迁移到临时目录：\(destination.path)。请选择文稿、图片或其他长期保存的位置。"
            return
        }
        guard destination != source else {
            lastError = "迁移目标与当前壁纸库相同。"
            return
        }

        let worker = storeWorker
        let session = librarySessionID
        metadataEnrichmentTask?.cancel()
        libraryLoadTask?.cancel()
        isMigratingLibrary = true
        Task { [weak self] in
            guard let self else { return }
            defer {
                self.isMigratingLibrary = false
                if self.isCurrentLibrarySession(session) { self.wallpaperManager.resumeLibrary() }
            }
            do {
                try await self.wallpaperManager.drainLibrary()
                let result = try await worker.migrateLibrary(to: destination)
                guard self.isCurrentLibrarySession(session), self.setLibraryURL(destination) else { return }
                self.libraryMigrationCompletion = LibraryMigrationCompletion(
                    oldURL: source,
                    newURL: destination,
                    fileCount: result.fileCount,
                    byteCount: result.byteCount
                )
                self.showToast("壁纸库已迁移")
            } catch {
                guard self.isCurrentLibrarySession(session) else { return }
                self.lastError = error.localizedDescription
            }
        }
    }

    func deleteOldLibrary(at oldURL: URL) {
        let oldURL = oldURL.standardizedFileURL.resolvingSymlinksInPath()
        let current = libraryURL.standardizedFileURL.resolvingSymlinksInPath()
        guard oldURL != current,
              !current.path.hasPrefix(oldURL.path + "/") else {
            lastError = "拒绝删除当前壁纸库或其父目录：\(oldURL.path)"
            return
        }
        let worker = storeWorker
        Task { [weak self] in
            do {
                try await worker.removeLibrary(at: oldURL)
                guard let self else { return }
                self.showToast("已删除旧壁纸库")
            } catch {
                guard let self else { return }
                self.lastError = "旧壁纸库删除失败：\(error.localizedDescription)"
            }
        }
    }

    func setWebInteractionEnabled(_ enabled: Bool, for item: WallpaperItem) {
        guard item.type == .web, item.allowsWebInteraction != enabled,
              pendingWebInteractions[item.id] == nil, !isMigratingLibrary else { return }
        let worker = storeWorker
        let session = librarySessionID
        pendingWebInteractions[item.id] = enabled
        Task { [weak self] in
            do {
                let updated = try await worker.updateWebInteraction(id: item.id, enabled: enabled)
                guard let self, self.isCurrentLibrarySession(session) else { return }
                self.pendingWebInteractions[item.id] = nil
                guard let index = self.wallpapers.firstIndex(where: { $0.id == item.id }) else { return }
                self.wallpapers[index] = updated
                self.refreshVisibleWallpapers()
                self.wallpaperManager.updateWebInteraction(for: updated)
            } catch {
                guard let self, self.isCurrentLibrarySession(session) else { return }
                self.pendingWebInteractions[item.id] = nil
                self.lastError = "保存网页交互设置失败：\(error.localizedDescription)"
            }
        }
    }

    func setFitModeOverride(_ mode: WallpaperFitMode?, for item: WallpaperItem) {
        guard item.fitModeOverride != mode else { return }
        let worker = storeWorker
        let session = librarySessionID
        Task { [weak self] in
            do {
                let persisted = try await worker.updateFitModeOverride(id: item.id, mode: mode)
                guard let self, self.isCurrentLibrarySession(session) else { return }
                if let index = self.wallpapers.firstIndex(where: { $0.id == item.id }) {
                    self.wallpapers[index] = persisted
                    self.refreshVisibleWallpapers()
                }
                self.wallpaperManager.updateFitMode(for: persisted)
            } catch {
                guard let self, self.isCurrentLibrarySession(session) else { return }
                self.lastError = error.localizedDescription
            }
        }
    }

    // MARK: - Lock-screen preview overrides

    func lockScreenPreviewImage(for item: WallpaperItem) async -> NSImage? {
        // For an applied web wallpaper, the live ready page is more useful
        // than an old library thumbnail. A custom override still wins.
        if item.type == .web, item.lockScreenOverrideURL == nil,
           let displayID = wallpaperManager.appliedWallpaperIDs.first(where: { $0.value == item.id })?.key,
           let image = try? await wallpaperManager.lockScreenSnapshot(for: displayID) {
            return image
        }
        guard let url = LockScreenResourceResolver.existingImageURL(for: item) else { return nil }
        return ThumbnailCache.shared.image(at: url)
    }

    func replaceLockScreenImage(for item: WallpaperItem) {
        let panel = NSOpenPanel()
        panel.title = "选择锁屏图片"
        panel.message = "选择一张图片作为该壁纸的锁屏覆盖图。"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let image = NSImage(contentsOf: url),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let data = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) else {
            lastError = "无法读取所选图片，请选择 PNG、JPEG 或其他常见图片格式。"
            return
        }
        let directory = libraryURL.appendingPathComponent("LockScreen", isDirectory: true)
        let destination = directory.appendingPathComponent("\(item.id.uuidString).png")
        do {
            guard LibraryResourcePaths(libraryURL: libraryURL).ownsGeneratedFile(destination, directory: "LockScreen", id: item.id) else {
                throw WallpaperStoreError.permissionDenied(destination)
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: destination, options: .atomic)
        } catch {
            lastError = "保存锁屏图片失败：\(error.localizedDescription)"
            return
        }
        let worker = storeWorker
        let session = librarySessionID
        Task { [weak self] in
            do {
                let persisted = try await worker.updateLockScreenOverride(id: item.id, imageURL: destination)
                guard let self, self.isCurrentLibrarySession(session) else { return }
                if let index = self.wallpapers.firstIndex(where: { $0.id == item.id }) {
                    self.wallpapers[index] = persisted
                }
                self.lockScreenPreviewVersion += 1
                self.notifyLockScreenOverrideChanged(for: item.id)
                self.showToast("锁屏图片已替换")
            } catch {
                guard let self, self.isCurrentLibrarySession(session) else { return }
                self.lastError = error.localizedDescription
            }
        }
    }

    func clearLockScreenOverride(for item: WallpaperItem) {
        guard let oldURL = item.lockScreenOverrideURL else { return }
        let worker = storeWorker
        let session = librarySessionID
        Task { [weak self] in
            do {
                let persisted = try await worker.updateLockScreenOverride(id: item.id, imageURL: nil)
                guard let self, self.isCurrentLibrarySession(session) else { return }
                if let index = self.wallpapers.firstIndex(where: { $0.id == item.id }) {
                    self.wallpapers[index] = persisted
                }
                if LibraryResourcePaths(libraryURL: self.libraryURL).ownsGeneratedFile(oldURL, directory: "LockScreen", id: item.id) {
                    try? FileManager.default.removeItem(at: oldURL)
                }
                self.lockScreenPreviewVersion += 1
                self.notifyLockScreenOverrideChanged(for: item.id)
                self.showToast("已恢复自动锁屏预览")
            } catch {
                guard let self, self.isCurrentLibrarySession(session) else { return }
                self.lastError = error.localizedDescription
            }
        }
    }

    private func notifyLockScreenOverrideChanged(for itemID: UUID) {
        for (displayID, appliedID) in wallpaperManager.appliedWallpaperIDs where appliedID == itemID {
            NotificationCenter.default.post(
                name: .wallpaperMacAppliedWallpaperChanged,
                object: nil,
                userInfo: ["displayID": displayID, "itemID": itemID]
            )
        }
    }

    // MARK: - Hidden wallpapers

    func requestSetShowsHiddenWallpapers(_ enabled: Bool) {
        guard enabled != showsHiddenWallpapers else { return }
        if !enabled {
            lockHiddenWallpapers()
            return
        }
        hiddenPasswordIsSet = (try? store.hiddenWallpaperLock()) != nil
        presentHiddenAuth(
            mode: hiddenPasswordIsSet ? .unlock : .setPassword,
            purpose: .enableVisibility
        )
    }

    func setHidden(_ isHidden: Bool, for ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        if isHidden {
            guard showsHiddenWallpapers else {
                hiddenPasswordIsSet = (try? store.hiddenWallpaperLock()) != nil
                presentHiddenAuth(
                    mode: hiddenPasswordIsSet ? .unlock : .setPassword,
                    purpose: .hide(ids)
                )
                return
            }
        } else {
            // Hidden items are not reachable unless hidden mode is unlocked.
            guard showsHiddenWallpapers else { return }
        }
        persistHidden(isHidden, for: ids)
    }

    func cancelHiddenAuth() {
        hiddenAuthRequest = nil
        hiddenAuthError = nil
    }

    func beginHiddenPasswordReset(for requestID: UUID) {
        guard let request = hiddenAuthRequest,
              request.id == requestID,
              request.mode == .unlock else { return }
        hiddenAuthError = nil
        hiddenAuthRequest = HiddenWallpaperAuthRequest(
            id: request.id,
            mode: .resetPassword,
            purpose: request.purpose
        )
    }

    func requestChangeHiddenPassword() {
        guard hiddenPasswordIsSet else { return }
        presentHiddenAuth(mode: .changePassword, purpose: .changePassword)
    }

    func submitHiddenPassword(
        currentPassword: String,
        password: String,
        confirmation: String?
    ) {
        guard let request = hiddenAuthRequest else { return }
        hiddenAuthError = nil
        switch request.mode {
        case .setPassword, .resetPassword:
            guard confirmation == password else {
                hiddenAuthError = "两次输入的密码不一致。"
                return
            }
            guard HiddenWallpaperLock.isValidPassword(password) else {
                hiddenAuthError = "密码至少需要 \(HiddenWallpaperLock.minimumPasswordLength) 个字符。"
                return
            }
            let worker = storeWorker
            let session = librarySessionID
            Task { [weak self] in
                let lock = await Task.detached(priority: .userInitiated) {
                    HiddenWallpaperLock.make(password: password)
                }.value
                guard let self,
                      self.isCurrentLibrarySession(session),
                      self.hiddenAuthRequest?.id == request.id else { return }
                guard let lock else {
                    self.hiddenAuthError = "无法生成密码校验信息。"
                    return
                }
                do {
                    try await worker.save(hiddenWallpaperLock: lock)
                } catch {
                    self.hiddenAuthError = "无法保存密码：\(error.localizedDescription)"
                    return
                }
                guard self.isCurrentLibrarySession(session),
                      self.hiddenAuthRequest?.id == request.id else { return }
                self.hiddenPasswordIsSet = true
                self.finishHiddenAuth(request)
            }
        case .unlock:
            guard let lock = (try? store.hiddenWallpaperLock()) ?? nil else {
                hiddenAuthError = "未找到密码配置。"
                return
            }
            Task { [weak self] in
                let verified = await Task.detached(priority: .userInitiated) {
                    lock.verify(password: password)
                }.value
                guard let self, self.hiddenAuthRequest?.id == request.id else { return }
                guard verified else {
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    if self.hiddenAuthRequest?.id == request.id {
                        self.hiddenAuthError = "密码不正确。"
                    }
                    return
                }
                self.finishHiddenAuth(request)
            }
        case .changePassword:
            guard confirmation == password else {
                hiddenAuthError = "两次输入的新密码不一致。"
                return
            }
            guard HiddenWallpaperLock.isValidPassword(password) else {
                hiddenAuthError = "新密码至少需要 \(HiddenWallpaperLock.minimumPasswordLength) 个字符。"
                return
            }
            guard let lock = (try? store.hiddenWallpaperLock()) ?? nil else {
                hiddenAuthError = "未找到密码配置。"
                return
            }
            let worker = storeWorker
            let session = librarySessionID
            Task { [weak self] in
                let verified = await Task.detached(priority: .userInitiated) {
                    lock.verify(password: currentPassword)
                }.value
                guard let self,
                      self.isCurrentLibrarySession(session),
                      self.hiddenAuthRequest?.id == request.id else { return }
                guard verified else {
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    if self.isCurrentLibrarySession(session), self.hiddenAuthRequest?.id == request.id {
                        self.hiddenAuthError = "当前密码不正确。"
                    }
                    return
                }

                let updatedLock = await Task.detached(priority: .userInitiated) {
                    HiddenWallpaperLock.make(password: password)
                }.value
                guard self.isCurrentLibrarySession(session),
                      self.hiddenAuthRequest?.id == request.id else { return }
                guard let updatedLock else {
                    self.hiddenAuthError = "无法生成新密码校验信息。"
                    return
                }
                do {
                    try await worker.save(hiddenWallpaperLock: updatedLock)
                } catch {
                    self.hiddenAuthError = "无法保存新密码：\(error.localizedDescription)"
                    return
                }
                guard self.isCurrentLibrarySession(session),
                      self.hiddenAuthRequest?.id == request.id else { return }
                self.finishHiddenAuth(request)
            }
        }
    }

    private func presentHiddenAuth(
        mode: HiddenWallpaperAuthRequest.Mode,
        purpose: HiddenWallpaperAuthRequest.Purpose
    ) {
        hiddenAuthError = nil
        hiddenAuthRequest = HiddenWallpaperAuthRequest(mode: mode, purpose: purpose)
    }

    private func finishHiddenAuth(_ request: HiddenWallpaperAuthRequest) {
        hiddenAuthRequest = nil
        hiddenAuthError = nil
        switch request.purpose {
        case .enableVisibility:
            showsHiddenWallpapers = true
            wallpaperManager.setShowsHiddenWallpapers(true, policy: playbackPolicy, items: wallpapers)
            refreshVisibleWallpapers()
        case .hide(let ids):
            persistHidden(true, for: ids)
        case .changePassword:
            showToast("隐藏壁纸密码已修改")
        }
    }

    /// Re-hides hidden wallpapers from the global shortcut. Enabling hidden
    /// visibility still requires the password; closing it never does.
    private func hideHiddenWallpapersFromShortcut() {
        guard showsHiddenWallpapers else { return }
        lockHiddenWallpapers()
    }

    private func lockHiddenWallpapers() {
        showsHiddenWallpapers = false
        hiddenAuthRequest = nil
        hiddenAuthError = nil
        wallpaperManager.setShowsHiddenWallpapers(false, policy: playbackPolicy, items: wallpapers)
        pruneHiddenSelection()
        refreshVisibleWallpapers()
    }

    private func persistHidden(_ isHidden: Bool, for ids: Set<UUID>) {
        let worker = storeWorker
        let session = librarySessionID
        Task { [weak self] in
            let updated: [WallpaperItem]
            do {
                updated = try await worker.updateHidden(ids: ids, isHidden: isHidden)
            } catch {
                guard let self, self.isCurrentLibrarySession(session) else { return }
                self.lastError = error.localizedDescription
                return
            }
            guard let self, self.isCurrentLibrarySession(session) else { return }
            for item in updated {
                if let index = self.wallpapers.firstIndex(where: { $0.id == item.id }) {
                    self.wallpapers[index] = item
                }
            }
            self.wallpaperManager.updateHiddenState(for: updated)
            if isHidden {
                self.wallpaperManager.removeHiddenItemsFromDefaultQueues(ids)
            }
            self.pruneTagSelection()
            self.refreshVisibleWallpapers()
            if !self.showsHiddenWallpapers {
                self.wallpaperManager.setShowsHiddenWallpapers(
                    false,
                    policy: self.playbackPolicy,
                    items: self.wallpapers
                )
                self.pruneHiddenSelection()
            }
            self.showToast(isHidden ? "已隐藏 \(updated.count) 项" : "已取消隐藏 \(updated.count) 项")
        }
    }

    func apply(item: WallpaperItem, to display: DisplayService.Display) {
        guard item.availability == .available else {
            lastError = "资源不可用，请先恢复文件后重试。"
            return
        }
        do {
            try wallpaperManager.apply(item: item, to: display, policy: playbackPolicy)
            if let index = wallpapers.firstIndex(where: { $0.id == item.id }) {
                wallpapers[index].lastUsedAt = Date()
                let worker = storeWorker
                let session = librarySessionID
                Task { [weak self] in
                    do {
                        // Field-level write: a stale whole-item snapshot could
                        // erase a concurrent fit-mode or metadata change.
                        let persisted = try await worker.touchLastUsed(id: item.id)
                        guard let self,
                              self.isCurrentLibrarySession(session),
                              let currentIndex = self.wallpapers.firstIndex(where: { $0.id == persisted.id }) else { return }
                        self.wallpapers[currentIndex] = persisted
                    } catch {
                        guard let self, self.isCurrentLibrarySession(session) else { return }
                        self.lastError = error.localizedDescription
                    }
                }
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func applyWorkshopProperties(
        for item: WallpaperItem,
        values: [String: WorkshopJSONValue],
        defaults: [String: WorkshopJSONValue],
        selectedFiles: [String: URL],
        definitions: [WorkshopPropertyDefinition]
    ) async throws -> WallpaperItem {
        let worker = storeWorker
        let session = librarySessionID
        let paths = LibraryResourcePaths(libraryURL: libraryURL)
        if !selectedFiles.isEmpty {
            try await worker.validatePropertyTarget(item)
            guard isCurrentLibrarySession(session) else { throw CancellationError() }
        }
        let oldValues = item.workshopProperties ?? [:]
        let fileDefinitions = Dictionary(
            definitions.filter { ["file", "directory", "scenetexture"].contains($0.normalizedType) }.map { ($0.key, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let staged = try await Task.detached(priority: .userInitiated) {
            var persistedValues = values
            var createdFiles: [URL] = []
            guard !selectedFiles.isEmpty else { return (persistedValues, createdFiles) }
            guard item.storageMode == .managedCopy else {
                throw NSError(
                    domain: "WallpaperMac.WorkshopProperties",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "文件配置只能用于应用库中的壁纸副本。"]
                )
            }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: item.sourceURL.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                throw NSError(
                    domain: "WallpaperMac.WorkshopProperties",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "壁纸项目目录不可用，无法保存所选文件。"]
                )
            }
            let destinationDirectory = item.sourceURL.appendingPathComponent("wallpapermac-properties", isDirectory: true)
            guard paths.ownsAsset(item), paths.contains(destinationDirectory) else {
                throw WallpaperStoreError.permissionDenied(item.sourceURL)
            }
            try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
            do {
                for (key, source) in selectedFiles {
                    guard let definition = fileDefinitions[key] else { continue }
                    let sourceValues = try source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    let expectsDirectory = definition.normalizedType == "directory"
                    guard sourceValues.isSymbolicLink != true,
                          sourceValues.isDirectory == expectsDirectory else {
                        throw NSError(
                            domain: "WallpaperMac.WorkshopProperties",
                            code: 3,
                            userInfo: [NSLocalizedDescriptionKey: expectsDirectory
                                ? "请选择文件夹。" : "请选择单个文件。"]
                        )
                    }
                    if !expectsDirectory,
                       !WorkshopPropertyFileTypes.supports(
                           extension: source.pathExtension,
                           fileType: definition.effectiveFileType
                       ) {
                        throw NSError(
                            domain: "WallpaperMac.WorkshopProperties",
                            code: 6,
                            userInfo: [NSLocalizedDescriptionKey: "所选文件类型与壁纸配置要求不符。"]
                        )
                    }
                    let isSceneTexture = definition.normalizedType == "scenetexture"
                    let ext = expectsDirectory ? "" : (isSceneTexture ? "png" : source.pathExtension.lowercased())
                        .filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
                    let name = UUID().uuidString + (ext.isEmpty ? "" : ".\(ext)")
                    let destination = destinationDirectory.appendingPathComponent(name)
                    guard paths.ownsProperty(destination, item: item),
                          !FileManager.default.fileExists(atPath: destination.path) else {
                        throw WallpaperStoreError.permissionDenied(destination)
                    }
                    let accessed = source.startAccessingSecurityScopedResource()
                    defer { if accessed { source.stopAccessingSecurityScopedResource() } }
                    if expectsDirectory {
                        try validateNoSymbolicLinks(in: source)
                    }
                    createdFiles.append(destination)
                    if isSceneTexture {
                        guard let imageSource = CGImageSourceCreateWithURL(source as CFURL, nil),
                              let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil),
                              let imageDestination = CGImageDestinationCreateWithURL(destination as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                            throw NSError(domain: "WallpaperMac.WorkshopProperties", code: 7,
                                userInfo: [NSLocalizedDescriptionKey: "无法读取所选图片，请选择有效的 PNG、JPEG 或其他位图图片。"])
                        }
                        CGImageDestinationAddImage(imageDestination, image, nil)
                        guard CGImageDestinationFinalize(imageDestination) else {
                            throw NSError(domain: "WallpaperMac.WorkshopProperties", code: 8,
                                userInfo: [NSLocalizedDescriptionKey: "无法保存场景配置图片。"])
                        }
                    } else {
                        try FileManager.default.copyItem(at: source, to: destination)
                    }
                    persistedValues[key] = .string("wallpapermac-properties/\(name)")
                }
            } catch {
                for file in createdFiles where paths.ownsProperty(file, item: item) { try? FileManager.default.removeItem(at: file) }
                throw error
            }
            return (persistedValues, createdFiles)
        }.value

        var valuesWerePersisted = false
        do {
            guard isCurrentLibrarySession(session), !Task.isCancelled else { throw CancellationError() }
            let updated = try await worker.updateWorkshopProperties(
                id: item.id,
                properties: staged.0,
                defaults: defaults
            )
            valuesWerePersisted = true
            guard isCurrentLibrarySession(session),
                  let index = wallpapers.firstIndex(where: { $0.id == updated.id }) else { return updated }
            wallpapers[index] = updated
            for displayID in playbackDisplayIDs(for: updated) {
                // Scalar/color/bool/combo Scene edits update live without tearing down the window.
                // updateSceneProperties compares merged property maps and rejects file-backed edits,
                // which (like web wallpapers) fall back to the full reload path.
                let appliedLive = updated.type == .scene && selectedFiles.isEmpty
                    && wallpaperManager.updateSceneProperties(
                        displayID: displayID, item: updated, policy: playbackPolicy
                    )
                if !appliedLive {
                    wallpaperManager.reload(displayID: displayID, policy: playbackPolicy)
                }
            }
            let retained = Set(staged.0.values.compactMap { value -> String? in
                guard case .string(let path) = value else { return nil }
                return path
            })
            Task.detached(priority: .utility) {
                guard paths.ownsAsset(updated), updated.sourceURL == item.sourceURL else { return }
                for value in oldValues.values {
                    guard case .string(let path) = value,
                          path.hasPrefix("wallpapermac-properties/"),
                          !retained.contains(path) else { continue }
                    let oldURL = updated.sourceURL.appendingPathComponent(path)
                    guard paths.ownsProperty(oldURL, item: updated) else { continue }
                    try? FileManager.default.removeItem(at: oldURL)
                }
            }
            showToast("壁纸配置已应用")
            return updated
        } catch {
            if !valuesWerePersisted {
                for file in staged.1 where paths.ownsProperty(file, item: item) { try? FileManager.default.removeItem(at: file) }
            }
            throw error
        }
    }

    func playbackDisplayIDs(for item: WallpaperItem) -> [String] {
        displayService.displays.compactMap { display in
            wallpaperManager.appliedWallpaperIDs[display.id] == item.id ? display.id : nil
        }
    }

    func togglePlayback(for item: WallpaperItem) {
        for displayID in playbackDisplayIDs(for: item) {
            wallpaperManager.togglePlayback(for: displayID)
        }
    }

    func setMuted(_ muted: Bool, for item: WallpaperItem) {
        for displayID in playbackDisplayIDs(for: item) {
            wallpaperManager.setMuted(muted, for: displayID)
        }
    }

    func reloadPlayback(for item: WallpaperItem) {
        for displayID in playbackDisplayIDs(for: item) {
            wallpaperManager.reload(displayID: displayID, policy: playbackPolicy)
        }
    }

    func isPlaying(_ item: WallpaperItem) -> Bool {
        playbackDisplayIDs(for: item).contains { wallpaperManager.playbackStates[$0]?.isPlaying == true }
    }

    func toggleAllPlayback() {
        let shouldPlay = !wallpaperManager.isAnyDynamicWallpaperPlaying
        wallpaperManager.setPlaybackEnabledForAll(shouldPlay)
        NotificationCenter.default.post(
            name: .wallpaperMacPlaybackStateChanged,
            object: nil,
            userInfo: ["isPlaying": shouldPlay]
        )
    }

    func toggleAllMute() {
        wallpaperManager.setMutedForAll(!wallpaperManager.areAllDynamicWallpapersMuted)
    }

    func isMuted(_ item: WallpaperItem) -> Bool {
        let IDs = playbackDisplayIDs(for: item)
        guard let firstID = IDs.first else { return playbackPolicy.isMuted }
        return wallpaperManager.playbackStates[firstID]?.isMuted ?? playbackPolicy.isMuted
    }

    func refreshAvailability(for item: WallpaperItem) {
        let worker = storeWorker
        let session = librarySessionID
        Task { [weak self] in
            do {
                let refreshed = try await worker.refreshAvailability(for: item)
                guard let self,
                      self.isCurrentLibrarySession(session),
                      let index = self.wallpapers.firstIndex(where: { $0.id == item.id }) else { return }
                self.wallpapers[index] = refreshed
                self.refreshVisibleWallpapers()
            } catch {
                guard let self, self.isCurrentLibrarySession(session) else { return }
                self.lastError = error.localizedDescription
            }
        }
    }

    func relocate(item: WallpaperItem) {
        let panel = NSOpenPanel()
        panel.title = "重新定位壁纸资源"
        panel.message = "选择原壁纸文件或网页项目文件夹"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let worker = storeWorker
        let session = librarySessionID
        Task { [weak self] in
            do {
                let snapshot = try await worker.relocate(item: item, to: url)
                guard let self, self.isCurrentLibrarySession(session) else { return }
                self.applyMutationSnapshot(snapshot)
            } catch {
                guard let self, self.isCurrentLibrarySession(session) else { return }
                self.lastError = error.localizedDescription
            }
        }
    }

    func remove(item: WallpaperItem) {
        removeWallpapers(ids: [item.id])
        selectedWallpaperID = nil
    }

    func requestDelete(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        pendingDeleteIDs = ids
        isDeleteConfirmationPresented = true
    }

    func removeWallpapers(ids: Set<UUID>) {
        let items = wallpapers.filter { ids.contains($0.id) }
        guard !items.isEmpty else { return }
        let removedIDs = Set(items.map(\.id))
        let worker = storeWorker
        let session = librarySessionID
        Task { [weak self] in
            do {
                let snapshot = try await worker.remove(items: items)
                guard let self, self.isCurrentLibrarySession(session) else { return }
                // Index first; keep queue/display references intact on failure.
                LocalWallpaperServer.shared.unregister(
                    wallpaperIDs: Set(removedIDs.map(\.uuidString))
                )
                self.wallpaperManager.removeWallpaperIDs(removedIDs)
                self.selectedWallpaperIDs.subtract(removedIDs)
                if let selectedWallpaperID, removedIDs.contains(selectedWallpaperID) {
                    self.selectedWallpaperID = nil
                }
                self.applyMutationSnapshot(snapshot, enrichMetadata: false)
            } catch {
                guard let self, self.isCurrentLibrarySession(session) else { return }
                self.lastError = error.localizedDescription
            }
        }
    }

    func showInFinder(_ item: WallpaperItem) {
        let url = item.entryURL ?? item.sourceURL
        if url.isFileURL {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    var queueLibrary: [PlaybackQueue] { wallpaperManager.playbackQueues }

    func queueKind(_ queue: PlaybackQueue) -> PlaybackQueueKind {
        let byID = UniquedDictionary.build(wallpapers.map { ($0.id, $0) }, label: "queue items")
        return queue.kind(items: byID)
    }

    func queues(for kind: PlaybackQueueKind) -> [PlaybackQueue] {
        queueLibrary
            .filter { queueKind($0) == kind }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func queueSlotID(for displayID: String, kind: PlaybackQueueKind) -> UUID? {
        wallpaperManager.queueSlotID(for: displayID, kind: kind)
    }

    @discardableResult
    func setQueueSlot(_ kind: PlaybackQueueKind, queue: PlaybackQueue?, for displayID: String) -> Bool {
        guard let display = displayService.displays.first(where: { $0.id == displayID }) else {
            lastError = "该显示器当前不可用。"
            return false
        }
        let accepted = wallpaperManager.setQueueSlot(
            kind,
            queueID: queue?.id,
            for: display.id,
            policy: playbackPolicy,
            items: wallpapers
        )
        if !accepted {
            lastError = kind == .normal
                ? "默认模式只能选择不含隐藏壁纸的队列。"
                : "隐藏模式只能选择包含隐藏壁纸的队列。"
        }
        return accepted
    }

    func beginCreateQueue(for ids: Set<UUID> = []) {        pendingQueueAssignmentIDs = ids
        isNewQueueSheetPresented = true
    }

    @discardableResult
    func createQueue(named name: String) -> PlaybackQueue? {
        guard let queue = wallpaperManager.createQueue(named: name) else {
            lastError = queueOperationBlockedError() ?? "已经存在同名播放队列，或名称为空。"
            return nil
        }
        if !pendingQueueAssignmentIDs.isEmpty {
            wallpaperManager.addWallpaperIDs(Array(pendingQueueAssignmentIDs), to: queue.id, items: wallpapers)
            pendingQueueAssignmentIDs.removeAll()
        }
        return wallpaperManager.queue(with: queue.id)
    }

    @discardableResult
    func duplicateQueue(_ queue: PlaybackQueue) -> PlaybackQueue? {
        guard let copy = wallpaperManager.createQueue(
            named: "\(queue.name) 副本",
            playbackMode: queue.playbackMode,
            completionBehavior: queue.completionBehavior,
            advanceMode: queue.advanceMode,
            defaultIntervalSeconds: queue.defaultIntervalSeconds,
            transition: queue.transition
        ) else {
            lastError = "无法创建队列副本，请检查名称是否重复。"
            return nil
        }
        var duplicate = copy
        duplicate.sortMode = queue.sortMode
        duplicate.itemIntervalOverrides = queue.itemIntervalOverrides
        duplicate.addWallpaperIDs(queue.wallpaperIDs)
        _ = wallpaperManager.updateQueue(duplicate, items: wallpapers)
        return wallpaperManager.queue(with: copy.id)
    }

    func deleteQueue(_ queue: PlaybackQueue) {
        guard !queue.isDefault else {
            lastError = "默认队列不可删除。"
            return
        }
        if !wallpaperManager.deleteQueue(id: queue.id, policy: playbackPolicy, items: wallpapers) {
            lastError = queueOperationBlockedError() ?? "删除队列失败，请重试。"
        }
    }

    func addWallpapers(_ ids: Set<UUID>, to queueID: UUID) {
        let ordered = wallpapers.filter { ids.contains($0.id) }.map(\.id)
        wallpaperManager.addWallpaperIDs(ordered, to: queueID, items: wallpapers)
    }

    func removeWallpapers(_ ids: Set<UUID>, from queueID: UUID) {
        guard !ids.isEmpty else { return }
        wallpaperManager.removeWallpaperIDs(ids, from: queueID)
        showToast("已从队列移除 \(ids.count) 项", undo: { [weak self] in
            guard let self else { return }
            self.wallpaperManager.addWallpaperIDs(Array(ids), to: queueID, items: self.wallpapers)
        })
    }

    func moveWallpaper(in queue: PlaybackQueue, from source: Int, to destination: Int) {
        var updated = queue
        updated.moveWallpaper(from: source, to: destination)
        if !wallpaperManager.updateQueue(updated, items: wallpapers) {
            lastError = queueOperationBlockedError() ?? "调整队列顺序失败，请重试。"
        }
    }

    @discardableResult
    func setActiveQueue(_ queue: PlaybackQueue, for displayID: String) -> Bool {
        guard let display = displayService.displays.first(where: { $0.id == displayID }) else {
            lastError = "该显示器当前不可用。"
            return false
        }
        let itemsByID = UniquedDictionary.build(wallpapers.map { ($0.id, $0) }, label: "queue items")
        let hasPlayableItem = queue.wallpaperIDs.contains { itemID in
            WallpaperVisibility.isEligible(itemsByID[itemID], showsHidden: showsHiddenWallpapers)
        }
        guard hasPlayableItem else {
            lastError = "该队列没有当前可播放的壁纸，请检查隐藏模式或恢复失效资源。"
            return false
        }
        let accepted = wallpaperManager.setActiveQueue(
            queue.id,
            for: display,
            policy: playbackPolicy,
            items: wallpapers
        )
        if !accepted {
            lastError = queueOperationBlockedError() ?? "应用队列失败，请重试。"
        }
        return accepted
    }

    func toggleFavorites(for ids: Set<UUID>) {
        let items = wallpapers.filter { ids.contains($0.id) }
        guard !items.isEmpty else { return }
        let shouldFavorite = !items.allSatisfy(\.isFavorite)
        let worker = storeWorker
        let session = librarySessionID
        Task { [weak self] in
            do {
                let snapshot = try await worker.setFavorite(itemIDs: ids, isFavorite: shouldFavorite)
                guard let self, self.isCurrentLibrarySession(session) else { return }
                self.applyMutationSnapshot(snapshot, enrichMetadata: false)
            } catch {
                guard let self, self.isCurrentLibrarySession(session) else { return }
                self.lastError = error.localizedDescription
            }
        }
    }

    func showToast(_ message: String, undo: (() -> Void)? = nil) {
        // Tag each toast so a stale timer cannot clear a newer one that reused
        // the same message text (including undo prompts).
        let toastID = UUID()
        activeToastID = toastID
        toastMessage = message
        undoOperation = undo
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.activeToastID == toastID else { return }
            self.toastMessage = nil
            self.undoOperation = nil
            self.activeToastID = nil
        }
    }

    func undoLastAction() {
        undoOperation?()
        undoOperation = nil
        toastMessage = nil
    }

    func appliedDisplayNames(for item: WallpaperItem) -> [String] {
        displayService.displays.compactMap { display in
            wallpaperManager.appliedWallpaperIDs[display.id] == item.id ? display.name : nil
        }
    }

    func toggleFavorite(_ item: WallpaperItem) {
        toggleFavorites(for: [item.id])
    }

    private func applySettingsFromDefaults() {
        let defaults = UserDefaults.standard
        storageMode = StorageMode(rawValue: defaults.string(forKey: SettingsKey.storageMode) ?? "") ?? .managedCopy
        playbackPolicy = PlaybackPolicy(
            isMuted: defaults.object(forKey: SettingsKey.muted) as? Bool ?? true,
            loops: defaults.object(forKey: SettingsKey.loops) as? Bool ?? true,
            pauseOnBattery: defaults.object(forKey: SettingsKey.pauseOnBattery) as? Bool ?? false,
            pauseInFullScreenApps: defaults.object(forKey: SettingsKey.pauseInFullScreen) as? Bool ?? false,
            fitMode: WallpaperFitMode(rawValue: defaults.string(forKey: SettingsKey.fitMode) ?? "") ?? .fill
        )
        wallpaperManager.update(policy: playbackPolicy)
        if let path = defaults.string(forKey: SettingsKey.libraryPath) {
            let configuredURL = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            if configuredURL != libraryURL.standardizedFileURL {
                switchLibrary(to: configuredURL)
            }
        }
    }
}
