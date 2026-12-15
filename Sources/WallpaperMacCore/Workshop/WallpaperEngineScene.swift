import Foundation

public enum WallpaperEngineScenePackageError: Error, Equatable, Sendable, LocalizedError {
    case invalidHeader
    case invalidEntryCount
    case invalidEntryPath(String)
    case duplicateEntryPath(String)
    case entryOutsidePayload(String)

    public var errorDescription: String? {
        switch self {
        case .invalidHeader:
            return "无法识别 Wallpaper Engine 场景包。"
        case .invalidEntryCount:
            return "场景包中的资源数量无效。"
        case .invalidEntryPath(let path):
            return "场景包包含不安全的资源路径：\(path)"
        case .duplicateEntryPath(let path):
            return "场景包中存在重复资源：\(path)"
        case .entryOutsidePayload(let path):
            return "场景包资源数据不完整：\(path)"
        }
    }
}

/// Bounded reader used to validate a Scene package and locate its scene.json.
/// Playback is delegated to the native Metal renderer; this type never turns
/// a Scene layer into a video or still image.
public struct WallpaperEngineScenePackage: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public let path: String
        public let offset: Int
        public let size: Int
    }

    public let version: String
    public let entries: [Entry]

    private let data: Data
    private let payloadOffset: Int
    private let entriesByPath: [String: Entry]

    public init(data: Data) throws {
        guard let versionLength = Self.uint32LE(data, at: 0),
              (4...64).contains(versionLength),
              Int(versionLength) <= data.count - 4 else {
            throw WallpaperEngineScenePackageError.invalidHeader
        }
        let versionStart = 4
        let versionEnd = versionStart + Int(versionLength)
        guard let version = String(data: data[versionStart..<versionEnd], encoding: .ascii),
              version.hasPrefix("PKGV"),
              version.dropFirst(4).allSatisfy(\.isNumber) else {
            throw WallpaperEngineScenePackageError.invalidHeader
        }
        guard let entryCount = Self.uint32LE(data, at: versionEnd),
              (1...100_000).contains(entryCount) else {
            throw WallpaperEngineScenePackageError.invalidEntryCount
        }

        var cursor = versionEnd + 4
        var parsedEntries: [Entry] = []
        parsedEntries.reserveCapacity(Int(entryCount))
        var byPath: [String: Entry] = [:]

        for _ in 0..<entryCount {
            guard let pathLength = Self.uint32LE(data, at: cursor),
                  (1...4_096).contains(pathLength) else {
                throw WallpaperEngineScenePackageError.invalidHeader
            }
            cursor += 4
            let endOfPath = cursor + Int(pathLength)
            guard endOfPath <= data.count,
                  let rawPath = String(data: data[cursor..<endOfPath], encoding: .utf8) else {
                throw WallpaperEngineScenePackageError.invalidEntryPath("<invalid UTF-8>")
            }
            guard let path = Self.normalizedRelativePath(rawPath) else {
                throw WallpaperEngineScenePackageError.invalidEntryPath(rawPath)
            }
            cursor = endOfPath
            guard let offset = Self.uint32LE(data, at: cursor),
                  let size = Self.uint32LE(data, at: cursor + 4) else {
                throw WallpaperEngineScenePackageError.invalidHeader
            }
            cursor += 8
            let entry = Entry(path: path, offset: Int(offset), size: Int(size))
            guard byPath[path] == nil else {
                throw WallpaperEngineScenePackageError.duplicateEntryPath(path)
            }
            parsedEntries.append(entry)
            byPath[path] = entry
        }

        let payloadSize = data.count - cursor
        for entry in parsedEntries {
            guard entry.offset <= payloadSize,
                  entry.size <= payloadSize - entry.offset else {
                throw WallpaperEngineScenePackageError.entryOutsidePayload(entry.path)
            }
        }

        self.version = version
        self.entries = parsedEntries
        self.data = data
        self.payloadOffset = cursor
        self.entriesByPath = byPath
    }

    public init(url: URL, fileManager: FileManager = .default) throws {
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        try self.init(data: data)
    }

    public func contains(_ path: String) -> Bool {
        guard let path = Self.normalizedRelativePath(path) else { return false }
        return entriesByPath[path] != nil
    }

    public func data(for path: String) -> Data? {
        guard let path = Self.normalizedRelativePath(path),
              let entry = entriesByPath[path] else { return nil }
        let start = payloadOffset + entry.offset
        return data.subdata(in: start..<(start + entry.size))
    }

    fileprivate static func normalizedRelativePath(_ rawPath: String) -> String? {
        guard !rawPath.isEmpty, !rawPath.contains("\0") else { return nil }
        let path = rawPath.replacingOccurrences(of: "\\", with: "/")
        guard !path.hasPrefix("/"),
              !(path.count >= 2 && path[path.index(after: path.startIndex)] == ":") else {
            return nil
        }
        var components: [Substring] = []
        for component in path.split(separator: "/", omittingEmptySubsequences: false) {
            guard !component.isEmpty, component != ".." else { return nil }
            if component != "." { components.append(component) }
        }
        guard !components.isEmpty else { return nil }
        return components.joined(separator: "/")
    }

    private static func uint32LE(_ data: Data, at offset: Int) -> UInt32? {
        guard offset >= 0, offset <= data.count - 4 else { return nil }
        return UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}

