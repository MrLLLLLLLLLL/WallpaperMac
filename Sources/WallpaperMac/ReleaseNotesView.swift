import SwiftUI
import WallpaperMacCore

struct ReleaseNotesView: View {
    let notes: ReleaseNotes
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("更新说明")
                    .font(AppTheme.Typography.bodyMedium)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(notes.markdown, forType: .string)
                } label: {
                    Label(copied ? "已复制" : "复制 Markdown", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .font(AppTheme.Typography.micro)
                .buttonStyle(.plain)
                .foregroundStyle(AppTheme.Palette.textSecondary)
                .task(id: copied) {
                    guard copied else { return }
                    try? await Task.sleep(for: .seconds(2))
                    copied = false
                }
            }
            ThemeHairline()
            ForEach(notes.blocks.indices, id: \.self) { index in
                row(notes.blocks[index])
            }
            .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(AppTheme.Palette.text)
        .tint(AppTheme.Palette.accent)
        .environment(\.openURL, OpenURLAction { url in
            ReleaseNotes.isWebLink(url) ? .systemAction : .discarded
        })
    }

    private func row(_ block: ReleaseNotes.Block) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            if block.depth > 0 {
                Text(block.marker ?? "")
                    .font(AppTheme.Typography.mono(12))
                    .foregroundStyle(AppTheme.Palette.textSecondary)
                    .frame(minWidth: 14, alignment: .trailing)
            }
            content(block)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 13))
        .lineSpacing(3)
        .padding(.leading, CGFloat(max(0, min(block.depth - 1, 6))) * 16 + (block.quoted ? 12 : 0))
        .overlay(alignment: .leading) {
            if block.quoted {
                Rectangle().fill(AppTheme.Palette.hairlineStrong).frame(width: 3)
            }
        }
    }

    @ViewBuilder
    private func content(_ block: ReleaseNotes.Block) -> some View {
        switch block.kind {
        case .heading(let level):
            Text(block.text)
                .font(AppTheme.Typography.display(level == 1 ? 18 : level == 2 ? 16 : 14))
                .padding(.top, 5)
                .accessibilityAddTraits(.isHeader)
        case .paragraph:
            Text(block.text)
                .foregroundStyle(block.quoted ? AppTheme.Palette.textSecondary : AppTheme.Palette.text)
        case .code:
            Text(block.text)
                .font(AppTheme.Typography.mono(12, weight: .regular))
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppTheme.Palette.canvas)
        case .divider:
            ThemeHairline()
        case .table(let rows):
            Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 6) {
                ForEach(rows.indices, id: \.self) { row in
                    GridRow {
                        ForEach(rows[row].indices, id: \.self) { col in
                            Text(rows[row][col])
                                .font(row == 0 ? AppTheme.Typography.section : AppTheme.Typography.caption)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    if row == 0 { ThemeHairline().gridCellUnsizedAxes(.horizontal) }
                }
            }
        }
    }
}

struct InstalledReleaseNotesButton: View {
    let version: String
    @State private var showing = false

    private static let bundled: ReleaseNotes? = {
        guard let url = Bundle.main.url(forResource: "ReleaseNotes", withExtension: "md"),
              let source = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return ReleaseNotes(markdown: source)
    }()

    var body: some View {
        if let notes = Self.bundled {
            Button("本版更新说明") { showing = true }
                .buttonStyle(QuietButtonStyle(compact: true))
                .sheet(isPresented: $showing) {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack {
                            Image(nsImage: AppArtwork.logo)
                                .renderingMode(.original)
                                .resizable()
                                .frame(width: 36, height: 36)
                            Text("WallpaperMac \(version)")
                                .font(AppTheme.Typography.display(17))
                                .foregroundStyle(AppTheme.Palette.text)
                            Spacer()
                            Button("完成") { showing = false }
                                .buttonStyle(QuietButtonStyle(compact: true))
                                .keyboardShortcut(.cancelAction)
                        }
                        ScrollView {
                            ReleaseNotesView(notes: notes)
                                .padding(.trailing, 6)
                        }
                    }
                    .padding(22)
                    .frame(width: 572, height: 492)
                    .background(AppTheme.Palette.canvas)
                }
        }
    }
}
