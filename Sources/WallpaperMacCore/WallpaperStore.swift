import Darwin
import Foundation

public enum WallpaperStoreError: Error, LocalizedError, Equatable {
    case sourceMissing(URL)
    case unsupportedSource(URL)
    case itemNotFound(UUID)
    case permissionDenied(URL)
    case invalidHTMLEntry(URL)
    case invalidWebURL
    case queuePersistenceBlocked(String)

    public var errorDescription: String? {
        switch self {
        case .sourceMissing(let url):
            return "壁纸资源不存在：\(url.path)"
        case .unsupportedSource(let url):
            return "不支持的壁纸资源：\(url.lastPathComponent)"
        case .itemNotFound(let id):
            return "找不到壁纸记录：\(id.uuidString)"
        case .permissionDenied(let url):
            return "没有权限读取壁纸资源：\(url.path)"
        case .invalidHTMLEntry(let url):
            return "网页入口文件无效：\(url.path)"
        case .invalidWebURL:
            return "请输入有效的 HTTP 或 HTTPS 网址，且不要包含账号密码。"
        case .queuePersistenceBlocked(let reason):
            return "播放队列文件读取失败，已暂停写入以避免覆盖原文件：\(reason)"
        }
    }
}

public enum PlaybackQueueFileState: Equatable, Sendable {
    case missing
    case loaded
    case failed(String)
}

public struct PlaybackQueueLoadResult: Equatable, Sendable {
    public let queues: [PlaybackQueue]
    public let bindings: [DisplayPlaybackBinding]
    public let queuesFile: PlaybackQueueFileState
    public let bindingsFile: PlaybackQueueFileState

    public var loadError: String? {
        if case .failed(let message) = queuesFile { return message }
        if case .failed(let message) = bindingsFile { return message }
        return nil
    }

    /// A read/decode failure means the in-memory fallback must never be
    /// written back over the user's original files.
    public var blocksPersistence: Bool { loadError != nil }
}

public final class WallpaperStore {
    public let libraryURL: URL
    private let fileManager: FileManager
    private var resources: LibraryResourcePaths { LibraryResourcePaths(libraryURL: libraryURL) }
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var queuePersistenceGate = LibraryPersistenceGate()

    // This in-memory cache lives only as long as this library and this build
    // of the normalization rules. Never trust the index for file identity.
    private final class VideoRevision {
        let info: stat

        init?(_ url: URL) {
            var current = stat()
            guard lstat(url.path, &current) == 0, current.st_mode & S_IFMT == S_IFREG else { return nil }
            info = current
        }

        func matches(_ other: VideoRevision) -> Bool {
            info.st_dev == other.info.st_dev && info.st_ino == other.info.st_ino &&
            info.st_size == other.info.st_size && info.st_mtimespec.tv_sec == other.info.st_mtimespec.tv_sec &&
            info.st_mtimespec.tv_nsec == other.info.st_mtimespec.tv_nsec &&
            info.st_ctimespec.tv_sec == other.info.st_ctimespec.tv_sec &&
            info.st_ctimespec.tv_nsec == other.info.st_ctimespec.tv_nsec
        }
    }

    private let checkedVideos = NSCache<NSURL, VideoRevision>()

    private var metadataURL: URL {
        libraryURL.appendingPathComponent("wallpapers.json")
    }

    private var metadataBackupURL: URL {
        libraryURL.appendingPathComponent("wallpapers.json.bak")
    }

    private var indexNeedsReconcileURL: URL {
        libraryURL.appendingPathComponent("wallpapers.json.recover")
    }

    private var assignmentsURL: URL {
        libraryURL.appendingPathComponent("display-assignments.json")
    }

    private var groupsURL: URL {
        libraryURL.appendingPathComponent("wallpaper-groups.json")
    }

    private var displayQueuesURL: URL {
        libraryURL.appendingPathComponent("display-queues.json")
    }

    private var playbackQueuesURL: URL {
        libraryURL.appendingPathComponent("playback-queues.json")
    }

    private var displayPlaybackBindingsURL: URL {
        libraryURL.appendingPathComponent("display-playback-bindings.json")
    }

    private var queueConfigurationTransactionURL: URL {
        libraryURL.appendingPathComponent("playback-queue-configuration.pending.json")
    }

    private var displayProfilesURL: URL {
        libraryURL.appendingPathComponent("display-profiles.json")
    }

    private var hiddenWallpaperLockURL: URL {
        libraryURL.appendingPathComponent("hidden-wallpapers-lock.json")
    }

    private var migrationPlanURL: URL {
        libraryURL.appendingPathComponent("display-queue-migration-plan.json")
    }

    private var migrationMarkerURL: URL {
        libraryURL.appendingPathComponent("display-queues.migrated")
    }

    public init(libraryURL: URL, fileManager: FileManager = .default) {
        self.libraryURL = libraryURL
        self.fileManager = fileManager
        checkedVideos.countLimit = 10_000
        self.encoder = JSONEncoder()
        self.decoder = JSONDecoder()
        self.encoder.dateEncodingStrategy = .iso8601
        self.decoder.dateDecodingStrategy = .iso8601
    }

    public func items() throws -> [WallpaperItem] {
        guard fileManager.fileExists(atPath: metadataURL.path) else {
            // A missing index while managed assets are still on disk means the
            // library was damaged (failed atomic write, sync conflict, manual
            // deletion) rather than freshly created. Try to self-heal from the
            // last known-good snapshot before treating the library as empty.
            if try recoverIndexFromBackup() {
                return try items()
            }
            return []
        }
        let data = try Data(contentsOf: metadataURL)
        return try decoder.decode([WallpaperItem].self, from: data)
            .sorted { $0.createdAt > $1.createdAt }
    }

    public func save(items: [WallpaperItem]) throws {
        try save(items)
    }

    public func groups() throws -> [WallpaperGroup] {
        guard fileManager.fileExists(atPath: groupsURL.path) else {
            return []
        }
        let data = try Data(contentsOf: groupsURL)
        return try decoder.decode([WallpaperGroup].self, from: data)
            .sorted { $0.createdAt < $1.createdAt }
    }

    public func save(groups: [WallpaperGroup]) throws {
        try ensureLibraryDirectories()
        let data = try encoder.encode(groups)
        try data.write(to: groupsURL, options: .atomic)
    }

    public func playbackQueues() throws -> [PlaybackQueue] {
        try migrateLegacyDisplayQueuesIfNeeded()
        if fileManager.fileExists(atPath: playbackQueuesURL.path) {
            let data = try Data(contentsOf: playbackQueuesURL)
            var queues = try decoder.decode([PlaybackQueue].self, from: data)
            queues = normalizedQueues(queues)
            return queues.sorted { lhs, rhs in
                if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
                return lhs.createdAt < rhs.createdAt
            }
        }
        return [PlaybackQueue.defaultQueue]
    }

    public func save(playbackQueues: [PlaybackQueue]) throws {
        try ensureQueuePersistenceAllowed()
        try recoverPendingQueueConfigurationTransaction()
        try ensureLibraryDirectories()
        let normalized = normalizedQueues(playbackQueues)
        let data = try encoder.encode(normalized)
        try data.write(to: playbackQueuesURL, options: .atomic)
    }

