import AppKit
import SwiftUI
import WallpaperMacCore

struct LockScreenCacheUsageView: View {
    let home: URL
    let systemDirectory: URL
    let appDirectory: URL
    let now: () -> Date
    let trash: @Sendable (URL) throws -> Void

    @State private var systemUsage: LockScreenStorage.Usage?
    @State private var appUsage: LockScreenStorage.Usage?
    @State private var scanID: UUID?
    @State private var isScanning = false
    @State private var finderFailures: Set<URL> = []
    @State private var cleanupPlan: LockScreenCacheCleanup.Plan?
    @State private var cleanupTask: Task<Void, Never>?
    @State private var cleanupMessage: String?

    init(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        appDirectory: URL = LockScreenStorage.appFiles(
            under: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        ),
        now: @escaping () -> Date = Date.init,
        trash: @escaping @Sendable (URL) throws -> Void = {
            try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
        }
    ) {
        self.home = home.resolvingSymlinksInPath()
        self.systemDirectory = LockScreenStorage.systemImageCache(under: self.home)
        self.appDirectory = appDirectory
        self.now = now
        self.trash = trash
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("锁屏缓存占用")
                .font(AppTheme.Typography.body)
                .foregroundStyle(AppTheme.Palette.text)
            usageRow("macOS 系统图片缓存", systemUsage,
                     directory: systemDirectory, identifier: "openSystemImageCache")
            usageRow("WallpaperMac 锁屏文件", appUsage,
                     directory: appDirectory, identifier: "openWallpaperMacLockScreenFiles")
            Text("系统图片缓存由所有墙纸共享。清理只会将旧 BMP 移到废纸篓，保留最近一小时使用过的图片和每种分辨率最新的 3 张。应用的临时视频和航拍备份不参与清理。")
                .font(AppTheme.Typography.micro)
                .foregroundStyle(AppTheme.Palette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button(systemUsage == nil ? "统计占用" : "刷新占用") { scanID = UUID() }
                    .buttonStyle(QuietButtonStyle(compact: true))
                    .disabled(isScanning || cleanupTask != nil)
                Button("清理锁屏缓存…", action: previewCleanup)
                    .buttonStyle(QuietButtonStyle(compact: true))
                    .accessibilityIdentifier("previewLockScreenCacheCleanup")
                    .disabled(isScanning || cleanupTask != nil)
                if isScanning || cleanupTask != nil {
                    ProgressView().controlSize(.small).accessibilityLabel("正在处理锁屏缓存")
                }
                if let cleanupTask {
                    Button("停止") { cleanupTask.cancel() }
                        .buttonStyle(QuietButtonStyle(compact: true))
                }
            }
            if let cleanupMessage {
                Text(cleanupMessage)
                    .font(AppTheme.Typography.micro)
                    .foregroundStyle(AppTheme.Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .task(id: scanID) { await refresh(includeSystem: scanID != nil) }
        .onDisappear { cleanupTask?.cancel() }
        .alert(item: $cleanupPlan) { plan in
            Alert(
                title: Text("将 \(plan.fileCount) 张旧缓存图片移到废纸篓？"),
                message: Text("估算占用 \(size(plan.allocatedBytes))。这些是 macOS 共享的 BMP 缓存，可能包含其他墙纸的图片。已排除能识别的当前画面，不会改动壁纸原文件、数据库或航拍备份。系统可能重新生成部分缓存。清空废纸篓后才会释放空间。"),
                primaryButton: .destructive(Text("移到废纸篓")) { performCleanup(plan) },
                secondaryButton: .cancel(Text("取消"))
            )
        }
    }

    @MainActor
    private func protectedImages() -> [URL] {
        var urls = NSScreen.screens.compactMap { NSWorkspace.shared.desktopImageURL(for: $0) }
        for key in [SettingsKey.originalDesktopImages, SettingsKey.lastSyncedDesktopImages] {
            let paths = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
            urls += paths.values.map { URL(fileURLWithPath: $0) }
        }
        return urls
    }

    @MainActor
    private func previewCleanup() {
        guard cleanupTask == nil, !isScanning else { return }
        cleanupMessage = "正在检查可清理的图片…"
        cleanupTask = Task {
            defer { cleanupTask = nil }
            do {
                let plan = try await LockScreenCacheCleanup.preview(under: home, protecting: protectedImages(), now: now())
                await refresh(includeSystem: true)
                try Task.checkCancellation()
                cleanupMessage = plan.fileCount == 0 ? "没有符合清理条件的旧图片。" : nil
                if plan.fileCount > 0 { cleanupPlan = plan }
            } catch is CancellationError {
                cleanupMessage = nil
            } catch {
                cleanupMessage = error.localizedDescription
                await refresh(includeSystem: true)
            }
        }
    }

    @MainActor
    private func performCleanup(_ plan: LockScreenCacheCleanup.Plan) {
        guard cleanupTask == nil else { return }
        cleanupMessage = "正在重新核对文件…"
        cleanupTask = Task {
            defer { cleanupTask = nil }
            do {
                let result = try await LockScreenCacheCleanup.moveToTrash(
                    plan, protecting: protectedImages(), now: now(),
                    progress: { count in
                        await MainActor.run { cleanupMessage = "正在移到废纸篓 · \(count) / \(plan.fileCount)" }
                    },
                    trash: trash
                )
                var message = "已移到废纸篓 \(result.moved) 张（\(size(result.movedBytes))），跳过 \(result.skipped) 张，失败 \(result.failed) 张。"
                if result.stopped { message = "清理已停止。" + message }
                if result.moved > 0 { message += "从废纸篓删除这些图片后才会释放空间。" }
                if let problem = result.firstError { message += "\n\(problem)" }
                cleanupMessage = message
            } catch is CancellationError {
                cleanupMessage = "清理已停止，已移动的文件仍在废纸篓内。"
            } catch {
                cleanupMessage = error.localizedDescription
            }
            // A cancelled cleanup can still have moved files. Refresh with a
            // new task so the cancelled task does not suppress the new counts.
            scanID = UUID()
        }
    }

    @MainActor
    private func refresh(includeSystem: Bool) async {
        isScanning = true
        finderFailures.removeAll()
        defer { if !Task.isCancelled { isScanning = false } }
        do {
            appUsage = try await LockScreenStorage.measure(at: appDirectory)
            if includeSystem {
                systemUsage = try await LockScreenStorage.measure(at: systemDirectory)
            }
        } catch {
            // Leaving the panel cancels the scan; keep the last complete value.
        }
    }

    @ViewBuilder
    private func usageRow(_ title: String, _ usage: LockScreenStorage.Usage?, directory: URL, identifier: String) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Text(title)
                Spacer(minLength: 8)
                Text(description(for: usage))
                    .monospacedDigit()
                    .multilineTextAlignment(.trailing)
            }
            .font(AppTheme.Typography.micro)
            .foregroundStyle(AppTheme.Palette.textSecondary)
            .accessibilityElement(children: .combine)
            Button {
                if NSWorkspace.shared.open(directory) {
                    finderFailures.remove(directory)
                } else {
                    finderFailures.insert(directory)
                }
            } label: {
                Label("在访达中打开", systemImage: "folder")
            }
            .buttonStyle(QuietButtonStyle(compact: true))
            .fixedSize()
            .help(directory.path)
            .accessibilityLabel("在访达中打开 \(title)")
            .accessibilityIdentifier(identifier)
        }
        if finderFailures.contains(directory) || usage == .unavailable || usage == .missing {
            Text(usage == .missing ? "此目录尚不存在。" : "如无法打开，可在访达按 ⇧⌘G 前往下列路径。")
                .font(AppTheme.Typography.micro)
                .foregroundStyle(AppTheme.Palette.textSecondary)
            Text(directory.path)
                .font(AppTheme.Typography.micro)
                .foregroundStyle(AppTheme.Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    private func description(for usage: LockScreenStorage.Usage?) -> String {
        switch usage {
        case let .measured(bytes, count):
            return "\(size(bytes)) · \(count) 个文件"
        case .missing: return "未找到目录"
        case .unavailable: return "无法读取"
        case nil: return "尚未统计"
        }
    }

    private func size(_ bytes: Int64) -> String {
        bytes == 0 ? "0 KB" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
