import CoreVideo
import Foundation
import WallpaperMacCore

func testNV12FramePoolRetainsPixelsAndBoundsMemory() throws {
    for (width, height) in [(66, 34), (1920, 1080)] {
        let pool = VideoFramePool(width: width, height: height, capacity: 2)
        let length = width * height * 3 / 2
        var bytes = Data(count: length)
        bytes.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            for index in raw.indices { raw[index] = UInt8(truncatingIfNeeded: index) }
        }
        let first = try require(pool.acquire(), "first allocation")
        try expect(!pool.copyFrame(bytes.dropLast(), into: first), "incomplete frames are rejected")
        try expect(pool.copyFrame(bytes, into: first), "full NV12 frame is accepted")
        try autoreleasepool {
            let second = try require(pool.acquire(), "second allocation")
            try expect(pool.copyFrame(Data(repeating: 0, count: length), into: second), "second frame is written")
            let blocked = withExtendedLifetime(second) { pool.acquire() == nil }
            try expect(blocked, "held buffers cannot be reused or exceed capacity")
        }
        try expect(pool.acquire() != nil, "pool can resume once downstream releases a buffer")
        try expect(CVPixelBufferLockBaseAddress(first, .readOnly) == kCVReturnSuccess, "frame locks for inspection")
        defer { CVPixelBufferUnlockBaseAddress(first, .readOnly) }
        for plane in 0..<2 {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(first, plane)
            let base = try require(CVPixelBufferGetBaseAddressOfPlane(first, plane), "plane is readable")
            let matches = bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                (0..<(height / (plane + 1))).allSatisfy { row in
                    let offset = plane * width * height + row * width
                    return memcmp(base.advanced(by: row * stride), raw.baseAddress!.advanced(by: offset), width) == 0
                }
            }
            try expect(matches, "retained plane content and row stride match raw input")
        }
    }
}

func testManagedVideoReplacementTriggersInspection() throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let source = fixture.root.appendingPathComponent("replace.mp4")
    let original = makeVideoFixtureData(sampleEntryType: "hvc1", includeFalsePositiveInMediaData: true)
    let replacement = makeVideoFixtureData(sampleEntryType: "hev1", includeFalsePositiveInMediaData: true)
    try original.write(to: source)
    let managed = try fixture.store.importItem(at: source, storageMode: .managedCopy)
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    let fm = FileManager.default
    try fm.setAttributes([.modificationDate: date], ofItemAtPath: managed.sourceURL.path)
    _ = try fixture.store.refreshAllAvailability()
    _ = try fixture.store.refreshAllAvailability()
    try replacement.write(to: managed.sourceURL, options: .atomic)
    try fm.setAttributes([.modificationDate: date], ofItemAtPath: managed.sourceURL.path)
    _ = try fixture.store.refreshAllAvailability()
    let inspected = try Data(contentsOf: managed.sourceURL)
    try expect(inspected, equals: original, "same size and mtime cannot hide a replaced HEVC file")
    let untouched = try Data(contentsOf: source)
    try expect(untouched, equals: original, "source file remains untouched")
}
