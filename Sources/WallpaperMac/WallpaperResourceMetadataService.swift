import AVFoundation
import AppKit
import CoreGraphics
import ImageIO
import WallpaperMacCore

struct WallpaperResourceMetadataService {
    // Nonisolated async work inherits cancellation without running file probes on MainActor.
    static func batches(items: [WallpaperItem], visible: [WallpaperItem]) async -> [[WallpaperItem]] {
        let visibleIDs = Set(visible.map(\.id))
        var batches = [visible]
        var pending: [WallpaperItem] = []
        for item in items where !visibleIDs.contains(item.id) {
            if Task.isCancelled { return [] }
            pending.append(item)
            if pending.count == 250 {
                batches.append(pending)
                pending = []
            }
        }
        if !pending.isEmpty { batches.append(pending) }
        return batches
    }

    static func patches(for items: [WallpaperItem], libraryURL: URL) async -> [UUID: WallpaperStore.MetadataPatch] {
        var result: [UUID: WallpaperStore.MetadataPatch] = [:]
        for item in items {
            guard !Task.isCancelled else { return [:] }
            guard needsEnrichment(item), let updated = await enrich(item: item, libraryURL: libraryURL),
                  updated.metadata != item.metadata || updated.thumbnailURL != item.thumbnailURL else { continue }
            result[item.id] = .init(metadata: updated.metadata, thumbnailURL: updated.thumbnailURL,
                                    sourceURL: item.sourceURL, entryURL: item.entryURL)
        }
        return result
    }

    private static func needsEnrichment(_ item: WallpaperItem) -> Bool {
        guard item.availability == .available else { return false }
        if item.type == .web {
            return item.thumbnailURL == nil
                || !FileManager.default.fileExists(atPath: item.thumbnailURL!.path)
        }
        guard let metadata = item.metadata else { return true }
        guard metadata.fileSizeBytes != nil, metadata.fileExtension != nil else { return true }
        switch item.type {
        case .image:
            return metadata.pixelWidth == nil || metadata.pixelHeight == nil
        case .video:
            return metadata.pixelWidth == nil
                || metadata.pixelHeight == nil
                || metadata.durationSeconds == nil
                || item.thumbnailURL == nil
                || !FileManager.default.fileExists(atPath: item.thumbnailURL!.path)
        case .scene:
            return metadata.fileSizeBytes == nil || metadata.fileExtension == nil
        case .web:
            return false
        }
    }

    static func enrich(item: WallpaperItem, libraryURL: URL) async -> WallpaperItem? {
        guard item.availability == .available, item.sourceURL.isFileURL else { return nil }
        let fileURL: URL
        switch item.type {
        case .web:
            fileURL = item.entryURL ?? item.sourceURL
        case .video:
            // Use the app-managed compatible copy when the original uses a
            // HEVC `hev1` sample entry that AVFoundation cannot decode here.
            fileURL = item.playbackURL ?? item.sourceURL
        case .image:
            fileURL = item.sourceURL
        case .scene:
            guard let project = WallpaperEngineSceneCompatibility.resolvedProject(at: item.sourceURL) else { return nil }
            fileURL = project.url
        }
        guard FileManager.default.isReadableFile(atPath: fileURL.path) else { return nil }

        var updated = item
        var metadata = item.metadata ?? WallpaperMetadata()
        metadata.fileSizeBytes = fileSize(at: item.type == .scene ? fileURL : item.sourceURL)
        metadata.fileExtension = item.type == .scene
            ? "scene"
            : (fileURL.pathExtension.isEmpty ? nil : fileURL.pathExtension.lowercased())

        switch item.type {
        case .image:
            guard let imageInfo = imageInfo(at: fileURL) else { return nil }
            metadata.pixelWidth = imageInfo.width
            metadata.pixelHeight = imageInfo.height
        case .video:
            guard let videoInfo = await videoInfo(at: fileURL), !Task.isCancelled else { return nil }
            metadata.pixelWidth = videoInfo.width
            metadata.pixelHeight = videoInfo.height
            metadata.durationSeconds = videoInfo.duration
            if item.thumbnailURL == nil || !FileManager.default.fileExists(atPath: item.thumbnailURL!.path) {
                if let thumbnailURL = await makeVideoThumbnail(assetURL: fileURL, itemID: item.id, libraryURL: libraryURL) {
                    updated.thumbnailURL = thumbnailURL
                }
            }
        case .web:
            guard let previewURL = WorkshopImportPlanner.previewImageURL(
                in: item.sourceURL,
                fileManager: .default
            ) else {
                return nil
            }
            if item.thumbnailURL == nil || !FileManager.default.fileExists(atPath: item.thumbnailURL!.path) {
                if let thumbnailURL = copyWebPreview(
                    from: previewURL,
                    itemID: item.id,
                    libraryURL: libraryURL
                ) {
                    updated.thumbnailURL = thumbnailURL
                }
            }
        case .scene:
            break
        }

        updated.metadata = metadata
        return updated
    }

