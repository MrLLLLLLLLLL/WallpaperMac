import Foundation
import WallpaperMacCore

func testUpdateScheduleAndNetworkRecovery() throws {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    var schedule = UpdateCheckSchedule()
    try expect(schedule.deadline(now: start, trigger: .resume), equals: start, "first launch")
    schedule.recordSuccess(at: start, notBefore: nil)
    try expect(schedule.deadline(now: start, trigger: .periodic), equals: start.addingTimeInterval(300), "normal cadence")
    try expect(schedule.deadline(now: start, trigger: .resume), equals: start.addingTimeInterval(60), "rapid relaunch")
    let wake = start.addingTimeInterval(90)
    try expect(schedule.deadline(now: wake, trigger: .resume), equals: wake, "wake up before the timer")
    try expect(schedule.deadline(now: wake, trigger: .reconnect), equals: wake, "reconnected before the timer")
    for delay in [60, 120, 240, 480, 960, 1920, 3600, 3600] {
        schedule.recordFailure(at: start, error: UpdateCheckError.network("offline"))
        try expect(schedule.deadline(now: start, trigger: .periodic),
                   equals: start.addingTimeInterval(Double(delay)), "bounded exponential backoff")
    }
    try expect(schedule.deadline(now: wake, trigger: .reconnect), equals: wake, "network recovery bypasses network backoff")
    try expect(schedule.deadline(now: wake, trigger: .resume), equals: start.addingTimeInterval(3600), "wake respects failures")
    schedule.recordSuccess(at: wake, notBefore: nil)
    try expect(schedule.deadline(now: wake, trigger: .periodic), equals: wake.addingTimeInterval(300), "success resets retries")
    try expect(schedule.deadline(now: start, trigger: .periodic), equals: start, "future activity after a clock change")
}

func testUpdateRateLimitPersistence() throws {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let reset = start.addingTimeInterval(900)
    var schedule = UpdateCheckSchedule()
    schedule.recordFailure(at: start, error: UpdateCheckError.retryAfter(reset))
    let restored = try JSONDecoder().decode(UpdateCheckSchedule.self, from: JSONEncoder().encode(schedule))
    for trigger in [UpdateCheckSchedule.Trigger.manual, .reconnect, .resume, .periodic] {
        try expect(restored.deadline(now: start, trigger: trigger), equals: reset, "all checks must respect the server limit")
    }
    schedule.recordSuccess(at: start, notBefore: reset)
    try expect(schedule.deadline(now: start, trigger: .periodic), equals: reset, "last available request consumed")
    schedule.recordFailure(at: reset, error: UpdateCheckError.rateLimited)
    try expect(schedule.deadline(now: reset, trigger: .manual), equals: reset.addingTimeInterval(60), "limits without headers")
}

