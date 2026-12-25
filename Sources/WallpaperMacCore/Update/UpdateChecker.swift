import Foundation

/// Checks GitHub Releases for a version newer than the running application.
///
/// Parsing is a pure function of the API payload so release-shape handling can
/// be tested without network access. The network path stays thin and only maps
/// transport failures onto `UpdateCheckError`.
public struct UpdateChecker: Sendable {
    public static let defaultRepository = "MrLLLLLLLLLL/WallpaperMac"

    private let apiURL: URL
    private let session: URLSession
    private let currentVersion: String

    public init(
        currentVersion: String,
        repository: String = UpdateChecker.defaultRepository,
        session: URLSession = .shared
    ) {
        self.init(
            currentVersion: currentVersion,
            apiURL: URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!,
            session: session
        )
    }

    public init(currentVersion: String, apiURL: URL, session: URLSession = .shared) {
        self.currentVersion = currentVersion
        self.apiURL = apiURL
        self.session = session
    }

    // MARK: - Pure parsing

    public static func parseLatestRelease(
        data: Data,
        currentVersion: String
    ) throws -> UpdateCheckResult {
        guard let current = SemVer(string: currentVersion) else {
            throw UpdateCheckError.invalidCurrentVersion(currentVersion)
        }

        let release: GitHubRelease
        do {
            release = try JSONDecoder().decode(GitHubRelease.self, from: data)
        } catch {
            throw UpdateCheckError.invalidResponse
        }

        guard let tag = release.tagName, !tag.isEmpty else {
            throw UpdateCheckError.invalidResponse
        }
        guard let remote = SemVer(string: tag) else {
            throw UpdateCheckError.invalidReleaseVersion(tag)
        }

        guard remote > current else {
            return .upToDate(currentVersion: current.description)
        }

        let assets = release.assets ?? []
        guard let zip = assets.first(where: { Self.isZipAssetName($0.name) && Self.assetName($0.name, matchesVersion: remote.description) }),
              let zipName = zip.name else {
            throw UpdateCheckError.missingAsset("WallpaperMac-v\(remote)-macOS.zip")
        }
        guard let zipURL = Self.validatedGitHubHTTPSURL(
            zip.browserDownloadUrl,
            expectedFilename: zipName
        ) else {
            throw UpdateCheckError.invalidAssetURL(zipName)
        }

        // checksums/sig must belong to the same release version as the zip.
        let checksumsAsset = assets.first(where: {
            Self.isChecksumsAssetName($0.name) && Self.assetName($0.name, matchesVersion: remote.description)
        })
        let checksumsURL: URL?
        if let checksumsAsset {
            let name = checksumsAsset.name ?? "SHA256SUMS"
            guard let url = Self.validatedGitHubHTTPSURL(
                checksumsAsset.browserDownloadUrl,
                expectedFilename: name
            ) else {
                throw UpdateCheckError.invalidAssetURL(name)
            }
            checksumsURL = url
        } else {
            checksumsURL = nil
        }
        let signatureAsset = assets.first(where: {
            Self.isSignatureAssetName($0.name) && Self.assetName($0.name, matchesVersion: remote.description)
        })
        let signatureURL: URL?
        if let signatureAsset {
            let name = signatureAsset.name ?? "WallpaperMac-v\(remote)-macOS.zip.sig"
            guard let url = Self.validatedGitHubHTTPSURL(
                signatureAsset.browserDownloadUrl,
                expectedFilename: name
            ) else {
                throw UpdateCheckError.invalidAssetURL(name)
            }
            signatureURL = url
        } else {
            signatureURL = nil
        }

        let notes = release.body?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let releasePageURL = Self.validatedGitHubHTTPSURL(release.htmlUrl)
            ?? URL(string: "https://github.com/\(defaultRepository)/releases/tag/\(tag)")!
        let publishedAt = (release.publishedAt).flatMap(Self.parsePublishedAt)

        return .updateAvailable(
            AvailableUpdate(
                version: remote.description,
                releaseNotes: notes,
                releasePageURL: releasePageURL,
                zipURL: zipURL,
                downloadSizeBytes: zip.size,
                checksumsURL: checksumsURL,
                signatureURL: signatureURL,
                publishedAt: publishedAt
            )
        )
    }

    // MARK: - Network

    /// An ETag can only be reused with the exact release endpoint and the
    /// running version that produced the parsed result. Keep both in memory.
    public struct Response: Sendable {
        public let result: UpdateCheckResult
        public let notBefore: Date?
        fileprivate let apiURL: URL
        fileprivate let currentVersion: String
        fileprivate let etag: String?
    }

    public func check() async throws -> UpdateCheckResult {
        try await fetch(previous: nil).result
    }

