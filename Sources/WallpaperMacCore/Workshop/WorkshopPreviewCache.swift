import CryptoKit
import Foundation

/// Persistent disk cache for Steam Workshop preview images.
public actor WorkshopPreviewCache {
    public struct Snapshot: Equatable, Sendable {
        public let usedBytes: Int64
        public let itemCount: Int
        public let maximumBytes: Int64

        public init(usedBytes: Int64, itemCount: Int, maximumBytes: Int64) {
            self.usedBytes = max(0, usedBytes)
            self.itemCount = max(0, itemCount)
            self.maximumBytes = max(0, maximumBytes)
        }
    }

    public enum CacheError: Error, LocalizedError {
        case invalidURL
        case httpStatus(Int)
        case emptyResponse
        case invalidImage
        case responseTooLarge

        public var errorDescription: String? {
            switch self {
            case .invalidURL:
                return "预览图片地址无效。"
            case .httpStatus(let status):
                return "预览图片服务器返回 HTTP \(status)。"
            case .emptyResponse:
                return "预览图片没有内容。"
            case .invalidImage:
                return "服务器返回的预览内容不是有效图片。"
            case .responseTooLarge:
                return "预览图片超过允许的大小。"
            }
        }
    }

    public static let defaultLimitMegabytes = 256
    public static let limitMegabytesDefaultsKey = "WallpaperMac.workshopPreviewCacheLimitMB"
    public static let didChangeNotification = Notification.Name("WallpaperMac.workshopPreviewCacheDidChange")
    public static let shared: WorkshopPreviewCache = {
        let savedLimit = UserDefaults.standard.object(forKey: limitMegabytesDefaultsKey) as? Int
        let limit = savedLimit ?? defaultLimitMegabytes
        return WorkshopPreviewCache(maximumBytes: Int64(max(0, limit)) * 1_048_576)
    }()

    private let directory: URL
    private let session: URLSession
    private let fileManager: FileManager
    private var maximumBytes: Int64
    private var inFlight: [String: Task<Data, Error>] = [:]

    public init(
        directory: URL? = nil,
        maximumBytes: Int64 = Int64(defaultLimitMegabytes) * 1_048_576,
        session: URLSession = .shared,
        fileManager: FileManager = .default
    ) {
        self.directory = directory ?? Self.defaultDirectory(fileManager: fileManager)
        self.maximumBytes = max(0, maximumBytes)
        self.session = session
        self.fileManager = fileManager
    }

    public func imageData(for remoteURL: URL) async throws -> Data {
        guard let scheme = remoteURL.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            throw CacheError.invalidURL
        }

        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let key = Self.cacheKey(for: remoteURL)
        let fileURL = directory.appendingPathComponent(key, isDirectory: false)
        if let data = try? Data(contentsOf: fileURL), !data.isEmpty {
            if WorkshopPreviewImageDecoder.isDecodableImageData(data) {
                touch(fileURL)
                return data
            }
        }
        try? fileManager.removeItem(at: fileURL)

        if let pending = inFlight[key] {
            return try await pending.value
        }

        let session = self.session
        let task = Task.detached(priority: .utility) {
            try await fetchPreviewImageData(from: remoteURL, using: session)
        }
        inFlight[key] = task

        do {
            let data = try await task.value
            inFlight[key] = nil
            if maximumBytes > 0 {
                try data.write(to: fileURL, options: .atomic)
                evictIfNeeded()
                NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
            }
            return data
        } catch {
            inFlight[key] = nil
            throw error
        }
    }

    public func setMaximumBytes(_ value: Int64) {
        maximumBytes = max(0, value)
        evictIfNeeded()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }

    public func snapshot() -> Snapshot {
        let entries = cacheEntries()
        return Snapshot(
            usedBytes: entries.reduce(Int64.zero) { $0 + $1.size },
            itemCount: entries.count,
            maximumBytes: maximumBytes
        )
    }

    public func clear() throws {
        for task in inFlight.values { task.cancel() }
        inFlight.removeAll()
        if fileManager.fileExists(atPath: directory.path) {
            for url in try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                try fileManager.removeItem(at: url)
            }
        }
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }

    private func evictIfNeeded() {
        var entries = cacheEntries().sorted { $0.modifiedAt < $1.modifiedAt }
        var usedBytes = entries.reduce(Int64.zero) { $0 + $1.size }
        while usedBytes > maximumBytes, let oldest = entries.first {
            try? fileManager.removeItem(at: oldest.url)
            usedBytes -= oldest.size
            entries.removeFirst()
        }
    }

    private func cacheEntries() -> [CacheEntry] {
        guard let urls = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey]
        ) else { return [] }

        return urls.compactMap { url in
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let attributes = try? fileManager.attributesOfItem(atPath: url.path),
                  let size = attributes[.size] as? NSNumber else { return nil }
            return CacheEntry(
                url: url,
                size: size.int64Value,
                modifiedAt: attributes[.modificationDate] as? Date ?? .distantPast
            )
        }
    }

    private func touch(_ url: URL) {
        try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    private static func cacheKey(for url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func defaultDirectory(fileManager: FileManager) -> URL {
        let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return caches
            .appendingPathComponent("WallpaperMac", isDirectory: true)
            .appendingPathComponent("WorkshopPreviewCache", isDirectory: true)
    }

    private struct CacheEntry {
        let url: URL
        let size: Int64
        let modifiedAt: Date
    }
}

private let maximumPreviewResponseBytes = 32 * 1_048_576

private func fetchPreviewImageData(from url: URL, using session: URLSession) async throws -> Data {
    var lastError: Error = WorkshopPreviewCache.CacheError.emptyResponse
    for attempt in 1...3 {
        try Task.checkCancellation()
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 25
            request.setValue("WallpaperMac/0.2 (Workshop preview cache)", forHTTPHeaderField: "User-Agent")
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw WorkshopPreviewCache.CacheError.httpStatus((response as? HTTPURLResponse)?.statusCode ?? 0)
            }
            if response.expectedContentLength > Int64(maximumPreviewResponseBytes) {
                throw WorkshopPreviewCache.CacheError.responseTooLarge
            }

            var data = Data()
            if response.expectedContentLength > 0 {
                data.reserveCapacity(min(Int(response.expectedContentLength), maximumPreviewResponseBytes))
            }
            for try await byte in bytes {
                try Task.checkCancellation()
                guard data.count < maximumPreviewResponseBytes else {
                    throw WorkshopPreviewCache.CacheError.responseTooLarge
                }
                data.append(byte)
            }
            guard !data.isEmpty else { throw WorkshopPreviewCache.CacheError.emptyResponse }
            guard WorkshopPreviewImageDecoder.isDecodableImageData(data) else {
                throw WorkshopPreviewCache.CacheError.invalidImage
            }
            return data
        } catch {
            lastError = error
            guard attempt < 3, shouldRetryPreviewRequest(after: error) else { throw error }
            try await Task.sleep(for: .milliseconds(Int64(attempt) * 400))
        }
    }
    throw lastError
}

private func shouldRetryPreviewRequest(after error: Error) -> Bool {
    if error is CancellationError { return false }
    if let urlError = error as? URLError { return urlError.code != .cancelled }
    guard let cacheError = error as? WorkshopPreviewCache.CacheError else { return false }
    switch cacheError {
    case .httpStatus(let status):
        return status == 408 || status == 429 || (500...599).contains(status)
    case .emptyResponse, .invalidImage:
        return true
    case .invalidURL, .responseTooLarge:
        return false
    }
}