    private static func fileSize(at url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]), let size = values.fileSize else { return nil }
        return Int64(size)
    }

    private static func imageInfo(at url: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber else { return nil }
        return (width.intValue, height.intValue)
    }

    private static func videoInfo(at url: URL) async -> (width: Int, height: Int, duration: Double)? {
        let asset = AVURLAsset(url: url)
        do {
            let duration = try await asset.load(.duration).seconds
            let tracks = try await asset.loadTracks(withMediaType: .video)
            guard let track = tracks.first else { return nil }
            let size = try await track.load(.naturalSize)
            let transform = try await track.load(.preferredTransform)
            let transformed = CGRect(origin: .zero, size: size).applying(transform)
            return (max(1, Int(abs(transformed.width).rounded())), max(1, Int(abs(transformed.height).rounded())), max(0, duration))
        } catch {
            return nil
        }
    }

    private static func makeVideoThumbnail(assetURL: URL, itemID: UUID, libraryURL: URL) async -> URL? {
        let thumbnailDirectory = libraryURL.appendingPathComponent("Thumbnails", isDirectory: true)
        guard LibraryResourcePaths(libraryURL: libraryURL).contains(thumbnailDirectory) else { return nil }
        do {
            try FileManager.default.createDirectory(at: thumbnailDirectory, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        let destination = thumbnailDirectory.appendingPathComponent("\(itemID.uuidString).jpg")
        guard LibraryResourcePaths(libraryURL: libraryURL).contains(destination) else { return nil }
        if FileManager.default.fileExists(atPath: destination.path) { return destination }

        let asset = AVURLAsset(url: assetURL)
        let image: CGImage?
        if let artwork = try? await embeddedArtwork(from: asset) {
            image = artwork
        } else {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 640, height: 640)
            // Prefer the actual first frame. A small offset is a codec-compatible fallback
            // for containers that reject an exact zero timestamp. The generator is local and
            // released immediately after this await to avoid retaining decoder state.
            if let firstFrame = try? await generateImage(generator: generator, at: .zero) {
                image = firstFrame
            } else {
                image = try? await generateImage(
                    generator: generator,
                    at: CMTime(seconds: 0.1, preferredTimescale: 600)
                )
            }
        }
        if image == nil, let fallbackData = try? await WallpaperVideoCompatibilityService.thumbnailData(
            for: assetURL,
            itemID: itemID
        ) {
            do {
                guard !Task.isCancelled, LibraryResourcePaths(libraryURL: libraryURL).contains(destination) else { return nil }
                try fallbackData.write(to: destination, options: .atomic)
                return destination
            } catch {
                return nil
            }
        }
        guard let image else { return nil }
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.82]) else { return nil }
        do {
            guard !Task.isCancelled, LibraryResourcePaths(libraryURL: libraryURL).contains(destination) else { return nil }
            try data.write(to: destination, options: .atomic)
            return destination
        } catch {
            return nil
        }
    }

    private static func copyWebPreview(from sourceURL: URL, itemID: UUID, libraryURL: URL) -> URL? {
        let thumbnailDirectory = libraryURL.appendingPathComponent("Thumbnails", isDirectory: true)
        let destination = thumbnailDirectory.appendingPathComponent(
            "\(itemID.uuidString).\(sourceURL.pathExtension.lowercased())"
        )
        guard !Task.isCancelled, LibraryResourcePaths(libraryURL: libraryURL).contains(destination) else { return nil }
        do {
            try FileManager.default.createDirectory(at: thumbnailDirectory, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: sourceURL, to: destination)
            return destination
        } catch {
            return nil
        }
    }

    private static func embeddedArtwork(from asset: AVAsset) async throws -> CGImage? {
        let metadata = try await asset.load(.metadata)
        for item in metadata {
            guard item.commonKey?.rawValue == AVMetadataKey.commonKeyArtwork.rawValue,
                  let data = try await item.load(.dataValue),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { continue }
            return image
        }
        throw MetadataError.artworkUnavailable
    }

    private static func generateImage(generator: AVAssetImageGenerator, at time: CMTime) async throws -> CGImage {
        try await withCheckedThrowingContinuation { continuation in
            generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: time)]) { _, image, _, result, error in
                if let image, result == .succeeded {
                    continuation.resume(returning: image)
                } else {
                    continuation.resume(throwing: error ?? MetadataError.thumbnailUnavailable)
                }
            }
        }
    }

    private enum MetadataError: Error {
        case artworkUnavailable
        case thumbnailUnavailable
    }
}
