import Foundation

public struct WorkshopExistingProject: Equatable, Sendable {
    public let itemID: String
    public let title: String
    public let directory: URL
    public let entryFile: String
    public let properties: [String: WorkshopJSONValue]

    public init(
        itemID: String,
        title: String,
        directory: URL,
        entryFile: String,
        properties: [String: WorkshopJSONValue] = [:]
    ) {
        self.itemID = itemID
        self.title = title
        self.directory = directory
        self.entryFile = entryFile
        self.properties = properties
    }

    public func validatedPlan(fileManager: FileManager = .default) -> WorkshopImportPlan? {
        guard itemID.count >= 6, itemID.count <= 20,
              itemID.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return nil }
        var normalizedEntry = entryFile.replacingOccurrences(of: "\\", with: "/")
        let manifestURL = directory.appendingPathComponent("project.json")
        if let manifest = try? WorkshopProjectManifest.parse(at: manifestURL),
           manifest.kind == .web {
            guard case .webProject(_, let manifestEntry, _) = WorkshopImportPlanner.plan(
                directory: directory,
                manifest: manifest,
                fileManager: fileManager
            ) else { return nil }
            normalizedEntry = manifestEntry.replacingOccurrences(of: "\\", with: "/")
        }
        guard !normalizedEntry.hasPrefix("/"),
              !normalizedEntry.split(separator: "/").contains("..") else { return nil }
        let root = directory.standardizedFileURL.resolvingSymlinksInPath().path
        let resolvedEntry = WorkshopImportPlanner.resolveEntry(normalizedEntry, in: directory)
            .standardizedFileURL.resolvingSymlinksInPath()
        guard resolvedEntry.path.hasPrefix(root + "/"),
              fileManager.fileExists(atPath: resolvedEntry.path),
              fileManager.isReadableFile(atPath: resolvedEntry.path) else { return nil }
        return .webProject(directory: directory, entryFile: normalizedEntry, title: title)
    }
}

public struct WorkshopDownloadPrerequisite: Equatable, Sendable {
    public let itemID: String
    public let plan: WorkshopImportPlan

    public init(itemID: String, plan: WorkshopImportPlan) {
        self.itemID = itemID
        self.plan = plan
    }
}

public struct WorkshopDownloadResult: Equatable, Sendable {
    /// Newly downloaded dependencies in prerequisite-first order.
    public let prerequisites: [WorkshopDownloadPrerequisite]
    public let requestedPlan: WorkshopImportPlan
    public let stagingItemIDs: [String]

    public init(
        prerequisites: [WorkshopDownloadPrerequisite],
        requestedPlan: WorkshopImportPlan,
        stagingItemIDs: [String]
    ) {
        var seen = Set<String>()
        self.prerequisites = prerequisites.filter { seen.insert($0.itemID).inserted }
        self.requestedPlan = requestedPlan
        self.stagingItemIDs = Array(Set(stagingItemIDs)).sorted()
    }
}

