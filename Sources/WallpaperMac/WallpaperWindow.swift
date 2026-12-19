import AVFoundation
import AppKit
import CoreMedia
import WebKit
import WallpaperMacCore

final class WallpaperWindow: NSWindow {
    enum InteractionLayer {
        /// Scene input is routed only for blank desktop areas; keep Finder icons above it.
        case desktop
        /// Interactive web content owns the gesture and must sit above desktop icons.
        case webContent
    }

    private var allowsMouseEvents: Bool
    private let interactionLayer: InteractionLayer

    // Preserve the display's full frame, including the area beneath the menu bar.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    init(
        screen: NSScreen,
        allowsMouseEvents: Bool = false,
        interactionLayer: InteractionLayer = .desktop
    ) {
        self.allowsMouseEvents = allowsMouseEvents
        self.interactionLayer = interactionLayer
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        setFrame(screen.frame, display: false)
        title = "WallpaperMac"
        isOpaque = true
        backgroundColor = .black
        hasShadow = false
        ignoresMouseEvents = !allowsMouseEvents
        acceptsMouseMovedEvents = allowsMouseEvents
        level = Self.wallpaperLevel(allowsMouseEvents: allowsMouseEvents, interactionLayer: interactionLayer)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        canHide = false
        isExcludedFromWindowsMenu = true
        // These windows are recreated for every queue transition. Allow AppKit
        // to release the native window once the controller has torn it down.
        isReleasedWhenClosed = true
    }

    func setAllowsMouseEvents(_ enabled: Bool) {
        allowsMouseEvents = enabled
        ignoresMouseEvents = !enabled
        acceptsMouseMovedEvents = enabled
        level = Self.wallpaperLevel(allowsMouseEvents: enabled, interactionLayer: interactionLayer)
    }

    private static func wallpaperLevel(
        allowsMouseEvents: Bool,
        interactionLayer: InteractionLayer
    ) -> NSWindow.Level {
        if allowsMouseEvents, interactionLayer == .webContent {
            return NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        }
        // Sit above the system desktop background while remaining below desktop icons.
        return NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)
    }

    override var canBecomeKey: Bool {
        allowsMouseEvents
    }

    override var canBecomeMain: Bool {
        allowsMouseEvents
    }
}

