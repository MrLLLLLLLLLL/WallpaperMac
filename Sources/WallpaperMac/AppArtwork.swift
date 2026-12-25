import AppKit

@MainActor
enum AppArtwork {
    // Read the original PNG directly to avoid Dock icon masks and template tinting.
    static let logo: NSImage = {
        if let url = Bundle.main.url(forResource: "WallpaperMacLogo", withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        #if DEBUG
        if let image = NSImage(contentsOfFile: "Assets/WallpaperMacLogo.png") {
            return image
        }
        #endif
        return NSApplication.shared.applicationIconImage
    }()
}
