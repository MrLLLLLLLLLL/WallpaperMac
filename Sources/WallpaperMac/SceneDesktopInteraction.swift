import AppKit
import ApplicationServices
import Combine
import SwiftUI

/// Routes only empty-desktop left clicks to scenes. The scene stays below Finder's icons;
/// consuming the original event prevents Dock's click-to-reveal-desktop gesture.
final class SceneDesktopInteraction: ObservableObject {
    static let shared = SceneDesktopInteraction()

    @Published private(set) var hasPermission = AXIsProcessTrusted()
    private let views = NSHashTable<WallpaperContentView>.weakObjects()
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private weak var draggingView: WallpaperContentView?
    private var consumesGesture = false
    private var activationObserver: NSObjectProtocol?
    private let diagnosticsEnabled = ProcessInfo.processInfo.environment["WALLPAPERMAC_SCENE_INPUT_DIAGNOSTICS"] == "1"

    private init() {
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.refresh() }
    }

    func register(_ view: WallpaperContentView) {
        views.add(view)
        refresh()
    }

    func unregister(_ view: WallpaperContentView) {
        views.remove(view)
        if draggingView === view { draggingView = nil }
        refresh()
    }

    func requestPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
        refresh()
        if !hasPermission,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func refresh() {
        hasPermission = AXIsProcessTrusted()
        let active = views.allObjects.contains { $0.acceptsSceneDesktopInput }
        guard hasPermission, active else {
            stop()
            return
        }
        guard tap == nil else { return }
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
            diagnose("event tap unavailable")
            return
        }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        diagnose("event tap enabled")
    }

    private func stop() {
        draggingView?.receiveSceneDesktopPointer(NSEvent.mouseLocation, down: false)
        draggingView = nil
        // Keep suppressing an already consumed mouse-down's matching up if a scene is
        // replaced during a drag; never send an orphan mouse-up to Finder.
        guard !consumesGesture else { return }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        source = nil
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        let cgPoint = event.location
        let top = CGDisplayBounds(CGMainDisplayID()).height
        let point = NSPoint(x: cgPoint.x, y: top - cgPoint.y)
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
        let candidates = views.allObjects.filter {
            $0.acceptsSceneDesktopInput && $0.window?.isVisible == true
                && $0.window?.frame.contains(point) == true
        }
        // Cursor tracking also works while an ordinary application covers the scene.
        if type == .mouseMoved {
            candidates.forEach { $0.receiveSceneDesktopPointer(point) }
            return false
        }
        guard type == .leftMouseDown else { return false }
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

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(interaction.hasPermission
                 ? "场景交互已获授权：桌面空白处的左键交给场景，Finder 图标和右键菜单仍可使用。"
                 : "场景点击需要辅助功能权限，以避免触发 macOS 的点击显示桌面。")
                .font(AppTheme.Typography.caption)
                .foregroundStyle(AppTheme.Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if !interaction.hasPermission {
                Button("授权场景交互") { interaction.requestPermission() }
                    .buttonStyle(QuietButtonStyle(compact: true))
            }
        }
        .onAppear { interaction.refresh() }
    }
}
