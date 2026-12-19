import AVFoundation
import CoreGraphics
import Foundation

// Aerial playback and silent loop strategy adapted from NOOB-3301/LiveWallpaper
// (566acde, PaperFlowService/LockScreen.swift and LockSceneRecorder.swift).
// Copyright (c) 2026 NOOB-3301, MIT license in Vendor/SceneRenderer/LICENSE.
public enum LockScreenMovie {
    public enum Failure: LocalizedError {
        case invalidVideo, encode
        public var errorDescription: String? {
            switch self {
            case .invalidVideo: return "无法读取锁屏视频的画面轨道。"
            case .encode: return "无法生成锁屏视频，请检查视频格式与可用磁盘空间。"
            }
        }
    }

    /// Pre-render a 10-second scene or hold an image still. One frame at a time,
    /// outside the UI actor. The renderer and the encoder both use BGRA.
    public static func record(
        to url: URL, width: Int, height: Int, fps: Int,
        draw: (Double, CVPixelBuffer) throws -> Void
    ) async throws {
        guard width > 0, height > 0, (1...60).contains(fps) else { throw Failure.encode }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        defer { if writer.status == .writing { writer.cancelWriting() } }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height
        ])
        guard writer.canAdd(input) else { throw Failure.encode }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? Failure.encode }
        writer.startSession(atSourceTime: .zero)
        guard let pool = adaptor.pixelBufferPool else { throw Failure.encode }
        for index in 0..<(10 * fps) {
            try Task.checkCancellation()
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw writer.error ?? Failure.encode }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            try autoreleasepool {
                var pixelBuffer: CVPixelBuffer?
                guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer) == kCVReturnSuccess,
                      let pixelBuffer else { throw Failure.encode }
                let time = CMTime(value: Int64(index), timescale: Int32(fps))
                try draw(time.seconds, pixelBuffer)
                guard adaptor.append(pixelBuffer, withPresentationTime: time) else { throw writer.error ?? Failure.encode }
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure.encode }
    }

    /// Use only the video track. Never export the soundtrack to the system screen saver.
    public static func exportSilentLoop(from source: URL, to output: URL) async throws {
        guard !FileManager.default.fileExists(atPath: output.path) else { throw CocoaError(.fileWriteFileExists) }
        let asset = AVURLAsset(url: source)
        let composition = AVMutableComposition()
        guard let video = try await asset.loadTracks(withMediaType: .video).first,
              let target = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw Failure.invalidVideo
        }
        let range = try await video.load(.timeRange)
        guard range.duration.seconds.isFinite, range.duration.seconds > 0.1 else { throw Failure.invalidVideo }
        target.preferredTransform = try await video.load(.preferredTransform)
        let end = CMTime(seconds: 180, preferredTimescale: 600)
        var cursor = CMTime.zero
        for _ in 0..<600 {
            if cursor >= end { break }
            try Task.checkCancellation()
            let duration = min(range.duration, end - cursor)
            try target.insertTimeRange(CMTimeRange(start: range.start, duration: duration), of: video, at: cursor)
            cursor = cursor + duration
        }
        let formats = try await video.load(.formatDescriptions)
        let codec = formats.first.map(CMFormatDescriptionGetMediaSubType)
        if codec == kCMVideoCodecType_HEVC || codec == kCMVideoCodecType_H264 {
            do {
                try await export(composition, preset: AVAssetExportPresetPassthrough, to: output)
                return
            } catch {
                try Task.checkCancellation()
                try? FileManager.default.removeItem(at: output)
            }
        }
        try await export(composition, preset: AVAssetExportPresetHEVCHighestQuality, to: output)
    }

    private static func export(_ asset: AVAsset, preset: String, to output: URL) async throws {
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else { throw Failure.encode }
        session.shouldOptimizeForNetworkUse = true
        try Task.checkCancellation()
        if #available(macOS 15, *) {
            try await session.export(to: output, as: .mov)
            return
        }
        session.outputURL = output
        session.outputFileType = .mov
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { continuation.resume() }
        }
        try Task.checkCancellation()
        guard session.status == .completed else { throw session.error ?? Failure.encode }
    }
}
