import AppKit
import WallpaperMacCore

/// Both thresholds and the user's opt-in are one preference. A missing or
/// malformed preference must never enable permanent removal.
struct LockScreenCachePolicy: Equatable {
    static let gibibyte: Int64 = 1 << 30
    static let initial = LockScreenCachePolicy(maximum: "5", target: "4", enabled: false)!

    let limits: LockScreenCacheCleanup.Limits
    var enabled: Bool

    init?(maximum: String, target: String, enabled: Bool) {
        guard let high = Self.bytes(maximum), let low = Self.bytes(target),
              let limits = LockScreenCacheCleanup.Limits(maximumBytes: high, targetBytes: low) else { return nil }
        self.limits = limits
        self.enabled = enabled
    }

    var maximum: String { Self.number(limits.maximumBytes) }
    var target: String { Self.number(limits.targetBytes) }

    private static func bytes(_ text: String) -> Int64? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), parts.count == 1 || parts[1].count <= 3,
              parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let number = Double(value), number >= 0 else { return nil }
        return Int64(exactly: (number * Double(gibibyte)).rounded())
    }

    static func number(_ bytes: Int64) -> String {
        (Double(bytes) / Double(gibibyte)).formatted(
            .number.locale(Locale(identifier: "en_US_POSIX")).grouping(.never).precision(.fractionLength(0...3))
        )
    }

    static func load(from defaults: UserDefaults) -> Self {
        guard let record = defaults.dictionary(forKey: SettingsKey.lockScreenCachePolicy),
              let enabled = record["enabled"] as? NSNumber, CFGetTypeID(enabled) == CFBooleanGetTypeID(),
              let maximum = record["maximumGiB"] as? String,
              let target = record["targetGiB"] as? String,
              let policy = Self(maximum: maximum, target: target, enabled: enabled.boolValue) else { return .initial }
        return policy
    }

    func save(to defaults: UserDefaults) {
        defaults.set(["enabled": enabled, "maximumGiB": maximum, "targetGiB": target],
                     forKey: SettingsKey.lockScreenCachePolicy)
    }
}

/// One coordinator for the menu-bar session and the settings panel. Only one
/// scan/cleanup at a time, even while a manual confirmation is on screen.
@MainActor
final class LockScreenCacheController: ObservableObject {
    static let shared = LockScreenCacheController()
    typealias Cleanup = LockScreenCacheCleanup
    enum Activity { case refresh, preview, manual, automatic }

    let home: URL
    let appDirectory: URL
    private let defaults: UserDefaults
    private let now: () -> Date
    private let desktops: () -> [URL]
    private let trash: @Sendable (URL) throws -> Void
    private let checkInterval: Duration
    private let writeDelay: Duration
    private var timer: Task<Void, Never>?
    private var delayedCheck: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?
    private var operation: Task<Void, Never>?
    private var checkPending = false
    private var running = false
    private var retryAfter: ContinuousClock.Instant?
    var onMeasurement: ((Cleanup.Summary) -> Void)?

    @Published private(set) var policy: LockScreenCachePolicy
    @Published private(set) var summary: Cleanup.Summary?
    @Published private(set) var appUsage: LockScreenStorage.Usage?
    @Published private(set) var backupUsage: LockScreenStorage.Usage?
    @Published private(set) var lastChecked: Date?
    @Published private(set) var activity: Activity?
    @Published private(set) var message: String?
    @Published private(set) var warning: String?
    @Published var previewPlan: Cleanup.Plan?

