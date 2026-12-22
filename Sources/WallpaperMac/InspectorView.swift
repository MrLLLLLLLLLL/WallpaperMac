import AppKit
import SwiftUI
import WallpaperMacCore

/// Keep the editor's draft and scroll position, without exposing controls
/// from inactive panels to clicks, the keyboard or VoiceOver.
extension View {
    func inspectorPanelVisible(_ visible: Bool) -> some View {
        opacity(visible ? 1 : 0)
            .disabled(!visible)
            .allowsHitTesting(visible)
            .accessibilityElement(children: .contain)
            .accessibilityHidden(!visible)
    }
}

struct InspectorFavoriteButton: View {
    @ObservedObject var model: LibraryViewModel

    var body: some View {
        if let item = model.selectedWallpaper {
            Button { model.toggleFavorite(item) } label: {
                Image(systemName: item.isFavorite ? "star.fill" : "star")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(item.isFavorite ? AppTheme.Palette.accent : AppTheme.Palette.textSecondary)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(item.isFavorite ? AppTheme.Palette.accentWash : Color.clear))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.isFavorite ? "取消收藏" : "收藏壁纸")
            .help(item.isFavorite ? "取消收藏" : "收藏壁纸")
        }
    }
}

struct InspectorView: View {
    @ObservedObject var model: LibraryViewModel
    @State private var showingRemoveConfirmation = false
    @State private var section: Section = .details

    /// Queue pages use their own switcher instead of nesting a second set of
    /// tabs above the same inspector. Library uses the embedded switcher.
    var externalSection: Section? = nil

    enum Section: Hashable {
        case details, configuration
    }

