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
    private struct PendingRequest {
        let token: UUID
        let generation: Int
        let task: Task<Data, Error>
    }
    private var inFlight: [String: PendingRequest] = [:]
    private var cacheGeneration = 0
    private var cacheIndexLoaded = false
    private var indexedDirectoryDate: Date?
    private var entriesByName: [String: CacheEntry] = [:]
    private var indexedBytes: Int64 = 0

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
        loadCacheIndexIfNeeded()
        let key = Self.cacheKey(for: remoteURL)
        let fileURL = directory.appendingPathComponent(key, isDirectory: false)
        if maximumBytes > 0, let data = try? Data(contentsOf: fileURL), !data.isEmpty {
            if WorkshopPreviewImageDecoder.isDecodableImageData(data) {
                touchAndIndex(fileURL)
                return data
            }
        }
        if entriesByName[key] != nil {
            removeIndexedFileIfPossible(fileURL)
        }

        if let pending = inFlight[key] {
            return try await pending.task.value
        }

        let session = self.session
        let task = Task.detached(priority: .utility) {
            try await fetchPreviewImageData(from: remoteURL, using: session)
        }
        let pending = PendingRequest(token: UUID(), generation: cacheGeneration, task: task)
        inFlight[key] = pending

        do {
            let data = try await task.value
            if inFlight[key]?.token == pending.token { inFlight[key] = nil }
            guard pending.generation == cacheGeneration else { return data }
            if maximumBytes > 0 {
                loadCacheIndexIfNeeded()
                try data.write(to: fileURL, options: .atomic)
                indexedDirectoryDate = directoryDate
                updateIndex(for: fileURL)
                evictIfNeeded()
                NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
            }
            return data
        } catch {
            if inFlight[key]?.token == pending.token { inFlight[key] = nil }
            throw error
        }
    }

    public func setMaximumBytes(_ value: Int64) {
        loadCacheIndexIfNeeded()
        maximumBytes = max(0, value)
        evictIfNeeded()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }

    public func snapshot() -> Snapshot {
        loadCacheIndexIfNeeded()
        return Snapshot(usedBytes: indexedBytes, itemCount: entriesByName.count, maximumBytes: maximumBytes)
    }

    public func clear() throws {
        cacheGeneration &+= 1
        for pending in inFlight.values { pending.task.cancel() }
        inFlight.removeAll()
        defer {
            // A partial delete still changes the byte count.
            cacheIndexLoaded = false
            loadCacheIndexIfNeeded()
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
        guard fileManager.fileExists(atPath: directory.path) else { return }
        for url in try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            try fileManager.removeItem(at: url)
        }
    }

    private func evictIfNeeded() {
        guard indexedBytes > maximumBytes else { return }
        let oldestFirst = entriesByName.values.sorted { $0.modifiedAt < $1.modifiedAt }
        for entry in oldestFirst where indexedBytes > maximumBytes {
            removeIndexedFileIfPossible(entry.url)
        }
    }

    private var directoryDate: Date? {
        (try? fileManager.attributesOfItem(atPath: directory.path))?[.modificationDate] as? Date
    }

    private func loadCacheIndexIfNeeded() {
        let date = directoryDate
        guard !cacheIndexLoaded || indexedDirectoryDate != date else { return }
        let urls: [URL]
        do {
            urls = try fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
            )
        } catch CocoaError.fileReadNoSuchFile {
            urls = []
        } catch {
            cacheIndexLoaded = false
            return
        }
        var entries: [String: CacheEntry] = [:]
        var bytes: Int64 = 0
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  values.isRegularFile == true, let size = values.fileSize else { continue }
            entries[url.lastPathComponent] = CacheEntry(url: url, size: Int64(size), modifiedAt: values.contentModificationDate ?? .distantPast)
            bytes += Int64(size)
        }
        entriesByName = entries
        indexedBytes = bytes
        indexedDirectoryDate = date
        cacheIndexLoaded = true
    }

    private func touchAndIndex(_ url: URL) {
        do {
            try fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        } catch {
            NSLog("WallpaperMac: could not update Workshop preview usage time %@: %@", url.path, error.localizedDescription)
        }
        updateIndex(for: url)
    }

    private func updateIndex(for url: URL) {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else { return }
        let name = url.lastPathComponent
        if let previous = entriesByName[name] { indexedBytes -= previous.size }
        let entry = CacheEntry(
            url: url,
            size: size.int64Value,
            modifiedAt: attributes[.modificationDate] as? Date ?? .distantPast
        )
        entriesByName[name] = entry
        indexedBytes += entry.size
        cacheIndexLoaded = true
    }

    private func removeIndexedFileIfPossible(_ url: URL) {
        do {
            try fileManager.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
            // An external cleanup already removed this entry.
        } catch {
            NSLog("WallpaperMac: could not remove Workshop preview %@: %@", url.lastPathComponent, error.localizedDescription)
            return
        }
        indexedDirectoryDate = directoryDate
        if let removed = entriesByName.removeValue(forKey: url.lastPathComponent) {
            indexedBytes = max(0, indexedBytes - removed.size)
        }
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
