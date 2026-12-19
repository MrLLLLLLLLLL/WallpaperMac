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
        case .unauthorized: return "未授权或旧授权已失效"
        case .awaitingAuthorization: return "正在等待系统授权…"
        case .authorizedIdle: return "辅助功能已授权"
        case .authorizedActive: return "场景交互已授权并运行中"
        case .eventTapUnavailable: return "授权校验未通过（事件监听不可用）"
        }
    }

    public var detail: String {
        switch self {
        case .unauthorized:
            return "部分 X-ray 壁纸可直接跟随鼠标移动。要识别桌面空白处的点击和拖动，请授权辅助功能。替换 App 后可在此重新验证。"
        case .awaitingAuthorization:
            return "请在“系统设置 → 隐私与安全性 → 辅助功能”中打开 WallpaperMac 开关；此处每秒自动检测，授权后无需重启应用。"
        case .authorizedIdle:
            return "权限验证通过。应用或切换场景壁纸后，桌面指针事件会自动接入。"
        case .authorizedActive:
            return "桌面指针与空白处左键已接入场景，Finder 图标和右键菜单不受影响。移动鼠标可在下方验证事件输入。"
        case .eventTapUnavailable:
            return "系统记录为已授权，但当前二进制无法创建事件监听（通常是重新签名后签名记录不一致）。请使用“重新申请授权”清除旧记录。"
        }
    }

    /// Whether the primary "验证权限" button should offer re-request/reset actions.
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
