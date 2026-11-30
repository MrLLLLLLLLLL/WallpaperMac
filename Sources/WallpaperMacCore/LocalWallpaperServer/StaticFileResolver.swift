import Foundation

/// The single point of entry for turning an incoming URL path into a file
/// on disk. Every security decision about paths lives here (plan §3.5 layer
/// 4): percent-decode once, reject traversal/drive/absolute/backslash, then
/// re-check after symlink resolution that the result is still inside the
/// mount root.
///
/// The path handed in is the RAW (still percent-encoded) remainder after the
/// `/w/{id}/` prefix; decoding happens exactly once here so `%252e%252e`
/// cannot be laundered into `..` by a second decode upstream or downstream.
public enum StaticFileResolver {
    public enum Resolution: Equatable, Sendable {
        /// Serve this file (already validated to live inside the root).
        case file(URL)
        /// Missing file, missing index.html for a directory, or unknown mount
        /// content → 404. Never lists directories.
        case notFound
        /// Traversal / symlink escape / absolute path → 403.
        case forbidden
        /// Undecodable percent sequence or NUL → 400.
        case badRequest
    }

    public static func resolve(
        rawPath: String,
        mountRoot: URL,
        allowedRelativePaths: Set<String>? = nil
    ) -> Resolution {
        // 1. Percent-decode exactly once. `removingPercentEncoding` returns
        //    nil for malformed sequences (e.g. "%zz" or truncated "%2").
        guard let decoded = rawPath.removingPercentEncoding else {
            return .badRequest
        }
        guard !decoded.contains("\0") else { return .badRequest }

        // 2. Structural rejections before any filesystem call.
        guard !decoded.hasPrefix("/") else { return .forbidden } // absolute
        guard !decoded.contains("\\") else { return .forbidden } // Windows sep
        // Drive letter ("C:..." or "c:/...") — reject before split.
        if decoded.count >= 2, decoded[decoded.index(decoded.startIndex, offsetBy: 1)] == ":" {
            let first = decoded.first!
            if first.isLetter { return .forbidden }
        }

        // 3. Segment walk: drop "" (duplicate slash) and "." ; reject ".."
        //    outright rather than normalizing then re-checking — there is no
        //    state where a traversal segment ever reaches the filesystem.
        var segments: [Substring] = []
        for segment in decoded.split(separator: "/", omittingEmptySubsequences: false) {
            if segment.isEmpty || segment == "." { continue }
            if segment == ".." { return .forbidden }
            segments.append(segment)
        }
        let relative = segments.joined(separator: "/")
        if let allowedRelativePaths, !allowedRelativePaths.contains(relative) {
            return .notFound
        }

        // 4. Build the candidate and verify, after symlink resolution, that
        //    it still lives under the (also resolved) mount root.
        let candidate = mountRoot.appendingPathComponent(relative)
        guard let validated = validatedURL(candidate, mountRoot: mountRoot) else {
            // Path never existed or escaped; distinguish "exists but escaped"
            // (forbidden) from "never existed" (not found).
            if escapedRoot(candidate, mountRoot: mountRoot) {
                return .forbidden
            }
            return .notFound
        }

        // 5. Directory requests try index.html and never list contents.
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: validated.path, isDirectory: &isDir) else {
            return .notFound
        }
        if isDir.boolValue {
            let index = validated.appendingPathComponent("index.html")
            guard let indexValidated = validatedURL(index, mountRoot: mountRoot),
                  FileManager.default.fileExists(atPath: indexValidated.path, isDirectory: &isDir),
                  !isDir.boolValue else {
                return .notFound
            }
            return .file(indexValidated)
        }
        return .file(validated)
    }

    /// Relative path of `entry` under `root` for URL building, or nil when
    /// `entry` is not contained in `root` (after symlink resolution). Used at
    /// mount-registration time so a wallpaper entry can never point outside
    /// the directory the mount will serve.
    public static func relativePath(of entry: URL, within root: URL) -> String? {
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        let entryPath = entry.resolvingSymlinksInPath().standardizedFileURL.path
        guard entryPath != rootPath else { return "" }
        guard entryPath.hasPrefix(rootPath + "/") else { return nil }
        return String(entryPath.dropFirst(rootPath.count + 1))
    }

    // MARK: - Internals

    /// Returns the candidate if it exists AND resolves inside the root;
    /// nil otherwise (missing or escaped).
    private static func validatedURL(_ candidate: URL, mountRoot: URL) -> URL? {
        let resolvedRoot = mountRoot.resolvingSymlinksInPath().standardizedFileURL.path
        let resolvedCandidate = candidate.resolvingSymlinksInPath().standardizedFileURL.path
        guard resolvedCandidate == resolvedRoot
            || resolvedCandidate.hasPrefix(resolvedRoot + "/") else {
            return nil
        }
        guard FileManager.default.fileExists(atPath: candidate.path) else { return nil }
        return candidate
    }

    /// True when the candidate's resolved location is outside the root —
    /// i.e. a symlink escape rather than a plain miss.
    private static func escapedRoot(_ candidate: URL, mountRoot: URL) -> Bool {
        let resolvedRoot = mountRoot.resolvingSymlinksInPath().standardizedFileURL.path
        let resolvedCandidate = candidate.resolvingSymlinksInPath().standardizedFileURL.path
        guard resolvedCandidate != resolvedRoot else { return false }
        return !resolvedCandidate.hasPrefix(resolvedRoot + "/")
    }
}
