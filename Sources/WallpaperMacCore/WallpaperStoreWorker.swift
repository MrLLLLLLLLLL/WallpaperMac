import Foundation

/// A point-in-time view of the library metadata. File-system work is isolated
/// inside `WallpaperStoreWorker` so the SwiftUI main actor only receives the
/// already-decoded result.
public struct WallpaperLibrarySnapshot: Sendable {
    public let items: [WallpaperItem]
    public let groups: [WallpaperGroup]

    public init(items: [WallpaperItem], groups: [WallpaperGroup]) {
        self.items = items
        self.groups = groups
    }
}

/// Precomputed import information used by the import sheet. Keeping this data
/// out of SwiftUI's `body` prevents recursive directory enumeration whenever
/// the sheet redraws.
public struct WallpaperImportCandidate: Identifiable, Sendable {
    public let url: URL
    public let type: WallpaperType?
    /// Actual file or directory that will be copied/read, shown to the user
    /// before import. For a single HTML file this is never its parent.
    public let scopeURL: URL
    public let fileCount: Int?
    public let estimatedBytes: Int64?

    public var id: URL { url }

    public init(
        url: URL,
        type: WallpaperType?,
        scopeURL: URL? = nil,
        fileCount: Int? = nil,
        estimatedBytes: Int64? = nil
    ) {
        self.url = url
        self.type = type
        self.scopeURL = scopeURL ?? url
        self.fileCount = fileCount
        self.estimatedBytes = estimatedBytes
    }
}

public struct WallpaperImportInspection: Sendable {
    public let candidates: [WallpaperImportCandidate]
    public let webEntryCandidates: [URL]

    public init(candidates: [WallpaperImportCandidate], webEntryCandidates: [URL]) {
        self.candidates = candidates
        self.webEntryCandidates = webEntryCandidates
    }
}

public struct WallpaperImportResult: Sendable {
    public let snapshot: WallpaperLibrarySnapshot
    public let importedIDs: [UUID]
    public let failures: [String]

    public init(snapshot: WallpaperLibrarySnapshot, importedIDs: [UUID], failures: [String]) {
        self.snapshot = snapshot
        self.importedIDs = importedIDs
        self.failures = failures
    }
}

