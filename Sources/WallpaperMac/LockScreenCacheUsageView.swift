import AppKit
import SwiftUI
import WallpaperMacCore

@MainActor
struct LockScreenCacheUsageView: View {
    @ObservedObject private var controller: LockScreenCacheController
    @State private var finderFailures: Set<URL> = []
    @State private var maximum: String
    @State private var target: String
    @State private var pendingPolicy: LockScreenCachePolicy?
    private enum Field { case maximum, target }
    @FocusState private var editing: Field?

    init() { self.init(controller: .shared) }

    init(controller: LockScreenCacheController) {
        self.controller = controller
        _maximum = State(initialValue: controller.policy.maximum)
        _target = State(initialValue: controller.policy.target)
    }

    private var draft: LockScreenCachePolicy? {
        LockScreenCachePolicy(maximum: maximum, target: target, enabled: controller.policy.enabled)
    }

    private var busy: Bool { controller.activity != nil || controller.previewPlan != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("锁屏缓存占用")
                    .font(AppTheme.Typography.body)
                    .foregroundStyle(AppTheme.Palette.text)
                Spacer()
                if let checked = controller.lastChecked {
                    Text("统计于 \(checked.formatted(date: .omitted, time: .standard))")
                        .monospacedDigit()
                        .font(AppTheme.Typography.micro)
                        .foregroundStyle(AppTheme.Palette.textTertiary)
                }
            }
            total
            usageRow("macOS 系统图片缓存", controller.summary?.image,
                     directory: LockScreenStorage.systemImageCache(under: controller.home), identifier: "openSystemImageCache")
            usageRow("macOS 航拍缓存", controller.summary?.aerial,
                     directory: LockScreenStorage.systemAerialCache(under: controller.home), identifier: "openSystemAerialCache")
            limitControls
            actions
            if let warning = controller.warning {
                note(warning, warning: true).textSelection(.enabled)
            }
            if let message = controller.message {
                note(message).textSelection(.enabled)
            }
            ThemeHairline()
            usageRow("WallpaperMac 锁屏文件", controller.appUsage,
                     directory: controller.appDirectory, identifier: "openWallpaperMacLockScreenFiles")
            if let backup = controller.backupUsage, backup != .missing {
                usageRow("其中 · 航拍恢复备份", backup, directory: LockScreenStorage.aerialBackups(in: controller.appDirectory),
                         identifier: "openWallpaperMacAerialBackups")
            }
            note("锁屏文件包含临时视频、静态画面和恢复备份，不计入系统缓存上限，也不参与清理。")
        }
        .onAppear { controller.refresh() }
        .onDisappear { controller.panelClosed() }
        .onChange(of: controller.policy) { saved in
            maximum = saved.maximum
            target = saved.target
        }
        .alert(item: $controller.previewPlan) { plan in
            Alert(
                title: Text("将最多 \(plan.fileCount) 张旧缓存图片移到废纸篓？"),
                message: Text("预计占用 \(LockScreenCacheController.size(plan.allocatedBytes))。图片与航拍缓存由 macOS 共享，可能包含其他墙纸的图片。将复核文件并跳过仍在使用的图片。清空废纸篓后才会释放空间。"),
                primaryButton: .destructive(Text("移到废纸篓")) { controller.moveToTrash(plan) },
                secondaryButton: .cancel(Text("取消"))
            )
        }
    }

    @ViewBuilder private var total: some View {
        let combined = controller.summary?.combined
        let policy = controller.policy
        let high = policy.limits.maximumBytes
        HStack {
            Text("系统墙纸缓存合计")
            Spacer()
            Text(description(for: combined))
                .monospacedDigit()
        }
        .font(AppTheme.Typography.body)
        .foregroundStyle(AppTheme.Palette.text)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("wallpaperCacheTotal")
        if policy.enabled, let bytes = combined?.allocatedBytes {
            ProgressView(value: min(Double(bytes) / Double(high), 1))
                .tint(bytes >= high ? AppTheme.Palette.warning : AppTheme.Palette.accent)
                .accessibilityLabel("系统墙纸缓存用量")
                .accessibilityValue("\(LockScreenCacheController.size(bytes))，总上限 \(policy.maximum) GiB")
        }
        if let summary = controller.summary, summary.cleanupFailure == nil {
            note("预计可清理 \(LockScreenCacheController.size(summary.candidateBytes)) · \(summary.candidateCount) 张旧图片")
        }
    }

    private var limitControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("到达上限自动清理")
                    .font(AppTheme.Typography.body)
                    .foregroundStyle(AppTheme.Palette.text)
                Spacer()
                Toggle("到达上限自动清理", isOn: Binding(
                    get: { controller.policy.enabled },
                    set: { enabled in
                        editing = nil
                        if enabled, var policy = draft {
                            policy.enabled = true
                            pendingPolicy = policy
                        } else if !enabled {
                            var policy = controller.policy
                            policy.enabled = false
                            controller.save(policy)
                        }
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .accessibilityIdentifier("automaticWallpaperCacheCleanup")
                .disabled(!controller.policy.enabled && (draft == nil || busy))
            }
            HStack(spacing: 12) {
                limitField(.maximum, title: "总上限", value: $maximum, identifier: "wallpaperCacheMaximum")
                limitField(.target, title: "清理至", value: $target, identifier: "wallpaperCacheTarget")
                Spacer(minLength: 0)
                Button("保存上限", action: saveDraft)
                    .buttonStyle(QuietButtonStyle(compact: true))
                    .fixedSize()
                    .disabled(draft == nil || draft == controller.policy || busy)
                    .accessibilityIdentifier("saveWallpaperCacheLimits")
            }
            if draft == nil {
                note("总上限需大于 0，清理目标可为 0，且必须低于总上限。最多保留三位小数。", warning: true)
            } else if draft != controller.policy {
                note("修改尚未保存。当前总上限 \(controller.policy.maximum) GiB，清理目标 \(controller.policy.target) GiB。")
            }
            note("图片和航拍缓存由 macOS 共享。自动清理会永久删除最久未使用的旧 BMP，手动清理会移到废纸篓。保留可识别的当前画面、最近一小时使用过的图片和每组最新的 3 张，实际占用可能高于目标。")
        }
        .alert(controller.policy.enabled ? "更改自动清理上限？" : "开启自动清理并保存上限？", isPresented: Binding(
            get: { pendingPolicy != nil },
            set: { if !$0 { pendingPolicy = nil } }
        ), presenting: pendingPolicy) { policy in
            Button("保存并自动清理", role: .destructive) { controller.save(policy) }
            Button("取消", role: .cancel) {}
        } message: { policy in
            Text("保存后立即检查。系统图片与航拍缓存合计达到 \(policy.maximum) GiB 时，将尝试清到 \(policy.target) GiB。符合条件的旧 BMP 会永久删除，不经过废纸篓，可能包含其他墙纸的缓存。不会删除原图、航拍视频、恢复备份或数据库。")
        }
    }

    private func limitField(_ field: Field, title: String, value: Binding<String>, identifier: String) -> some View {
        HStack(spacing: 5) {
            Text(title)
            TextField(title, text: value)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .frame(width: 67)
                .focused($editing, equals: field)
                .onSubmit(saveDraft)
                .accessibilityIdentifier(identifier)
                .accessibilityLabel("\(title)（GiB）")
            Text("GiB")
        }
        .font(AppTheme.Typography.micro)
        .foregroundStyle(AppTheme.Palette.textSecondary)
        .fixedSize()
    }

    private func saveDraft() {
        guard !busy, let policy = draft, policy != controller.policy else { return }
        editing = nil
        if policy.enabled { pendingPolicy = policy } else { controller.save(policy) }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button("刷新占用") {
                finderFailures.removeAll()
                controller.refresh()
            }
            .disabled(busy)
            .accessibilityIdentifier("refreshWallpaperCacheUsage")
            Button("清理锁屏缓存…", action: controller.preview)
                .accessibilityIdentifier("previewLockScreenCacheCleanup")
                .disabled(busy)
            if let activity = controller.activity {
                ProgressView().controlSize(.small).accessibilityLabel("正在处理锁屏缓存")
                if activity != .refresh {
                    Button(activity == .automatic ? "停止并关闭自动清理" : "停止", action: controller.stop)
                }
            }
        }
        .buttonStyle(QuietButtonStyle(compact: true))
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
            .disabled(usage == .missing)
            .help(directory.path)
            .accessibilityLabel("在访达中打开 \(title)")
            .accessibilityIdentifier(identifier)
        }
        if finderFailures.contains(directory) || usage == .unavailable {
            note("如无法打开，可在访达按 ⇧⌘G 前往下列路径。\n\(directory.path)").textSelection(.enabled)
        }
    }

    private func note(_ text: String, warning: Bool = false) -> some View {
        Text(text)
            .font(AppTheme.Typography.micro)
            .foregroundStyle(warning ? AppTheme.Palette.warning : AppTheme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func description(for usage: LockScreenStorage.Usage?) -> String {
        switch usage {
        case let .measured(bytes, count):
            return "\(LockScreenCacheController.size(bytes)) · \(count) 个文件"
        case .missing: return "暂无文件"
        case .unavailable: return "无法读取"
        case nil: return "正在统计…"
        }
    }
}
