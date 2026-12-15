import Foundation

/// Where Steam login state lives for Workshop downloads.
///
/// - The **username** is persisted in UserDefaults (via the app layer).
/// - The **password is never stored by this app**. SteamCMD keeps its own
///   machine-bound login cache under `steamHomeDirectory` after a successful
///   interactive login; later `+login <user>` runs reuse that cache without
///   prompting. Logout clears the session files in this home.
/// - Workshop bytes go to a separate per-item staging directory so a failed
///   download never touches the login cache.
public struct SteamSessionConfiguration: Equatable, Sendable {
    public let steamHomeDirectory: URL
    public let steamCMDDirectory: URL

    public init(steamHomeDirectory: URL, steamCMDDirectory: URL) {
        self.steamHomeDirectory = steamHomeDirectory
        self.steamCMDDirectory = steamCMDDirectory
    }

    public static func standard(rootDirectory: URL) -> SteamSessionConfiguration {
        SteamSessionConfiguration(
            steamHomeDirectory: rootDirectory.appendingPathComponent("SteamHome", isDirectory: true),
            steamCMDDirectory: rootDirectory.appendingPathComponent("SteamCMD", isDirectory: true)
        )
    }
}

/// Login / logout commands and state checks for the Steam account used to
/// download Workshop items. Pure logic + filesystem; no UI.
public struct SteamSessionStore {
    public static let usernameDefaultsKey = "WallpaperMac.steamWorkshopAccount"

    private let defaults: UserDefaults
    private let fileManager: FileManager

    public enum LogoutError: Error, LocalizedError {
        case removalFailed(URL, String)

        public var errorDescription: String? {
            switch self {
            case .removalFailed(let url, let reason):
                return "无法清理 Steam 登录文件 \(url.lastPathComponent)：\(reason)"
            }
        }
    }

    public init(defaults: UserDefaults = .standard, fileManager: FileManager = .default) {
        self.defaults = defaults
        self.fileManager = fileManager
    }

