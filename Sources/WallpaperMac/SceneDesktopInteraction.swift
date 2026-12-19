import AppKit
import ApplicationServices
import Combine
import SwiftUI
import WallpaperMacCore

/// Routes only empty-desktop left clicks to scenes. The scene stays below Finder's icons;
/// consuming the original event prevents Dock's click-to-reveal-desktop gesture.
final class SceneDesktopInteraction: ObservableObject {
    static let shared = SceneDesktopInteraction()

    @Published private(set) var hasPermission = AXIsProcessTrusted()
    @Published private(set) var isEventTapRunning = false
    @Published private(set) var isWaitingForAuthorization = false
    private struct PointerSample {
        var location: NSPoint?
        var count = 0
    }

    @Published private var displayedPointer = PointerSample()
    var lastPointerLocation: NSPoint? { displayedPointer.location }
    var pointerEventCount: Int { displayedPointer.count }
    @Published private(set) var lastVerificationNote: String?

    private let views = NSHashTable<WallpaperContentView>.weakObjects()
    private var pointerMonitor: Any?
    private var localPointerMonitor: Any?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private weak var draggingView: WallpaperContentView?
    private weak var monitoredPressView: WallpaperContentView?
    private var consumesGesture = false
    private var activationObserver: NSObjectProtocol?
    private var permissionPollTimer: Timer?
    private var settingsPanelObservers = 0
    private var latestPointer = PointerSample()
    private let pointerUpdates = PassthroughSubject<Void, Never>()
    private var pointerSubscription: AnyCancellable?
    private let diagnosticsEnabled = ProcessInfo.processInfo.environment["WALLPAPERMAC_SCENE_INPUT_DIAGNOSTICS"] == "1"

    var hasActiveSceneInput: Bool {
        views.allObjects.contains { $0.acceptsSceneDesktopInput }
    }

    var permissionSnapshot: ScenePermissionSnapshot {
        ScenePermissionSnapshot(
            trusted: hasPermission,
            waiting: isWaitingForAuthorization,
            hasActiveScene: hasActiveSceneInput,
            eventTapRunning: isEventTapRunning
        )
    }

