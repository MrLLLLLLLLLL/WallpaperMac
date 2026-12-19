import Foundation

public enum ScenePointer {
    /// AppKit global points, with the same inclusive top/left edges as Quartz.
    /// The wallpaper window fills one display, including its menu bar.
    public static func normalized(_ point: CGPoint, in frame: CGRect) -> CGPoint? {
        guard frame.width > 0, frame.height > 0,
              point.x >= frame.minX, point.x < frame.maxX,
              point.y > frame.minY, point.y <= frame.maxY else { return nil }
        return CGPoint(x: (point.x - frame.minX) / frame.width,
                       y: (frame.maxY - point.y) / frame.height)
    }
}