    init(
        defaults: UserDefaults = .standard,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        appDirectory: URL? = nil,
        checkInterval: Duration = .seconds(300),
        writeDelay: Duration = .seconds(8),
        now: @escaping () -> Date = Date.init,
        desktops: @escaping () -> [URL] = {
            NSScreen.screens.compactMap { NSWorkspace.shared.desktopImageURL(for: $0) }
        },
        trash: @escaping @Sendable (URL) throws -> Void = {
            try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
        }
    ) {
        self.defaults = defaults
        self.home = home
        self.appDirectory = appDirectory ?? LockScreenStorage.appFiles(
            under: home.appendingPathComponent("Library/Application Support", isDirectory: true)
        )
        self.checkInterval = checkInterval
        self.writeDelay = writeDelay
        self.now = now
        self.desktops = desktops
        self.trash = trash
        self.policy = .load(from: defaults)
    }

    deinit {
        timer?.cancel()
        delayedCheck?.cancel()
        operation?.cancel()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
    }

    func start() {
        guard !running else { return }
        running = true
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.wallpaperDidChange() }
        }
        schedule()
    }

    func shutdown() {
        running = false
        timer?.cancel()
        delayedCheck?.cancel()
        delayedCheck = nil
        checkPending = false
        operation?.cancel()
        previewPlan = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
    }

    func save(_ policy: LockScreenCachePolicy) {
        guard self.policy != policy else { return }
        let wasEnabled = self.policy.enabled
        policy.save(to: defaults)
        self.policy = policy
        if activity == .automatic { operation?.cancel() }
        retryAfter = nil
        warning = nil
        message = policy.enabled ? nil : "上限已保存，自动清理已关闭。"
        schedule()
        // Legacy sync switches back to its image-only limit on opt-out.
        // Revisit any paused display even if no wallpaper change follows.
        if wasEnabled && !policy.enabled && running { refresh() }
    }

    private func schedule() {
        timer?.cancel()
        delayedCheck?.cancel()
        delayedCheck = nil
        checkPending = false
        guard running, policy.enabled else { return }
        checkAutomatically()
        timer = Task { [weak self, checkInterval] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: checkInterval) } catch { return }
                self?.checkAutomatically()
            }
        }
    }

    /// The agent writes its BMP after installing a wallpaper. Coalesce nearby
    /// display commits without indefinitely postponing checks during rotation.
    func wallpaperDidChange() {
        guard running, policy.enabled, delayedCheck == nil,
              retryAfter.map({ $0 <= .now }) ?? true else { return }
        delayedCheck = Task { [weak self, writeDelay] in
            do { try await Task.sleep(for: writeDelay) } catch { return }
            self?.delayedCheck = nil
            self?.checkAutomatically()
        }
    }

    func checkAutomatically() {
        guard running, policy.enabled, previewPlan == nil else { return }
        if activity != nil {
            if activity != .automatic || operation?.isCancelled == true { checkPending = true }
            return
        }
        begin(.automatic)
    }

    func refresh() { begin(.refresh) }
    func preview() { begin(.preview) }
    func moveToTrash(_ plan: Cleanup.Plan) {
        previewPlan = nil
        begin(.manual, plan: plan)
    }

    func stop() {
        if activity == .automatic {
            var disabled = policy
            disabled.enabled = false
            save(disabled)
        } else {
            operation?.cancel()
        }
    }

    func panelClosed() {
        previewPlan = nil
        if activity == .preview || activity == .manual { operation?.cancel() }
    }

    private func protectedImages() -> [URL] {
        var urls = desktops()
        for key in [SettingsKey.originalDesktopImages, SettingsKey.lastSyncedDesktopImages] {
            let paths = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
            urls += paths.values.map { URL(fileURLWithPath: $0) }
        }
        return urls
    }

    private func measure() async throws -> Cleanup.Plan {
        let plan = try await Cleanup.scan(under: home, protecting: protectedImages(), now: now())
        let app = try await LockScreenStorage.measure(at: appDirectory)
        let backups = try await LockScreenStorage.measure(at: LockScreenStorage.aerialBackups(in: appDirectory))
        try Task.checkCancellation()
        appUsage = app
        backupUsage = backups
        summary = plan.summary
        lastChecked = now()
        onMeasurement?(plan.summary)
        return plan
    }

    private func begin(_ action: Activity, plan: Cleanup.Plan? = nil) {
        guard activity == nil, previewPlan == nil else { return }
        activity = action
        operation = Task { [weak self] in
            guard let self else { return }
            await self.run(action, plan: plan)
            self.operation = nil
            self.activity = nil
            if self.checkPending {
                self.checkPending = false
                self.checkAutomatically()
            } else if Task.isCancelled && self.running {
                // A cancelled pass still needs a fresh count of any partial work.
                self.refresh()
            }
        }
    }

    private func run(_ action: Activity, plan: Cleanup.Plan?) async {
        let limits = policy.limits
        let automatic = action == .automatic
        do {
            try Task.checkCancellation()
            let current: Cleanup.Plan
            if let plan { current = plan } else { current = try await measure() }
            if let failure = current.summary.cleanupFailure { throw failure }
            warning = nil
            if action == .refresh { return }
            if action == .preview {
                message = current.fileCount == 0 ? "没有符合清理条件的旧图片。" : nil
                if current.fileCount > 0 { previewPlan = current }
                return
            }
            if automatic {
                guard running, policy.enabled, policy.limits == limits else { return }
                guard current.summary.reached(limits.maximumBytes) else {
                    retryAfter = nil
                    return
                }
                if current.fileCount == 0 {
                    warning = "已达到总上限，暂无可清理的旧图片。将保留受保护的文件并稍后复查。"
                    retryAfter = .now.advanced(by: checkInterval)
                    return
                }
            }
            let progress: @Sendable (Int) async -> Void = { [weak self] count in
                await self?.showProgress(count, total: current.fileCount, automatic: automatic)
            }
            let result: Cleanup.Result
            if automatic {
                result = try await Cleanup.trimToLimit(current, limits: limits, protecting: protectedImages(),
                                                       now: now(), progress: progress)
            } else {
                result = try await Cleanup.moveToTrash(current, protecting: protectedImages(), now: now(),
                                                        progress: progress, trash: trash)
            }
            let verb = automatic ? "自动清理" : "移到废纸篓"
            var text = (result.stopped ? "已停止。" : "") + "已\(verb) \(result.moved) 张（\(Self.size(result.movedBytes))）。"
            if result.skipped > 0 || result.failed > 0 { text += "跳过 \(result.skipped) 张，失败 \(result.failed) 张。" }
            if !automatic && result.moved > 0 { text += "从废纸篓删除这些图片后才会释放空间。" }
            if let problem = result.firstError { text += "\n\(problem)" }
            message = text
            guard !Task.isCancelled else { return }
            let after = try await measure()
            if let failure = after.summary.cleanupFailure { throw failure }
            guard let bytes = after.summary.combined.allocatedBytes else { throw Cleanup.Failure.unavailable }
            if automatic && bytes > limits.targetBytes {
                message = text + "未降到目标值。已保留近期使用、正在使用或无法安全清理的文件。"
                retryAfter = .now.advanced(by: checkInterval)
            } else {
                retryAfter = nil
            }
        } catch is CancellationError {
            if action == .manual || action == .preview { message = "清理已停止，已移动的文件仍在废纸篓中。" }
        } catch {
            warning = error.localizedDescription
            if automatic { retryAfter = .now.advanced(by: checkInterval) }
        }
    }

    private func showProgress(_ count: Int, total: Int, automatic: Bool) {
        message = automatic ? "正在自动清理，已检查 \(count) 张…" : "正在移到废纸篓 · \(count) / \(total)"
    }

    static func size(_ bytes: Int64) -> String {
        if bytes >= LockScreenCachePolicy.gibibyte { return "\(LockScreenCachePolicy.number(bytes)) GiB" }
        let mib = bytes >= 1_048_576
        let amount = Double(bytes) / (mib ? 1_048_576 : 1_024)
        return amount.formatted(.number.precision(.fractionLength(0...1))) + (mib ? " MiB" : " KiB")
    }
}