public enum WallpaperEngineSceneCompatibility {
    public static func isSceneProject(
        at directory: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        guard directory.isFileURL,
              (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            return false
        }
        let manifestURL = directory.appendingPathComponent("project.json")
        if let manifest = try? WorkshopProjectManifest.parse(at: manifestURL), manifest.kind == .scene {
            return true
        }
        return packageURL(in: directory, fileManager: fileManager) != nil
            || sceneJSONData(in: directory, manifest: nil, fileManager: fileManager) != nil
    }

    public static func isValidSceneProject(
        at directory: URL,
        manifest: WorkshopProjectManifest? = nil,
        fileManager: FileManager = .default
    ) -> Bool {
        guard directory.isFileURL,
              (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return false }
        let resolvedManifest = manifest ?? (try? WorkshopProjectManifest.parse(
            at: directory.appendingPathComponent("project.json")
        ))
        if let resolvedManifest, resolvedManifest.kind != .scene { return false }
        guard let data = sceneJSONData(in: directory, manifest: resolvedManifest, fileManager: fileManager),
              (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] != nil else {
            return false
        }
        return true
    }

    /// Resolve the manifest once for both validation and renderer properties.
    public static func resolvedProject(
        at directory: URL, fileManager: FileManager = .default
    ) -> (url: URL, manifest: WorkshopProjectManifest?)? {
        let manifest = try? WorkshopProjectManifest.parse(at: directory.appendingPathComponent("project.json"))
        guard isValidSceneProject(at: directory, manifest: manifest, fileManager: fileManager),
              let url = packageURL(in: directory, manifest: manifest, fileManager: fileManager) else { return nil }
        return (url, manifest)
    }

    /// Returns the package file, or the unpacked project directory, expected by
    /// the native Scene renderer.
    public static func packageURL(
        in source: URL,
        fileManager: FileManager = .default
    ) -> URL? {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: source.path, isDirectory: &isDirectory) else { return nil }
        if !isDirectory.boolValue {
            guard source.pathExtension.lowercased() == "pkg",
                  (try? WallpaperEngineScenePackage(url: source, fileManager: fileManager)) != nil else { return nil }
            return source
        }

        let manifest = try? WorkshopProjectManifest.parse(at: source.appendingPathComponent("project.json"))
        return packageURL(in: source, manifest: manifest, fileManager: fileManager)
    }

    private static func packageURL(
        in source: URL, manifest: WorkshopProjectManifest?, fileManager: FileManager
    ) -> URL? {
        if let manifest, manifest.kind != .scene, manifest.kind != .unknown {
            // project.json.file names an HTML or video entry for other item
            // kinds; it must never be interpreted as a Scene JSON file.
            return nil
        }
        let sceneManifest = manifest?.kind == .scene ? manifest : nil
        var candidates: [String] = []
        if let declared = sceneManifest?.file.flatMap(WallpaperEngineScenePackage.normalizedRelativePath),
           URL(fileURLWithPath: declared).pathExtension.lowercased() == "pkg" {
            candidates.append(declared)
        }
        candidates.append("scene.pkg")
        if let children = try? fileManager.contentsOfDirectory(atPath: source.path) {
            candidates.append(contentsOf: children.filter { $0.lowercased().hasSuffix(".pkg") }.sorted())
        }
        for candidate in candidates {
            guard let relative = WallpaperEngineScenePackage.normalizedRelativePath(candidate) else { continue }
            let url = source.appendingPathComponent(relative)
            if (try? WallpaperEngineScenePackage(url: url, fileManager: fileManager)) != nil {
                return url
            }
        }
        return sceneJSONData(in: source, manifest: sceneManifest, fileManager: fileManager) == nil ? nil : source
    }

    private static func sceneJSONData(
        in directory: URL,
        manifest: WorkshopProjectManifest?,
        fileManager: FileManager
    ) -> Data? {
        let sceneManifest = manifest?.kind == .scene ? manifest : nil
        let scenePath = sceneManifest?.file.flatMap(WallpaperEngineScenePackage.normalizedRelativePath) ?? "scene.json"
        let sceneURL = directory.appendingPathComponent(scenePath)
        if fileManager.isReadableFile(atPath: sceneURL.path),
           let data = try? Data(contentsOf: sceneURL, options: [.mappedIfSafe]) {
            return data
        }

        let packageNames = [scenePath, "scene.json"]
        let packagePaths = [directory.appendingPathComponent("scene.pkg").path]
            + ((try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? [])
                .filter { $0.lowercased().hasSuffix(".pkg") }
                .sorted()
                .map { directory.appendingPathComponent($0).path }
        for path in packagePaths {
            guard let package = try? WallpaperEngineScenePackage(
                url: URL(fileURLWithPath: path),
                fileManager: fileManager
            ) else { continue }
            for name in packageNames {
                if let data = package.data(for: name) { return data }
            }
        }
        return nil
    }
}
