import Foundation

/// Installs SteamCMD when needed and plans the import of one downloaded project.
public actor WorkshopDownloadCoordinator {
    private enum StagingDisposition: Equatable {
        case retainForResume
        case discard
        case keepForImport
    }

    public enum Phase: Equatable, Sendable {
        case preparingSteamCMD
        case installingSteamCMD(SteamCMDInstaller.State)
        case downloading(status: String?, fraction: Double?)
        case planning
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

    private let installer: SteamCMDInstaller
    private let fileManager: FileManager

    public init(
        installer: SteamCMDInstaller = SteamCMDInstaller(),
        fileManager: FileManager = .default
    ) {
        self.installer = installer
        self.fileManager = fileManager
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
        try Task.checkCancellation()
        // The item ID is a directory name as well as a SteamCMD argument.
        guard Self.isValidItemID(itemID) else { throw SteamCMDFailure.itemUnavailable }
        guard let credentials = context.credentials else {
            throw SteamCMDSession.SessionError.launchFailed("缺少 Steam 登录凭据")
        }

        onPhase?(.preparingSteamCMD)
        let executable = try await ensureSteamCMD(context: context) { state in
            onPhase?(.installingSteamCMD(state))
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
            onPhase?(.downloading(status: progress.status, fraction: progress.fraction))
        }

        try Task.checkCancellation()
        if let failure = result.failure {
            throw failure
        }
        guard let downloaded = result.downloadedDirectory else {
            throw SteamCMDFailure.loggedInButDownloadFailed("未找到下载内容")
        }

        // A completed but unsupported item should be discarded; supported
        // video, Web and Scene projects switch to keepForImport below.
        stagingDisposition = .discard

        onPhase?(.planning)
        let plan = WorkshopImportPlanner.plan(directory: downloaded, fileManager: fileManager)
        try Task.checkCancellation()
        if plan.isSupported {
            stagingDisposition = .keepForImport
        }
        return plan
    }

    private static func isValidItemID(_ itemID: String) -> Bool {
        (6...20).contains(itemID.count) && itemID.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// Removes the per-item staging folder after import or when abandoning a download.
    public func cleanupStaging(itemID: String, context: Context) {
        guard Self.isValidItemID(itemID) else { return }
        let stagingRoot = context.stagingDirectory.appendingPathComponent(itemID, isDirectory: true)
        try? fileManager.removeItem(at: stagingRoot)
    }

    public static func defaultRootDirectory(fileManager: FileManager = .default) -> URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("WallpaperMac", isDirectory: true)
    }
}
