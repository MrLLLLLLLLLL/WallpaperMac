import Foundation

public struct UpdateAutomationPreferences: Equatable, Sendable {
    public var automaticCheckEnabled: Bool
    public var automaticInstallEnabled: Bool

    public init(automaticCheckEnabled: Bool = true, automaticInstallEnabled: Bool = false) {
        self.automaticCheckEnabled = automaticCheckEnabled
        self.automaticInstallEnabled = automaticInstallEnabled
    }

    public var shouldInstallAutomatically: Bool {
        automaticCheckEnabled && automaticInstallEnabled
    }

    // Preserve the original library API for callers outside the app.
    public init(dailyCheckEnabled: Bool, automaticInstallEnabled: Bool = false) {
        self.init(automaticCheckEnabled: dailyCheckEnabled, automaticInstallEnabled: automaticInstallEnabled)
    }

    public var dailyCheckEnabled: Bool {
        get { automaticCheckEnabled }
        set { automaticCheckEnabled = newValue }
    }

    public var shouldScheduleDailyCheck: Bool { automaticCheckEnabled }

    public func shouldCheck(
        now: Date,
        lastCheck: Date?,
        lastAutomaticAttempt: Date? = nil,
        isBusy: Bool = false,
        interval: TimeInterval = UpdateCheckSchedule.interval
    ) -> Bool {
        guard automaticCheckEnabled, !isBusy else { return false }
        let last = [lastCheck, lastAutomaticAttempt].compactMap { $0 }.filter { $0 <= now }.max()
        return last.map { now.timeIntervalSince($0) >= interval } ?? true
    }
}

/// A single next deadline drives a one-shot timer. Persist server limits and
/// failure counts so relaunching the app cannot cause a retry loop.
public struct UpdateCheckSchedule: Codable, Equatable, Sendable {
    public static let interval: TimeInterval = 5 * 60
    public enum Trigger: Sendable { case periodic, resume, reconnect, manual }

    public private(set) var lastAttempt: Date?
    public private(set) var serverNotBefore: Date?
    private var failures = 0
    private var networkFailure = false

    public init(lastAttempt: Date? = nil) {
        self.lastAttempt = lastAttempt
    }

    public mutating func recordAttempt(at date: Date) {
        lastAttempt = date
    }

    public mutating func recordSuccess(at date: Date, notBefore: Date?) {
        lastAttempt = date
        serverNotBefore = notBefore
        failures = 0
        networkFailure = false
    }

    public mutating func recordFailure(at date: Date, error: Error) {
        lastAttempt = date
        failures = min(7, failures + 1)
        networkFailure = false
        switch error {
        case UpdateCheckError.network:
            networkFailure = true
        case UpdateCheckError.retryAfter(let reset):
            serverNotBefore = reset
        case UpdateCheckError.rateLimited:
            serverNotBefore = date.addingTimeInterval(backoff)
        default:
            break
        }
    }

    private var backoff: TimeInterval {
        min(3600, 60 * pow(2, Double(failures - 1)))
    }

    public func deadline(now: Date, trigger: Trigger) -> Date {
        // Treat local times in the future as a clock adjustment. Keep an
        // explicit server deadline even when the user asks to check manually.
        let earliest = max(now, serverNotBefore ?? now)
        guard trigger != .manual, let lastAttempt, lastAttempt <= now else { return earliest }
        let delay: TimeInterval
        if failures > 0 && !(trigger == .reconnect && networkFailure) {
            delay = backoff
        } else {
            delay = trigger == .periodic ? Self.interval : 60
        }
        return max(earliest, lastAttempt.addingTimeInterval(delay))
    }
}

/// Per-version decisions survive restarts, without suppressing a newer release.
public struct UpdateReminder: Codable, Equatable, Sendable {
    public private(set) var notifiedVersion: String?
    private var deferredVersion: String?
    private var deferredUntil: Date?
    private var failedInstallVersion: String?
    private var retryInstallAfter: Date?

    public init() {}

    public mutating func deferPrompt(for version: String, now: Date) {
        deferredVersion = version
        deferredUntil = now.addingTimeInterval(24 * 3600)
        // An explicit "remind me tomorrow" allows one additional notification.
        if notifiedVersion == version { notifiedVersion = nil }
    }

    public func isDeferred(_ version: String, now: Date) -> Bool {
        version == deferredVersion && (deferredUntil ?? .distantPast) > now
    }

    public func shouldNotify(_ version: String, now: Date) -> Bool {
        version != notifiedVersion && !isDeferred(version, now: now)
    }

    public mutating func markNotified(_ version: String) {
        notifiedVersion = version
    }

    // Checking a small JSON file every few minutes should not retry a large
    // failed download on each pass. Explicit manual retries remain immediate.
    public mutating func deferInstallRetry(for version: String, now: Date) {
        failedInstallVersion = version
        retryInstallAfter = now.addingTimeInterval(30 * 60)
    }

    public func canAttemptInstall(_ version: String, now: Date) -> Bool {
        !isDeferred(version, now: now) &&
            (version != failedInstallVersion || (retryInstallAfter ?? .distantPast) <= now)
    }
}