    private init() {
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.refresh() }
    }

    func register(_ view: WallpaperContentView) {
        views.add(view)
        refresh()
        updatePermissionPolling()
    }

    func unregister(_ view: WallpaperContentView) {
        views.remove(view)
        if draggingView === view { draggingView = nil }
        if monitoredPressView === view { monitoredPressView = nil }
        refresh()
        updatePermissionPolling()
    }

    /// Keeps a 1-second permission check alive while Settings is open or a Scene is on screen.
    /// Granting or revoking Accessibility in System Settings then takes effect without relaunching.
    func beginSettingsMonitoring() {
        settingsPanelObservers += 1
        if pointerSubscription == nil {
            displayedPointer = latestPointer
            // Limit SwiftUI work only. The last move in a burst must reach the
            // panel even if the mouse stops before the next sampling interval.
            pointerSubscription = pointerUpdates
                .throttle(for: .milliseconds(100), scheduler: DispatchQueue.main, latest: true)
                .sink { [weak self] in
                    guard let self, self.settingsPanelObservers > 0 else { return }
                    self.displayedPointer = self.latestPointer
                }
        }
        refresh()
        updatePermissionPolling()
    }

    func endSettingsMonitoring() {
        settingsPanelObservers = max(0, settingsPanelObservers - 1)
        if settingsPanelObservers == 0 { pointerSubscription = nil }
        updatePermissionPolling()
    }

    private func updatePermissionPolling() {
        let needed = settingsPanelObservers > 0 || hasActiveSceneInput || isWaitingForAuthorization
        if needed, permissionPollTimer == nil {
            let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                self?.pollPermissionAndTapHealth()
            }
            RunLoop.main.add(timer, forMode: .common)
            permissionPollTimer = timer
        } else if !needed, let timer = permissionPollTimer {
            timer.invalidate()
            permissionPollTimer = nil
        }
    }

    private func pollPermissionAndTapHealth() {
        let trusted = AXIsProcessTrusted()
        if trusted != hasPermission {
            refresh()
            return
        }
        if trusted, !consumesGesture {
            let tapHealthy = tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false
            if tap != nil && !tapHealthy {
                stopEventTap()
                refresh()
            } else if tap == nil && hasActiveSceneInput {
                refresh()
            }
        }
    }

    /// Actively verifies Accessibility and event-tap creation for this running binary.
    /// When verification fails, re-prompts for authorization and opens System Settings.
    @discardableResult
    func verifyPermission(promptIfNeeded: Bool = true) -> Bool {
        let trusted = AXIsProcessTrusted()
        if !trusted {
            guard promptIfNeeded else {
                refresh()
                return false
            }
            isWaitingForAuthorization = true
            lastVerificationNote = nil
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
            _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
            openAccessibilitySettings()
            refresh()
            updatePermissionPolling()
            return false
        }

        isWaitingForAuthorization = false
        guard probeEventTap() else {
            lastVerificationNote = "系统列表中虽有记录，但当前 App 无法创建事件监听（重新编译或签名变化后旧授权会失效）。请点击“重新申请授权”。"
            stopEventTap()
            refresh()
            return false
        }
        lastVerificationNote = nil
        refresh()
        return true
    }

    func requestPermission() {
        _ = verifyPermission(promptIfNeeded: true)
    }

    /// Clears WallpaperMac's stale Accessibility record (e.g. after an ad-hoc rebuild changed
    /// the binary hash) so macOS shows the authorization prompt again, then re-requests it.
    func resetAuthorizationAndReprompt() {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.wallpaper.mac"
        isWaitingForAuthorization = true
        lastVerificationNote = nil
        updatePermissionPolling()
        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            process.arguments = ["reset", "Accessibility", bundleID]
            do {
                try process.run()
                process.waitUntilExit()
            } catch {
                NSLog("WallpaperMac: tccutil reset Accessibility failed: %@", error.localizedDescription)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self else { return }
                if !self.consumesGesture { self.stopEventTap() }
                self.hasPermission = AXIsProcessTrusted()
                let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
                _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
                self.openAccessibilitySettings()
                self.refresh()
                self.updatePermissionPolling()
            }
        }
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Lightweight probe so verification works even when no Scene wallpaper is currently active.
    private func probeEventTap() -> Bool {
        let mask = CGEventMask(1 << CGEventType.mouseMoved.rawValue)
        guard let probe = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, _, event, _ in Unmanaged.passUnretained(event) },
            userInfo: nil
        ) else { return false }
        CFMachPortInvalidate(probe)
        return true
    }

    func refresh() {
        hasPermission = AXIsProcessTrusted()
        if hasPermission {
            isWaitingForAuthorization = false
        }
        let active = hasActiveSceneInput
        guard active else {
            stop()
            updatePermissionPolling()
            return
        }
        guard hasPermission else {
            if !consumesGesture { stopEventTap() }
            startPointerMonitors()
            updatePermissionPolling()
            return
        }
        guard tap == nil else {
            isEventTapRunning = tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false
            stopPointerMonitors()
            updatePermissionPolling()
            return
        }
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                let router = Unmanaged<SceneDesktopInteraction>.fromOpaque(context).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let tap = router.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                    return Unmanaged.passUnretained(event)
                }
                return router.handle(type, event) ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            isEventTapRunning = false
            diagnose("event tap unavailable")
            startPointerMonitors()
            updatePermissionPolling()
            return
        }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        isEventTapRunning = CGEvent.tapIsEnabled(tap: tap)
        stopPointerMonitors()
        updatePermissionPolling()
        diagnose("event tap enabled")
    }

    private func stop() {
        stopPointerMonitors()
        draggingView?.receiveSceneDesktopPointer(NSEvent.mouseLocation, down: false)
        draggingView = nil
        // Keep suppressing an already consumed mouse-down's matching up if a scene is
        // replaced during a drag; never send an orphan mouse-up to Finder.
        guard !consumesGesture else { return }
        stopEventTap()
    }

    private func stopEventTap() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        source = nil
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        isEventTapRunning = false
    }

    private func startPointerMonitors() {
        guard pointerMonitor == nil, localPointerMonitor == nil else { return }
        // Wallpaper windows are click-through without Accessibility, so global monitors also
        // carry press/drag/release to X-ray and cursor-driven scenes without stealing Finder clicks.
        pointerMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged]
        ) { [weak self] event in
            let point = NSEvent.mouseLocation
            let down: Bool?
            switch event.type {
            case .leftMouseDown: down = true
            case .leftMouseUp: down = false
            default: down = nil
            }
            // AppKit dispatches monitor handlers on the main thread.
            self?.updatePointer(at: point, down: down)
        }
        localPointerMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged]
        ) { [weak self] event in
            // Never forward clicks on our own controls to the wallpaper. A drag that
            // began outside this app can, however, end over one of our windows.
            let point = NSEvent.mouseLocation
            if event.type == .leftMouseUp {
                self?.finishMonitoredPress(at: point)
            }
            if !(event.window is WallpaperWindow) && (event.type == .mouseMoved || event.type == .leftMouseDragged) {
                self?.updatePointer(at: point)
            } else {
                self?.recordPointer(point)
            }
            return event
        }
    }

    private func stopPointerMonitors() {
        if monitoredPressView != nil { finishMonitoredPress(at: NSEvent.mouseLocation) }
        if let pointerMonitor { NSEvent.removeMonitor(pointerMonitor) }
        if let localPointerMonitor { NSEvent.removeMonitor(localPointerMonitor) }
        pointerMonitor = nil
        localPointerMonitor = nil
    }

    private func finishMonitoredPress(at point: NSPoint) {
        monitoredPressView?.receiveSceneDesktopPointer(point, down: false)
        monitoredPressView = nil
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        let cgPoint = event.location
        let top = CGDisplayBounds(CGMainDisplayID()).height
        let point = NSPoint(x: cgPoint.x, y: top - cgPoint.y)
        if type != .mouseMoved { recordPointer(point) }
        if type == .leftMouseUp, consumesGesture {
            draggingView?.receiveSceneDesktopPointer(point, down: false)
            draggingView = nil
            consumesGesture = false
            refresh()
            diagnose("consumed left up")
            return true
        }
        if type == .leftMouseDragged, consumesGesture {
            draggingView?.receiveSceneDesktopPointer(point)
            return true
        }
        if type == .mouseMoved {
            updatePointer(at: point)
            return false
        }
        guard type == .leftMouseDown else { return false }
        return routeLeftMouseDown(event, quartzPoint: cgPoint, appKitPoint: point)
    }

    private func updatePointer(at point: NSPoint, down: Bool? = nil) {
        let candidates = views.allObjects.filter {
            $0.acceptsSceneDesktopInput && $0.window?.isVisible == true
                && $0.window?.frame.contains(point) == true
        }
        // In fallback mode the release may occur on a different display. Pair
        // it with the original press even when that display no longer contains the cursor.
        if down != nil { finishMonitoredPress(at: point) }
        if down == true {
            monitoredPressView = candidates.first
            monitoredPressView?.receiveSceneDesktopPointer(point, down: true)
        } else {
            candidates.forEach { $0.receiveSceneDesktopPointer(point) }
        }
        recordPointer(point)
    }

    private func recordPointer(_ point: NSPoint) {
        latestPointer.count &+= 1
        latestPointer.location = point
        if pointerSubscription != nil { pointerUpdates.send(()) }
    }

    private func routeLeftMouseDown(
        _ event: CGEvent,
        quartzPoint cgPoint: CGPoint,
        appKitPoint point: NSPoint
    ) -> Bool {
        let candidates = views.allObjects.filter {
            $0.acceptsSceneDesktopInput && $0.window?.isVisible == true
                && $0.window?.frame.contains(point) == true
        }
        guard let view = candidates.first else {
            diagnose("passed left down: no active scene at \(cgPoint)")
            return false
        }
        guard event.flags.intersection([.maskControl, .maskCommand, .maskAlternate, .maskShift]).isEmpty,
              isEmptyDesktop(at: cgPoint, sceneWindow: view.window) else { return false }
        consumesGesture = true
        draggingView = view
        view.receiveSceneDesktopPointer(point, down: true)
        diagnose("consumed left down at \(cgPoint)")
        return true
    }

    private func isEmptyDesktop(at point: CGPoint, sceneWindow: NSWindow?) -> Bool {
        let iconLevel = Int(CGWindowLevelForKey(.desktopIconWindow))
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], 0) as? [[String: Any]] else {
            return false
        }
        for info in windows {
            guard let dictionary = info[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: dictionary as CFDictionary), rect.contains(point),
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.01 else { continue }
            let number = info[kCGWindowNumber as String] as? Int
            if number == sceneWindow?.windowNumber { continue }
            let level = info[kCGWindowLayer as String] as? Int ?? 0
            if level > iconLevel {
                diagnose("passed left down: covered by \(info[kCGWindowOwnerName as String] ?? "unknown") at level \(level)")
                return false
            }
        }
        guard let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first else {
            return false
        }
        let application = AXUIElementCreateApplication(finder.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.04)
        var hit: AXUIElement?
        let hitResult = AXUIElementCopyElementAtPosition(application, Float(point.x), Float(point.y), &hit)
        guard hitResult == .success, var element = hit else {
            diagnose("passed left down: Finder hit test failed \(hitResult.rawValue)")
            return false
        }
        // A blank desktop is AXGroup -> AXScrollArea -> AXApplication. An icon is
        // AXImage (or a selectable cell). Reject unknown shapes instead of stealing clicks.
        for depth in 0..<6 {
            var role: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success,
                  let role = role as? String else { return false }
            if role == kAXApplicationRole { return depth > 0 }
            guard role == kAXGroupRole || role == kAXScrollAreaRole else {
                diagnose("passed left down: Finder \(role)")
                return false
            }
            var parent: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parent) == .success,
                  let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else { return false }
            element = unsafeBitCast(parent, to: AXUIElement.self)
        }
        return false
    }

    private func diagnose(_ message: String) {
        if diagnosticsEnabled { NSLog("WallpaperMac Scene input: %@", message) }
    }
}

