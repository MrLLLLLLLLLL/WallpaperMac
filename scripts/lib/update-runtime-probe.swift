import AppKit
import Foundation
import SwiftUI
import WallpaperMacCore
@testable import WallpaperMac

private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private func require(_ value: Bool, _ message: String) throws {
    if !value { throw Failure(message) }
}

private final class ReleaseProtocol: URLProtocol {
    enum Reply { case ok(Data), unchanged, offline, hold, limited }
    private static let lock = NSLock()
    private static var reply = Reply.hold
    private static var count = 0
    static func set(_ next: Reply) { lock.withLock { reply = next } }
    static var requests: Int { lock.withLock { count } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let reply = Self.lock.withLock { Self.count += 1; return Self.reply }
        let status: Int
        var body = Data()
        var headers = ["ETag": "\"test\""]
        switch reply {
        case .ok(let data): status = 200; body = data
        case .unchanged: status = request.value(forHTTPHeaderField: "If-None-Match") == "\"test\"" ? 304 : 412
        case .limited: status = 429; headers = ["Retry-After": "3600"]
        case .hold: return
        case .offline:
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main
@MainActor
private enum Probe {
    static func main() async {
        do {
            try await run()
            print("UPDATE_RUNTIME_TEST_PASSED")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }

    static func wait(_ reason: String, until condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw Failure("Timed out: \(reason)")
    }

    static func release(_ version: String, notes: String, omitting: String? = nil) throws -> Data {
        let suffixes = ["macOS.zip", "macOS.zip.sig", "SHA256SUMS.txt"]
        let assets = suffixes.filter { $0 != omitting }.map { suffix -> [String: Any] in
            let name = "WallpaperMac-v\(version)-\(suffix)"
            return ["name": name, "size": 23873494, "browser_download_url": "https://github.com/mock/releases/download/v\(version)/\(name)"]
        }
        return try JSONSerialization.data(withJSONObject: [
            "tag_name": "v\(version)", "published_at": "2026-12-22T21:37:57Z",
            "body": notes, "assets": assets
        ])
    }

    static func run() async throws {
        let domain = ProcessInfo.processInfo.processName
        let prefix = "WallpaperMac.UpdateProbe."
        guard let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"],
              home.contains("wallpapermac-update-test."), home == ProcessInfo.processInfo.environment["HOME"],
              domain.hasPrefix(prefix), UUID(uuidString: String(domain.dropFirst(prefix.count))) != nil,
              Bundle.main.bundleIdentifier == nil else {
            throw Failure("Run via scripts/update-runtime-test.sh to isolate preferences")
        }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let defaults = UserDefaults.standard
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(true, forKey: SettingsKey.autoCheckUpdates)
        defaults.set(false, forKey: SettingsKey.autoInstallUpdates)
        defaults.set(true, forKey: SettingsKey.updateNotifications)
        try require(defaults.persistentDomain(forName: domain)?[SettingsKey.updateNotifications] as? Bool == true,
                    "incorrect defaults domain")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReleaseProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let checker = UpdateChecker(currentVersion: "0.3.11", session: session)
        var now = Date()
        var messages: [String] = []
        var deliveryWorks = false
        func newService() -> UpdateService {
            UpdateService(defaults: defaults, clock: { now }, checker: checker, notify: { version in
                if deliveryWorks { messages.append(version) }
                return deliveryWorks
            }, clearNotification: {})
        }
        let service = newService()
        let changelog = try String(contentsOfFile: "CHANGELOG.md", encoding: .utf8)
        guard let legacy = changelog.components(separatedBy: "## [0.3.12]").dropFirst().first?
            .components(separatedBy: "## [0.3.11]").first else { throw Failure("missing legacy changelog") }
        var first = try release("0.3.12", notes: legacy.components(separatedBy: "\n").dropFirst().joined(separator: "\n"))
        if CommandLine.arguments.count > 2 {
            first = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
        }
        ReleaseProtocol.set(.ok(first))
        service.updateAutomaticPreferences(observeSystemEvents: false)
        service.updateAutomaticPreferences(observeSystemEvents: false)
        service.scheduleCheck(.resume)
        try await wait("startup check") { !service.isBusy }
        guard case .available(let update) = service.phase else {
            throw Failure("startup: \(service.phase) requests=\(ReleaseProtocol.requests) message=\(service.checkMessage ?? "-")")
        }
        try require(update.version == "0.3.12", "incorrect release")
        try require(ReleaseProtocol.requests == 1 && messages.isEmpty, "overlapping requests or spurious delivery")
        let sections = update.notes.blocks.filter { $0.kind == .heading(3) }
        try require(sections.count == 3, "legacy Markdown heading count")
        try await Task.sleep(for: .milliseconds(80))
        deliveryWorks = true
        service.updateNotificationPreference()
        try await wait("post notification after granting permission") { messages == ["0.3.12"] }
        ReleaseProtocol.set(.unchanged)
        now.addTimeInterval(301)
        service.scheduleCheck()
        try require(service.phase == .available(update), "badge disappeared during a background request")
        try await wait("304") { !service.isBusy }
        try require(service.checkMessage == nil && messages.count == 1 && service.phase == .available(update), "304 repeated or lost a notification")
        print("PASS: startup, coalescing, 304, notification permission retry and deduplication")
        if CommandLine.arguments.count > 1 {
            try await snapshots(of: service, to: URL(fileURLWithPath: CommandLine.arguments[1]))
        }

        ReleaseProtocol.set(.offline)
        now.addTimeInterval(301)
        service.scheduleCheck()
        try await wait("network error") { !service.isBusy }
        try require(service.phase == .available(update) && service.checkMessage != nil, "network error erased an update")
        service.networkChanged(online: false)
        now.addTimeInterval(500)
        service.scheduleCheck(.resume)
        try require(!service.isChecking, "wake started an offline request")
        ReleaseProtocol.set(.unchanged)
        service.networkChanged(online: true)
        try await wait("network recovery") { !service.isBusy && service.checkMessage == nil }
        service.dismissPrompt()
        now.addTimeInterval(301)
        service.scheduleCheck()
        try await wait("deferral") { !service.isBusy }
        try require(service.phase == .idle, "deferred prompt reappeared on next check")
        defaults.set(false, forKey: SettingsKey.autoCheckUpdates)
        service.updateAutomaticPreferences()
        defaults.set(true, forKey: SettingsKey.autoCheckUpdates)
        now.addTimeInterval(301)
        let second = newService()
        ReleaseProtocol.set(.ok(first))
        second.updateAutomaticPreferences(observeSystemEvents: false)
        try await wait("relaunch") { !second.isBusy }
        try require(second.phase == .idle && messages.count == 1, "restart forgot the deferral")
        defaults.set(true, forKey: SettingsKey.autoInstallUpdates)
        second.scheduleCheck(.manual)
        try await wait("manual check") { !second.isBusy }
        try require(second.phase == .available(update), "manual check did not display the deferred release")
        defaults.set(false, forKey: SettingsKey.autoInstallUpdates)
        print("PASS: offline recovery, persisted deferral and manual check without installation")

        ReleaseProtocol.set(.unchanged)
        now.addTimeInterval(86_400)
        second.scheduleCheck()
        try await wait("snooze expired") { messages == ["0.3.12", "0.3.12"] }
        now.addTimeInterval(301)
        second.scheduleCheck()
        try await wait("next poll after reminder") { !second.isBusy }
        try require(messages.count == 2, "reminder repeated on the next poll")
        print("PASS: reminder resumes once after 24 hours")

        let markdown = """
        ### 添加了新的功能：
        - **自动检查**支持 [查看发布记录](https://github.com/MrLLLLLLLLLL/WallpaperMac/releases)。
          - 仅提醒一次。

        ### 修复了已知问题：
        无

        ### 优化了使用体验：
        1. 使用 `ETag` 减少传输。
        2. 更新后重启。
        > 支持引用和代码。
        """
        defaults.set(true, forKey: SettingsKey.autoInstallUpdates)
        for missing in ["macOS.zip.sig", "SHA256SUMS.txt"] {
            now.addTimeInterval(301)
            ReleaseProtocol.set(.ok(try release("0.3.13", notes: markdown, omitting: missing)))
            second.scheduleCheck()
            try await wait("staged release") { !second.isBusy }
            guard case .available(let partial) = second.phase, partial.version == "0.3.13",
                  !partial.hasVerificationAssets else { throw Failure("incomplete release not detected") }
            second.installUpdate(partial)
            try require(!second.isBusy && messages.count == 2 && second.retryUpdate == nil &&
                        defaults.string(forKey: SettingsKey.automaticUpdateBlockedVersion) == nil,
                        "incomplete release triggered an alert or install")
        }
        defaults.set(false, forKey: SettingsKey.autoInstallUpdates)
        now.addTimeInterval(301)
        ReleaseProtocol.set(.ok(try release("0.3.13", notes: markdown)))
        second.scheduleCheck(.resume)
        try await wait("new version alert") { messages == ["0.3.12", "0.3.12", "0.3.13"] }
        print("PASS: incomplete releases wait for both verification assets")
        guard case .available(let newer) = second.phase, newer.version == "0.3.13" else { throw Failure("newer release missing") }
        if CommandLine.arguments.count > 1 {
            try await snapshots(of: second, to: URL(fileURLWithPath: CommandLine.arguments[1]), short: true)
        }
        ReleaseProtocol.set(.hold)
        now.addTimeInterval(301)
        second.scheduleCheck()
        try require(second.isChecking, "expected a pending check")
        defaults.set(false, forKey: SettingsKey.autoCheckUpdates)
        second.updateAutomaticPreferences()
        try await Task.sleep(for: .milliseconds(100))
        try require(!second.isBusy && second.phase == .available(newer), "disable did not cancel a pending check safely")
        now.addTimeInterval(301)
        second.scheduleCheck(.resume)
        try require(!second.isBusy, "disabled schedule still active")
        defaults.set(true, forKey: SettingsKey.autoCheckUpdates)
        ReleaseProtocol.set(.limited)
        second.updateAutomaticPreferences(observeSystemEvents: false)
        try await wait("server deadline") { !second.isBusy }
        let count = ReleaseProtocol.requests
        second.scheduleCheck(.manual)
        try require(!second.isChecking && second.checkMessage != nil && ReleaseProtocol.requests == count, "manual check ignored server delay")
        now.addTimeInterval(3599)
        second.scheduleCheck(.reconnect)
        second.scheduleCheck(.resume)
        try require(!second.isChecking && ReleaseProtocol.requests == count, "server delay expired early")
        now.addTimeInterval(1)
        ReleaseProtocol.set(.unchanged)
        second.scheduleCheck()
        try await wait("rate limit expired") { !second.isBusy && second.checkMessage == nil }
        try require(ReleaseProtocol.requests == count + 1, "missed server reset")
        defaults.set(false, forKey: SettingsKey.autoCheckUpdates)
        second.updateAutomaticPreferences()
        print("PASS: newer release, cancellation, re-enable and rate-limit handling")

        // Use real time for one short wait, exercising the actual one-shot
        // timer rather than asking the service to poll at a simulated deadline.
        defaults.set(true, forKey: SettingsKey.autoCheckUpdates)
        let schedule = UpdateCheckSchedule(lastAttempt: Date().addingTimeInterval(0.35 - UpdateCheckSchedule.interval))
        defaults.set(try JSONEncoder().encode(schedule), forKey: SettingsKey.updateSchedule)
        let timerService = UpdateService(defaults: defaults, checker: checker,
                                         notify: { _ in false }, clearNotification: {})
        ReleaseProtocol.set(.ok(try release("0.3.11", notes: "")))
        timerService.scheduleCheck()
        try require(!timerService.isBusy, "timer fired synchronously")
        try await wait("one-shot timer") { timerService.phase == .upToDate("0.3.11") }
        defaults.set(false, forKey: SettingsKey.autoCheckUpdates)
        timerService.updateAutomaticPreferences()
        print("PASS: scheduled timer launches a real check")
    }

    static func snapshots(of service: UpdateService, to directory: URL, short: Bool = false) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let controller = SettingsWindowController(updateService: service)
        controller.showUpdates()
        guard let window = controller.window, let view = window.contentView else { throw Failure("missing settings window") }
        window.setContentSize(NSSize(width: 820, height: 700))
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        for theme in short ? [.darkroom, .morning] : AppThemeDefinition.all {
            ThemeStore.shared.select(theme)
            try await Task.sleep(for: .milliseconds(250))
            view.layoutSubtreeIfNeeded()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw Failure("no bitmap") }
            view.cacheDisplay(in: view.bounds, to: rep)
            guard let data = rep.representation(using: .png, properties: [:]), data.count > 10000 else {
                throw Failure("blank settings capture")
            }
            let name = (short ? "markdown-" : "updates-") + theme.id + ".png"
            try data.write(to: directory.appendingPathComponent(name))
            print("PASS: \(name) \(rep.pixelsWide)x\(rep.pixelsHigh)")
        }
    }
}