/// Serializes library file-system operations away from the main actor.
/// `WallpaperStore` intentionally remains synchronous for command-line tests
/// and services, while the macOS UI uses this actor for potentially expensive
/// directory scans, copies, deletes, and JSON writes.
public actor WallpaperStoreWorker {
    private let store: WallpaperStore

    public init(libraryURL: URL) {
        store = WallpaperStore(libraryURL: libraryURL)
    }

    public func migrateLibrary(to destination: URL) throws -> WallpaperLibraryMigrationResult {
        try WallpaperLibraryMigrator.migrate(from: store.libraryURL, to: destination)
    }

    public func removeLibrary(at url: URL) throws {
        try FileManager.default.removeItem(at: url)
    }

    public func loadLibrary(legacyWebInteractionEnabled: Bool = false) throws -> WallpaperLibrarySnapshot {
        let items = try store.refreshAllAvailability(legacyWebInteractionEnabled: legacyWebInteractionEnabled)
        return WallpaperLibrarySnapshot(items: items, groups: try store.groups())
    }

    public func snapshot() throws -> WallpaperLibrarySnapshot {
        WallpaperLibrarySnapshot(items: try store.items(), groups: try store.groups())
    }

    public func inspectImportURLs(_ urls: [URL]) -> WallpaperImportInspection {
        let candidates = urls.map { url in
            let scope = importScope(for: url)
            return WallpaperImportCandidate(
                url: url,
                type: WallpaperType.detect(from: url),
                scopeURL: url,
                fileCount: scope.count,
                estimatedBytes: scope.bytes
            )
        }
        let webDirectories = candidates.compactMap { candidate -> URL? in
            guard candidate.type == .web, candidate.url.isExistingDirectory else { return nil }
            return candidate.url
        }
        let entries = webDirectories.count == 1
            ? store.webEntryCandidates(at: webDirectories[0])
            : []
        return WallpaperImportInspection(candidates: candidates, webEntryCandidates: entries)
    }

    public func importItems(
        at urls: [URL],
        entryURL: URL?,
        storageMode: StorageMode,
        tags: [String]? = nil
    ) throws -> WallpaperImportResult {
        var importedIDs: [UUID] = []
        var failures: [(Int, String)] = []
        importedIDs.reserveCapacity(urls.count)
        let batchSize = 25
        for start in stride(from: 0, to: urls.count, by: batchSize) {
            if Task.isCancelled { break }
            var batch: [(index: Int, resource: WallpaperStore.PreparedImport)] = []
            for index in start..<min(start + batchSize, urls.count) {
                if Task.isCancelled { break }
                let url = urls[index]
                do {
                    let entry = entryURL ?? preferredEntryURL(for: url)
                    let pending = try store.prepareImport(at: url, storageMode: storageMode, entryURL: entry, tags: tags)
                    batch.append((index, pending))
                } catch {
                    failures.append((index, "\(url.lastPathComponent)：\(error.localizedDescription)"))
                }
            }
            if Task.isCancelled {
                for (_, pending) in batch { store.rollbackImport(pending) }
                break
            }
            do {
                try store.commitImports(batch.map(\.resource))
                importedIDs.append(contentsOf: batch.map { $0.resource.item.id })
            } catch {
                // A full batch may fail even when individual items fit. Each
                // retry merges with the latest successfully committed index.
                for (index, pending) in batch {
                    if Task.isCancelled {
                        store.rollbackImport(pending)
                        continue
                    }
                    do {
                        try store.commitImports([pending])
                        importedIDs.append(pending.item.id)
                    } catch {
                        store.rollbackImport(pending)
                        failures.append((index, "\(urls[index].lastPathComponent)：\(error.localizedDescription)"))
                    }
                }
            }
        }
        return WallpaperImportResult(
            snapshot: try snapshot(), importedIDs: importedIDs,
            failures: failures.sorted { $0.0 < $1.0 }.map(\.1)
        )
    }

    public func importWorkshopItem(
        _ plan: WorkshopImportPlan,
        itemID: String,
        tags: [String]? = nil
    ) throws -> WallpaperImportResult {
        let sourceURL: URL
        let entryURL: URL?
        let title: String?
        switch plan {
        case .video(let source, let projectTitle):
            sourceURL = source
            entryURL = nil
            title = projectTitle
        case .sceneProject(let directory, let projectTitle):
            sourceURL = directory
            entryURL = nil
            title = projectTitle
        case .webProject(let directory, let entryFile, let projectTitle):
            sourceURL = directory
            entryURL = WorkshopImportPlanner.resolveEntry(entryFile, in: directory)
            title = projectTitle
        case .unsupported(let reason):
            throw reason
        }

        let manifestDirectory = sourceURL.isExistingDirectory
            ? sourceURL
            : sourceURL.deletingLastPathComponent()
        let manifest = try? WorkshopProjectManifest.parse(
            at: manifestDirectory.appendingPathComponent("project.json")
        )
        let importTags = tags ?? manifest?.tags
        let properties: [String: WorkshopJSONValue]?
        if case .webProject = plan {
            properties = manifest?.propertyValues ?? [:]
        } else {
            properties = nil
        }

        try Task.checkCancellation()
        let item = try store.importItem(
            at: sourceURL,
            storageMode: .managedCopy,
            entryURL: entryURL,
            tags: importTags,
            workshopItemID: itemID,
            workshopTitle: title,
            workshopProperties: properties
        )
        return WallpaperImportResult(
            snapshot: try snapshot(),
            importedIDs: [item.id],
            failures: []
        )
    }

    public func importWebURL(_ url: URL) throws -> WallpaperImportResult {
        let item = try store.importWebURL(url)
        return WallpaperImportResult(
            snapshot: try snapshot(),
            importedIDs: [item.id],
            failures: []
        )
    }

    public func createGroup(
        _ group: WallpaperGroup,
        assigning itemIDs: Set<UUID>
    ) throws -> WallpaperLibrarySnapshot {
        var groups = try store.groups()
        if !itemIDs.isEmpty {
            let availableIDs = Set(try store.items().map(\.id))
            guard itemIDs.isSubset(of: availableIDs) else {
                throw WallpaperStoreError.itemNotFound(itemIDs.subtracting(availableIDs).first ?? UUID())
            }
        }
        let originalGroups = groups
        groups.append(group)
        try store.save(groups: groups)
        do {
            _ = try store.assign(itemsWithIDs: itemIDs, to: group.id)
        } catch {
            do {
                try store.save(groups: originalGroups)
            } catch {
                NSLog("WallpaperMac: failed to roll back group creation: \(error.localizedDescription)")
            }
            throw error
        }
        return try snapshot()
    }

    public func assign(itemsWithIDs itemIDs: Set<UUID>, to groupID: UUID?) throws -> WallpaperLibrarySnapshot {
        _ = try store.assign(itemsWithIDs: itemIDs, to: groupID)
        return try snapshot()
    }

    public func remove(items: [WallpaperItem]) throws -> WallpaperLibrarySnapshot {
        _ = try store.remove(items: items)
        return try snapshot()
    }

    public func relocate(item: WallpaperItem, to replacementURL: URL) throws -> WallpaperLibrarySnapshot {
        _ = try store.relocate(item: item, to: replacementURL)
        return try snapshot()
    }

    public func refreshAvailability(for item: WallpaperItem) throws -> WallpaperItem {
        try store.refreshAvailability(for: item)
    }

    public func updateFitModeOverride(
        id: UUID,
        mode: WallpaperFitMode?
    ) throws -> WallpaperItem {
        try store.updateFitModeOverride(id: id, mode: mode)
    }

    public func updateWebInteraction(id: UUID, enabled: Bool) throws -> WallpaperItem {
        try store.updateWebInteraction(id: id, enabled: enabled)
    }

    public func touchLastUsed(id: UUID, date: Date = Date()) throws -> WallpaperItem {
        try store.touchLastUsed(id: id, date: date)
    }

    public func updateLockScreenOverride(id: UUID, imageURL: URL?) throws -> WallpaperItem {
        try store.updateLockScreenOverride(id: id, imageURL: imageURL)
    }

    public func validatePropertyTarget(_ item: WallpaperItem) throws {
        let paths = LibraryResourcePaths(libraryURL: store.libraryURL)
        guard paths.ownsAsset(item),
              let saved = try store.items().first(where: { $0.id == item.id }),
              saved.sourceURL == item.sourceURL, saved.storageMode == .managedCopy,
              paths.contains(item.sourceURL.appendingPathComponent("wallpapermac-properties")) else {
            throw WallpaperStoreError.permissionDenied(item.sourceURL)
        }
    }

    public func updateWorkshopProperties(
        id: UUID,
        workshopItemID: String? = nil,
        properties: [String: WorkshopJSONValue],
        defaults: [String: WorkshopJSONValue]
    ) throws -> WallpaperItem {
        try store.updateWorkshopProperties(
            id: id,
            workshopItemID: workshopItemID,
            properties: properties,
            defaults: defaults
        )
    }

    public func updateTags(_ patches: [UUID: WallpaperStore.TagPatch]) throws -> [WallpaperItem] {
        try store.updateTags(patches)
    }

    public func updateHidden(ids: Set<UUID>, isHidden: Bool) throws -> [WallpaperItem] {
        try store.updateHidden(ids: ids, isHidden: isHidden)
    }

    public func save(hiddenWallpaperLock: HiddenWallpaperLock) throws {
        try store.save(hiddenWallpaperLock: hiddenWallpaperLock)
    }

    /// Field-level enrichment update: never accepts a full item array.
    public func updateMetadata(
        _ patches: [UUID: WallpaperStore.MetadataPatch]
    ) throws -> [WallpaperItem] {
        try Task.checkCancellation()
        return try store.updateMetadata(patches)
    }

    public func setFavorite(itemIDs: Set<UUID>, isFavorite: Bool) throws -> WallpaperLibrarySnapshot {
        guard !itemIDs.isEmpty else { return try snapshot() }
        var items = try store.items()
        var didChange = false
        for index in items.indices where itemIDs.contains(items[index].id) {
            guard items[index].isFavorite != isFavorite else { continue }
            items[index].isFavorite = isFavorite
            didChange = true
        }
        if didChange {
            try store.save(items: items)
        }
        return WallpaperLibrarySnapshot(items: items, groups: try store.groups())
    }

    private func preferredEntryURL(for url: URL) -> URL? {
        guard WallpaperType.detect(from: url) == .web else { return nil }
        return store.webEntryCandidates(at: url).first
    }

    private func importScope(for url: URL) -> (count: Int, bytes: Int64) {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return (1, 0)
        }
        if !isDirectory.boolValue {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            return (1, size)
        }
        var count = 0
        var bytes: Int64 = 0
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
            options: []
        ) else { return (0, 0) }
        for case let candidate as URL in enumerator {
            guard let values = try? candidate.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey]),
                  values.isDirectory != true else { continue }
            count += 1
            bytes += Int64(values.fileSize ?? 0)
        }
        return (count, bytes)
    }
}