    public func displayPlaybackBindings() throws -> [DisplayPlaybackBinding] {
        try migrateLegacyDisplayQueuesIfNeeded()
        guard fileManager.fileExists(atPath: displayPlaybackBindingsURL.path) else { return [] }
        let data = try Data(contentsOf: displayPlaybackBindingsURL)
        return try decoder.decode([DisplayPlaybackBinding].self, from: data)
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    public func save(displayPlaybackBindings: [DisplayPlaybackBinding]) throws {
        try ensureQueuePersistenceAllowed()
        try recoverPendingQueueConfigurationTransaction()
        try ensureLibraryDirectories()
        let data = try encoder.encode(displayPlaybackBindings)
        try data.write(to: displayPlaybackBindingsURL, options: .atomic)
    }

    public var isPlaybackQueuePersistenceBlocked: Bool {
        queuePersistenceGate.blocksPersistence
    }

    public var playbackQueuePersistenceError: String? {
        queuePersistenceGate.loadError
    }

    /// Loads both queue files as one recovery point and records whether a
    /// failed read must block all future writes. A missing file is a normal
    /// first-run state and stays writable; only a present-but-unreadable file
    /// blocks persistence.
    public func loadPlaybackQueueConfiguration() -> PlaybackQueueLoadResult {
        let queuesExisted = fileManager.fileExists(atPath: playbackQueuesURL.path)
        var queues: [PlaybackQueue] = [.defaultQueue]
        var queuesFile: PlaybackQueueFileState = .missing
        do {
            queues = try playbackQueues()
            queuesFile = queuesExisted ? .loaded : .missing
        } catch {
            queuesFile = .failed("无法读取播放队列：\(error.localizedDescription)")
        }

        let bindingsExisted = fileManager.fileExists(atPath: displayPlaybackBindingsURL.path)
        var bindings: [DisplayPlaybackBinding] = []
        var bindingsFile: PlaybackQueueFileState = .missing
        do {
            bindings = try displayPlaybackBindings()
            bindingsFile = bindingsExisted ? .loaded : .missing
        } catch {
            bindingsFile = .failed("无法读取显示器队列绑定：\(error.localizedDescription)")
        }

        let result = PlaybackQueueLoadResult(
            queues: queues,
            bindings: bindings,
            queuesFile: queuesFile,
            bindingsFile: bindingsFile
        )
        if let error = result.loadError {
            queuePersistenceGate.recordLoadFailure(error)
        } else {
            queuePersistenceGate.recordSuccessfulLoad()
        }
        return result
    }

    public func save(
        playbackQueues: [PlaybackQueue],
        displayPlaybackBindings: [DisplayPlaybackBinding]
    ) throws {
        try ensureQueuePersistenceAllowed()
        try ensureLibraryDirectories()
        let transaction = QueueConfigurationTransaction(
            queues: normalizedQueues(playbackQueues),
            bindings: displayPlaybackBindings
        )
        let data = try encoder.encode(transaction)
        try data.write(to: queueConfigurationTransactionURL, options: .atomic)
        try writeQueueConfigurationFiles(transaction)
        try? fileManager.removeItem(at: queueConfigurationTransactionURL)
    }

    private struct QueueConfigurationTransaction: Codable {
        let queues: [PlaybackQueue]
        let bindings: [DisplayPlaybackBinding]
    }

    private func writeQueueConfigurationFiles(_ transaction: QueueConfigurationTransaction) throws {
        try ensureLibraryDirectories()
        let queuesData = try encoder.encode(normalizedQueues(transaction.queues))
        let bindingsData = try encoder.encode(transaction.bindings)
        try queuesData.write(to: playbackQueuesURL, options: .atomic)
        try bindingsData.write(to: displayPlaybackBindingsURL, options: .atomic)
    }

    private func recoverPendingQueueConfigurationTransaction() throws {
        guard fileManager.fileExists(atPath: queueConfigurationTransactionURL.path) else { return }
        let data = try Data(contentsOf: queueConfigurationTransactionURL)
        let transaction = try decoder.decode(QueueConfigurationTransaction.self, from: data)
        try writeQueueConfigurationFiles(transaction)
        try fileManager.removeItem(at: queueConfigurationTransactionURL)
    }

    private func ensureQueuePersistenceAllowed() throws {
        if let error = queuePersistenceGate.loadError {
            throw WallpaperStoreError.queuePersistenceBlocked(error)
        }
    }

    private func normalizedQueues(_ queues: [PlaybackQueue]) -> [PlaybackQueue] {
        var result: [PlaybackQueue] = []
        var seenIDs = Set<UUID>()
        var hasDefault = false
        for value in queues {
            var queue = value
            queue.normalize()
            guard seenIDs.insert(queue.id).inserted else { continue }
            if queue.isDefault {
                if hasDefault { continue }
                hasDefault = true
            }
            result.append(queue)
        }
        if !hasDefault {
            result.insert(.defaultQueue, at: 0)
        }
        return result
    }

    /// Legacy `display-queues.json` migration with crash-safe commit protocol.
    ///
    /// Layout:
    /// - `display-queue-migration-plan.json` — full generated queues/bindings
    ///   (the mapping from legacy display IDs to queue UUIDs lives here).
    /// - `display-playback-bindings.json` then `playback-queues.json` — the
    ///   modern pair. Either may be missing after a crash; the plan restores it.
    /// - `display-queues.migrated` — commit marker. Modern files without a
    ///   marker are treated as an untrusted partial migration and can be
    ///   regenerated from the still-present legacy file.
    private func migrateLegacyDisplayQueuesIfNeeded() throws {
        try recoverPendingQueueConfigurationTransaction()
        if fileManager.fileExists(atPath: migrationMarkerURL.path) {
            return
        }

        // Resume an interrupted migration first: the plan already holds the
        // canonical queue UUIDs, so regenerating cannot orphan bindings.
        if fileManager.fileExists(atPath: migrationPlanURL.path) {
            try resumeMigrationFromPlan()
            return
        }

        guard fileManager.fileExists(atPath: displayQueuesURL.path) else {
            // No legacy source. If a complete modern pair already decodes,
            // record the marker so future loads skip this path.
            if validatesModernQueueFiles() {
                try commitMigration(removingLegacy: false)
            }
            return
        }

        let legacyQueues: [DisplayPlaybackQueue]?
        do {
            let data = try Data(contentsOf: displayQueuesURL)
            legacyQueues = try decoder.decode([DisplayPlaybackQueue].self, from: data)
        } catch {
            // Corrupt or unreadable legacy must not fail queue loading. Skip
            // migration and leave whatever modern files exist in place.
            NSLog("WallpaperMac: skipping legacy queue migration: \(error.localizedDescription)")
            legacyQueues = nil
        }

        // Users who migrated with an older build kept display-queues.json and
        // never wrote a marker — and may have edited queues/bindings since.
        // The validated modern pair is authoritative; only regenerate when it
        // is missing or fails cross-checks (an interrupted newer migration).
        // A non-empty legacy file paired with empty modern bindings is an
        // incomplete migration, not an authoritative modern state: retiring it
        // would silently drop every display's active queue and progress.
        if validatesModernQueueFiles(requiringBindingsFor: legacyQueues) {
            try commitMigration(removingLegacy: true)
            return
        }

        guard let legacyQueues else { return }

        var queues: [PlaybackQueue] = [.defaultQueue]
        var bindings: [DisplayPlaybackBinding] = []
        var usedNames = Set<String>()

        for legacy in legacyQueues {
            var name = legacy.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty { name = "显示器队列" }
            let baseName = name
            var suffix = 2
            while usedNames.contains(name) || name == PlaybackQueue.defaultName {
                name = "\(baseName) \(suffix)"
                suffix += 1
            }
            usedNames.insert(name)
            let queue = PlaybackQueue(
                name: name,
                wallpaperIDs: legacy.wallpaperIDs,
                defaultIntervalSeconds: legacy.normalizedIntervalSeconds,
                transition: legacy.transition
            )
            queues.append(queue)
            let state = DisplayQueueState(
                queueID: queue.id,
                currentIndex: legacy.currentIndex,
                isPlaying: legacy.isEnabled,
                isEnabled: legacy.isEnabled
            )
            bindings.append(DisplayPlaybackBinding(
                displayID: legacy.displayID,
                displayName: legacy.displayName,
                activeQueueID: queue.id,
                queueStates: [queue.id: state]
            ))
        }

        try ensureLibraryDirectories()
        let plan = MigrationPlan(queues: queues, bindings: bindings)
        try encoder.encode(plan).write(to: migrationPlanURL, options: .atomic)
        try writeMigrationOutputs(queues: queues, bindings: bindings)
        try commitMigration(removingLegacy: true)
    }

    private struct MigrationPlan: Codable {
        let queues: [PlaybackQueue]
        let bindings: [DisplayPlaybackBinding]
    }

    private func resumeMigrationFromPlan() throws {
        let data = try Data(contentsOf: migrationPlanURL)
        let plan = try decoder.decode(MigrationPlan.self, from: data)
        try writeMigrationOutputs(queues: plan.queues, bindings: plan.bindings)
        try commitMigration(removingLegacy: true)
    }

    private func writeMigrationOutputs(queues: [PlaybackQueue], bindings: [DisplayPlaybackBinding]) throws {
        try ensureLibraryDirectories()
        // Bindings first: a crash here leaves only the plan + legacy (or plan
        // alone), never a queues file that cannot be reconciled without it.
        try encoder.encode(bindings).write(to: displayPlaybackBindingsURL, options: .atomic)
        try encoder.encode(queues).write(to: playbackQueuesURL, options: .atomic)
    }

    private func commitMigration(removingLegacy: Bool) throws {
        try ensureLibraryDirectories()
        let stamp = ISO8601DateFormatter().string(from: Date())
        try Data("migrated \(stamp)\n".utf8).write(to: migrationMarkerURL, options: .atomic)
        try? fileManager.removeItem(at: migrationPlanURL)
        if removingLegacy {
            let retired = libraryURL.appendingPathComponent("display-queues.json.migrated")
            if fileManager.fileExists(atPath: displayQueuesURL.path) {
                try? fileManager.removeItem(at: retired)
                try? fileManager.moveItem(at: displayQueuesURL, to: retired)
            }
        }
    }

    /// True when both modern files decode and cross-reference cleanly.
    ///
    /// When a non-empty legacy queue file is still present, an empty modern
    /// bindings file cannot represent a completed migration: the legacy file
    /// is the only remaining source of per-display queue state. Treat that
    /// combination as incomplete so it is regenerated instead of retired.
    private func validatesModernQueueFiles(
        requiringBindingsFor legacyQueues: [DisplayPlaybackQueue]? = nil
    ) -> Bool {
        guard fileManager.fileExists(atPath: playbackQueuesURL.path),
              fileManager.fileExists(atPath: displayPlaybackBindingsURL.path) else {
            return false
        }
        guard let queueData = try? Data(contentsOf: playbackQueuesURL),
              let queues = try? decoder.decode([PlaybackQueue].self, from: queueData),
              let bindingData = try? Data(contentsOf: displayPlaybackBindingsURL),
              let bindings = try? decoder.decode([DisplayPlaybackBinding].self, from: bindingData) else {
            return false
        }
        if let legacyQueues, !legacyQueues.isEmpty, bindings.isEmpty {
            return false
        }
        let queueIDs = Set(queues.map(\.id))
        guard queues.contains(where: \.isDefault) else { return false }
        for binding in bindings {
            guard queueIDs.contains(binding.activeQueueID) else { return false }
            for state in binding.queueStates.values where !queueIDs.contains(state.queueID) {
                return false
            }
        }
        return true
    }

    public func displayQueues() throws -> [DisplayPlaybackQueue] {
        guard fileManager.fileExists(atPath: displayQueuesURL.path) else {
            return []
        }
        let data = try Data(contentsOf: displayQueuesURL)
        return try decoder.decode([DisplayPlaybackQueue].self, from: data).map { queue in
            var normalized = queue
            normalized.normalize()
            return normalized
        }.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    public func save(displayQueues: [DisplayPlaybackQueue]) throws {
        try ensureLibraryDirectories()
        let normalized = displayQueues.map { queue -> DisplayPlaybackQueue in
            var queue = queue
            queue.normalize()
            return queue
        }
        let data = try encoder.encode(normalized)
        try data.write(to: displayQueuesURL, options: .atomic)
    }

    public func webEntryCandidates(at sourceURL: URL) -> [URL] {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: sourceURL.path, isDirectory: &isDirectory) else {
            return []
        }
        if !isDirectory.boolValue {
            return [sourceURL].filter { ["html", "htm"].contains($0.pathExtension.lowercased()) }
        }
        guard let enumerator = fileManager.enumerator(
            at: sourceURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        let candidates: [URL] = enumerator.compactMap { candidate in
            guard let url = candidate as? URL,
                  ["html", "htm"].contains(url.pathExtension.lowercased()),
                  (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true else {
                return nil
            }
            return url
        }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }

        let manifestURL = sourceURL.appendingPathComponent("project.json")
        let declaredEntry: URL? = {
            guard let manifest = try? WorkshopProjectManifest.parse(at: manifestURL),
                  manifest.kind == .web,
                  let file = manifest.file?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !file.isEmpty else {
                return nil
            }
            return WorkshopImportPlanner.resolveEntry(file, in: sourceURL).standardizedFileURL
        }()
        return candidates.sorted { lhs, rhs in
            let lhsPath = lhs.standardizedFileURL
            let rhsPath = rhs.standardizedFileURL
            let lhsPriority = lhsPath == declaredEntry ? 0 : (lhs.lastPathComponent.lowercased() == "index.html" ? 1 : 2)
            let rhsPriority = rhsPath == declaredEntry ? 0 : (rhs.lastPathComponent.lowercased() == "index.html" ? 1 : 2)
            if lhsPriority != rhsPriority { return lhsPriority < rhsPriority }
            return lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
        }
    }

    @discardableResult
    public func importWebURL(_ url: URL) throws -> WallpaperItem {
        guard WebWallpaperURL.isValid(url) else {
            throw WallpaperStoreError.invalidWebURL
        }
        try ensureLibraryDirectories()
        let item = WallpaperItem(
            name: url.host ?? url.absoluteString,
            type: .web,
            sourceURL: url,
            storageMode: .externalReference
        )
        var currentItems = try items()
        currentItems.append(item)
        try save(currentItems)
        return item
    }

    @discardableResult
    public func importItem(
        at sourceURL: URL,
        storageMode: StorageMode,
        entryURL: URL? = nil,
        tags: [String]? = nil,
        workshopItemID: String? = nil,
        workshopTitle: String? = nil,
        workshopProperties: [String: WorkshopJSONValue]? = nil
    ) throws -> WallpaperItem {
        let pending = try prepareImport(
            at: sourceURL, storageMode: storageMode, entryURL: entryURL, tags: tags,
            workshopItemID: workshopItemID, workshopTitle: workshopTitle, workshopProperties: workshopProperties
        )
        do {
            try commitImports([pending])
            return pending.item
        } catch {
            rollbackImport(pending)
            throw error
        }
    }

    // Only creations belong to this transaction. A Scene preview may be
    // borrowed directly from an external project, including on rollback.
    struct PreparedImport {
        let item: WallpaperItem
        let directory: URL?
        let thumbnail: URL?
    }

    func commitImports(_ batch: [PreparedImport]) throws {
        guard !batch.isEmpty else { return }
        var latest = try items()
        latest.append(contentsOf: batch.map(\.item))
        try save(latest)
    }

    func rollbackImport(_ pending: PreparedImport) {
        cleanupImport(id: pending.item.id, directory: pending.directory, thumbnail: pending.thumbnail)
    }

    private func cleanupImport(id: UUID, directory: URL?, thumbnail: URL?) {
        if let thumbnail, resources.ownsGeneratedFile(thumbnail, directory: "Thumbnails", id: id) {
            try? fileManager.removeItem(at: thumbnail)
        }
        if let directory, directory == managedAssetDirectory(for: id), resources.contains(directory) {
            try? fileManager.removeItem(at: directory)
        }
    }

    func prepareImport(
        at sourceURL: URL,
        storageMode: StorageMode,
        entryURL: URL? = nil,
        tags: [String]? = nil,
        workshopItemID: String? = nil,
        workshopTitle: String? = nil,
        workshopProperties: [String: WorkshopJSONValue]? = nil
    ) throws -> PreparedImport {
        guard sourceURL.isFileURL else {
            throw WallpaperStoreError.unsupportedSource(sourceURL)
        }
        guard fileManager.fileExists(atPath: sourceURL.path) else {
            throw WallpaperStoreError.sourceMissing(sourceURL)
        }
        guard let type = WallpaperType.detect(from: sourceURL, fileManager: fileManager) else {
            throw WallpaperStoreError.unsupportedSource(sourceURL)
        }

        try ensureLibraryDirectories()
        let id = UUID()
        let sourceIsDirectory = (try? sourceURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        // A single HTML file is not a project directory. Never copy or grant
        // its parent implicitly; relative resources require an explicit folder.
        let managedCopySourceURL = sourceURL
        let storedURL: URL
        var thumbnailURL: URL?
        var createdDirectory: URL?
        var createdThumbnail: URL?

        switch storageMode {
        case .managedCopy:
            let assetDirectory = managedAssetDirectory(for: id)
            // Each wallpaper owns one UUID directory. The original filename is
            // retained inside it, so Assets never mixes unrelated wallpapers
            // or requires UUID-prefix parsing to find an item's contents.
            storedURL = assetDirectory.appendingPathComponent(
                managedCopySourceURL.lastPathComponent,
                isDirectory: managedCopySourceURL.isExistingDirectory
            )
        case .externalReference:
            storedURL = sourceURL
        }

        var playbackURL: URL?
        var relativeEntryPath: String?
        do {
            if storageMode == .managedCopy {
                let directory = managedAssetDirectory(for: id)
                guard resources.contains(storedURL), resources.layout(of: storedURL, id: id) == .current else {
                    throw WallpaperStoreError.permissionDenied(storedURL)
                }
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: false)
                createdDirectory = directory
                try fileManager.copyItem(at: managedCopySourceURL, to: storedURL)
            }

            let resolvedEntryURL: URL?
            if type == .web {
                let selectedEntry = entryURL ?? webEntryURL(for: sourceURL)
                let entryValidationRoot = storageMode == .managedCopy ? managedCopySourceURL : sourceURL
                guard let selectedEntry,
                      isValidWebEntry(selectedEntry, for: entryValidationRoot) else {
                    throw WallpaperStoreError.invalidHTMLEntry(sourceURL)
                }
                let relativePath = relativePath(of: selectedEntry, to: entryValidationRoot)
                let isProjectDirectory = storageMode == .managedCopy
                    ? managedCopySourceURL.isExistingDirectory
                    : sourceIsDirectory
                relativeEntryPath = isProjectDirectory && !relativePath.isEmpty ? relativePath : nil
                let candidateURL: URL
                if storageMode == .managedCopy {
                    candidateURL = managedCopySourceURL.isExistingDirectory
                        ? storedURL.appendingPathComponent(relativePath)
                        : storedURL
                } else {
                    candidateURL = selectedEntry
                }
                guard fileManager.fileExists(atPath: candidateURL.path),
                      fileManager.isReadableFile(atPath: candidateURL.path) else {
                    throw WallpaperStoreError.invalidHTMLEntry(selectedEntry)
                }
                resolvedEntryURL = candidateURL
            } else {
                resolvedEntryURL = nil
            }

            if type == .video {
                playbackURL = try prepareVideoPlaybackURL(
                    sourceURL: storedURL,
                    storageMode: storageMode
                )
            }

            if type == .scene, storedURL.isExistingDirectory {
                guard WallpaperEngineSceneCompatibility.isValidSceneProject(
                    at: storedURL,
                    fileManager: fileManager
                ) else {
                    throw WallpaperStoreError.unsupportedSource(storedURL)
                }
                playbackURL = nil
                let previewRoot = storageMode == .managedCopy ? storedURL : sourceURL
                thumbnailURL = WorkshopImportPlanner.previewImageURL(in: previewRoot, fileManager: fileManager)
            }

            if type == .web, sourceIsDirectory {
                createdThumbnail = copyWebPreviewThumbnail(from: sourceURL, itemID: id)
                thumbnailURL = createdThumbnail
            }

            let item = WallpaperItem(
                id: id,
                name: (workshopTitle?.trimmingCharacters(in: .whitespacesAndNewlines))
                    .flatMap { $0.isEmpty ? nil : $0 }
                    ?? displayName(for: sourceURL),
                type: type,
                sourceURL: storedURL,
                playbackURL: playbackURL,
                entryURL: resolvedEntryURL,
                relativeEntryPath: relativeEntryPath,
                storageMode: storageMode,
                thumbnailURL: thumbnailURL,
                workshopItemID: workshopItemID,
                tags: tags ?? (sourceIsDirectory
                    ? (try? WorkshopProjectManifest.parse(at: sourceURL.appendingPathComponent("project.json")))?.tags
                    : nil),
                workshopProperties: workshopProperties,
                workshopPropertyDefaults: workshopProperties
            )
            return PreparedImport(item: item, directory: createdDirectory, thumbnail: createdThumbnail)
        } catch {
            cleanupImport(id: id, directory: createdDirectory, thumbnail: createdThumbnail)
            throw error
        }
    }

    @discardableResult
    public func update(item: WallpaperItem) throws -> WallpaperItem {
        var currentItems = try items()
        guard let index = currentItems.firstIndex(where: { $0.id == item.id }) else {
            throw WallpaperStoreError.itemNotFound(item.id)
        }
        currentItems[index] = item
        try save(currentItems)
        return item
    }

    /// Changes only the fit override so a concurrent metadata enrichment or
    /// last-used update cannot be clobbered by a stale whole-item snapshot.
    @discardableResult
    public func updateFitModeOverride(
        id: UUID,
        mode: WallpaperFitMode?
    ) throws -> WallpaperItem {
        var currentItems = try items()
        guard let index = currentItems.firstIndex(where: { $0.id == id }) else {
            throw WallpaperStoreError.itemNotFound(id)
        }
        guard currentItems[index].fitModeOverride != mode else {
            return currentItems[index]
        }
        currentItems[index].fitModeOverride = mode
        try save(currentItems)
        return currentItems[index]
    }

    /// Change only this field on the latest index row, not a stale inspector snapshot.
    @discardableResult
    public func updateWebInteraction(id: UUID, enabled: Bool) throws -> WallpaperItem {
        var currentItems = try items()
        guard let index = currentItems.firstIndex(where: { $0.id == id }) else {
            throw WallpaperStoreError.itemNotFound(id)
        }
        guard currentItems[index].type == .web else {
            throw WallpaperStoreError.unsupportedSource(currentItems[index].sourceURL)
        }
        guard currentItems[index].webInteractionEnabled != enabled else { return currentItems[index] }
        currentItems[index].webInteractionEnabled = enabled
        try save(currentItems)
        return currentItems[index]
    }

    /// Changes only the user-selected lock-screen override, preserving all
    /// concurrent metadata/favorite/import edits.
    @discardableResult
    public func updateLockScreenOverride(id: UUID, imageURL: URL?) throws -> WallpaperItem {
        var currentItems = try items()
        guard let index = currentItems.firstIndex(where: { $0.id == id }) else {
            throw WallpaperStoreError.itemNotFound(id)
        }
        guard currentItems[index].lockScreenOverrideURL != imageURL else {
            return currentItems[index]
        }
        currentItems[index].lockScreenOverrideURL = imageURL
        try save(currentItems)
        return currentItems[index]
    }

    /// Updates Wallpaper Engine settings without replacing unrelated item
    /// fields that may have changed while the inspector was open.
    @discardableResult
    public func updateWorkshopProperties(
        id: UUID,
        workshopItemID: String? = nil,
        properties: [String: WorkshopJSONValue],
        defaults: [String: WorkshopJSONValue]
    ) throws -> WallpaperItem {
        var currentItems = try items()
        guard let index = currentItems.firstIndex(where: { $0.id == id }) else {
            throw WallpaperStoreError.itemNotFound(id)
        }
        if (workshopItemID == nil || currentItems[index].workshopItemID == workshopItemID)
            && currentItems[index].workshopProperties == properties
            && currentItems[index].workshopPropertyDefaults == defaults {
            return currentItems[index]
        }
        if let workshopItemID {
            currentItems[index].workshopItemID = workshopItemID
        }
        currentItems[index].workshopProperties = properties
        currentItems[index].workshopPropertyDefaults = defaults
        try save(currentItems)
        return currentItems[index]
    }

    /// Field-level last-used update; never writes a stale whole-item snapshot.
    @discardableResult
    public func touchLastUsed(id: UUID, date: Date = Date()) throws -> WallpaperItem {
        var currentItems = try items()
        guard let index = currentItems.firstIndex(where: { $0.id == id }) else {
            throw WallpaperStoreError.itemNotFound(id)
        }
        currentItems[index].lastUsedAt = date
        try save(currentItems)
        return currentItems[index]
    }

    /// Field-level hidden flag update. Keeping this separate from a full item
    /// snapshot prevents concurrent metadata/favorite edits from being lost.
    @discardableResult
    public func updateHidden(id: UUID, isHidden: Bool) throws -> WallpaperItem {
        guard let updated = try updateHidden(ids: [id], isHidden: isHidden).first else {
            throw WallpaperStoreError.itemNotFound(id)
        }
        return updated
    }

    /// Applies a visibility change as one read-modify-write so a batch cannot
    /// be left partially committed when one selected ID is stale.
    @discardableResult
    public func updateHidden(ids: Set<UUID>, isHidden: Bool) throws -> [WallpaperItem] {
        guard !ids.isEmpty else { return [] }
        var currentItems = try items()
        let matchedIDs = Set(currentItems.lazy.map(\.id)).intersection(ids)
        guard matchedIDs.count == ids.count else {
            throw WallpaperStoreError.itemNotFound(ids.subtracting(matchedIDs).first ?? UUID())
        }
        var updatedItems: [WallpaperItem] = []
        var didChange = false
        for index in currentItems.indices where ids.contains(currentItems[index].id) {
            if currentItems[index].isHidden != isHidden {
                currentItems[index].isHidden = isHidden
                didChange = true
            }
            updatedItems.append(currentItems[index])
        }
        if didChange {
            try save(currentItems)
        }
        return updatedItems
    }

    public func hiddenWallpaperLock() throws -> HiddenWallpaperLock? {
        guard fileManager.fileExists(atPath: hiddenWallpaperLockURL.path) else { return nil }
        let data = try Data(contentsOf: hiddenWallpaperLockURL)
        return try decoder.decode(HiddenWallpaperLock.self, from: data)
    }

    public func save(hiddenWallpaperLock: HiddenWallpaperLock) throws {
        try ensureLibraryDirectories()
        let data = try encoder.encode(hiddenWallpaperLock)
        try data.write(to: hiddenWallpaperLockURL, options: .atomic)
        try? fileManager.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: hiddenWallpaperLockURL.path
        )
    }

    /// Patches only enrichment fields for several items in one read-modify-write.
    ///
    /// Callers must not hand over a full item array: the array is often a stale
    /// UI snapshot that would clobber renames, favorites and imports written
    /// after it was taken.
    @discardableResult
    public func updateMetadata(
        _ patches: [UUID: MetadataPatch]
    ) throws -> [WallpaperItem] {
        guard !patches.isEmpty else { return [] }
        var currentItems = try items()
        var updated: [WallpaperItem] = []
        for index in currentItems.indices {
            guard let patch = patches[currentItems[index].id] else { continue }
            if let source = patch.sourceURL,
               source != currentItems[index].sourceURL || patch.entryURL != currentItems[index].entryURL { continue }
            if let metadata = patch.metadata {
                currentItems[index].metadata = metadata
            }
            if let thumbnailURL = patch.thumbnailURL {
                currentItems[index].thumbnailURL = thumbnailURL
            }
            updated.append(currentItems[index])
        }
        guard !updated.isEmpty else { return [] }
        try save(currentItems)
        return updated
    }

    public struct MetadataPatch: Equatable, Sendable {
        public var metadata: WallpaperMetadata?
        public var thumbnailURL: URL?

        public let sourceURL: URL?
        public let entryURL: URL?

        public init(metadata: WallpaperMetadata? = nil, thumbnailURL: URL? = nil, sourceURL: URL? = nil, entryURL: URL? = nil) {
            self.sourceURL = sourceURL
            self.entryURL = entryURL
            self.metadata = metadata
            self.thumbnailURL = thumbnailURL
        }
    }

    /// Fills unknown tags only. A moved/reidentified/deleted item or a newer
    /// tag value must not be overwritten by a delayed network response.
    @discardableResult
    public func updateTags(_ patches: [UUID: TagPatch]) throws -> [WallpaperItem] {
        guard !patches.isEmpty else { return [] }
        var currentItems = try items()
        var updated: [WallpaperItem] = []
        for index in currentItems.indices {
            guard let patch = patches[currentItems[index].id],
                  currentItems[index].tags == nil,
                  currentItems[index].sourceURL == patch.sourceURL,
                  currentItems[index].workshopItemID == patch.workshopItemID else { continue }
            currentItems[index].tags = WallpaperTagFilter.normalized(patch.tags)
            updated.append(currentItems[index])
        }
        if !updated.isEmpty { try save(currentItems) }
        return updated
    }

    public struct TagPatch: Equatable, Sendable {
        public let tags: [String]
        public let sourceURL: URL
        public let workshopItemID: String?

        public init(tags: [String], sourceURL: URL, workshopItemID: String?) {
            self.tags = tags
            self.sourceURL = sourceURL
            self.workshopItemID = workshopItemID
        }
    }

    @discardableResult
    public func update(item: WallpaperItem, isFavorite: Bool) throws -> WallpaperItem {
        var updated = item
        updated.isFavorite = isFavorite
        return try update(item: updated)
    }

    /// Assigns several wallpapers to the same group while decoding and writing the
    /// wallpaper metadata only once. This keeps bulk context-menu actions from
    /// issuing a complete JSON read/write cycle for every selected item.
    @discardableResult
    public func assign(itemsWithIDs itemIDs: Set<UUID>, to groupID: UUID?) throws -> [WallpaperItem] {
        guard !itemIDs.isEmpty else { return [] }

        var currentItems = try items()
        let matchedIDs = Set(currentItems.lazy.map(\.id)).intersection(itemIDs)
        guard matchedIDs.count == itemIDs.count else {
            throw WallpaperStoreError.itemNotFound(itemIDs.subtracting(matchedIDs).first ?? UUID())
        }

        var updatedItems: [WallpaperItem] = []
        updatedItems.reserveCapacity(itemIDs.count)
        var didChange = false
        for index in currentItems.indices where itemIDs.contains(currentItems[index].id) {
            if currentItems[index].groupID != groupID {
                currentItems[index].groupID = groupID
                didChange = true
            }
            updatedItems.append(currentItems[index])
        }
        if didChange {
            try save(currentItems)
        }
        return updatedItems
    }

    @discardableResult
    public func relocate(item requested: WallpaperItem, to replacementURL: URL) throws -> WallpaperItem {
        guard let item = try items().first(where: { $0.id == requested.id }) else {
            throw WallpaperStoreError.itemNotFound(requested.id)
        }
        guard item.sourceURL == requested.sourceURL,
              item.storageMode != .managedCopy || resources.ownsAsset(item) else {
            throw WallpaperStoreError.permissionDenied(item.sourceURL)
        }
        guard fileManager.fileExists(atPath: replacementURL.path) else {
            throw WallpaperStoreError.sourceMissing(replacementURL)
        }
        guard let detectedType = WallpaperType.detect(from: replacementURL, fileManager: fileManager), detectedType == item.type else {
            throw WallpaperStoreError.unsupportedSource(replacementURL)
        }
        guard !fileManager.fileExists(atPath: item.sourceURL.path) else {
            throw WallpaperStoreError.permissionDenied(item.sourceURL)
        }

        let relativeEntryPath: String? = {
            guard item.type == .web else { return nil }
            if let stored = item.relativeEntryPath?.trimmingCharacters(in: .whitespacesAndNewlines),
               !stored.isEmpty {
                return stored
            }
            // Legacy records predate `relativeEntryPath`: derive it from the
            // old URLs by string comparison. The original directory may
            // already be gone, so do not consult the file system here.
            return storedRelativeEntryPath(for: item)
        }()

        var updated = item
        var copiedReplacement = false
        var generatedPlaybackURL: URL?
        do {
            switch item.storageMode {
            case .managedCopy:
                try fileManager.createDirectory(at: item.sourceURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fileManager.copyItem(at: replacementURL, to: item.sourceURL)
                copiedReplacement = true
            case .externalReference:
                updated.sourceURL = replacementURL
            }

            if item.type == .video {
                let preparedPlaybackURL = try prepareVideoPlaybackURL(
                    sourceURL: updated.sourceURL,
                    storageMode: item.storageMode
                )
                updated.playbackURL = preparedPlaybackURL
                if preparedPlaybackURL != item.playbackURL {
                    generatedPlaybackURL = preparedPlaybackURL
                }
            }

            if item.type == .scene {
                guard WallpaperEngineSceneCompatibility.isValidSceneProject(
                    at: updated.sourceURL,
                    fileManager: fileManager
                ) else {
                    throw WallpaperStoreError.unsupportedSource(updated.sourceURL)
                }
                updated.playbackURL = nil
            }

            // The replacement may have different dimensions, duration, or artwork.
            // Keep existing previews intact until the new record is durable.
            updated.metadata = nil
            updated.thumbnailURL = nil
            updated.lockScreenOverrideURL = nil

            if item.type == .web {
                let baseURL = item.storageMode == .managedCopy ? item.sourceURL : replacementURL
                if let relativeEntryPath, !relativeEntryPath.isEmpty {
                    let candidateURL = baseURL.appendingPathComponent(relativeEntryPath)
                    // Never silently switch to index.html: if the replacement
                    // lacks the user's original entry, report it and let the
                    // caller re-select instead of persisting a different page.
                    guard isValidWebEntry(candidateURL, for: baseURL) else {
                        throw WallpaperStoreError.invalidHTMLEntry(candidateURL)
                    }
                    updated.entryURL = candidateURL
                } else if baseURL.isExistingDirectory {
                    updated.entryURL = webEntryURL(for: baseURL)
                } else {
                    updated.entryURL = baseURL
                }
                updated.relativeEntryPath = relativeEntryPath
                guard let entryURL = updated.entryURL,
                      isValidWebEntry(entryURL, for: baseURL) else {
                    throw WallpaperStoreError.invalidHTMLEntry(baseURL)
                }
            }

            updated.availability = availability(for: updated)
            let persisted = try update(item: updated)
            removeThumbnailIfOwned(by: item)
            removeLockScreenOverrideIfOwned(by: item)
            if item.playbackURL != persisted.playbackURL {
                removePlaybackProxyIfOwned(at: item.playbackURL, for: item.id)
            }
            return persisted
        } catch {
            if copiedReplacement, resources.ownsAsset(item), fileManager.fileExists(atPath: item.sourceURL.path) {
                try? fileManager.removeItem(at: item.sourceURL)
            }
            if generatedPlaybackURL != item.playbackURL {
                removePlaybackProxyIfOwned(at: generatedPlaybackURL, for: item.id)
            }
            throw error
        }
    }

    @discardableResult
    public func remove(items selectedItems: [WallpaperItem]) throws -> [WallpaperItem] {
        guard !selectedItems.isEmpty else { return [] }
        var currentItems = try items()
        let selectedIDs = Set(selectedItems.map(\.id))
        let removedItems = currentItems.filter { selectedIDs.contains($0.id) }
        guard removedItems.count == selectedIDs.count else {
            let missingID = selectedIDs.subtracting(removedItems.map(\.id)).first ?? UUID()
            throw WallpaperStoreError.itemNotFound(missingID)
        }
        // Index first: if a later file delete fails the entry is still gone,
        // leaving only reclaimable orphan files rather than phantom rows.
        currentItems.removeAll { selectedIDs.contains($0.id) }
        try save(currentItems)
        for item in removedItems {
            removeManagedResources(for: item)
        }
        return removedItems
    }

    @discardableResult
    public func remove(item: WallpaperItem) throws -> WallpaperItem {
        var currentItems = try items()
        guard let index = currentItems.firstIndex(where: { $0.id == item.id }) else {
            throw WallpaperStoreError.itemNotFound(item.id)
        }
        let removed = currentItems.remove(at: index)
        try save(currentItems)
        removeManagedResources(for: removed)
        return removed
    }

    /// Best-effort resource cleanup after the index no longer references the item.
    /// Failures are logged as orphans; they must not roll back the index write.
    private func removeManagedResources(for item: WallpaperItem) {
        if resources.ownsAsset(item), fileManager.fileExists(atPath: item.sourceURL.path) {
            do {
                try fileManager.removeItem(at: item.sourceURL)
            } catch {
                NSLog("WallpaperMac: orphaned managed asset \(item.sourceURL.path): \(error.localizedDescription)")
            }
        }
        if resources.ownsAsset(item) {
            removeEmptyManagedAssetDirectory(for: item)
        }
        removeLockScreenOverrideIfOwned(by: item)
        removeThumbnailIfOwned(by: item)
        removePlaybackProxyIfOwned(at: item.playbackURL, for: item.id)
    }

    private func removeLockScreenOverrideIfOwned(by item: WallpaperItem) {
        guard let override = item.lockScreenOverrideURL,
              resources.ownsGeneratedFile(override, directory: "LockScreen", id: item.id) else { return }
        try? fileManager.removeItem(at: override)
    }

    /// Normalizes the pre-0.2.16 flat layout
    /// `Assets/{UUID}-filename` into `Assets/{UUID}/filename`. Indexed items
    /// are moved before orphan cleanup runs, and their source/entry URLs are
    /// updated in the same save. Existing destination files are never
    /// overwritten; if both layouts exist, the UUID-directory form wins and
    /// the legacy file is left untouched for manual reconciliation.
    private func migrateLegacyManagedAssetsIfNeeded(_ items: inout [WallpaperItem]) throws {
        guard !fileManager.fileExists(atPath: indexNeedsReconcileURL.path) else { return }
        var moves: [(from: URL, to: URL)] = []
        var changed = false
        do {
            for i in items.indices {
                let item = items[i]
                let old = item.sourceURL
                guard item.storageMode == .managedCopy,
                      resources.layout(of: old, id: item.id) == .legacy,
                      resources.contains(old) else { continue }
                let target = managedAssetURL(for: item)
                guard resources.contains(target) else { continue }
                // The old index and deterministic UUID destination form a replay
                // record if a previous process exited between move and save.
                if !fileManager.fileExists(atPath: target.path) {
                    guard fileManager.fileExists(atPath: old.path) else { continue }
                    try fileManager.createDirectory(at: managedAssetDirectory(for: item.id), withIntermediateDirectories: true)
                    try fileManager.moveItem(at: old, to: target)
                    moves.append((old, target))
                }
                items[i].sourceURL = target
                if item.type == .web {
                    items[i].entryURL = migratedEntryURL(for: item, oldSource: old, newSource: target)
                }
                changed = true
            }
            if changed { try save(items) }
        } catch {
            for move in moves.reversed() where resources.contains(move.from) && resources.contains(move.to) {
                // Never overwrite a file that appeared during recovery.
                if !fileManager.fileExists(atPath: move.from.path) {
                    try? fileManager.moveItem(at: move.to, to: move.from)
                }
            }
            throw error
        }
    }

    private func migratedEntryURL(for item: WallpaperItem, oldSource: URL, newSource: URL) -> URL? {
        guard item.type == .web else { return item.entryURL }
        if let relative = item.relativeEntryPath, !relative.isEmpty {
            return newSource.appendingPathComponent(relative)
        }
        guard let oldEntry = item.entryURL else { return nil }
        if oldEntry.standardizedFileURL == oldSource.standardizedFileURL {
            return newSource
        }
        let oldPath = oldSource.standardizedFileURL.path
        let oldEntryPath = oldEntry.standardizedFileURL.path
        let prefix = oldPath.hasSuffix("/") ? oldPath : oldPath + "/"
        guard oldEntryPath.hasPrefix(prefix) else { return oldEntry }
        return newSource.appendingPathComponent(String(oldEntryPath.dropFirst(prefix.count)))
    }

    @discardableResult
    public func refreshAllAvailability(legacyWebInteractionEnabled: Bool = false) throws -> [WallpaperItem] {
        var currentItems = try items()
        try migrateLegacyManagedAssetsIfNeeded(&currentItems)
        let hasAmbiguousPaths = currentItems.contains {
            $0.storageMode == .managedCopy && resources.layout(of: $0.sourceURL, id: $0.id) == nil
        }
        if !hasAmbiguousPaths {
            cleanupOrphanedManagedAssets(knownIDs: Set(currentItems.map { $0.id.uuidString }))
        }
        var refreshed: [WallpaperItem] = []
        refreshed.reserveCapacity(currentItems.count)
        var didChange = false
        for item in currentItems {
            var updated = item
            // Migrate each pre-existing web item once, in the same atomic index write.
            if item.type == .web, item.webInteractionEnabled == nil {
                updated.webInteractionEnabled = legacyWebInteractionEnabled
            }
            try refreshVideoPlaybackURL(for: &updated)
            updated.availability = availability(for: updated)
            didChange = didChange || updated != item
            refreshed.append(updated)
        }
        // Availability checks run during every library load. Avoiding an
        // atomic JSON rewrite when nothing changed substantially reduces disk
        // pressure for large libraries and external volumes.
        if didChange {
            try save(refreshed)
        }
        // items() already sorted these rows. Availability and migration preserve order.
        return refreshed
    }

    @discardableResult
    public func refreshAvailability(for item: WallpaperItem) throws -> WallpaperItem {
        var currentItems = try items()
        guard let index = currentItems.firstIndex(where: { $0.id == item.id }) else {
            throw WallpaperStoreError.itemNotFound(item.id)
        }

        var refreshed = currentItems[index]
        try refreshVideoPlaybackURL(for: &refreshed)
        refreshed.availability = availability(for: refreshed)
        currentItems[index] = refreshed
        try save(currentItems)
        return refreshed
    }

    public func displayAssignments() throws -> [DisplayAssignment] {
        guard fileManager.fileExists(atPath: assignmentsURL.path) else {
            return []
        }
        let data = try Data(contentsOf: assignmentsURL)
        return try decoder.decode([DisplayAssignment].self, from: data)
    }

    public func save(displayAssignments: [DisplayAssignment]) throws {
        try ensureLibraryDirectories()
        let data = try encoder.encode(displayAssignments)
        try data.write(to: assignmentsURL, options: .atomic)
    }

    /// Stable display profiles. A missing file means the library has not been
    /// migrated yet; the caller should run the legacy migrator.
    public func displayProfilesDocument() throws -> DisplayProfileDocument? {
        guard fileManager.fileExists(atPath: displayProfilesURL.path) else { return nil }
        let data = try Data(contentsOf: displayProfilesURL)
        return try decoder.decode(DisplayProfileDocument.self, from: data)
    }

    public func save(displayProfilesDocument: DisplayProfileDocument) throws {
        try ensureLibraryDirectories()
        let data = try encoder.encode(displayProfilesDocument)
        try data.write(to: displayProfilesURL, options: .atomic)
    }

    private func availability(for item: WallpaperItem) -> WallpaperAvailability {
        if item.storageMode == .managedCopy && !resources.ownsAsset(item) { return .unsupported }
        if !item.sourceURL.isFileURL {
            return item.type == .web && WebWallpaperURL.isValid(item.sourceURL) ? .available : .unsupported
        }
        guard fileManager.fileExists(atPath: item.sourceURL.path) else {
            return .missing
        }
        guard fileManager.isReadableFile(atPath: item.sourceURL.path) else {
            return .permissionDenied
        }
        guard item.type == .web, let entryURL = item.entryURL else {
            return .available
        }
        guard fileManager.fileExists(atPath: entryURL.path) else {
            return .missing
        }
        return fileManager.isReadableFile(atPath: entryURL.path) ? .available : .permissionDenied
    }

    private func removeThumbnailIfOwned(by item: WallpaperItem) {
        guard let thumbnailURL = item.thumbnailURL else { return }
        guard resources.ownsGeneratedFile(thumbnailURL, directory: "Thumbnails", id: item.id) else { return }
        try? fileManager.removeItem(at: thumbnailURL)
    }

    private func ensureLibraryDirectories() throws {
        let assetsURL = libraryURL.appendingPathComponent("Assets", isDirectory: true)
        guard resources.contains(assetsURL) else { throw WallpaperStoreError.permissionDenied(assetsURL) }
        try fileManager.createDirectory(at: assetsURL, withIntermediateDirectories: true)
    }

    private func copyWebPreviewThumbnail(from directory: URL, itemID: UUID) -> URL? {
        guard let source = WorkshopImportPlanner.previewImageURL(in: directory, fileManager: fileManager) else {
            return nil
        }
        let thumbnailDirectory = libraryURL.appendingPathComponent("Thumbnails", isDirectory: true)
        let destination = thumbnailDirectory.appendingPathComponent(
            "\(itemID.uuidString).\(source.pathExtension.lowercased())"
        )
        guard resources.ownsGeneratedFile(destination, directory: "Thumbnails", id: itemID) else { return nil }
        do {
            try fileManager.createDirectory(at: thumbnailDirectory, withIntermediateDirectories: true)
            try fileManager.copyItem(at: source, to: destination)
            return destination
        } catch {
            return nil
        }
    }

    private func managedAssetDirectory(for id: UUID) -> URL {
        libraryURL
            .appendingPathComponent("Assets", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func managedAssetURL(for item: WallpaperItem) -> URL {
        let legacyPrefix = "\(item.id.uuidString)-"
        let filename = item.sourceURL.lastPathComponent.hasPrefix(legacyPrefix)
            ? String(item.sourceURL.lastPathComponent.dropFirst(legacyPrefix.count))
            : item.sourceURL.lastPathComponent
        return managedAssetDirectory(for: item.id).appendingPathComponent(
            filename,
            isDirectory: item.sourceURL.hasDirectoryPath
        )
    }

    private func removeEmptyManagedAssetDirectory(for item: WallpaperItem) {
        removeEmptyManagedAssetDirectory(for: item.id)
    }

    private func removeEmptyManagedAssetDirectory(for id: UUID) {
        let directory = managedAssetDirectory(for: id)
        guard let contents = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: []
        ), contents.isEmpty else { return }
        try? fileManager.removeItem(at: directory)
    }

    /// Prepares the URL AVFoundation should open for a video wallpaper.
    /// Managed imports can be normalized in their library copy. External
    /// references always open the original file and never create persistent
    /// playback copies inside the wallpaper library.
    private func prepareVideoPlaybackURL(
        sourceURL: URL,
        storageMode: StorageMode
    ) throws -> URL? {
        switch storageMode {
        case .managedCopy:
            _ = try VideoContainerCompatibility.normalizeHVC1InPlace(at: sourceURL, fileManager: fileManager)
            return nil
        case .externalReference:
            return nil
        }
    }

    private func refreshVideoPlaybackURL(for item: inout WallpaperItem) throws {
        guard item.type == .video else { return }
        if item.storageMode == .managedCopy && !resources.ownsAsset(item) { return }
        if item.storageMode == .externalReference {
            removePlaybackProxyIfOwned(at: item.playbackURL, for: item.id)
            item.playbackURL = nil
            return
        }

        removePlaybackProxyIfOwned(at: item.playbackURL, for: item.id)
        item.playbackURL = nil
        guard fileManager.fileExists(atPath: item.sourceURL.path),
              fileManager.isReadableFile(atPath: item.sourceURL.path) else { return }
        let key = item.sourceURL as NSURL
        let revision = VideoRevision(item.sourceURL)
        if let revision, checkedVideos.object(forKey: key)?.matches(revision) == true { return }
        item.playbackURL = try prepareVideoPlaybackURL(
            sourceURL: item.sourceURL,
            storageMode: item.storageMode
        )
        // Normalization can itself replace the file. Cache only a version
        // that was stable across the entire inspection.
        if let revision, let after = VideoRevision(item.sourceURL), revision.matches(after) {
            checkedVideos.setObject(after, forKey: key)
        }
    }

    /// Removes managed assets under `Assets/` whose UUID ownership marker does
    /// not match an indexed item. Both the current UUID-directory layout and
    /// the legacy `{UUID}-filename` layout are recognized. Files without that
    /// namespace are never touched.
    private func cleanupOrphanedManagedAssets(knownIDs: Set<String>) {
        // Never clean when the index is missing: items() returns [] for a
        // missing file, which would make every managed asset look orphaned and
        // wipe the user's whole library. Only an index that exists and decodes
        // is allowed to authorize deletions.
        guard fileManager.fileExists(atPath: metadataURL.path) else {
            NSLog("WallpaperMac: skipped orphan cleanup because wallpapers.json is missing")
            return
        }
        // A recovered-from-backup index has not been reconciled against the
        // assets on disk (it may predate imports). Refuse to treat its ID set
        // as authoritative until a fresh save() clears the marker.
        if fileManager.fileExists(atPath: indexNeedsReconcileURL.path) {
            NSLog("WallpaperMac: skipped orphan cleanup because the index was recovered from backup and is not yet reconciled")
            return
        }
        let assetsURL = libraryURL.appendingPathComponent("Assets", isDirectory: true)
        guard resources.contains(assetsURL), let entries = try? fileManager.contentsOfDirectory(
            at: assetsURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }

        // An empty index with managed assets still present is an inconsistent
        // state (e.g. a restored-but-stale index). Refuse to delete in that
        // case; the user can re-import or repair explicitly.
        let hasManagedAssets = entries.contains { entry in
            managedAssetUUID(from: entry) != nil
        }
        if knownIDs.isEmpty, hasManagedAssets {
            NSLog("WallpaperMac: skipped orphan cleanup because the index is empty while Assets/ is not")
            return
        }

        for listed in entries {
            // Directory enumeration may return /private/var for a /var root.
            let entry = assetsURL.appendingPathComponent(listed.lastPathComponent)
            guard let uuid = managedAssetUUID(from: entry), !knownIDs.contains(uuid.uuidString), resources.contains(entry) else { continue }
            do {
                // UUID directories are removed as a unit; legacy flat files
                // and legacy project directories use the same ownership rule.
                try fileManager.removeItem(at: entry)
                NSLog("WallpaperMac: removed orphaned managed asset \(entry.lastPathComponent)")
            } catch {
                NSLog("WallpaperMac: failed to remove orphaned asset \(entry.lastPathComponent): \(error.localizedDescription)")
            }
        }
    }

    private func managedAssetUUID(from entry: URL) -> UUID? {
        let name = entry.lastPathComponent
        if name.count == 36, let uuid = UUID(uuidString: name) {
            return uuid
        }
        guard name.count > 36,
              name.dropFirst(36).hasPrefix("-"),
              let uuid = UUID(uuidString: String(name.prefix(36))) else {
            return nil
        }
        return uuid
    }

    private func removePlaybackProxyIfOwned(at url: URL?, for id: UUID) {
        guard let url, resources.contains(url) else { return }
        let parent = url.deletingLastPathComponent()
        let proxies = libraryURL.appendingPathComponent("VideoProxies")
        // Old transcoded videos used independent UUIDs rather than item IDs.
        if parent.path == proxies.path, UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil {
            try? fileManager.removeItem(at: url)
            return
        }
        let scene = libraryURL.appendingPathComponent("SceneProxies").appendingPathComponent(id.uuidString)
        guard parent.path == scene.path else { return }
        try? fileManager.removeItem(at: url)
        if let contents = try? fileManager.contentsOfDirectory(atPath: parent.path), contents.isEmpty {
            try? fileManager.removeItem(at: parent)
        }
    }

    private func save(_ items: [WallpaperItem]) throws {
        try ensureLibraryDirectories()
        let data = try encoder.encode(items)
        try data.write(to: metadataURL, options: .atomic)
        // The freshly saved index is authoritative; it supersedes any prior
        // backup-recovery marker and re-enables orphan cleanup.
        try? fileManager.removeItem(at: indexNeedsReconcileURL)
        // Write the same bytes as the backup so it always matches the latest
        // index. Rotating the *previous* file would leave .bak one step stale
        // (e.g. import A then B leaves .bak = [A]); a later recovery from that
        // stale snapshot would then let orphan cleanup delete B's assets.
        try? data.write(to: metadataBackupURL, options: .atomic)
    }

    /// Restores wallpapers.json from the .bak snapshot when the index is
    /// missing but managed assets are still present. Returns false when there
    /// is nothing to recover (fresh library, no backup, or unusable backup).
    /// A recovered index is *not* asset-reconciled: orphan cleanup stays
    /// disabled until a fresh index (written by save) supersedes it, because
    /// the backup may be older than assets imported after it.
    private func recoverIndexFromBackup() throws -> Bool {
        let assetsURL = libraryURL.appendingPathComponent("Assets", isDirectory: true)
        let entries = (try? fileManager.contentsOfDirectory(atPath: assetsURL.path)) ?? []
        guard !entries.isEmpty, fileManager.fileExists(atPath: metadataBackupURL.path) else { return false }
        guard let data = try? Data(contentsOf: metadataBackupURL),
              let recovered = try? decoder.decode([WallpaperItem].self, from: data),
              !recovered.isEmpty else { return false }
        try data.write(to: metadataURL, options: .atomic)
        // Durable marker: only a successful save() of a reconciled index clears
        // this. cleanupOrphanedManagedAssets refuses to run while it is set.
        try? "1".write(to: indexNeedsReconcileURL, atomically: true, encoding: .utf8)
        NSLog("WallpaperMac: recovered wallpapers.json from backup (\(recovered.count) items); orphan cleanup disabled until a fresh index is saved")
        return true
    }

    private func displayName(for url: URL) -> String {
        if url.isExistingDirectory {
            return url.lastPathComponent
        }
        return url.deletingPathExtension().lastPathComponent
    }

    private func webEntryURL(for url: URL) -> URL? {
        let candidates = webEntryCandidates(at: url)
        return candidates.first(where: { $0.lastPathComponent.lowercased() == "index.html" }) ?? candidates.first
    }

    private func isValidWebEntry(_ entryURL: URL, for sourceURL: URL) -> Bool {
        guard fileManager.fileExists(atPath: entryURL.path),
              fileManager.isReadableFile(atPath: entryURL.path),
              (try? entryURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true else {
            return false
        }
        guard sourceURL.isExistingDirectory else {
            return entryURL.standardizedFileURL == sourceURL.standardizedFileURL
        }
        let basePath = sourceURL.standardizedFileURL.path
        let entryPath = entryURL.standardizedFileURL.path
        return entryPath.hasPrefix(basePath + "/")
            && ["html", "htm"].contains(entryURL.pathExtension.lowercased())
    }

    private func relativePath(of entryURL: URL, to sourceURL: URL) -> String {
        let base = sourceURL.standardizedFileURL.path
        let entry = entryURL.standardizedFileURL.path
        guard entry == base || entry.hasPrefix(base + "/") else {
            return entryURL.lastPathComponent
        }
        return String(entry.dropFirst(base.count + (entry == base ? 0 : 1)))
    }

    /// Derives a project-relative entry path from already-persisted URLs.
    /// Uses string paths only so it works after the original directory is gone.
    private func storedRelativeEntryPath(for item: WallpaperItem) -> String? {
        guard item.type == .web, let entryURL = item.entryURL else { return nil }
        let base = item.sourceURL.standardizedFileURL.path
        let entry = entryURL.standardizedFileURL.path
        guard entry != base else { return nil }
        let basePrefix = base.hasSuffix("/") ? base : base + "/"
        guard entry.hasPrefix(basePrefix) else { return nil }
        let relative = String(entry.dropFirst(basePrefix.count))
        return relative.isEmpty ? nil : relative
    }
}
