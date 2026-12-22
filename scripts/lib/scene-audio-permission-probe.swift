import Foundation
import os

private struct ProbeFailure: Error, CustomStringConvertible {
    let description: String
}

private func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw ProbeFailure(description: message) }
}

@available(macOS 14.2, *)
private final class MockTap: SceneSpectrumCapturing {
    private let state = OSAllocatedUnfairLock(initialState: State())
    private struct State {
        var starts = 0
        var stops = 0
        var failNext = false
        var hadMainThreadStart = false
    }

    var starts: Int { state.withLock { $0.starts } }
    var stops: Int { state.withLock { $0.stops } }
    var hadMainThreadStart: Bool { state.withLock { $0.hadMainThreadStart } }
    func failOnce() { state.withLock { $0.failNext = true } }

    func start() throws {
        let shouldFail = state.withLock { value in
            value.starts += 1
            value.hadMainThreadStart = value.hadMainThreadStart || Thread.isMainThread
            defer { value.failNext = false }
            return value.failNext
        }
        if shouldFail { throw ProbeFailure(description: "mock Core Audio denial") }
    }

    func stop() { state.withLock { $0.stops += 1 } }
}

@main
struct SceneAudioPermissionProbe {
    @MainActor
    static func main() async throws {
        guard #available(macOS 14.2, *) else {
            print("SKIP: audio taps require macOS 14.2")
            return
        }
        try require(SceneAudioSource.runningCodeRequirement() != nil, "unable to read the ad-hoc signing requirement")
        let suite = "WallpaperMacSceneAudioProbe.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw ProbeFailure(description: "unable to create isolated preferences")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        let signature = Data([1])
        let tap = MockTap()
        let audio = SceneAudioSource(defaults: defaults, signingRequirement: signature, makeCapture: { _ in tap })
        let sink: SceneSpectrumHandler = { _, _ in }
        try require(!audio.isEnabled && audio.subscribe(sink) == nil && tap.starts == 0,
                    "restoring a Scene before opt-in tried to start an audio tap")
        print("PASS: first launch and scene restoration require explicit opt-in")

        tap.failOnce()
        audio.requestAccess()
        try await waitFor("failure from the first permission request") { !audio.isRequestingAccess }
        try require(!audio.isEnabled && audio.lastError != nil && tap.starts == 1,
                    "the failed request was remembered as authorization")
        try require(audio.subscribe(sink) == nil && tap.starts == 1, "failed request must not be repeated by scenes")
        print("PASS: failure suppresses automatic retries")

        audio.requestAccess()
        try await waitFor("success from the explicit retry") { !audio.isRequestingAccess }
        try require(audio.isEnabled && audio.lastError == nil && tap.starts == 2,
                    "explicit retry should reuse the same API and enable the preference on success")
        guard let left = audio.subscribe(sink), let right = audio.subscribe(sink) else {
            throw ProbeFailure(description: "both displays should be able to subscribe")
        }
        try require(tap.starts == 2, "playing scenes must reuse the authorization tap")
        audio.unsubscribe(left)
        try require(tap.stops == 1, "unsubscribing one display stopped the shared tap")
        audio.unsubscribe(right)
        try require(tap.stops == 2, "unsubscribing the last display didn't stop the tap")
        try require(!tap.hadMainThreadStart, "audio device negotiation ran on the UI thread")
        print("PASS: both displays share one tap and permission never blocks the main thread")

        let updated = SceneAudioSource(defaults: defaults, signingRequirement: Data([2]), makeCapture: { _ in tap })
        try require(updated.requiresNewConfirmation && !updated.isEnabled && updated.subscribe(sink) == nil,
                    "a changed signing requirement must stop automatic capture")
        try require(tap.starts == 2, "another build requested system audio without confirmation")
        let relaunched = SceneAudioSource(defaults: defaults, signingRequirement: signature, makeCapture: { _ in tap })
        try require(relaunched.isEnabled && !relaunched.requiresNewConfirmation && tap.starts == 2,
                    "same identity should remember the choice with no tap before playback")
        guard relaunched.subscribe(sink) != nil else {
            throw ProbeFailure(description: "previously enabled same build couldn't subscribe")
        }
        try await waitFor("relaunched app started the audio device") { tap.starts == 3 }
        relaunched.disable()
        try await waitFor("turning the feature off released the tap") { tap.stops == 3 }
        let disabled = SceneAudioSource(defaults: defaults, signingRequirement: signature, makeCapture: { _ in tap })
        try require(!disabled.isEnabled && disabled.subscribe(sink) == nil && tap.starts == 3,
                    "disabling audio should persist for the next launch")
        print("PASS: same signature remembers opt-in, a changed signature pauses, and disable persists")
    }

    @MainActor
    private static func waitFor(_ message: String, _ condition: () -> Bool) async throws {
        let until = Date().addingTimeInterval(5)
        while !condition(), Date() < until {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try require(condition(), "timeout: \(message)")
    }
}
