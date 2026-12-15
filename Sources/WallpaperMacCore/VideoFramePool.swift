import CoreVideo
import Foundation

/// One pool per compatibility stream. CoreVideo owns reuse decisions while the
/// display layer, a sample buffer or a tiled image still retains a frame.
package final class VideoFramePool {
    private let pool: CVPixelBufferPool?
    private let allocationLimit: CFDictionary
    private let width: Int
    private let height: Int

    package init(width: Int, height: Int, capacity: Int = 12) {
        self.width = width
        self.height = height
        let attributes: [String: Any] = [
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        var created: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &created)
        pool = created
        allocationLimit = [kCVPixelBufferPoolAllocationThresholdKey as String: max(1, capacity)] as CFDictionary
    }

    package func acquire() -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        if let pool {
            let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, allocationLimit, &buffer)
            if status == kCVReturnWouldExceedAllocationThreshold { return nil }
            if status == kCVReturnSuccess { return buffer }
        }
        // Keep the existing direct allocation path on unsupported configurations.
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attributes, &buffer)
        return buffer
    }

    /// ffmpeg emits tightly packed NV12. IOSurface may pad either plane.
    package func copyFrame(_ data: Data, into buffer: CVPixelBuffer) -> Bool {
        guard data.count == width * height * 3 / 2,
              CVPixelBufferGetWidth(buffer) == width, CVPixelBufferGetHeight(buffer) == height,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferGetPlaneCount(buffer) == 2,
              CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        return data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return false }
            for plane in 0..<2 {
                let rows = plane == 0 ? height : height / 2
                let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
                guard stride >= width, CVPixelBufferGetHeightOfPlane(buffer, plane) == rows,
                      let target = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { return false }
                let source = base.advanced(by: plane * width * height)
                if stride == width {
                    memcpy(target, source, width * rows)
                } else {
                    for row in 0..<rows {
                        memcpy(target.advanced(by: row * stride), source.advanced(by: row * width), width)
                    }
                }
            }
            return true
        }
    }
}