/// End-to-end orchestration for one workshop import: resolve link → metadata
/// → (optional) SteamCMD install → download → plan import.
/// All steps are injectable so tests can drive the flow without Steam.
public actor WorkshopDownloadCoordinator {
    private enum StagingDisposition: Equatable {
        case retainForResume
        case discard
        case keepForImport
    }

    public enum Phase: Equatable, Sendable {
        case resolving
        case fetchingMetadata
        case metadataReady(WorkshopMetadata)
        case unsupported(WorkshopUnsupportedReason)
        case preparingSteamCMD(itemID: String)
        case installingSteamCMD(itemID: String, state: SteamCMDInstaller.State)
        case downloading(itemID: String, status: String?, fraction: Double?)
        case resolvingPresetDependency(itemID: String)
        case reusingExistingDependency(itemID: String)
        case planning(itemID: String)
        case ready(WorkshopImportPlan)
        case failed(String)
    }

    public struct Context: Sendable {
        /// Application Support/WallpaperMac — SteamCMD and staging live under it.
        public let rootDirectory: URL
        public let credentials: SteamCMDSession.Credentials?

        public init(rootDirectory: URL, credentials: SteamCMDSession.Credentials?) {
            self.rootDirectory = rootDirectory
            self.credentials = credentials
        }

        public var steamCMDDirectory: URL {
            rootDirectory.appendingPathComponent("SteamCMD", isDirectory: true)
        }

        public var stagingDirectory: URL {
            rootDirectory.appendingPathComponent("SteamWorkshop", isDirectory: true)
        }

        /// Persistent SteamCMD HOME so a successful login survives per-item
        /// staging cleanup (see SteamSessionStore).
        public var steamHomeDirectory: URL {
            rootDirectory.appendingPathComponent("SteamHome", isDirectory: true)
        }

        public var sessionConfiguration: SteamSessionConfiguration {
            SteamSessionConfiguration(
                steamHomeDirectory: steamHomeDirectory,
                steamCMDDirectory: steamCMDDirectory
            )
        }
    }

    private let metadataClient: WorkshopMetadataClient
    private let installer: SteamCMDInstaller
    private let fileManager: FileManager

    public init(
        metadataClient: WorkshopMetadataClient = WorkshopMetadataClient(),
        installer: SteamCMDInstaller = SteamCMDInstaller(),
        fileManager: FileManager = .default
    ) {
        self.metadataClient = metadataClient
        self.installer = installer
        self.fileManager = fileManager
    }

    /// Parses and validates the pasted text, then fetches metadata.
    /// Returns nil when the text is not a workshop link at all.
    public func resolveAndFetch(rawLink: String) async throws -> WorkshopMetadata? {
        guard let link = WorkshopLink.parse(rawLink) else { return nil }
        return try await metadataClient.fetch(itemID: link.itemID)
    }

    /// Ensures a usable steamcmd exists under the context root, installing
    /// from Valve's manifest when missing.
    public func ensureSteamCMD(
        context: Context,
        onState: (@Sendable (SteamCMDInstaller.State) -> Void)? = nil
    ) async throws -> URL {
        if let existing = SteamCMDInstaller.executable(in: context.steamCMDDirectory) {
            return existing
        }
        try fileManager.createDirectory(at: context.steamCMDDirectory, withIntermediateDirectories: true)
        return try await installer.install(to: context.steamCMDDirectory, onState: onState)
    }

    /// Downloads one item and returns the import plan. Throws on Steam/network
    /// failures; returns `.unsupported` plans for type rejections so the UI can
    /// show a precise reason without treating it as an error.
    public func downloadAndPlan(
        itemID: String,
        context: Context,
        onPhase: (@Sendable (Phase) -> Void)? = nil
    ) async throws -> WorkshopImportPlan {
        try await downloadWithDependencies(
            itemID: itemID,
            context: context,
            onPhase: onPhase
        ).requestedPlan
    }

    public func downloadWithDependencies(
        itemID: String,
        context: Context,
        existingProjects: [String: WorkshopExistingProject] = [:],
        onPhase: (@Sendable (Phase) -> Void)? = nil
    ) async throws -> WorkshopDownloadResult {
        let resolved = try await resolveAndPlan(
            itemID: itemID,
            context: context,
            existingProjects: existingProjects,
            onPhase: onPhase,
            allowExisting: false,
            dependencyDepth: 0,
            dependencyChain: []
        )
        return WorkshopDownloadResult(
            prerequisites: resolved.prerequisites,
            requestedPlan: resolved.plan,
            stagingItemIDs: resolved.stagingItemIDs
        )
    }

    private struct ResolvedDownload {
        let plan: WorkshopImportPlan
        let prerequisites: [WorkshopDownloadPrerequisite]
        let stagingItemIDs: [String]
        let isExisting: Bool
    }

    private func resolveAndPlan(
        itemID: String,
        context: Context,
        existingProjects: [String: WorkshopExistingProject],
        onPhase: (@Sendable (Phase) -> Void)?,
        allowExisting: Bool,
        dependencyDepth: Int,
        dependencyChain: Set<String>
    ) async throws -> ResolvedDownload {
        try Task.checkCancellation()
        // itemID becomes a directory name; digits only, never traversal.
        guard itemID.allSatisfy({ $0.isASCII && $0.isNumber }),
              itemID.count >= 6, itemID.count <= 20 else {
            throw SteamCMDFailure.itemUnavailable
        }
        guard dependencyDepth <= 4, !dependencyChain.contains(itemID) else {
            throw WorkshopUnsupportedReason.invalidPresetDependency(itemID)
        }
        if allowExisting, let existing = existingProjects[itemID],
           let existingPlan = existing.validatedPlan(fileManager: fileManager) {
            onPhase?(.reusingExistingDependency(itemID: itemID))
            return ResolvedDownload(
                plan: existingPlan,
                prerequisites: [],
                stagingItemIDs: [],
                isExisting: true
            )
        }
        var nextDependencyChain = dependencyChain
        nextDependencyChain.insert(itemID)
        guard let credentials = context.credentials else {
            throw SteamCMDSession.SessionError.launchFailed("缺少 Steam 登录凭据")
        }

        onPhase?(.preparingSteamCMD(itemID: itemID))
        let executable = try await ensureSteamCMD(context: context) { state in
            onPhase?(.installingSteamCMD(itemID: itemID, state: state))
        }
        try Task.checkCancellation()

        // Per-item staging persists across failed attempts so SteamCMD can
        // reuse its download and .patch state. Login cache remains separate.
        let stagingRoot = context.stagingDirectory
            .appendingPathComponent(itemID, isDirectory: true)
        try fileManager.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: context.steamHomeDirectory, withIntermediateDirectories: true)

        let command = SteamCMDCommand(
            account: credentials.username,
            itemID: itemID,
            forceInstallDirectory: stagingRoot.path
        )
        let isResuming = command.hasResumableState(fileManager: fileManager)

        var stagingDisposition = StagingDisposition.retainForResume
        defer {
            let shouldDiscard: Bool
            switch stagingDisposition {
            case .retainForResume:
                shouldDiscard = !command.hasResumableState(fileManager: fileManager)
            case .discard:
                shouldDiscard = true
            case .keepForImport:
                shouldDiscard = false
            }
            if shouldDiscard {
                try? fileManager.removeItem(at: stagingRoot)
            }
        }

        let environment: [String: String] = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": context.steamHomeDirectory.path,
            "TMPDIR": stagingRoot.appendingPathComponent("tmp").path,
            "TERM": "dumb",
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8"
        ]
        try fileManager.createDirectory(
            at: stagingRoot.appendingPathComponent("tmp"),
            withIntermediateDirectories: true
        )

        onPhase?(.downloading(
            itemID: itemID,
            status: isResuming ? "发现未完成的下载，正在尝试续传…" : "启动 SteamCMD…",
            fraction: nil
        ))
        let session = SteamCMDSession(executable: executable)
        let result = try await session.run(
            command: command,
            credentials: credentials,
            environment: environment,
            workingDirectory: stagingRoot
        ) { progress in
            onPhase?(.downloading(itemID: itemID, status: progress.status, fraction: progress.fraction))
        }

        try Task.checkCancellation()
        if let failure = result.failure {
            throw failure
        }
        guard let downloaded = result.downloadedDirectory else {
            throw SteamCMDFailure.loggedInButDownloadFailed("未找到下载内容")
        }

        // A completed but unsupported item should be discarded; supported
        // video content switches to keepForImport below.
        stagingDisposition = .discard

        onPhase?(.planning(itemID: itemID))
        let manifestURL = downloaded.appendingPathComponent("project.json")
        let hasManifest = fileManager.fileExists(atPath: manifestURL.path)
        let manifest = hasManifest ? try? WorkshopProjectManifest.parse(at: manifestURL) : nil
        if hasManifest && manifest == nil {
            return ResolvedDownload(
                plan: .unsupported(.unknownType(nil)),
                prerequisites: [],
                stagingItemIDs: [],
                isExisting: false
            )
        }
        if manifest?.dependencyID != nil {
            return ResolvedDownload(
                plan: .unsupported(.videoProjectsOnly),
                prerequisites: [],
                stagingItemIDs: [],
                isExisting: false
            )
        }

        let planned = WorkshopImportPlanner.plan(
            directory: downloaded,
            manifest: manifest,
            fileManager: fileManager
        )
        try Task.checkCancellation()
        let plan: WorkshopImportPlan
        switch planned {
        case .video:
            plan = planned
            stagingDisposition = .keepForImport
        case .webProject(_, _, _), .webPreset(_, _, _, _, _, _):
            plan = .unsupported(.videoProjectsOnly)
        case .unsupported:
            plan = planned
        }
        return ResolvedDownload(
            plan: plan,
            prerequisites: [],
            stagingItemIDs: stagingDisposition == .keepForImport ? [itemID] : [],
            isExisting: false
        )
    }

    private static func relativeEntryPath(_ entryFile: String, in directory: URL) -> String? {
        let entry = WorkshopImportPlanner.resolveEntry(entryFile, in: directory)
            .resolvingSymlinksInPath().standardizedFileURL.path
        let root = directory.resolvingSymlinksInPath().standardizedFileURL.path
        guard entry.hasPrefix(root + "/") else { return nil }
        return String(entry.dropFirst(root.count + 1))
    }

    /// Presets carry user-selected files in addition to their property values.
    /// Merge those files into the dependency tree while keeping its project.json.
    private static func overlayPresetAssets(
        from presetDirectory: URL,
        onto dependencyDirectory: URL,
        fileManager: FileManager
    ) throws {
        let sourceRoot = presetDirectory.resolvingSymlinksInPath().standardizedFileURL
        let rootPath = sourceRoot.path.hasSuffix("/") ? sourceRoot.path : sourceRoot.path + "/"
        guard let enumerator = fileManager.enumerator(
            at: presetDirectory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else {
            throw WorkshopUnsupportedReason.invalidPresetDependency(presetDirectory.lastPathComponent)
        }
        for case let source as URL in enumerator {
            let values = try source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true {
                enumerator.skipDescendants()
                continue
            }
            let resolved = source.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolved.hasPrefix(rootPath) else {
                throw WorkshopUnsupportedReason.invalidPresetDependency(presetDirectory.lastPathComponent)
            }
            let relative = String(source.standardizedFileURL.path.dropFirst(presetDirectory.standardizedFileURL.path.count + 1))
            guard relative != "project.json", relative != "preview.jpg",
                  !relative.hasPrefix("../"), !relative.hasPrefix("/") else { continue }
            let destination = dependencyDirectory.appendingPathComponent(relative)
            if values.isDirectory == true {
                try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
            } else {
                try fileManager.createDirectory(
                    at: destination.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                if fileManager.fileExists(atPath: destination.path) {
                    try fileManager.removeItem(at: destination)
                }
                try fileManager.copyItem(at: source, to: destination)
            }
        }
    }

    /// Removes the per-item staging folder after a successful library import.
    public func cleanupStaging(itemID: String, context: Context) {
        guard itemID.count >= 6, itemID.count <= 20,
              itemID.allSatisfy({ $0.isASCII && $0.isNumber }) else { return }
        let stagingRoot = context.stagingDirectory.appendingPathComponent(itemID, isDirectory: true)
        try? fileManager.removeItem(at: stagingRoot)
    }

    /// Reads `project.json` when the plan needs a manifest (already inside planner).
    public static func defaultRootDirectory(fileManager: FileManager = .default) -> URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("WallpaperMac", isDirectory: true)
    }
}
