import AppKit
import SwiftUI

@available(macOS 14.2, *)
struct SceneAudioPermissionView: View {
    @ObservedObject private var audio = SceneAudioSource.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("音频响应")
                .font(AppTheme.Typography.body)
                .foregroundStyle(AppTheme.Palette.text)
            Text("让支持的场景随系统声音变化。只读取音频频谱，不录制屏幕，不使用麦克风。")
                .font(AppTheme.Typography.micro)
                .foregroundStyle(AppTheme.Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(status)
                .font(AppTheme.Typography.micro)
                .foregroundStyle(audio.lastError == nil ? AppTheme.Palette.textSecondary : AppTheme.Palette.warning)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                if !audio.isEnabled || audio.lastError != nil {
                    Button(audio.lastError == nil ? "申请系统音频权限…" : "重试系统音频") {
                        audio.requestAccess()
                    }
                    .buttonStyle(QuietButtonStyle(compact: true))
                    .disabled(audio.isRequestingAccess)
                }
                if audio.isEnabled {
                    Button("关闭音频响应") { audio.disable() }
                        .buttonStyle(QuietButtonStyle(compact: true))
                }
                Button("打开系统音频权限设置") {
                    guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
                    else { return }
                    NSWorkspace.shared.open(url)
                }
                .buttonStyle(QuietButtonStyle(compact: true))
            }
            Text("在系统设置的「屏幕与系统音频录制」中，允许 WallpaperMac 仅录制系统音频。是否保留授权由 macOS 管理，应用签名变化后可能需要重新允许。")
                .font(AppTheme.Typography.micro)
                .foregroundStyle(AppTheme.Palette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var status: String {
        if audio.isRequestingAccess { return "正在请求系统音频权限，请查看 macOS 提示。" }
        if let error = audio.lastError { return error }
        if audio.requiresNewConfirmation {
            return "应用签名已变化，已暂停音频响应。可在此重新申请。"
        }
        if audio.isEnabled {
            return "音频响应已启用。实际访问权限以系统设置为准。"
        }
        return "音频响应未启用。只有主动申请后，应用才会访问系统音频。"
    }
}
