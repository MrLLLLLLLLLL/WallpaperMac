import AppKit
import SwiftUI
@testable import WallpaperMac
import WallpaperMacCore

@MainActor
enum CacheProbe {
    struct Problem: LocalizedError {
        var errorDescription: String?
        init(_ value: String) { errorDescription = value }
    }

    static func check(_ test: Bool, _ why: String) throws {
        if !test { throw Problem(why) }
    }

    static func wait(_ why: String, _ test: () -> Bool) async throws {
        let until = ContinuousClock.now.advanced(by: .seconds(12))
        while !test() {
            if ContinuousClock.now >= until { throw Problem(why) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    static func populate(_ home: URL, from: Int, count: Int) throws {
        let image = LockScreenStorage.systemImageCache(under: home)
        let aerial = LockScreenStorage.systemAerialCache(under: home)
        for directory in [image, aerial] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        // 256x128, 32 bpp, 131126 bytes.
        var bitmap = Data(repeating: 0, count: 131_126)
        for (index, value) in [(0, 0x42), (1, 0x4d), (2, 54), (4, 2), (10, 54), (14, 40), (19, 1),
                               (22, 128), (26, 1), (28, 32)] { bitmap[index] = UInt8(value) }
        for i in from..<(from + count) {
            let time = Date(timeIntervalSinceReferenceDate: 700_000_000 + Double(i))
            let name = String(format: "%064llx-2560-1440-0-%016llx.bmp", Int64(1), time.timeIntervalSinceReferenceDate.bitPattern)
            let url = (i.isMultiple(of: 2) ? image : aerial).appendingPathComponent(name)
            try bitmap.write(to: url)
        }
    }

    static func run(home: URL) async throws {
        let domain = "WallpaperMac.CacheProbe.\(UUID())"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let fm = FileManager.default
        let now = Date().addingTimeInterval(7200)
        let trash = home.appendingPathComponent("Trash")
        try fm.createDirectory(at: trash, withIntermediateDirectories: true)
        func make(_ interval: Duration = .seconds(60)) -> LockScreenCacheController {
            LockScreenCacheController(defaults: defaults, home: home, checkInterval: interval, writeDelay: .milliseconds(100),
                now: { now }, desktops: { [] }, trash: { url in
                    try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
                })
        }
        let initial = LockScreenCachePolicy.load(from: defaults)
        try check(!initial.enabled && initial.maximum == "5" && initial.target == "4", "initial opt-in must be off")
        for (high, low) in [("", "1"), ("0", "0"), ("-1", "0"), ("2", "2.0"), ("1", "1.5"), ("nan", "0"),
                            ("50000000000000000", "1"), ("1", "-0.5"), ("1", "0.9999"), ("2", "1.2.3")] {
            try check(LockScreenCachePolicy(maximum: high, target: low, enabled: true) == nil, "invalid thresholds accepted")
        }
        defaults.set(["enabled": true, "maximumGiB": "1", "targetGiB": "42"], forKey: SettingsKey.lockScreenCachePolicy)
        try check(LockScreenCachePolicy.load(from: defaults) == initial, "malformed preference failed open")
        defaults.set(["enabled": 1, "maximumGiB": "5", "targetGiB": "2"], forKey: SettingsKey.lockScreenCachePolicy)
        try check(LockScreenCachePolicy.load(from: defaults) == initial, "integer incorrectly granted consent")
        let manual = LockScreenCachePolicy(maximum: "0,002", target: "0.001", enabled: false)!
        let enabled = LockScreenCachePolicy(maximum: "0.002", target: "0.001", enabled: true)!
        try populate(home, from: 0, count: 20)
        let manager = make()
        manager.start()
        manager.save(manual)
        manager.wallpaperDidChange()
        manager.checkAutomatically()
        try await Task.sleep(for: .milliseconds(200))
        try check(manager.lastChecked == nil && LockScreenCachePolicy.load(from: defaults) == manual, "disabled schedule fired")
        manager.preview()
        try await wait("preview did not finish") { manager.activity == nil }
        try check(manager.previewPlan?.fileCount == 14, "two-extension preview before auto cleanup")
        manager.previewPlan = nil
        try check(try fm.contentsOfDirectory(atPath: trash.path).isEmpty, "cancel moved a file")
        manager.save(enabled)
        try await wait("opt-in did not trigger") { manager.activity == nil }
        let first = try await LockScreenCacheCleanup.preview(under: home, protecting: [], now: now)
        let after = first.summary.combined.allocatedBytes ?? .max
        try check(after <= enabled.limits.targetBytes && first.fileCount == 1, "custom cleanup target not applied: \(after) \(manager.message ?? "")")
        try check(try fm.contentsOfDirectory(atPath: trash.path).isEmpty, "background cleanup cannot silently fill the Trash")
        var measurements = 0
        manager.onMeasurement = { _ in measurements += 1 }
        try populate(home, from: 20, count: 15)
        for _ in 0..<20 { manager.wallpaperDidChange() }
        manager.panelClosed()
        try await wait("post-write checks not coalesced or tied to UI") { manager.activity == nil && measurements >= 2 }
        try check(measurements == 2, "one before and one after a batch")
        try populate(home, from: 35, count: 20)
        manager.preview()
        try await wait("waiting for manual confirmation") { manager.previewPlan != nil && manager.activity == nil }
        manager.checkAutomatically()
        try check(manager.activity == nil, "automatic cleanup overlapped a manual preview")
        manager.moveToTrash(manager.previewPlan!)
        try await wait("manual cleanup did not complete") { manager.activity == nil }
        try check(try fm.contentsOfDirectory(atPath: trash.path).count == 21, "manual selection bypassed the requested Trash")
        manager.shutdown()

        try populate(home, from: 55, count: 25)
        let restarted = make(.milliseconds(500))
        try check(restarted.policy == enabled, "settings lost on restart")
        restarted.start()
        try await wait("startup cleanup did not complete") { restarted.activity == nil && restarted.summary?.candidateCount == 1 }
        try populate(home, from: 80, count: 24)
        try await wait("periodic fallback did not run") {
            guard restarted.activity == nil else { return false }
            let count = (try? fm.contentsOfDirectory(atPath: LockScreenStorage.systemAerialCache(under: home).path).count) ?? 100
            return count <= 4
        }
        restarted.shutdown()

        let stopped = make()
        try populate(home, from: 104, count: 20)
        let beforeStop = try await LockScreenCacheCleanup.preview(under: home, protecting: [], now: now)
        stopped.start()
        stopped.stop()
        try await wait("cancel never returned") { stopped.activity == nil }
        let afterStop = try await LockScreenCacheCleanup.preview(under: home, protecting: [], now: now)
        try check(beforeStop.summary == afterStop.summary && !LockScreenCachePolicy.load(from: defaults).enabled,
                  "stop did not persist or cancelled cleanup removed pictures")
        stopped.save(LockScreenCachePolicy(maximum: "0.001", target: "0", enabled: true)!)
        try await wait("lower target did not run") { stopped.activity == nil }
        try check(stopped.summary?.candidateCount == 0 && stopped.message?.contains("未降到目标值") == true,
                  "protected floor should be explained")
        stopped.shutdown()
        print("LOCK SCREEN CACHE OPT-IN, TARGETS, PERSISTENCE, ROTATION, TIMER, MANUAL EXCLUSION AND STOP PASSED")
    }

    // Exercise real editors and confirmation sheets in our own offscreen
    // window. Never inject keyboard or mouse events into another application.
    static func testSettings(home: URL) async throws {
        let domain = "WallpaperMac.CacheUI.\(UUID())"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        try populate(home, from: 0, count: 20)
        let now = Date().addingTimeInterval(7200)
        let controller = LockScreenCacheController(defaults: defaults, home: home, now: { now }, desktops: { [] },
                                                   trash: { _ in throw Problem("unexpected move after cancel") })
        controller.start()
        defer { controller.shutdown() }
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 491, height: 540),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let view = NSHostingView(rootView: LockScreenCacheUsageView(controller: controller).padding(14))
        window.contentView = view
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        func controls(_ view: NSView) -> [NSControl] {
            if let control = view as? NSControl { return [control] }
            return view.subviews.flatMap { controls($0) }
        }
        func edit(_ index: Int, _ value: String, submit: Bool = false) async throws {
            let fields = controls(view).compactMap { $0 as? NSTextField }.filter(\.isEditable)
            try check(fields.count == 2, "both editable thresholds must be present")
            let field = fields[index]
            try check(window.makeFirstResponder(field), "cannot focus limit editor")
            guard let editor = field.currentEditor() as? NSTextView else { throw Problem("no limit editor") }
            editor.selectAll(nil)
            editor.insertText(value, replacementRange: editor.selectedRange())
            if submit { editor.insertNewline(nil) } else { window.makeFirstResponder(nil) }
            try await Task.sleep(for: .milliseconds(150))
        }
        func respond(_ title: String) async throws {
            try await wait("no confirmation for \(title)") { window.attachedSheet != nil }
            guard let content = window.attachedSheet?.contentView,
                  let button = controls(content).compactMap({ $0 as? NSButton }).first(where: { $0.title == title })
            else { throw Problem("confirmation missing \(title)") }
            button.performClick(nil)
            try await wait("confirmation still pending") { window.attachedSheet == nil && controller.activity == nil }
        }
        try await wait("cache panel never measured") { controller.summary != nil && controller.activity == nil }
        guard let toggle = controls(view).compactMap({ $0 as? NSSwitch }).first else { throw Problem("no automatic switch") }
        try await edit(0, "3", submit: true)
        try check(!toggle.isEnabled && controller.policy == .initial, "invalid target permitted cleanup")
        try await edit(0, "10")
        try await edit(1, "6", submit: true)
        try check(controller.policy == LockScreenCachePolicy(maximum: "10", target: "6", enabled: false),
                  "editing limits must not implicitly enable cleanup")
        toggle.performClick(nil)
        try await respond("取消")
        try check(!controller.policy.enabled, "cancel enabled cleanup")
        toggle.performClick(nil)
        try await respond("保存并自动清理")
        try check(controller.policy.enabled, "switch did not enable cleanup")
        try await edit(1, "1.25", submit: true)
        try await respond("取消")
        try check(controller.policy.target == "6", "cancel changed active target")
        try await edit(0, "3.5", submit: true)
        try await respond("保存并自动清理")
        try check(LockScreenCachePolicy.load(from: defaults) == LockScreenCachePolicy(maximum: "3.5", target: "1.25", enabled: true),
                  "both user-defined thresholds must survive a reload")
        controller.preview()
        try await respond("取消")
        try check(controller.previewPlan == nil && controller.summary?.candidateCount == 14,
                  "manual preview cancellation lost images")
        print("LOCK SCREEN CACHE EDITORS, VALIDATION, BOTH CONFIRMATIONS AND SAVED THRESHOLDS PASSED")
    }
}