    private var activeSection: Section { externalSection ?? section }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if externalSection == nil {
                HStack(spacing: 8) {
                    Picker("壁纸侧栏", selection: $section) {
                        Text("壁纸详情").tag(Section.details)
                        Text("壁纸配置").tag(Section.configuration)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .accessibilityIdentifier("wallpaperInspectorSection")
                    .disabled(model.selectedWallpaper == nil)
                    Spacer(minLength: 0)
                    InspectorFavoriteButton(model: model)
                }
                .padding(.horizontal, 16)
                .frame(height: MainWindowMetrics.libraryHeaderHeight)
                ThemeHairline()
            }

            if let item = model.selectedWallpaper {
                ZStack {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            preview(for: item)
                            titleBlock(for: item)
                            displaySection(for: item)
                            resourceSection(for: item)
                            actionSection(for: item)
                        }
                        .padding(16)
                    }
                    .inspectorPanelVisible(activeSection == .details)
                    configuration(for: item, isVisible: activeSection == .configuration)
                        .inspectorPanelVisible(activeSection == .configuration)
                }
                .id(item.id)
            } else {
                emptyState
            }
        }
        .background(AppTheme.Palette.panel)
        .confirmationDialog("移除壁纸记录？", isPresented: $showingRemoveConfirmation, titleVisibility: .visible) {
            if let item = model.selectedWallpaper {
                Button("移除记录", role: .destructive) {
                    model.remove(item: item)
                }
                Button("取消", role: .cancel) {}
            }
        } message: {
            if let item = model.selectedWallpaper {
                Text(item.storageMode == .managedCopy
                     ? "这会删除应用库中的副本和记录，原始导入文件不会受到影响。"
                     : "这只会删除壁纸记录，不会删除原文件。")
            }
        }
    }

    private func configuration(for item: WallpaperItem, isVisible: Bool) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if item.type != .image { playbackSection(for: item) }
                fitSection(for: item)
                if item.type == .web { webInteractionSection(for: item) }
                WorkshopPropertyEditor(model: model, item: item, isVisible: isVisible)
            }
            .padding(16)
        }
    }

    private func preview(for item: WallpaperItem) -> some View {
        WallpaperPreviewFrame {
            ThumbnailView(item: item)
        }
        .clipShape(RoundedRectangle(cornerRadius: AppTheme.Metrics.cardCorner, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.Metrics.cardCorner, style: .continuous)
                .stroke(AppTheme.Palette.hairline, lineWidth: 1)
        )
    }

    private func titleBlock(for item: WallpaperItem) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(item.name)
                .font(AppTheme.Typography.inspectorTitle)
                .foregroundStyle(AppTheme.Palette.text)
                .lineLimit(2)
            HStack(spacing: 6) {
                Image(systemName: iconName(for: item))
                    .font(.system(size: 9, weight: .medium))
                Text(typeName(for: item))
                    .font(AppTheme.Typography.caption)
                Spacer(minLength: 8)
                if let badge = resolutionBadge(for: item) {
                    Text(badge)
                        .font(AppTheme.Typography.mono(9.5))
                        .foregroundStyle(AppTheme.Palette.textTertiary)
                }
            }
            .foregroundStyle(AppTheme.Palette.textSecondary)
        }
    }

    private func webInteractionSection(for item: WallpaperItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("网页交互", isOn: Binding(
                get: { model.pendingWebInteractions[item.id] ?? item.allowsWebInteraction },
                set: { model.setWebInteractionEnabled($0, for: item) }
            ))
            .toggleStyle(.switch)
            .accessibilityLabel("网页交互")
            .controlSize(.small)
            .tint(AppTheme.Palette.accent)
            .font(AppTheme.Typography.section)
            .foregroundStyle(AppTheme.Palette.text)
            .disabled(model.pendingWebInteractions[item.id] != nil || model.isMigratingLibrary)
            Text("仅对此壁纸生效。开启后网页会接收鼠标点击并遮挡桌面图标，关闭后可正常操作图标。")
                .font(AppTheme.Typography.micro)
                .foregroundStyle(AppTheme.Palette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func displaySection(for item: WallpaperItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ThemeSectionHeader(title: "显示器")
            VStack(spacing: 0) {
                ForEach(model.displayRows) { row in
                    displayRow(row, item: item)
                    if row.id != model.displayRows.last?.id {
                        ThemeHairline()
                            .padding(.leading, 10)
                    }
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(AppTheme.Palette.raised.opacity(0.45))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(AppTheme.Palette.hairline, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
    }

    private func displayRow(_ row: DisplayRow, item: WallpaperItem) -> some View {
        let applied = model.wallpaperManager.appliedWallpaperIDs[row.id] == item.id
        return HStack(alignment: .center, spacing: 10) {
            Image(systemName: row.isConnected ? "display" : "display.trianglebadge.exclamationmark")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(row.isConnected ? AppTheme.Palette.textSecondary : AppTheme.Palette.warning)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(row.name)
                        .font(AppTheme.Typography.bodyMedium)
                        .foregroundStyle(AppTheme.Palette.text)
                        .lineLimit(1)
                    if row.isConnected && applied {
                        ThemeStatusDot(color: AppTheme.Palette.applied, size: 4)
                        Text("当前壁纸")
                            .font(AppTheme.Typography.micro)
                            .foregroundStyle(AppTheme.Palette.applied)
                    }
                }
                Text(row.isConnected ? (applied ? "已应用" : "未应用") : "已断开，保留原分配")
                    .font(AppTheme.Typography.micro)
                    .foregroundStyle(row.isConnected ? AppTheme.Palette.textTertiary : AppTheme.Palette.warning)
                if let queue = model.wallpaperManager.queue(for: row.id), !queue.wallpaperIDs.isEmpty {
                    HStack(spacing: 8) {
                        Text(queue.isEnabled ? "队列播放中" : "队列已配置")
                            .font(AppTheme.Typography.micro)
                            .foregroundStyle(queue.isEnabled ? AppTheme.Palette.applied : AppTheme.Palette.textTertiary)
                        Text("\(queue.wallpaperIDs.count) 项")
                            .font(AppTheme.Typography.mono(8.5))
                            .foregroundStyle(AppTheme.Palette.textTertiary)
                        Text("\(Int(queue.normalizedIntervalSeconds)) 秒")
                            .font(AppTheme.Typography.mono(8.5))
                            .foregroundStyle(AppTheme.Palette.textTertiary)
                        Text(queue.transition.title)
                            .font(AppTheme.Typography.micro)
                            .foregroundStyle(AppTheme.Palette.textTertiary)
                            .lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 4)
            if row.isConnected,
               let display = model.displayService.displays.first(where: { $0.id == row.id }) {
                VStack(alignment: .trailing, spacing: 5) {
                    Button(applied ? "已应用" : "应用") {
                        model.apply(item: item, to: display)
                    }
                    .buttonStyle(AccentActionButtonStyle(compact: true))
                    .disabled(item.availability != .available || applied)
                    Button("队列") {
                        model.openQueue(for: display.id)
                    }
                    .buttonStyle(QuietButtonStyle(compact: true))
                }
            } else {
                Text("已断开")
                    .font(AppTheme.Typography.caption)
                    .foregroundStyle(AppTheme.Palette.warning)
            }
        }
        .padding(10)
    }

    private func playbackSection(for item: WallpaperItem) -> some View {
        let hasDisplay = !model.playbackDisplayIDs(for: item).isEmpty
        return VStack(alignment: .leading, spacing: 8) {
            ThemeSectionHeader(title: "播放")
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Button {
                        model.togglePlayback(for: item)
                    } label: {
                        Label(model.isPlaying(item) ? "暂停" : "播放", systemImage: model.isPlaying(item) ? "pause.fill" : "play.fill")
                    }
                    .buttonStyle(AccentActionButtonStyle(compact: true))
                    .disabled(!hasDisplay)

                    Button {
                        model.setMuted(!model.isMuted(item), for: item)
                    } label: {
                        Label(model.isMuted(item) ? "取消静音" : "静音", systemImage: model.isMuted(item) ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    }
                    .buttonStyle(QuietButtonStyle(compact: true))
                    .disabled(!hasDisplay)

                    Button {
                        model.reloadPlayback(for: item)
                    } label: {
                        Label("重新加载", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(QuietButtonStyle(compact: true))
                    .disabled(!hasDisplay)
                    Spacer(minLength: 0)
                }
                Text(hasDisplay ? (model.isMuted(item) ? "当前静音" : "当前有声") : "尚未应用到显示器")
                    .font(AppTheme.Typography.caption)
                    .foregroundStyle(AppTheme.Palette.textTertiary)
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(AppTheme.Palette.raised.opacity(0.45))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(AppTheme.Palette.hairline, lineWidth: 1)
            )
        }
    }

    private func fitSection(for item: WallpaperItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ThemeSectionHeader(title: "适配方式")
            HStack(spacing: 8) {
                Picker("适配方式", selection: Binding<WallpaperFitMode?>(
                    get: { item.fitModeOverride },
                    set: { model.setFitModeOverride($0, for: item) }
                )) {
                    Text("跟随全局（\(model.playbackPolicy.fitMode.title)）").tag(nil as WallpaperFitMode?)
                    ForEach(WallpaperFitMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(Optional(mode))
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .tint(AppTheme.Palette.accent)
                .fixedSize()
                Spacer(minLength: 0)
                Text(item.fitModeOverride == nil ? "跟随全局" : "仅此壁纸")
                    .font(AppTheme.Typography.caption)
                    .foregroundStyle(AppTheme.Palette.textTertiary)
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(AppTheme.Palette.raised.opacity(0.45))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(AppTheme.Palette.hairline, lineWidth: 1)
            )
        }
    }

    private func resourceSection(for item: WallpaperItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ThemeSectionHeader(title: "资源")
            VStack(spacing: 0) {
                ledgerRow("存储模式", value: storageModeText(for: item))
                ThemeHairline()
                ledgerRow("状态", value: availabilityText(for: item))
                ThemeHairline()
                ledgerRow("格式", value: formatText(for: item))
                ThemeHairline()
                ledgerRow("大小", value: sizeText(for: item))
                if item.type == .image || item.type == .video || item.type == .scene {
                    ThemeHairline()
                    ledgerRow("分辨率", value: resolutionText(item.metadata))
                }
                if item.type == .video || (item.type == .scene && item.metadata?.durationSeconds != nil) {
                    ThemeHairline()
                    ledgerRow("时长", value: durationText(item.metadata?.durationSeconds))
                }
                ThemeHairline()
                ledgerRow("可见性", value: item.isHidden ? "已隐藏" : "正常")
                ThemeHairline()
                ledgerRow(item.sourceURL.isFileURL ? "路径" : "网址", value: item.sourceURL.isFileURL ? item.sourceURL.path : item.sourceURL.absoluteString, stacked: true)
                if let entryURL = item.entryURL {
                    ThemeHairline()
                    ledgerRow(entryURL.isFileURL ? "入口文件" : "网页地址", value: entryURL.isFileURL ? entryURL.path : entryURL.absoluteString, stacked: true)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(AppTheme.Palette.raised.opacity(0.45))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(AppTheme.Palette.hairline, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

            if item.availability != .available {
                VStack(alignment: .leading, spacing: 6) {
                    Label(availabilityLabel(item.availability), systemImage: "exclamationmark.triangle.fill")
                        .font(AppTheme.Typography.caption)
                        .foregroundStyle(AppTheme.Palette.danger)
                    Text(availabilityExplanation(item.availability))
                        .font(AppTheme.Typography.micro)
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(AppTheme.Palette.danger.opacity(0.08))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(AppTheme.Palette.danger.opacity(0.35), lineWidth: 1)
                )
            }
        }
    }

    @ViewBuilder
    private func ledgerRow(_ label: String, value: String, stacked: Bool = false) -> some View {
        if stacked {
            VStack(alignment: .leading, spacing: 3) {
                Text(label)
                    .font(AppTheme.Typography.micro)
                    .foregroundStyle(AppTheme.Palette.textSecondary)
                Text(value)
                    .font(AppTheme.Typography.mono(9))
                    .foregroundStyle(AppTheme.Palette.textSecondary)
                    .lineLimit(3)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(label)
                    .font(AppTheme.Typography.micro)
                    .foregroundStyle(AppTheme.Palette.textSecondary)
                Spacer(minLength: 8)
                Text(value)
                    .font(AppTheme.Typography.mono(9.5))
                    .foregroundStyle(AppTheme.Palette.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
        }
    }

    private func actionSection(for item: WallpaperItem) -> some View {
        HStack(spacing: 8) {
            Button(item.isHidden ? "取消隐藏" : "隐藏壁纸") {
                model.setHidden(!item.isHidden, for: [item.id])
            }
            .buttonStyle(QuietButtonStyle(compact: true))

            if item.availability != .available {
                Button("重新定位") {
                    model.relocate(item: item)
                }
                .buttonStyle(AccentActionButtonStyle(compact: true))
                Button("重新扫描") {
                    model.refreshAvailability(for: item)
                }
                .buttonStyle(QuietButtonStyle(compact: true))
            }

            Spacer(minLength: 4)
            Button("移除记录") {
                showingRemoveConfirmation = true
            }
            .buttonStyle(QuietButtonStyle(compact: true, tone: AppTheme.Palette.danger))
        }
        .padding(.top, 2)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: AppTheme.Metrics.cardCorner, style: .continuous)
                    .stroke(AppTheme.Palette.hairline, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    .frame(width: 132, height: 74)
                Image(systemName: "cursorarrow.click")
                    .font(.system(size: 20, weight: .light))
                    .foregroundStyle(AppTheme.Palette.textTertiary)
            }
            Text("选择一张壁纸")
                .font(AppTheme.Typography.display(17))
                .foregroundStyle(AppTheme.Palette.text)
            Text(activeSection == .details ? "预览画面、分配显示器并查看资源信息" : "调整播放、适配方式和壁纸参数")
                .font(AppTheme.Typography.caption)
                .foregroundStyle(AppTheme.Palette.textSecondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(20)
    }

    private func availabilityLabel(_ availability: WallpaperAvailability) -> String {
        switch availability {
        case .available: return "可用"
        case .importing: return "导入中"
        case .missing: return "资源已失效"
        case .unsupported: return "格式不支持"
        case .permissionDenied: return "没有读取权限"
        }
    }

    private func availabilityExplanation(_ availability: WallpaperAvailability) -> String {
        switch availability {
        case .missing: return "文件或网页入口已移动、删除，重新定位后可恢复应用。"
        case .permissionDenied: return "应用无法读取当前路径，请检查文件权限后重新扫描。"
        case .unsupported: return "当前资源类型无法由 WallpaperMac 承载。"
        case .importing: return "资源正在导入，请稍候。"
        case .available: return ""
        }
    }

    private func availabilityText(for item: WallpaperItem) -> String {
        if !item.sourceURL.isFileURL && item.availability == .available {
            return "网址已保存，联网时加载"
        }
        return availabilityLabel(item.availability)
    }

    private func typeName(for item: WallpaperItem) -> String {
        switch item.type {
        case .image: return "图片壁纸"
        case .video: return "视频壁纸"
        case .web: return "网页壁纸"
        case .scene: return "场景壁纸"
        }
    }

    private func iconName(for item: WallpaperItem) -> String {
        switch item.type {
        case .image: return "photo"
        case .video: return "film"
        case .web: return "safari"
        case .scene: return "cube.transparent"
        }
    }

    private func resolutionBadge(for item: WallpaperItem) -> String? {
        if let width = item.metadata?.pixelWidth,
           let height = item.metadata?.pixelHeight,
           width > 0, height > 0 {
            return "\(width)×\(height)"
        }
        if item.type == .web {
            return item.sourceURL.isFileURL ? "HTML" : "URL"
        }
        return nil
    }

    private func storageModeText(for item: WallpaperItem) -> String {
        if !item.sourceURL.isFileURL {
            return "远程网址"
        }
        if item.entryURL != nil {
            return "HTML 项目"
        }
        return item.storageMode == .managedCopy ? "应用库副本" : "外部文件引用"
    }

    private func formatText(for item: WallpaperItem) -> String {
        if !item.sourceURL.isFileURL {
            return "远程网页"
        }
        if let entryURL = item.entryURL {
            return entryURL.pathExtension.isEmpty ? "HTML" : entryURL.pathExtension.uppercased()
        }
        return metadataValue(item.metadata?.fileExtension?.uppercased(), fallback: "正在读取…")
    }

    private func sizeText(for item: WallpaperItem) -> String {
        guard item.sourceURL.isFileURL else { return "不适用" }
        return fileSizeText(item.metadata?.fileSizeBytes)
    }

    private func metadataValue(_ value: String?, fallback: String) -> String {
        guard let value, !value.isEmpty else { return fallback }
        return value
    }

    private func resolutionText(_ metadata: WallpaperMetadata?) -> String {
        guard let width = metadata?.pixelWidth, let height = metadata?.pixelHeight, width > 0, height > 0 else {
            return metadata == nil ? "正在读取…" : "暂无信息"
        }
        return "\(width) × \(height)"
    }

    private func durationText(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "正在读取…" }
        let totalSeconds = Int(seconds.rounded())
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let remaining = totalSeconds % 60
        return hours > 0
            ? String(format: "%02d:%02d:%02d", hours, minutes, remaining)
            : String(format: "%02d:%02d", minutes, remaining)
    }

    private func fileSizeText(_ bytes: Int64?) -> String {
        guard let bytes, bytes >= 0 else { return "正在读取…" }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        formatter.includesUnit = true
        return formatter.string(fromByteCount: bytes)
    }
}