func testUpdateRateLimitHeaders() throws {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    func deadline(_ code: Int, _ headers: [String: String]) -> Date? {
        let response = HTTPURLResponse(url: URL(string: "https://example.com")!, statusCode: code,
                                       httpVersion: nil, headerFields: headers)!
        return UpdateChecker.retryDate(response: response, now: start)
    }
    try expect(deadline(200, ["X-RateLimit-Remaining": "14", "X-RateLimit-Reset": "1800000700"]) == nil,
               "a normal quota window is not a lockout")
    try expect(deadline(304, ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1800000700"]),
               equals: start.addingTimeInterval(700), "cache hits can exhaust anonymous quota")
    try expect(deadline(403, ["retry-after": "90", "x-ratelimit-reset": "1800000700", "x-ratelimit-remaining": "0"]),
               equals: start.addingTimeInterval(700), "use the later server deadline")
    try expect(deadline(429, ["Retry-After": "120"]), equals: start.addingTimeInterval(120), "delta seconds")
    let date = deadline(503, ["Retry-After": "Fri, 01 Jan 2027 00:00:00 GMT"])
    try expect(date == nil, "expired HTTP dates should not lock out checks")
    try expect(deadline(503, ["Retry-After": "Sat, 01 Jan 2028 00:00:00 GMT"]),
               equals: Date(timeIntervalSince1970: 1_830_297_600), "HTTP dates")
}

func testUpdateETagRevalidation() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [UpdateDownloadMockURLProtocol.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let checker = UpdateChecker(currentVersion: "1.0.0", session: session)
    let payload = Data(#"{"tag_name":"v1.1.0","body":"Release notes","assets":[{"name":"WallpaperMac-v1.1.0-macOS.zip","browser_download_url":"https://github.com/o/r/releases/download/v1.1.0/WallpaperMac-v1.1.0-macOS.zip"}]}"#.utf8)
    let tag = #"W/"previous""#
    UpdateDownloadMockURLProtocol.install { request in
        .init(statusCode: request.value(forHTTPHeaderField: "If-None-Match") == nil ? 200 : 400,
              headers: ["ETag": tag], body: payload)
    }
    let first = try await checker.fetch(previous: nil)
    UpdateDownloadMockURLProtocol.install { request in
        .init(statusCode: request.value(forHTTPHeaderField: "If-None-Match") == tag ? 304 : 400,
              headers: [:], body: Data())
    }
    let cached = try await checker.fetch(previous: first)
    try expect(cached.result, equals: first.result, "304 reuses the parsed release")
    let cachedAgain = try await checker.fetch(previous: cached)
    try expect(cachedAgain.result, equals: first.result, "304 without ETag retains the old validator")
    UpdateDownloadMockURLProtocol.install { request in
        .init(statusCode: request.value(forHTTPHeaderField: "If-None-Match") == nil ? 200 : 400,
              headers: [:], body: payload)
    }
    let newApp = UpdateChecker(currentVersion: "1.1.0", session: session)
    let changed = try await newApp.fetch(previous: cached)
    try expect(changed.result, equals: .upToDate(currentVersion: "1.1.0"), "another running version cannot reuse a cached decision")
    let other = UpdateChecker(currentVersion: "1.0.0", repository: "another/repo", session: session)
    _ = try await other.fetch(previous: first)
    UpdateDownloadMockURLProtocol.install { _ in .init(statusCode: 304, headers: [:], body: Data()) }
    do {
        _ = try await checker.fetch(previous: nil)
        throw TestFailure(message: "unexpected 304 must not become an up-to-date result")
    } catch UpdateCheckError.invalidResponse {}
    UpdateDownloadMockURLProtocol.install { _ in .init(statusCode: 429, headers: ["Retry-After": "360"], body: Data()) }
    do {
        _ = try await checker.fetch(previous: first, now: { Date(timeIntervalSince1970: 10) })
        throw TestFailure(message: "429 must return a deadline")
    } catch UpdateCheckError.retryAfter(let date) {
        try expect(date, equals: Date(timeIntervalSince1970: 370), "propagate rate limit to the scheduler")
    }
}

func testUpdateReminderPersistence() throws {
    let now = Date()
    var reminder = UpdateReminder()
    try expect(reminder.shouldNotify("1.0", now: now), "new versions should notify")
    reminder.markNotified("1.0")
    reminder.deferPrompt(for: "1.1", now: now)
    reminder.deferInstallRetry(for: "1.2", now: now)
    let restored = try JSONDecoder().decode(UpdateReminder.self, from: JSONEncoder().encode(reminder))
    try expect(!restored.shouldNotify("1.0", now: now), "notification deduplication after restart")
    try expect(!restored.shouldNotify("1.1", now: now.addingTimeInterval(86399)), "defer the current version")
    try expect(restored.shouldNotify("1.1", now: now.addingTimeInterval(86400)), "resume after 24 hours")
    try expect(!restored.canAttemptInstall("1.1", now: now), "respect the deferral for automatic installs")
    try expect(!restored.canAttemptInstall("1.2", now: now.addingTimeInterval(300)), "do not redownload at every poll")
    try expect(restored.canAttemptInstall("1.2", now: now.addingTimeInterval(1800)), "later download retry")
    try expect(restored.canAttemptInstall("1.3", now: now), "newer releases bypass old retry limits")
    try expect(restored.shouldNotify("1.3", now: now), "a newer version can be announced immediately")
}

func testUpdateReminderAfterSnooze() throws {
    let now = Date()
    var reminder = UpdateReminder()
    reminder.markNotified("1.0.0")
    reminder.deferPrompt(for: "1.0.0", now: now)
    var restored = try JSONDecoder().decode(UpdateReminder.self, from: JSONEncoder().encode(reminder))
    try expect(!restored.shouldNotify("1.0.0", now: now.addingTimeInterval(86_399)), "no early repeat")
    try expect(restored.shouldNotify("1.0.0", now: now.addingTimeInterval(86_400)), "repeat a previously sent alert")
    restored.markNotified("1.0.0")
    try expect(!restored.shouldNotify("1.0.0", now: now.addingTimeInterval(86_701)), "only one repeat")
}

func testReleaseNotesLegacySections() throws {
    let source = """
    添加了新的功能：
    - 记录到 `playback-state.backup.json`。

    修复了已知问题：
    无

    优化了使用体验：
    - **启动**时不弹窗。
    """
    let blocks = ReleaseNotes(markdown: source).blocks
    try expect(blocks.count, equals: 6, "three legacy sections")
    for i in [0, 2, 4] { try expect(blocks[i].kind, equals: .heading(3), "legacy heading") }
    try expect(String(blocks[3].text.characters), equals: "无", "empty section preserved")
    try expect(blocks[1].text.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true }, "inline code")
    try expect(blocks[5].text.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }, "bold")
    try expect(ReleaseNotes(markdown: " \n ").blocks.isEmpty, "empty release")
}

