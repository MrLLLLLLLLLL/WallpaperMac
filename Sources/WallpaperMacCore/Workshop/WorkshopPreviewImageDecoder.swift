import Foundation
import ImageIO

/// Validates remote preview bytes and extracts a useful still from animated
/// Workshop previews. Steam often starts preview GIFs with a black frame.
public enum WorkshopPreviewImageDecoder {
    /// Reject oversized source dimensions before ImageIO performs a full
    /// decode. Workshop previews are display assets, so inputs beyond these
    /// bounds are treated as invalid instead of becoming decompression bombs.
    private static let maximumSourceDimension = 16_384
    private static let maximumSourcePixels = 32_000_000
    private static let validationThumbnailPixels = 1_024

    public static func isDecodableImageData(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return false }
        return (0..<min(count, 3)).contains { index in
            guard sourceDimensionsAreSafe(source, at: index) else { return false }
            return makeThumbnail(source, at: index, maximumPixelSize: validationThumbnailPixels) != nil
        }
    }

    /// Returns a PNG still. For animations, sample frames after the opening
    /// frame and keep the frame with the strongest visible image content.
    public static func posterData(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let frameCount = CGImageSourceGetCount(source)
        guard frameCount > 0 else { return nil }

        let bestFrame = sampledFrameIndexes(count: frameCount).compactMap { index -> (CGImage, Double)? in
            guard sourceDimensionsAreSafe(source, at: index),
                  let image = makeThumbnail(source, at: index, maximumPixelSize: 640) else {
                return nil
            }
            return (image, visibleLuminance(of: image))
        }
        .max { $0.1 < $1.1 }?.0

        guard let bestFrame else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output as CFMutableData,
            "public.png" as CFString,
            1,
            nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, bestFrame, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    private static func sampledFrameIndexes(count: Int) -> [Int] {
        guard count > 1 else { return [0] }
        let sampleCount = min(count, 12)
        let first = max(1, count / 20)
        let last = max(first, Int(Double(count - 1) * 0.85))
        guard sampleCount > 1 else { return [first] }
        return (0..<sampleCount).map { sample in
            first + (last - first) * sample / (sampleCount - 1)
        }
    }

    private static func visibleLuminance(of image: CGImage) -> Double {
        let width = 16
        let height = 16
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let rendered = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return 0 }

        var total = 0.0
        var visiblePixels = 0
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = Double(pixels[offset + 3]) / 255
            guard alpha > 0.05 else { continue }
            let red = Double(pixels[offset]) / 255
            let green = Double(pixels[offset + 1]) / 255
            let blue = Double(pixels[offset + 2]) / 255
            total += (0.2126 * red + 0.7152 * green + 0.0722 * blue) / alpha
            visiblePixels += 1
        }
        return visiblePixels > 0 ? total / Double(visiblePixels) : 0
    }

    private static func makeThumbnail(
        _ source: CGImageSource,
        at index: Int,
        maximumPixelSize: Int
    ) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
    }

    private static func sourceDimensionsAreSafe(_ source: CGImageSource, at index: Int) -> Bool {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let width = integerProperty(properties[kCGImagePropertyPixelWidth]),
              let height = integerProperty(properties[kCGImagePropertyPixelHeight]),
              width > 0, height > 0,
              width <= maximumSourceDimension,
              height <= maximumSourceDimension else {
            return false
        }
        return width <= maximumSourcePixels / height
    }

    private static func integerProperty(_ value: Any?) -> Int? {
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? Int { return value }
        return nil
    }
}
