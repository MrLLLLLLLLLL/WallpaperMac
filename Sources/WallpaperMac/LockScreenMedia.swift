import AVFoundation
import CoreGraphics
import ImageIO
import WallpaperMacCore

enum LockScreenMedia {
    static func read(_ url: URL) async -> CGImage? {
        guard url.isFileURL, let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    static func write(_ image: CGImage, to url: URL) async throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)
        else { throw LockScreenMovie.Failure.encode }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: url)
            throw LockScreenMovie.Failure.encode
        }
    }

    static func videoFrame(_ url: URL, size: CGSize) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = size
        return try await generator.image(at: .zero).image
    }

    static func prepareMovie(
        item: WallpaperItem, size: CGSize, still: CGImage?, directory: URL
    ) async throws -> URL {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
            throw LockScreenMovie.Failure.encode
        }
        let output = directory.appendingPathComponent("silent.mov")
        if item.type == .video, still == nil {
            try await LockScreenMovie.exportSilentLoop(from: item.playbackURL ?? item.sourceURL, to: output)
            return output
        }
        let loop = directory.appendingPathComponent("loop.mov")
        // Limit the extra offscreen renderer and encoder to a 1080p pixel budget.
        let scale = min(1, sqrt(1920 * 1080 / (size.width * size.height)))
        let width = max(2, Int(size.width * scale / 2) * 2)
        let height = max(2, Int(size.height * scale / 2) * 2)
        if let still {
            try await LockScreenMovie.record(to: loop, width: width, height: height, fps: 1) { _, buffer in
                try withPixels(buffer) { base, stride in
                    guard let canvas = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
                                                 bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
                    else { throw LockScreenMovie.Failure.encode }
                    let ratio = max(CGFloat(width) / CGFloat(still.width), CGFloat(height) / CGFloat(still.height))
                    let w = CGFloat(still.width) * ratio, h = CGFloat(still.height) * ratio
                    canvas.setFillColor(gray: 0, alpha: 1)
                    canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
                    canvas.draw(still, in: CGRect(x: (CGFloat(width) - w) / 2, y: (CGFloat(height) - h) / 2, width: w, height: h))
                }
            }
        } else {
            guard item.type == .scene else { throw LockScreenMovie.Failure.invalidVideo }
            let renderer = try await ScenePreparation.shared.prepare(item).renderer
            defer { renderer.stop() }
            renderer.resize(width: UInt32(width), height: UInt32(height))
            renderer.setMuted(muted: true)
            renderer.setHideScriptedText(hide: true)
            renderer.clearPointer()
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

    private static func withPixels(_ buffer: CVPixelBuffer, draw: (UnsafeMutableRawPointer, Int) throws -> Void) throws {
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw LockScreenMovie.Failure.encode }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              CVPixelBufferGetBytesPerRow(buffer) >= CVPixelBufferGetWidth(buffer) * 4 else { throw LockScreenMovie.Failure.encode }
        try draw(base, CVPixelBufferGetBytesPerRow(buffer))
    }
}
