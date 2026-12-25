import AppKit
import SwiftUI
import UserNotifications

/// Request permission only from an explicit settings action. A SwiftPM
/// executable without an application bundle cannot use Notification Center.
@MainActor
final class UpdateNotifications: NSObject, UNUserNotificationCenterDelegate {
    static let shared = UpdateNotifications()
    private nonisolated static let identifier = "WallpaperMac.availableUpdate"

    private var center: UNUserNotificationCenter? {
        guard Bundle.main.bundleURL.pathExtension == "app", Bundle.main.bundleIdentifier != nil else { return nil }
        return UNUserNotificationCenter.current()
    }

    func connect() {
        center?.delegate = self
    }

    func permission() async -> UNAuthorizationStatus? {
        await center?.notificationSettings().authorizationStatus
    }

    func requestPermission() async throws -> Bool {
        try await center?.requestAuthorization(options: [.alert]) ?? false
    }

    func send(version: String) async -> Bool {
        guard let center else { return false }
        let status = await permission()
        guard status == .authorized || status == .provisional, !Task.isCancelled else { return false }
        let content = UNMutableNotificationContent()
        content.title = "WallpaperMac \(version) 可用"
        content.body = "点击查看更新说明和安装选项。"
        let request = UNNotificationRequest(identifier: Self.identifier, content: content, trigger: nil)
        do {
            try await center.add(request)
            return true
        } catch {
            return false
        }
    }

    func clear() {
        center?.removePendingNotificationRequests(withIdentifiers: [Self.identifier])
        center?.removeDeliveredNotifications(withIdentifiers: [Self.identifier])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler(notification.request.identifier == Self.identifier ? [.banner, .list] : [])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        guard response.notification.request.identifier == Self.identifier,
              response.actionIdentifier == UNNotificationDefaultActionIdentifier else {
            completionHandler()
            return
        }
        Task { @MainActor in
            (NSApp.delegate as? AppDelegate)?.showUpdateSettings(fromNotification: true)
            completionHandler()
        }
    }
}

struct UpdateNotificationToggle: View {
    @AppStorage(SettingsKey.updateNotifications) private var enabled = false
    @State private var status: UNAuthorizationStatus?
    @State private var requesting = false
    @State private var awaitingSystemSettings = false
    @State private var message: String?
    let checksEnabled: Bool
    let preferenceChanged: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("系统通知").font(AppTheme.Typography.body)
                Text(message ?? description)
                    .font(AppTheme.Typography.micro)
                    .foregroundStyle(AppTheme.Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if status == .denied, checksEnabled,
                   let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                    Button("打开系统通知设置") {
                        awaitingSystemSettings = NSWorkspace.shared.open(url)
                    }
                        .buttonStyle(.link)
                        .font(AppTheme.Typography.caption)
                }
            }
            Spacer()
            Toggle("系统通知", isOn: Binding(get: { enabled }, set: change))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(requesting || !checksEnabled)
        }
        .foregroundStyle(AppTheme.Palette.text)
        .task { await refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refresh() }
        }
        .onChange(of: enabled) { _ in preferenceChanged() }
    }

    private var description: String {
        if !checksEnabled { return "自动检查已关闭，系统通知已暂停。" }
        if status == .denied { return "macOS 已关闭通知，仍可在菜单栏和应用内查看更新。" }
        return "发现新版本时通知一次，点击通知即可查看更新说明。"
    }

    @MainActor private func refresh() async {
        let previous = status
        status = await UpdateNotifications.shared.permission()
        guard status == .authorized || status == .provisional else { return }
        if awaitingSystemSettings && checksEnabled && !enabled {
            enabled = true
        } else if enabled, previous != status {
            preferenceChanged()
        }
        awaitingSystemSettings = false
    }

    private func change(_ value: Bool) {
        message = nil
        awaitingSystemSettings = false
        if !value {
            enabled = false
            return
        }
        requesting = true
        Task { @MainActor in
            defer { requesting = false }
            do {
                enabled = try await UpdateNotifications.shared.requestPermission()
                await refresh()
                if status == nil { message = "请从 WallpaperMac.app 开启系统通知。" }
            } catch {
                message = error.localizedDescription
            }
        }
    }
}