func testReleaseNotesMarkdown() throws {
    let source = """
    ## 新版本
    1. 第一项
       - 子项目
    2. 第二项

    > 引用

    ~~~swift
    添加了新的功能：
    ~~~

    ---

    | 版本 | 日期 |
    | --- | --- |
    | 1.0 | 今天 |
    """
    let blocks = ReleaseNotes(markdown: source).blocks
    try expect(blocks.count, equals: 8, "ordered list, nested item, quote, code, divider, table")
    try expect(blocks[0].kind, equals: .heading(2), "heading level")
    try expect(blocks[1].marker, equals: "1.", "first ordered item")
    try expect(blocks[2].depth, equals: 2, "nested item depth")
    try expect(blocks[2].marker, equals: "•", "nested bullet")
    try expect(blocks[3].marker, equals: "2.", "continue ordered markers")
    try expect(blocks[4].quoted, "quoted text")
    try expect(blocks[5].kind, equals: .code, "do not reinterpret code as a legacy header")
    try expect(blocks[6].kind, equals: .divider, "thematic break")
    guard case .table(let rows) = blocks[7].kind else { throw TestFailure(message: "table lost") }
    try expect(rows.count, equals: 2, "table header and body")
    try expect(String(rows[1][0].characters), equals: "1.0", "table contents")
}

func testReleaseNotesLimitLinksAndImages() throws {
    let source = """
    [详情](https://github.com/) [本机](file:///tmp/read) [程序](wallpaper://restart)
    [点按](javascript:alert) ![预览](https://example.com/example.png) [相对地址](./file.md)
    """
    let blocks = ReleaseNotes(markdown: source).blocks
    let links = blocks.flatMap { $0.text.runs.compactMap(\.link) }
    try expect(links.map(\.absoluteString), equals: ["https://github.com/"], "keep only safe web links")
    try expect(!blocks.contains { $0.text.runs.contains { $0.imageURL != nil } }, "no remote image requests")
    try expect(!ReleaseNotes.isWebLink(URL(string: "https://a@b.example/path")!), "reject embedded credentials")
    try expect(blocks.contains { String($0.text.characters).contains("预览") }, "image description retained")
}
