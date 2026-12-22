import Accelerate
import Combine
import CoreAudio
import Foundation
import Security
import os

// Audio response: what the Mac is playing, as a spectrum for scenes that move with music.
// A Core Audio process tap (macOS 14.2+) captures system output; the first use asks the user
// for permission (NSAudioCaptureUsageDescription). Only 64 band levels per channel are kept.

enum SceneAudioTapError: Error {
    case status(String, OSStatus)
}

typealias SceneSpectrumHandler = @Sendable ([Float], [Float]) -> Void

protocol SceneSpectrumCapturing: AnyObject, Sendable {
    func start() throws
    func stop()
}

/// Independent scenes all listen to the same output. Keep one tap and one pair of FFTs
/// until the last visible, playing, audio-responsive scene unsubscribes.
@available(macOS 14.2, *)
@MainActor final class SceneAudioSource: ObservableObject {
    static let shared = SceneAudioSource()
    private static let preferenceKey = "WallpaperMac.sceneAudioOptInSigningRequirement"

    /// This is the user's in-app choice. macOS independently controls access
    /// and may deny, revoke or request confirmation for the actual capture.
    @Published private(set) var isEnabled: Bool
    @Published private(set) var requiresNewConfirmation: Bool
    @Published private(set) var lastError: String?
    @Published private(set) var isRequestingAccess = false

    private let handlers = OSAllocatedUnfairLock(initialState: [UUID: SceneSpectrumHandler]())
    private let defaults: UserDefaults
    private let signingRequirement: Data?
    private let makeCapture: (@escaping SceneSpectrumHandler) -> SceneSpectrumCapturing
    private var capture: SceneSpectrumCapturing?
    private var isStartingCapture = false
    private var permissionProbe: Task<Void, Never>?

    init(
        defaults: UserDefaults = .standard,
        signingRequirement: Data? = SceneAudioSource.runningCodeRequirement(),
        makeCapture: @escaping (@escaping SceneSpectrumHandler) -> SceneSpectrumCapturing = SystemAudioTap.init
    ) {
        self.defaults = defaults
        self.signingRequirement = signingRequirement
        self.makeCapture = makeCapture
        let previous = defaults.data(forKey: Self.preferenceKey)
        isEnabled = previous != nil && previous == signingRequirement
        requiresNewConfirmation = previous != nil && previous != signingRequirement
    }

    /// Only the settings page calls this. Briefly start the same audio-only
    /// tap even if no Scene is playing, so macOS can present its own prompt.
    func requestAccess() {
        guard !isRequestingAccess else { return }
        lastError = nil
        isRequestingAccess = true
        if capture != nil {
            finishAccessRequest()
        } else {
            startCaptureIfNeeded()
        }
    }

