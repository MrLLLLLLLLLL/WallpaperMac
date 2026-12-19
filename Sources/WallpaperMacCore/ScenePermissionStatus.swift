import Foundation

/// Pure state derivation for the Settings scene-interaction permission panel.
public enum ScenePermissionState: Equatable, Sendable {
    /// Accessibility is not granted for this running binary.
    case unauthorized
    /// System prompt / Settings opened; polling for the user to grant access.
    case awaitingAuthorization
    /// Accessibility granted and verified; no Scene wallpaper currently needs desktop input.
    case authorizedIdle
    /// Accessibility granted and the desktop event tap is running.
    case authorizedActive
    /// TCC reports trusted, but creating/enabling the event tap failed for this binary.
    case eventTapUnavailable

    public var title: String {
        switch self {
        case .unauthorized, .awaitingAuthorization: return "辅助功能未开启（可选）"
        case .authorizedIdle: return "辅助功能已授权"
        case .authorizedActive: return "辅助功能已开启"
        case .eventTapUnavailable: return "桌面空白处点击识别暂不可用"
        }
    }

    public var detail: String {
        switch self {
        case .unauthorized:
            return "鼠标跟随和 X-ray 效果无需授权。若要区分桌面空白处和图标的点击与拖动，可开启辅助功能。"
        case .awaitingAuthorization:
            return "可在“系统设置 → 隐私与安全性 → 辅助功能”中开启 WallpaperMac，无需重启。不授权也能使用基础鼠标交互。"
        case .authorizedIdle:
            return "应用场景壁纸后，可识别桌面空白处的点击和拖动。可随时在系统设置中关闭。"
        case .authorizedActive:
            return "桌面指针与空白处左键已接入场景，Finder 图标和右键菜单不受影响。移动鼠标可在下方验证事件输入。"
        case .eventTapUnavailable:
            return "已切换到基础鼠标监听，鼠标跟随仍可使用。若更换过 App，可尝试重新申请授权。"
        }
    }

    /// Offer a manual grant or recovery action. Never prompt based on this state.
    public var needsAuthorizationAction: Bool {
        self == .unauthorized || self == .awaitingAuthorization || self == .eventTapUnavailable
    }
}

public struct ScenePermissionSnapshot: Equatable, Sendable {
    public let trusted: Bool
    public let waiting: Bool
    public let hasActiveScene: Bool
    public let eventTapRunning: Bool

    public init(trusted: Bool, waiting: Bool, hasActiveScene: Bool, eventTapRunning: Bool) {
        self.trusted = trusted
        self.waiting = waiting
        self.hasActiveScene = hasActiveScene
        self.eventTapRunning = eventTapRunning
    }

    public var state: ScenePermissionState {
        guard trusted else { return waiting ? .awaitingAuthorization : .unauthorized }
        guard hasActiveScene else { return .authorizedIdle }
        return eventTapRunning ? .authorizedActive : .eventTapUnavailable
    }
}