    /// Saved account name, if any. Presence means the user has logged in at
    /// least once; the actual auth token lives in the Steam home directory.
    public var savedUsername: String? {
        let value = defaults.string(forKey: Self.usernameDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    /// True when a username is saved **and** a live session marker exists.
    /// The marker is written by this app on successful login; SteamCMD's own
    /// `config.vdf`/`ssfn*` cache is accepted as a fallback so a pre-existing
    /// cache still counts. Checking only SteamCMD files is not enough right
    /// after login — SteamCMD may nest them where we do not look yet.
    public func isLoggedIn(configuration: SteamSessionConfiguration) -> Bool {
        guard let savedUsername, (try? validateHome(configuration)) != nil else { return false }
        if hasSessionMarker(in: configuration.steamHomeDirectory) {
            let marker = configuration.steamHomeDirectory.appendingPathComponent(Self.sessionMarkerName)
            guard let info = try? fileManager.attributesOfItem(atPath: marker.path),
                  info[.type] as? FileAttributeType == .typeRegular,
                  let markerUsername = try? String(contentsOf: marker, encoding: .utf8) else { return false }
            return markerUsername.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(savedUsername) == .orderedSame
        }
        return Self.hasSteamLoginCache(in: configuration.steamHomeDirectory, fileManager: fileManager)
    }

    /// App-owned marker that a login completed for `username` in this home.
    public static let sessionMarkerName = ".wallpapermac-session"

    public func writeSessionMarker(username: String, configuration: SteamSessionConfiguration) throws {
        try validateHome(configuration)
        let home = configuration.steamHomeDirectory
        try fileManager.createDirectory(at: home, withIntermediateDirectories: true)
        let url = home.appendingPathComponent(Self.sessionMarkerName)
        try Data(username.utf8).write(to: url, options: .atomic)
    }

    public func hasSessionMarker(in home: URL) -> Bool {
        fileManager.fileExists(atPath: home.appendingPathComponent(Self.sessionMarkerName).path)
    }

    public static func hasSteamLoginCache(in home: URL, fileManager: FileManager = .default) -> Bool {
        guard let files = try? sessionFiles(in: home, fileManager: fileManager) else { return false }
        return files.contains {
            let name = $0.lastPathComponent
            return name == "config.vdf" || name == "steam.token" || name.hasPrefix("ssfn")
        }
    }

    // Check each component before descending. A symlink could lead to the
    // user's separate Steam installation. Never recursively remove a directory.
    private static func sessionFiles(in home: URL, fileManager: FileManager) throws -> [URL] {
        var files: [URL] = []
        func visit(_ directory: URL, depth: Int) throws {
            let attributes: [FileAttributeKey: Any]
            do {
                attributes = try fileManager.attributesOfItem(atPath: directory.path)
            } catch CocoaError.fileReadNoSuchFile {
                return
            } catch CocoaError.fileNoSuchFile {
                return
            }
            guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                throw LogoutError.removalFailed(directory, "目录无效或是符号链接")
            }
            for name in try fileManager.contentsOfDirectory(atPath: directory.path) {
                let url = directory.appendingPathComponent(name)
                if (depth == 0 && [".steam", "steam", "Steam"].contains(name)) ||
                    (depth == 1 && name == "steam" && directory.lastPathComponent != "config") ||
                    (depth < 3 && name == "config" && directory.lastPathComponent != "config") {
                    try visit(url, depth: depth + 1)
                } else if name.hasPrefix("ssfn") || ["config.vdf", "config.vdf.old", "steam.token"].contains(name)
                            || (depth == 0 && name == sessionMarkerName) {
                    let type = try fileManager.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
                    guard type == .typeRegular else {
                        throw LogoutError.removalFailed(url, "登录文件类型异常")
                    }
                    files.append(url)
                }
            }
        }
        try visit(home, depth: 0)
        return files
    }

    private func validateHome(_ configuration: SteamSessionConfiguration) throws {
        let home = configuration.steamHomeDirectory
        let root = home.deletingLastPathComponent()
        let standard = SteamSessionConfiguration.standard(rootDirectory: root)
        let rootAttributes = try? fileManager.attributesOfItem(atPath: root.path)
        guard rootAttributes?[.type] as? FileAttributeType != .typeSymbolicLink,
              standard.steamHomeDirectory.path == home.path,
              standard.steamCMDDirectory.path == configuration.steamCMDDirectory.path,
              root.resolvingSymlinksInPath().appendingPathComponent("SteamHome").path
                == home.resolvingSymlinksInPath().path else {
            throw LogoutError.removalFailed(home, "登录目录不属于应用")
        }
    }

    public func saveUsername(_ username: String) {
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        defaults.set(trimmed, forKey: Self.usernameDefaultsKey)
    }

    /// Forgets the account and deletes SteamCMD's cached login material.
    /// SteamCMD binaries and workshop staging are left intact.
    public func logout(configuration: SteamSessionConfiguration) throws {
        try validateHome(configuration)
        let home = configuration.steamHomeDirectory
        let files = try Self.sessionFiles(in: home, fileManager: fileManager)
        // Keep the marker and account available for retry on a partial failure.
        for url in files where url.lastPathComponent != Self.sessionMarkerName {
            try fileManager.removeItem(at: url)
        }
        if let marker = files.first(where: { $0.lastPathComponent == Self.sessionMarkerName }) {
            try fileManager.removeItem(at: marker)
        }
        guard try Self.sessionFiles(in: home, fileManager: fileManager).isEmpty else {
            throw LogoutError.removalFailed(home, "仍存在登录缓存，请稍后重试")
        }
        defaults.removeObject(forKey: Self.usernameDefaultsKey)
    }

    /// Ensures the persistent Steam home exists (SteamCMD needs a writable HOME).
    public func prepareHome(_ configuration: SteamSessionConfiguration) throws {
        try validateHome(configuration)
        try fileManager.createDirectory(
            at: configuration.steamHomeDirectory,
            withIntermediateDirectories: true
        )
        try fileManager.createDirectory(
            at: configuration.steamCMDDirectory,
            withIntermediateDirectories: true
        )
    }
}

/// Pure command builders for SteamCMD login runs.
public enum SteamLoginCommand {
    /// Interactive login: password travels on stdin when SteamCMD prompts.
    /// Uses `-inhibitbootstrap` so a self-update cannot strand the login.
    public static func login(account: String) -> [String] {
        [
            "-inhibitbootstrap",
            "+@ShutdownOnFailedCommand", "1",
            "+login", account,
            "+quit"
        ]
    }

}
