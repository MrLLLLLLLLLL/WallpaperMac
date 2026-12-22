import AVFoundation
import CoreGraphics
import ImageIO
import SceneBridge
import WallpaperMacCore

enum LockScreenMedia {
    static func read(_ url: URL, size: CGSize) async -> CGImage? {
        guard url.isFileURL, let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(max(size.width, size.height))
        ] as CFDictionary)
    }

    static func jpeg(_ image: CGImage) async throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)
        else { throw LockScreenMovie.Failure.encode }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw LockScreenMovie.Failure.encode }
        return data as Data
    }

    static func videoFrame(_ url: URL, size: CGSize) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = size
        return try await generator.image(at: .zero).image
    }

    static func boundedSize(_ size: CGSize) -> CGSize {
        let scale = min(1, sqrt(1920 * 1080 / (size.width * size.height)))
        return CGSize(width: max(2, (size.width * scale / 2).rounded(.down) * 2),
                      height: max(2, (size.height * scale / 2).rounded(.down) * 2))
    }

    static func sceneFrame(_ item: WallpaperItem, size: CGSize, fitMode: WallpaperFitMode) async throws -> CGImage {
        let renderer = try await configuredRenderer(for: item, size: size, fitMode: fitMode)
        defer { renderer.renderer.stop() }
        let width = Int(size.width), height = Int(size.height)
        let pixels = try renderer.renderer.renderFrame(time: 0)
        let alpha = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard pixels.count == width * height * 4, let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: alpha), provider: provider,
                                  decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { throw LockScreenMovie.Failure.encode }
        return image
    }

    static func prepareMovie(
        item: WallpaperItem, size: CGSize, fitMode: WallpaperFitMode, still: CGImage?, directory: URL
    ) async throws -> URL {
        let output = directory.appendingPathComponent("silent.mov")
        if item.type == .video, still == nil {
            try await LockScreenMovie.exportSilentLoop(from: item.playbackURL ?? item.sourceURL, to: output)
            return output
        }
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
            throw LockScreenMovie.Failure.encode
        }
        let loop = directory.appendingPathComponent("loop.mov")
        let width = Int(size.width)
        let height = Int(size.height)
        if let still {
            try await LockScreenMovie.record(to: loop, width: width, height: height, fps: 1) { _, buffer in
                try withPixels(buffer) { base, stride in
                    guard let canvas = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
                                                 bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
                    else { throw LockScreenMovie.Failure.encode }
                    let horizontal = CGFloat(width) / CGFloat(still.width)
                    let vertical = CGFloat(height) / CGFloat(still.height)
                    let ratio = fitMode == .fit ? min(horizontal, vertical) : max(horizontal, vertical)
                    let w = fitMode == .stretch ? CGFloat(width) : CGFloat(still.width) * ratio
                    let h = fitMode == .stretch ? CGFloat(height) : CGFloat(still.height) * ratio
                    canvas.setFillColor(gray: 0, alpha: 1)
                    canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
                    canvas.draw(still, in: CGRect(x: (CGFloat(width) - w) / 2, y: (CGFloat(height) - h) / 2, width: w, height: h))
                }
            }
        } else {
            guard item.type == .scene else { throw LockScreenMovie.Failure.invalidVideo }
            let renderer = try await configuredRenderer(for: item, size: size, fitMode: fitMode).renderer
            defer { renderer.stop() }
            try await LockScreenMovie.record(to: loop, width: width, height: height, fps: 30) { time, buffer in
                let pixels = try renderer.renderFrame(time: time)
                let row = width * 4
                guard pixels.count == row * height else { throw LockScreenMovie.Failure.encode }
                try withPixels(buffer) { base, stride in
                    pixels.withUnsafeBytes { source in
                        guard let bytes = source.baseAddress else { return }
                        for y in 0..<height {
                            memcpy(base.advanced(by: y * stride), bytes.advanced(by: y * row), row)
                        }
                    }
                }
            }
        }
        try await LockScreenMovie.exportSilentLoop(from: loop, to: output)
        return output
    }

    private static func configuredRenderer(for item: WallpaperItem, size: CGSize, fitMode: WallpaperFitMode) async throws -> SceneRendererBox {
        let box = try await ScenePreparation.shared.prepare(item)
        let renderer = box.renderer
        renderer.resize(width: UInt32(size.width), height: UInt32(size.height))
        switch fitMode {
        case .fill, .tile: renderer.setFitMode(mode: .fill)
        case .fit: renderer.setFitMode(mode: .fit)
        case .stretch: renderer.setFitMode(mode: .stretch)
        }
        renderer.setMuted(muted: true)
        renderer.setHideScriptedText(hide: true)
        renderer.clearPointer()
        return box
    }

    private static func withPixels(_ buffer: CVPixelBuffer, draw: (UnsafeMutableRawPointer, Int) throws -> Void) throws {
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw LockScreenMovie.Failure.encode }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              CVPixelBufferGetBytesPerRow(buffer) >= CVPixelBufferGetWidth(buffer) * 4 else { throw LockScreenMovie.Failure.encode }
        try draw(base, CVPixelBufferGetBytesPerRow(buffer))
    }
}
