import AppKit
import Foundation
import WallpaperMacCore

func testLibraryQueryMatchesPreviousFilteringRules() throws {
    let groupIDs = (0..<3).map { _ in UUID() }
    let items = (0..<12).map { index in
        WallpaperItem(
            id: UUID(),
            name: ["Aurora", "海边", "forest", "同名"][index % 4],
            type: WallpaperType.allCases[index % WallpaperType.allCases.count],
            sourceURL: URL(fileURLWithPath: "/tmp/query-\(index).asset"),
            isHidden: index.isMultiple(of: 5),
            storageMode: .externalReference,
            availability: index.isMultiple(of: 4) ? .available : (index.isMultiple(of: 3) ? .missing : .permissionDenied),
            tags: index.isMultiple(of: 4) ? nil : (index.isMultiple(of: 3) ? [] : [[" Nature ", "Anime"], ["nature"], ["anime"]][index % 3]),
            createdAt: Date(timeIntervalSince1970: TimeInterval(index % 4)),
            lastUsedAt: index.isMultiple(of: 2) ? Date(timeIntervalSince1970: TimeInterval(index % 3)) : nil,
            isFavorite: index.isMultiple(of: 2),
            groupID: index.isMultiple(of: 4) ? nil : groupIDs[index % groupIDs.count]
        )
    }
    let appliedIDs: Set<UUID> = [items[1].id, items[6].id, items[9].id]
    let assignments = ["display-A": items[2].id, "display-B": items[9].id]
    let destinations: [WallpaperLibraryQueryDestination] = [
        .workshop, .all, .images, .videos, .scenes, .web, .favorites, .recent,
        .ungrouped(knownGroupIDs: Set(groupIDs.prefix(2))), .group(groupIDs[1]), .displaysOverview, .display("display-A"), .queue(UUID())
    ]
    let searches = ["", "a", "海"]
    let tags: [Set<String>] = [[], ["NATURE"], [" anime ", "Nature"], [" "]]

    for destination in destinations {
        for search in searches {
            for type in [WallpaperType?.none, .some(.image), .some(.web)] {
                for status in WallpaperStatusFilter.allCases {
                    for selectedTags in tags {
                        for sort in WallpaperSortOrder.allCases {
                            for showsHidden in [false, true] {
                                let legacy = items.filter { item in
                                    let matchesHidden = showsHidden || !item.isHidden
                                    let matchesSearch = search.isEmpty || item.name.localizedCaseInsensitiveContains(search)
                                    let matchesType = type == nil || item.type == type
                                    let isApplied = appliedIDs.contains(item.id)
                                    let matchesStatus: Bool
                                    switch status {
                                    case .all: matchesStatus = true
                                    case .applied: matchesStatus = isApplied
                                    case .unapplied: matchesStatus = !isApplied
                                    case .unavailable: matchesStatus = item.availability != .available
                                    }
                                    let matchesDestination: Bool
                                    switch destination {
                                    case .workshop, .all, .displaysOverview, .queue:
                                        matchesDestination = true
                                    case .display(let displayID):
                                        matchesDestination = assignments.first(where: { $0.key == displayID })?.value == item.id
                                    case .recent:
                                        matchesDestination = item.lastUsedAt != nil
                                    case .ungrouped(let ids):
                                        matchesDestination = !(item.groupID.map(ids.contains) ?? false)
                                    case .group(let groupID):
                                        matchesDestination = item.groupID == groupID
                                    case .images: matchesDestination = item.type == .image
                                    case .videos: matchesDestination = item.type == .video
                                    case .scenes: matchesDestination = item.type == .scene
                                    case .web: matchesDestination = item.type == .web
                                    case .favorites: matchesDestination = item.isFavorite
                                    }
                                    return matchesHidden && matchesSearch && matchesType && matchesStatus
                                        && matchesDestination && WallpaperTagFilter.matches(item, selectedTags: selectedTags)
                                }.sorted { lhs, rhs in
                                    switch sort {
                                    case .recentlyAdded: return lhs.createdAt > rhs.createdAt
                                    case .recentlyUsed: return (lhs.lastUsedAt ?? .distantPast) > (rhs.lastUsedAt ?? .distantPast)
                                    case .name: return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                                    }
                                }
                                let candidate = WallpaperLibraryQuery.evaluate(
                                    items: items,
                                    destination: destination,
                                    searchText: search,
                                    selectedType: type,
                                    statusFilter: status,
                                    selectedTags: selectedTags,
                                    sortOrder: sort,
                                    showsHiddenWallpapers: showsHidden,
                                    appliedWallpaperIDs: appliedIDs,
                                    assignmentsByDisplay: assignments
                                )
                                try expect(candidate.map(\.id), equals: legacy.map(\.id), "cached query preserves legacy result ordering and filters")
                            }
                        }
                    }
                }
            }
        }
    }
}

