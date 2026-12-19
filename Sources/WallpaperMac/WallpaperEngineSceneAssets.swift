import Foundation

enum WallpaperEngineSceneAssets {
    static func locate(fileManager: FileManager = .default) -> URL? {
        let support = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        var steamRoots = [
            support.appendingPathComponent("Steam", isDirectory: true),
            support.appendingPathComponent("WallpaperMac/SteamCMD", isDirectory: true),
        ]

        let steamLibrariesFile = support.appendingPathComponent("Steam/steamapps/libraryfolders.vdf")
        if let text = try? String(contentsOf: steamLibrariesFile, encoding: .utf8),
           let regex = try? NSRegularExpression(pattern: #""path"\s+"([^"]+)""#) {
            let source = text as NSString
            for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
                guard match.numberOfRanges > 1 else { continue }
                let rawPath = source.substring(with: match.range(at: 1))
                    .replacingOccurrences(of: #"\\""#, with: "\"")
                    .replacingOccurrences(of: #"\\\\"#, with: #"\\"#)
                steamRoots.append(URL(fileURLWithPath: rawPath, isDirectory: true))
            }
        }

        var candidates = [
            support.appendingPathComponent("WallpaperMac/WallpaperEngineAssets", isDirectory: true),
            support.appendingPathComponent("WallpaperMac/Library/WallpaperEngineAssets", isDirectory: true),
            // PaperFlow / LiveWallpaper stores the same read-only shared Wallpaper Engine assets.
            support.appendingPathComponent("LiveWallpaper/WallpaperEngineAssets", isDirectory: true),
        ]
        for root in steamRoots {
            for gameName in ["wallpaper_engine", "Wallpaper Engine"] {
                let game = root.appendingPathComponent("steamapps/common/\(gameName)", isDirectory: true)
                candidates.append(game.appendingPathComponent("assets", isDirectory: true))
                candidates.append(game.appendingPathComponent("WallpaperEngineAssets", isDirectory: true))
            }
        }

        return candidates.first { candidate in
            guard fileManager.fileExists(atPath: candidate.path),
                  let entries = try? fileManager.contentsOfDirectory(
                    at: candidate,
                    includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles]
                  ) else { return false }
            return !entries.isEmpty
        }
    }
}