    private func finishAccessRequest() {
        if let signingRequirement {
            defaults.set(signingRequirement, forKey: Self.preferenceKey)
        }
        requiresNewConfirmation = false
        isRequestingAccess = false
        isEnabled = true
        guard handlers.withLock({ $0.isEmpty }) else { return }
        permissionProbe?.cancel()
        permissionProbe = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.permissionProbe = nil
            self.stopCaptureIfUnused()
        }
    }

    func disable() {
        defaults.removeObject(forKey: Self.preferenceKey)
        requiresNewConfirmation = false
        lastError = nil
        isRequestingAccess = false
        isEnabled = false
        permissionProbe?.cancel()
        permissionProbe = nil
        handlers.withLock { $0.removeAll() }
        stopCaptureIfUnused()
    }

    func subscribe(_ receive: @escaping SceneSpectrumHandler) -> UUID? {
        guard isEnabled, lastError == nil else { return nil }
        let token = UUID()
        handlers.withLock { $0[token] = receive }
        permissionProbe?.cancel()
        permissionProbe = nil
        startCaptureIfNeeded()
        return token
    }

    func unsubscribe(_ token: UUID) {
        handlers.withLock { $0[token] = nil }
        stopCaptureIfUnused()
    }

    private func startCaptureIfNeeded() {
        guard capture == nil, !isStartingCapture else { return }
        isStartingCapture = true
        let source = makeCapture { [handlers] left, right in
            let sinks = handlers.withLock { $0 }
            for sink in sinks.values { sink(left, right) }
        }
        // Negotiating with Core Audio (including a system prompt) can wait.
        // Keep that work off the main actor and the settings UI responsive.
        Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try source.start() }
            }.value
            guard let self else {
                source.stop()
                return
            }
            self.isStartingCapture = false
            switch result {
            case .success:
                self.capture = source
                if self.isRequestingAccess { self.finishAccessRequest() }
                self.stopCaptureIfUnused()
            case .failure(let error):
                source.stop()
                if self.isEnabled || self.isRequestingAccess {
                    // Wait for a deliberate retry after a failure.
                    self.reportFailure(error)
                }
                self.isRequestingAccess = false
            }
        }
    }

    private func stopCaptureIfUnused() {
        guard permissionProbe == nil, handlers.withLock({ $0.isEmpty }) else { return }
        capture?.stop()
        capture = nil
    }

    private func reportFailure(_ error: Error) {
        lastError = "无法启动音频响应。请检查系统设置中的「仅系统音频录制」权限和当前音频输出设备，再重试。"
        NSLog("WallpaperMac Scene audio capture unavailable: %@", String(describing: error))
    }

    /// A Developer ID build can keep the same requirement across updates.
    /// An ad-hoc rebuild has a new requirement, so don't trigger a fresh
    /// system prompt automatically using a previous build's preference.
    nonisolated static func runningCodeRequirement() -> Data? {
        let flags = SecCSFlags(rawValue: 0)
        var code: SecCode?
        guard SecCodeCopySelf(flags, &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, flags, &staticCode) == errSecSuccess, let staticCode else { return nil }
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(staticCode, flags, &requirement) == errSecSuccess,
              let requirement else { return nil }
        var data: CFData?
        guard SecRequirementCopyData(requirement, flags, &data) == errSecSuccess, let data else {
            return nil
        }
        return data as Data
    }
}

/// Captures system audio and reports 64 band levels (0...1, low to high) per channel, about 30
/// times a second, on its own queue.
@available(macOS 14.2, *)
final class SystemAudioTap: SceneSpectrumCapturing, @unchecked Sendable {
    private let onSpectrum: SceneSpectrumHandler

    init(onSpectrum: @escaping SceneSpectrumHandler) { self.onSpectrum = onSpectrum }

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "com.wallpaper.mac.audio-tap", qos: .utility)
    private var left = SceneSpectrumAnalyzer()
    private var right = SceneSpectrumAnalyzer()

    func start() throws {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.uuid = UUID()
        description.muteBehavior = .unmuted
        description.isPrivate = true
        try check("create tap", AudioHardwareCreateProcessTap(description, &tapID))

        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        try check("tap format", AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &format))
        guard format.mFormatID == kAudioFormatLinearPCM, format.mFormatFlags & kAudioFormatFlagIsFloat != 0 else {
            throw SceneAudioTapError.status("tap format is not float PCM", -1)
        }
        let interleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        let channels = Int(format.mChannelsPerFrame)

        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "WallpaperMac audio response",
            kAudioAggregateDeviceUIDKey: "WallpaperMac-\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            // Explicit authorization should work even when no app is
            // currently playing audio. Start IO without waiting for sound.
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
        var aggregateWithOutput = aggregate
        if let output = Self.defaultOutputUID() {
            aggregateWithOutput[kAudioAggregateDeviceMainSubDeviceKey] = output
            aggregateWithOutput[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: output]]
        }
        try check("create device", AudioHardwareCreateAggregateDevice(aggregateWithOutput as CFDictionary, &aggregateID))

        try check("io proc", AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) {
            [weak self] _, input, _, _, _ in
            self?.consume(input, interleaved: interleaved, channels: channels)
        })
        try check("start", AudioDeviceStart(aggregateID, procID))
    }

    func stop() {
        if let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID) }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    deinit { stop() }

    /// Runs on `queue`.
    private func consume(_ input: UnsafePointer<AudioBufferList>, interleaved: Bool, channels: Int) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let first = buffers.first, let data = first.mData, channels > 0 else { return }
        if interleaved {
            let frames = Int(first.mDataByteSize) / (MemoryLayout<Float>.size * channels)
            let samples = data.assumingMemoryBound(to: Float.self)
            for i in 0..<frames {
                left.push(samples[i * channels])
                right.push(samples[i * channels + min(1, channels - 1)])
                publishIfReady()
            }
        } else {
            let frames = Int(first.mDataByteSize) / MemoryLayout<Float>.size
            let l = data.assumingMemoryBound(to: Float.self)
            let r = (buffers.count > 1 ? buffers[1].mData : data)?.assumingMemoryBound(to: Float.self) ?? l
            for i in 0..<frames {
                left.push(l[i])
                right.push(r[i])
                publishIfReady()
            }
        }
    }

    /// One spectrum per full analysis block: about 30 a second at 48 kHz.
    private func publishIfReady() {
        guard left.pending == SceneSpectrumAnalyzer.window else { return }
        onSpectrum(left.bands(), right.bands())
    }

    private static func defaultOutputUID() -> String? {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr
        else { return nil }
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        address.mSelector = kAudioDevicePropertyDeviceUID
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid) == noErr else { return nil }
        return uid?.takeRetainedValue() as String?
    }

    private func check(_ what: String, _ status: OSStatus) throws {
        guard status == noErr else { throw SceneAudioTapError.status(what, status) }
    }
}