struct SceneInteractionPermissionView: View {
    @ObservedObject private var interaction = SceneDesktopInteraction.shared
    @State private var isResetConfirmationPresented = false

    private var state: ScenePermissionState { interaction.permissionSnapshot.state }

    private var statusColor: Color {
        switch state {
        case .authorizedIdle, .authorizedActive: return AppTheme.Palette.applied
        case .unauthorized, .awaitingAuthorization: return AppTheme.Palette.warning
        case .eventTapUnavailable: return AppTheme.Palette.danger
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                    .padding(.top, 5)
                VStack(alignment: .leading, spacing: 3) {
                    Text(state.title)
                        .font(AppTheme.Typography.body)
                        .foregroundStyle(AppTheme.Palette.text)
                    Text(state.detail)
                        .font(AppTheme.Typography.micro)
                        .foregroundStyle(AppTheme.Palette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if interaction.isWaitingForAuthorization && !interaction.hasPermission {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.top, 2)
                }
            }

            if let note = interaction.lastVerificationNote {
                Text(note)
                    .font(AppTheme.Typography.micro)
                    .foregroundStyle(AppTheme.Palette.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button("验证权限") { interaction.verifyPermission() }
                    .buttonStyle(QuietButtonStyle(
                        compact: true,
                        tone: state.needsAuthorizationAction ? AppTheme.Palette.accent : AppTheme.Palette.textSecondary
                    ))
                if state.needsAuthorizationAction {
                    Button("重新申请授权…") { isResetConfirmationPresented = true }
                        .buttonStyle(QuietButtonStyle(compact: true))
                }
                Button("打开辅助功能设置") { interaction.openAccessibilitySettings() }
                    .buttonStyle(QuietButtonStyle(compact: true))
                Spacer(minLength: 0)
            }

            if interaction.hasPermission || interaction.hasActiveSceneInput {
                ThemeHairline()
                VStack(alignment: .leading, spacing: 3) {
                    let mode = interaction.isEventTapRunning ? "运行中"
                        : (interaction.hasActiveSceneInput ? "基础鼠标监听" : "待机（应用场景壁纸后启动）")
                    Text("事件监听：\(mode) · 已接收 \(interaction.pointerEventCount) 次指针事件")
                        .font(AppTheme.Typography.micro)
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                    if let point = interaction.lastPointerLocation {
                        Text(String(format: "鼠标自测：X %.0f, Y %.0f — 移动鼠标时坐标持续变化即表示事件已生效", point.x, point.y))
                            .font(AppTheme.Typography.mono(10))
                            .foregroundStyle(AppTheme.Palette.accent)
                    } else {
                        Text("鼠标自测：移动鼠标到桌面或本窗口，此处会实时显示指针坐标。")
                            .font(AppTheme.Typography.micro)
                            .foregroundStyle(AppTheme.Palette.textTertiary)
                    }
                }
            }
        }
        .onAppear { interaction.beginSettingsMonitoring() }
        .onDisappear { interaction.endSettingsMonitoring() }
        .confirmationDialog(
            "重新申请辅助功能授权？",
            isPresented: $isResetConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("清除旧记录并重新申请", role: .destructive) {
                interaction.resetAuthorizationAndReprompt()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("重新编译或替换 App 后，系统设置里的旧签名授权会失效且不再自动弹窗。此操作仅清除 WallpaperMac 的辅助功能授权记录（不影响音频、文件访问权限或其他应用），随后 macOS 会重新弹出授权申请。")
        }
    }
}
