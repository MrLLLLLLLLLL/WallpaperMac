import AppKit
import SwiftUI
import WallpaperMacCore

struct WorkshopPreviewImage: View {
    let url: URL?

    @State private var image: NSImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if url != nil && !failed {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: failed ? "photo.badge.exclamationmark" : "photo")
                    .foregroundStyle(AppTheme.Palette.textTertiary)
                    .accessibilityLabel(failed ? "预览图加载失败" : "没有预览图")
            }
        }
        .task(id: url) {
            image = nil
            failed = false
            guard let url else { return }
            do {
                let data = try await WorkshopPreviewCache.shared.imageData(for: url)
                guard !Task.isCancelled else { return }
                let poster = WorkshopPreviewImageDecoder.posterData(from: data) ?? data
                image = NSImage(data: poster)
                failed = image == nil
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
            }
        }
    }
}
