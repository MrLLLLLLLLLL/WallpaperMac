import AppKit
import Foundation
import ImageIO

/// Decoded-image cache keyed by path, file version, and requested pixel size.
public final class ThumbnailCache: @unchecked Sendable {
    public static let shared = ThumbnailCache()

    private final class Entry {
        let full: NSImage?
        let preview: CGImage?

        init(full: NSImage? = nil, preview: CGImage? = nil) {
            self.full = full
            self.preview = preview
        }
    }

    private struct InFlight {
        let task: Task<CGImage?, Never>
        var subscribers: Set<UUID>
    }

    private let cache = NSCache<NSString, Entry>()
    private let lock = NSLock()
    private var inFlight: [String: InFlight] = [:]

    public init(countLimit: Int = 256) {
        cache.countLimit = countLimit
        cache.totalCostLimit = 128 * 1024 * 1024
    }

    public func image(at url: URL) -> NSImage? {
        let key = Self.cacheKey(for: url) as NSString
        if let hit = cache.object(forKey: key)?.full { return hit }
        guard let image = NSImage(contentsOf: url) else { return nil }
        cache.setObject(Entry(full: image), forKey: key, cost: Self.memoryCost(of: image))
        return image
    }

    /// Coalesce only identical versions and sizes. SwiftUI may cancel a row
    /// while a second row is still waiting for the same immutable bitmap.
    public func image(at url: URL, targetPixelSize: CGSize) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let pixels = max(1, Int(ceil(max(targetPixelSize.width, targetPixelSize.height))))
        let key = Self.cacheKey(for: url, maxPixelSize: pixels)
        if let hit = cache.object(forKey: key as NSString)?.preview { return Task.isCancelled ? nil : hit }
        let subscriber = UUID()
        let task: Task<CGImage?, Never> = lock.withLock {
            if let hit = cache.object(forKey: key as NSString)?.preview { return Task { hit } }
            if let existing = inFlight[key] {
                inFlight[key]?.subscribers.insert(subscriber)
                return existing.task
            }
            let task = Task.detached(priority: .utility) { () -> CGImage? in
                guard !Task.isCancelled else { return nil }
                return Self.decodePreview(at: url, maxPixelSize: pixels)
            }
            inFlight[key] = InFlight(task: task, subscribers: [subscriber])
            return task
        }
        return await withTaskCancellationHandler {
            let image = await task.value
            release(key: key, subscriber: subscriber, image: image)
            return Task.isCancelled || task.isCancelled ? nil : image
        } onCancel: {
            self.release(key: key, subscriber: subscriber, image: nil)
        }
    }

    private func release(key: String, subscriber: UUID, image: CGImage?) {
        let task = lock.withLock { () -> Task<CGImage?, Never>? in
            guard inFlight[key]?.subscribers.remove(subscriber) != nil else { return nil }
            if let image {
                cache.setObject(Entry(preview: image), forKey: key as NSString, cost: image.bytesPerRow * image.height)
            }
            guard inFlight[key]?.subscribers.isEmpty == true else { return nil }
            return inFlight.removeValue(forKey: key)?.task
        }
        if image == nil { task?.cancel() }
    }

    public func removeAll() {
        let pending = lock.withLock {
            cache.removeAllObjects()
            let tasks = inFlight.values.map(\.task)
            inFlight.removeAll()
            return tasks
        }
        pending.forEach { $0.cancel() }
    }

    static func cacheKey(for url: URL, maxPixelSize: Int = 0) -> String {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let mtime = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = attributes?[.size] as? NSNumber ?? 0
        let file = attributes?[.systemFileNumber] as? NSNumber ?? 0
        return "\(url.standardizedFileURL.path)|\(file)|\(mtime)|\(size)|\(maxPixelSize)"
    }

    private static func decodePreview(at url: URL, maxPixelSize: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
            return image
        }
        guard !Task.isCancelled else { return nil }
        return NSImage(contentsOf: url)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    private static func memoryCost(of image: NSImage) -> Int {
        guard let representation = image.representations.compactMap({ $0 as? NSBitmapImageRep }).first else {
            return 0
        }
        return max(0, representation.bytesPerRow * representation.pixelsHigh)
    }
}

public enum ImageDimensions {
    /// Reads width/height via ImageIO without decoding pixel data.
    public static func pixelSize(at url: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return nil
        }
        guard let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else {
            return nil
        }
        return (width, height)
    }

}