func testThumbnailCacheDownsamplesAndInvalidatesChangedFiles() throws {
    try runAsyncTest {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wm-thumbnail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let imageURL = root.appendingPathComponent("preview.png")

        func png(width: Int, height: Int) throws -> Data {
            guard let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: width,
                pixelsHigh: height,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ), let data = bitmap.representation(using: .png, properties: [:]) else {
                throw TestFailure(message: "could not create thumbnail fixture")
            }
            return data
        }

        try png(width: 256, height: 128).write(to: imageURL)
        let cache = ThumbnailCache(countLimit: 4)
        let first = try require(await cache.image(at: imageURL, targetPixelSize: CGSize(width: 24, height: 16)), "first preview decodes")
        try expect(first.width == 24 && first.height == 12, "first preview is downsampled")
        try png(width: 200, height: 400).write(to: imageURL, options: .atomic)
        let sameSize = try require(await cache.image(at: imageURL, targetPixelSize: CGSize(width: 24, height: 16)), "replaced file decodes")
        try expect(sameSize.width == 12 && sameSize.height == 24, "same target observes new content")
        let larger = try require(await cache.image(at: imageURL, targetPixelSize: CGSize(width: 48, height: 32)), "larger preview decodes")
        try expect(larger.height == 48, "requested size participates in the cache key")
        cache.removeAll()
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await cache.image(at: imageURL, targetPixelSize: CGSize(width: 48, height: 32))
        }
        let result = await cancelled.value
        try expect(result == nil, "cancelled preview does not reach the row")
        try Data().write(to: imageURL)
        let broken = await cache.image(at: imageURL, targetPixelSize: CGSize(width: 48, height: 32))
        try expect(broken == nil, "invalid files never reuse an earlier bitmap")
    }
}

func testScenePointerCrossesDisplayEdges() throws {
    let left = CGRect(x: -1600, y: -200, width: 1600, height: 900)
    let right = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    let above = CGRect(x: 0, y: 1080, width: 1920, height: 1080)
    let seam = CGPoint(x: 0, y: 540)
    try expect(ScenePointer.normalized(seam, in: left) == nil, "exit left display")
    try expect(ScenePointer.normalized(seam, in: right), equals: CGPoint(x: 0, y: 0.5), "enter right display")
    let verticalSeam = CGPoint(x: 960, y: 1080)
    try expect(ScenePointer.normalized(verticalSeam, in: above) == nil, "exit upper display")
    try expect(ScenePointer.normalized(verticalSeam, in: right), equals: CGPoint(x: 0.5, y: 0), "top edge")
    try expect(ScenePointer.normalized(CGPoint(x: -800, y: 250), in: left), equals: CGPoint(x: 0.5, y: 0.5), "offset display")
    try expect(ScenePointer.normalized(CGPoint(x: 16, y: -15), in: right) == nil, "gap must not clamp")
    try expect(ScenePointer.normalized(.zero, in: .zero) == nil, "disconnected display")
}
