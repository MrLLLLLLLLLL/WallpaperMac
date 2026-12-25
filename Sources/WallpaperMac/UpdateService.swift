import AppKit
import Foundation
import Network
import WallpaperMacCore

/// The scheduler belongs to the menu-bar session, independent of any window.
@MainActor
final class UpdateService: ObservableObject {
    static let shared = UpdateService()

    enum FailureKind: Equatable {
        case network
        case verification
        case install
        case other
    }

    enum Phase: Equatable {
        case idle
        case upToDate(String)
        case available(AvailableUpdate)
        case downloading(AvailableUpdate, UpdateDownloadProgress?)
        case installing(AvailableUpdate)
        case failed(FailureKind, String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var isChecking = false
    @Published private(set) var lastCheckDate: Date?
    @Published private(set) var checkMessage: String?
    private(set) var retryUpdate: AvailableUpdate?

    private let defaults: UserDefaults
    private let clock: @MainActor @Sendable () -> Date
    private let checker: UpdateChecker
    private let notify: @MainActor (String) async -> Bool
    private let clearNotification: @MainActor () -> Void
    private var schedule: UpdateCheckSchedule {
        didSet { defaults.set(try? JSONEncoder().encode(schedule), forKey: SettingsKey.updateSchedule) }
    }
    private var reminder: UpdateReminder {
        didSet { defaults.set(try? JSONEncoder().encode(reminder), forKey: SettingsKey.updateReminder) }
    }
    private var previousResponse: UpdateChecker.Response?
    private var checkTask: Task<Void, Never>?
    private var installTask: Task<Void, Never>?
    private var notificationTask: Task<Void, Never>?
    private var checkingAutomatically = false
    private var timer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private var monitor: NWPathMonitor?
    private var isOnline = true

    init(
        defaults: UserDefaults = .standard,
        clock: @escaping @MainActor @Sendable () -> Date = { Date() },
        checker: UpdateChecker? = nil,
        notify: @escaping @MainActor (String) async -> Bool = { await UpdateNotifications.shared.send(version: $0) },
        clearNotification: @escaping @MainActor () -> Void = { UpdateNotifications.shared.clear() }
    ) {
        self.defaults = defaults
        self.clock = clock
        self.checker = checker ?? UpdateChecker(currentVersion: ApplicationVersionInfo(
            infoDictionary: Bundle.main.infoDictionary ?? [:],
            fallbackVersion: ApplicationVersionInfo.developmentFallbackVersion
        ).version)
        self.notify = notify
        self.clearNotification = clearNotification
        let lastCheck = defaults.object(forKey: SettingsKey.lastUpdateCheckDate) as? Date
        self.lastCheckDate = lastCheck
        let lastAttempt = defaults.object(forKey: SettingsKey.lastAutomaticUpdateAttemptDate) as? Date
        schedule = defaults.data(forKey: SettingsKey.updateSchedule).flatMap {
            try? JSONDecoder().decode(UpdateCheckSchedule.self, from: $0)
        } ?? UpdateCheckSchedule(lastAttempt: [lastAttempt, lastCheck].compactMap { $0 }.max())
        reminder = defaults.data(forKey: SettingsKey.updateReminder).flatMap {
            try? JSONDecoder().decode(UpdateReminder.self, from: $0)
        } ?? UpdateReminder()
    }

    private var preferences: UpdateAutomationPreferences {
        UpdateAutomationPreferences(
            automaticCheckEnabled: defaults.object(forKey: SettingsKey.autoCheckUpdates) as? Bool ?? true,
            automaticInstallEnabled: defaults.bool(forKey: SettingsKey.autoInstallUpdates)
        )
    }

    func updateAutomaticPreferences(observeSystemEvents: Bool = true) {
        guard preferences.automaticCheckEnabled else {
            timer?.invalidate()
            timer = nil
            if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
            wakeObserver = nil
            monitor?.cancel()
            monitor = nil
            isOnline = true
            if checkingAutomatically {
                checkTask?.cancel()
                finishCheck()
            }
            updateNotificationPreference()
            return
        }
        guard monitor == nil else { return }
        if observeSystemEvents { observeWakeAndConnectivity() }
        scheduleCheck(.resume)
    }

    private func observeWakeAndConnectivity() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.scheduleCheck(.resume) }
        }
        let pathMonitor = NWPathMonitor()
        monitor = pathMonitor
        pathMonitor.pathUpdateHandler = { [weak self, weak pathMonitor] path in
            let online = path.status == .satisfied
            Task { @MainActor in
                guard let self, let pathMonitor, self.monitor === pathMonitor else { return }
                self.networkChanged(online: online)
            }
        }
        pathMonitor.start(queue: .main)
    }

    func networkChanged(online: Bool) {
        guard online != isOnline else { return }
        isOnline = online
        scheduleCheck(.reconnect)
    }

    func scheduleCheck(_ trigger: UpdateCheckSchedule.Trigger = .periodic) {
        let manual = trigger == .manual
        if !manual {
            timer?.invalidate()
            timer = nil
            guard preferences.automaticCheckEnabled, isOnline else { return }
        }
        guard !isBusy else { return }
        let now = clock()
        let deadline = schedule.deadline(now: now, trigger: trigger)
        guard deadline > now else {
            startCheck(manual: manual, at: now)
            return
        }
        if manual {
            checkMessage = UpdateCheckError.retryAfter(deadline).localizedDescription
            return
        }
        let delay = deadline.timeIntervalSince(now)
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.scheduleCheck(trigger) }
        }
        timer.tolerance = min(5, delay / 10)
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    var isBusy: Bool {
        switch phase {
        case .downloading, .installing: return true
        default: return isChecking
        }
    }

    var canRetryDownload: Bool {
        if case .failed = phase { return retryUpdate != nil && !isBusy }
        return false
    }

    private func startCheck(manual: Bool, at now: Date) {
        timer?.invalidate()
        timer = nil
        isChecking = true
        checkingAutomatically = !manual
        checkMessage = nil
        schedule.recordAttempt(at: now)
        let allowInstall = !manual && preferences.shouldInstallAutomatically
        checkTask = Task { [weak self, checker, previousResponse, clock] in
            do {
                let response = try await checker.fetch(previous: previousResponse, now: clock)
                guard !Task.isCancelled, let self else { return }
                self.previousResponse = response
                let now = self.clock()
                self.schedule.recordSuccess(at: now, notBefore: response.notBefore)
                self.defaults.set(now, forKey: SettingsKey.lastUpdateCheckDate)
                self.lastCheckDate = now
                self.accept(response.result, manual: manual, allowInstall: allowInstall)
                self.finishCheck()
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.schedule.recordFailure(at: self.clock(), error: error)
                // A transient error must never erase a discovered version, an
                // install failure, or the user's ability to retry a download.
                self.checkMessage = error.localizedDescription
                if case .upToDate = self.phase { self.phase = .idle }
                self.finishCheck()
            }
        }
    }

    private func finishCheck() {
        checkingAutomatically = false
        isChecking = false
        checkTask = nil
        scheduleCheck()
    }

    private func accept(_ result: UpdateCheckResult, manual: Bool, allowInstall: Bool) {
        switch result {
        case .upToDate(let version):
            retryUpdate = nil
            phase = .upToDate(version)
            if notificationTask != nil || reminder.notifiedVersion != nil { cancelNotification() }
        case .updateAvailable(let update):
            let now = clock()
            guard manual || !reminder.isDeferred(update.version, now: now) else { return }
            // GitHub can expose the ZIP before the checksums and signature.
            // Do not block an incomplete publication as a failed installation.
            let retrying = retryUpdate?.version == update.version && update.hasVerificationAssets
            if !retrying || manual {
                retryUpdate = nil
                if phase != .available(update) { phase = .available(update) }
            } else {
                retryUpdate = update
            }
            guard update.hasVerificationAssets else { return }
            if allowInstall, preferences.shouldInstallAutomatically,
               reminder.canAttemptInstall(update.version, now: now),
               !isAutomaticInstallBlocked(update.version) {
                startInstall(update, automatic: true)
            } else if !manual, !retrying {
                updateNotificationPreference()
            }
        }
    }

    func updateNotificationPreference() {
        guard preferences.automaticCheckEnabled, defaults.bool(forKey: SettingsKey.updateNotifications) else {
            if notificationTask != nil || reminder.notifiedVersion != nil { cancelNotification() }
            return
        }
        guard case .available(let update) = phase, update.hasVerificationAssets,
              reminder.shouldNotify(update.version, now: clock()), notificationTask == nil else { return }
        notificationTask = Task { [weak self, notify] in
            let sent = await notify(update.version)
            guard let self, !Task.isCancelled else { return }
            if sent { self.reminder.markNotified(update.version) }
            self.notificationTask = nil
        }
    }

    private func cancelNotification() {
        notificationTask?.cancel()
        notificationTask = nil
        clearNotification()
    }

    func dismissPrompt() {
        guard case .available(let update) = phase else { return }
        reminder.deferPrompt(for: update.version, now: clock())
        cancelNotification()
        phase = .idle
    }

    func installUpdate(_ update: AvailableUpdate) {
        guard !isBusy, update.hasVerificationAssets, phase == .available(update) else { return }
        retryUpdate = update
        startInstall(update, automatic: false)
    }

    /// Retries the last approved update's download without running the GitHub
    /// release check again.
    func retryDownload() {
        guard canRetryDownload, let update = retryUpdate else { return }
        startInstall(update, automatic: false)
    }

    private func startInstall(_ update: AvailableUpdate, automatic: Bool) {
        timer?.invalidate()
        timer = nil
        cancelNotification()
        // A process can outlive the bundle it was launched from (for example
        // after installing the DMG over a running copy). Compare against the
        // version on disk before downloading or replacing anything, so a
        // stale in-memory version cannot trigger a same-version swap.
        if let diskVersion = UpdateInstaller.installedVersion(at: Bundle.main.bundleURL),
           !UpdateInstaller.shouldInstall(updateVersion: update.version, installedVersion: diskVersion) {
            phase = .upToDate(diskVersion)
            scheduleCheck()
            return
        }
        phase = .downloading(update, nil)

        let stagingDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WallpaperMacUpdate", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)

        installTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                try UpdateInstaller.preflight()
                // Hold the target lock across download, prepare and the
                // detached helper handoff. Another app instance must not
                // prune or replace the same target concurrently.
                let installLock = try UpdateInstallLock(targetAppURL: Bundle.main.bundleURL)
                UpdateInstaller.removeStaleInstallerBackups(targetAppURL: Bundle.main.bundleURL)
                Self.pruneStaleStagingDirectories()

                let downloader = UpdateDownloader()
                let outcome = try await downloader.downloadAndVerify(
                    update: update,
                    stagingDirectory: stagingDirectory
                ) { progress in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if case .downloading(let current, _) = self.phase, current == update {
                            self.phase = .downloading(current, progress)
                        }
                    }
                }

                // prepare runs ditto + wait: must stay off the main actor.
                let prepared = try UpdateInstaller.prepare(
                    zipFileURL: outcome.zipFileURL,
                    expectedVersion: update.version,
                    stagingDirectory: outcome.stagingDirectory
                )

                await MainActor.run {
                    self.phase = .installing(update)
                }
                try await UpdateInstaller.launchDetachedInstall(of: prepared, installLock: installLock)
                await MainActor.run {
                    (NSApp.delegate as? AppDelegate)?.requestApplicationTermination()
                }
            } catch {
                // Hard failure: remove the attempt's staging directory so no
                // partially downloaded or extracted update lingers.
                try? FileManager.default.removeItem(at: stagingDirectory)
                await MainActor.run {
                    self.retryUpdate = update
                    self.reminder.deferInstallRetry(for: update.version, now: self.clock())
                    if automatic {
                        let kind = Self.failureKind(for: error)
                        // Deterministic verification/install failures
                        // block only this version; manual retry remains
                        // available. Another owner holding the install lock is
                        // a defer, not a reason to block the package.
                        if kind != .network, !(error is UpdateInstallError && Self.isAlreadyInstalling(error)) {
                            self.defaults.set(update.version, forKey: SettingsKey.automaticUpdateBlockedVersion)
                        }
                    }
                    self.phase = .failed(Self.failureKind(for: error), error.localizedDescription)
                    self.scheduleCheck()
                }
            }
        }
    }

    private static func isAlreadyInstalling(_ error: Error) -> Bool {
        guard case UpdateInstallError.alreadyInstalling = error else { return false }
        return true
    }

    private func isAutomaticInstallBlocked(_ version: String) -> Bool {
        defaults.string(forKey: SettingsKey.automaticUpdateBlockedVersion) == version
    }

    private static func failureKind(for error: Error) -> FailureKind {
        if error is UpdateInstallError {
            return .install
        }
        if let downloadError = error as? UpdateDownloadError {
            switch downloadError {
            case .network, .httpStatus, .stalled:
                return .network
            case .checksumsUnavailable, .checksumMissingForAsset,
                 .checksumMismatch, .signatureMissing, .signatureInvalid:
                return .verification
            case .writeFailed:
                return .other
            }
        }
        if error is UpdateCheckError {
            return .network
        }
        return .other
    }

    /// Clears abandoned staging directories from crashed installers. Skips
    /// anything modified recently so an in-flight install is never deleted.
    private nonisolated static func pruneStaleStagingDirectories() {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("WallpaperMacUpdate", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
        for entry in entries {
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            guard modified < cutoff else { continue }
            try? FileManager.default.removeItem(at: entry)
        }
    }
}