    public func fetch(previous: Response?, now: @Sendable () async -> Date = { Date() }) async throws -> Response {
        let cached = previous.flatMap {
            $0.apiURL == apiURL && $0.currentVersion == currentVersion && $0.etag != nil ? $0 : nil
        }
        var request = URLRequest(url: apiURL)
        request.timeoutInterval = 30
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(cached?.etag, forHTTPHeaderField: "If-None-Match")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue(
            "WallpaperMac/\(currentVersion)",
            forHTTPHeaderField: "User-Agent"
        )

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw UpdateCheckError.network(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw UpdateCheckError.invalidResponse
        }

        let notBefore = Self.retryDate(response: http, now: await now())
        let result: UpdateCheckResult
        var etag = http.value(forHTTPHeaderField: "ETag")
        switch http.statusCode {
        case 200..<300:
            result = try Self.parseLatestRelease(data: data, currentVersion: currentVersion)
        case 304:
            guard let cached else { throw UpdateCheckError.invalidResponse }
            result = cached.result
            etag = etag ?? cached.etag
        case 404:
            throw UpdateCheckError.notFound
        case 403, 429:
            if let notBefore { throw UpdateCheckError.retryAfter(notBefore) }
            throw UpdateCheckError.rateLimited
        default:
            if let notBefore { throw UpdateCheckError.retryAfter(notBefore) }
            throw UpdateCheckError.network("HTTP \(http.statusCode)")
        }
        return Response(result: result, notBefore: notBefore, apiURL: apiURL,
                        currentVersion: currentVersion, etag: etag)
    }

    public static func retryDate(response: HTTPURLResponse, now: Date) -> Date? {
        var deadlines = [Date]()
        if let retry = response.value(forHTTPHeaderField: "Retry-After") {
            if let seconds = Int(retry), seconds > 0 {
                deadlines.append(now.addingTimeInterval(TimeInterval(seconds)))
            } else {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(secondsFromGMT: 0)
                formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
                if let date = formatter.date(from: retry) { deadlines.append(date) }
            }
        }
        // GitHub also sends the reset timestamp when plenty of quota remains.
        let remaining = response.value(forHTTPHeaderField: "X-RateLimit-Remaining")
        let limited = response.statusCode == 403 || response.statusCode == 429
        if remaining == "0" || (limited && remaining == nil && deadlines.isEmpty),
           let reset = response.value(forHTTPHeaderField: "X-RateLimit-Reset").flatMap(Int.init) {
            deadlines.append(Date(timeIntervalSince1970: TimeInterval(reset)))
        }
        return deadlines.filter { $0 > now }.max()
    }

    // MARK: - Helpers

    public static func isZipAssetName(_ name: String?) -> Bool {
        matchesAssetName(name, pattern: #"^WallpaperMac-v\d+\.\d+\.\d+-macOS\.zip$"#)
    }

    public static func isChecksumsAssetName(_ name: String?) -> Bool {
        matchesAssetName(name, pattern: #"^WallpaperMac-v\d+\.\d+\.\d+-SHA256SUMS\.txt$"#)
    }

    public static func isSignatureAssetName(_ name: String?) -> Bool {
        matchesAssetName(name, pattern: #"^WallpaperMac-v\d+\.\d+\.\d+-macOS\.zip\.sig$"#)
    }

    /// True when the asset version matches the release tag (e.g. v0.2.6).
    public static func assetName(_ name: String?, matchesVersion version: String) -> Bool {
        guard let name else { return false }
        return name.contains("-v" + version + "-")
    }

    static func matchesAssetName(_ name: String?, pattern: String) -> Bool {
        guard let name else { return false }
        return name.range(of: pattern, options: .regularExpression) != nil
    }

    private static func validatedGitHubHTTPSURL(
        _ rawValue: String?,
        expectedFilename: String? = nil
    ) -> URL? {
        guard let rawValue,
              let components = URLComponents(string: rawValue),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == "github.com",
              components.user == nil,
              components.password == nil,
              components.port == nil || components.port == 443,
              components.query == nil,
              components.fragment == nil,
              let url = components.url,
              url.path.hasPrefix("/"),
              expectedFilename == nil || url.lastPathComponent == expectedFilename else {
            return nil
        }
        return url
    }

    private static func parsePublishedAt(_ raw: String) -> Date? {
        ISO8601DateFormatter().date(from: raw)
    }
}

// MARK: - GitHub payload

private struct GitHubRelease: Decodable {
    let tagName: String?
    let body: String?
    let htmlUrl: String?
    let publishedAt: String?
    let assets: [GitHubAsset]?

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case body
        case htmlUrl = "html_url"
        case publishedAt = "published_at"
        case assets
    }
}

private struct GitHubAsset: Decodable {
    let name: String?
    let browserDownloadUrl: String?
    let size: Int64?

    enum CodingKeys: String, CodingKey {
        case name
        case browserDownloadUrl = "browser_download_url"
        case size
    }
}
