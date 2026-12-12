import SwiftUI
import WallpaperMacCore

struct LibraryTagFilterBar: View {
    @ObservedObject var model: LibraryViewModel
    @State private var isPresented = false

    private var selectedOptions: [WallpaperTagOption] {
        model.availableTagOptions.filter { model.selectedTags.contains($0.id) }
    }

    var body: some View {
        HStack(spacing: 10) {
            Button { isPresented.toggle() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "tag")
                    Text(model.selectedTags.isEmpty ? "标签" : "标签 · \(model.selectedTags.count)")
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                }
                .font(AppTheme.Typography.caption)
            }
            .buttonStyle(QuietButtonStyle(compact: true))
            .fixedSize()
            .accessibilityLabel("按标签筛选")
            .accessibilityValue(model.selectedTags.isEmpty ? "全部标签" : "已选择 \(model.selectedTags.count) 个标签")
            .help("搜索并选择标签，多个标签匹配任意一个")
            .popover(isPresented: $isPresented, arrowEdge: .bottom) {
                LibraryTagFilterPopover(model: model) { isPresented = false }
            }

            if selectedOptions.isEmpty {
                Text("全部标签")
                    .font(AppTheme.Typography.caption)
                    .foregroundStyle(AppTheme.Palette.textTertiary)
                Spacer(minLength: 0)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(selectedOptions) { option in
                            Button { model.toggleTag(option) } label: {
                                HStack(spacing: 5) {
                                    Text(tagTitle(option.title))
                                        .lineLimit(1)
                                    Image(systemName: "xmark")
                                        .font(.system(size: 8, weight: .semibold))
                                }
                                .font(AppTheme.Typography.caption)
                                .foregroundStyle(AppTheme.Palette.accent)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(AppTheme.Palette.accentWash, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .help("移除标签：\(tagTitle(option.title))（\(option.title)）")
                            .accessibilityLabel("移除标签 \(tagTitle(option.title))")
                        }
                    }
                }
                Button("清除") { model.clearTagFilter() }
                    .buttonStyle(.borderless)
                    .font(AppTheme.Typography.caption)
                    .foregroundStyle(AppTheme.Palette.textSecondary)
                    .fixedSize()
                    .accessibilityLabel("清除标签筛选")
            }
        }
        .padding(.horizontal, 20)
        .frame(height: 44)
        .background(AppTheme.Palette.canvas)
    }
}

private func tagTitle(_ tag: String) -> String {
    WorkshopBrowseLanguage.simplifiedChinese.localizedTagTitle(tag)
}

private struct LibraryTagFilterPopover: View {
    @ObservedObject var model: LibraryViewModel
    let dismiss: () -> Void
    @State private var search = ""

    private var options: [WallpaperTagOption] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.availableTagOptions.filter { option in
            query.isEmpty || option.title.localizedCaseInsensitiveContains(query)
                || tagTitle(option.title).localizedCaseInsensitiveContains(query)
        }.sorted {
            tagTitle($0.title).localizedStandardCompare(tagTitle($1.title)) == .orderedAscending
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("按标签筛选")
                    .font(AppTheme.Typography.section)
                Spacer()
                Button("完成", action: dismiss)
                    .buttonStyle(.borderless)
                    .foregroundStyle(AppTheme.Palette.accent)
            }
            .padding(16)
            ThemeSearchField(placeholder: "搜索标签（中文或原文）", text: $search, width: 290)
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            ThemeHairline()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if options.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(search.isEmpty ? "暂无可用标签" : "没有匹配的标签")
                                .foregroundStyle(AppTheme.Palette.textSecondary)
                            Text(search.isEmpty
                                 ? "工坊壁纸或带标签的本地项目导入后，可在这里筛选。"
                                 : "尝试其他关键词，或清除标签搜索。")
                                .foregroundStyle(AppTheme.Palette.textTertiary)
                                .fixedSize(horizontal: false, vertical: true)
                            if !search.isEmpty {
                                Button("清除标签搜索") { search = "" }
                                    .buttonStyle(.borderless)
                            }
                        }
                        .font(AppTheme.Typography.caption)
                        .padding(16)
                    } else {
                        ForEach(options) { option in
                            Toggle(isOn: Binding(
                                get: { model.selectedTags.contains(option.id) },
                                set: { selected in
                                    if selected != model.selectedTags.contains(option.id) { model.toggleTag(option) }
                                }
                            )) {
                                HStack(spacing: 8) {
                                    Text(tagTitle(option.title))
                                        .lineLimit(2)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Spacer(minLength: 4)
                                    Text("\(option.count)")
                                        .monospacedDigit()
                                        .foregroundStyle(AppTheme.Palette.textTertiary)
                                }
                            }
                            .toggleStyle(.checkbox)
                            .font(AppTheme.Typography.body)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 7)
                            .help("\(option.title) · \(option.count) 个壁纸")
                            .accessibilityLabel("\(tagTitle(option.title))，\(option.count) 个壁纸")
                        }
                    }
                }
                .padding(.vertical, 6)
            }
            .frame(height: 260)
            ThemeHairline()
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("已选 \(model.selectedTags.count) 个 · 匹配任一标签")
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                    Spacer(minLength: 0)
                    Button("清除标签") { model.clearTagFilter() }
                        .buttonStyle(.borderless)
                        .disabled(model.selectedTags.isEmpty)
                }
                Text("数量按当前壁纸库中的可见壁纸统计")
                    .foregroundStyle(AppTheme.Palette.textTertiary)
                if model.isUpdatingTags {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("正在补充工坊标签…")
                    }
                    .foregroundStyle(AppTheme.Palette.textSecondary)
                } else if let message = model.tagEnrichmentError {
                    HStack(alignment: .top, spacing: 8) {
                        Text(message)
                            .foregroundStyle(AppTheme.Palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("重试") { model.retryTagEnrichment() }
                            .buttonStyle(.borderless)
                            .fixedSize()
                            .accessibilityLabel("重试获取工坊标签")
                    }
                }
            }
            .font(AppTheme.Typography.caption)
            .padding(16)
        }
        .frame(width: 340)
        .foregroundStyle(AppTheme.Palette.text)
        .background(AppTheme.Palette.panel)
    }
}