/// One channel's spectrum for audio response. Each block of 1600 samples (about 33 ms at 48 kHz) is
/// Hann-windowed, zero-padded to a 2048-point FFT, and summed into 64 log-spaced bands.
struct SceneSpectrumAnalyzer {
    static let window = 1600
    private static let fftSize = 2048
    private static let log2n = vDSP_Length(11)
    private static let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
    private static let hann = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized,
                                          count: window, isHalfWindow: false)
    private static let gain = 1 / hann.reduce(0, +)
    private static let edges: [Int] = {
        var edges = [1]
        for band in 1...64 {
            let edge = Int(pow(1023.0, Double(band) / 64).rounded(.down))
            edges.append(max(edge, edges[band - 1] + 1))
        }
        return edges
    }()

    private var block: [Float] = []
    private var realp = [Float](repeating: 0, count: fftSize / 2)
    private var imagp = [Float](repeating: 0, count: fftSize / 2)
    private var magnitudes = [Float](repeating: 0, count: fftSize / 2)

    init() { block.reserveCapacity(Self.window) }

    var pending: Int { block.count }

    mutating func push(_ sample: Float) {
        block.append(sample.isFinite ? min(max(sample, -1), 1) : 0)
    }

    /// Analyses the pending block and clears it. Call once `pending` reaches `window`.
    mutating func bands() -> [Float] {
        defer { block.removeAll(keepingCapacity: true) }
        let half = Self.fftSize / 2
        let count = min(block.count, Self.window)
        realp.withUnsafeMutableBufferPointer { re in
            imagp.withUnsafeMutableBufferPointer { im in
                let even = (count + 1) / 2, odd = count / 2
                let r = re.baseAddress!, i = im.baseAddress!
                block.withUnsafeBufferPointer { samples in
                    guard let data = samples.baseAddress else { return }
                    Self.hann.withUnsafeBufferPointer { coefficients in
                        let hann = coefficients.baseAddress!
                        vDSP_vmul(data, 2, hann, 2, r, 1, vDSP_Length(even))
                        if odd > 0 { vDSP_vmul(data + 1, 2, hann + 1, 2, i, 1, vDSP_Length(odd)) }
                    }
                }
                vDSP_vclr(r + even, 1, vDSP_Length(half - even))
                vDSP_vclr(i + odd, 1, vDSP_Length(half - odd))
                magnitudes.withUnsafeMutableBufferPointer { out in
                    var split = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                    vDSP_fft_zrip(Self.setup, &split, 1, Self.log2n, FFTDirection(FFT_FORWARD))
                    vDSP_zvabs(&split, 1, out.baseAddress!, 1, vDSP_Length(half))
                }
            }
        }
        return (0..<64).map { band in
            let lo = Self.edges[band], hi = Self.edges[band + 1]
            var sum: Float = 0
            for bin in lo..<hi {
                sum += magnitudes[bin]
            }
            return Self.level(sum / Float(hi - lo) * Self.gain)
        }
    }

    /// Amplitude to a 0...1 level: -60 dB to -10 dB, squared, matching Wallpaper Engine's peaked
    /// spectrum so quiet bands stay near zero instead of forming solid flat bands.
    private static func level(_ amplitude: Float) -> Float {
        let decibels = 20 * log10(max(amplitude, 1e-6))
        let x = min(max((decibels + 60) / 50, 0), 1)
        return x * x
    }
}
