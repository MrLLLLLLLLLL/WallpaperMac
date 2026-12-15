import Foundation
import SceneBridge
import WallpaperMacCore

// Renderer only sends commands to its owning Rust thread. Waiting for a
// diagnostics reply may block, so it must not occupy the UI or loader actor.
final class SceneRendererBox: @unchecked Sendable {
    let renderer: Renderer
    init(_ renderer: Renderer) { self.renderer = renderer }

    func diagnostics() async -> [String] {
        guard !Task.isCancelled else { return [] }
        return renderer.loadErrors()
    }
}

// The synchronous native constructor cannot be interrupted. Serialize it and
// check cancellation on both sides so obsolete queued loads never start.
actor ScenePreparation {
    static let shared = ScenePreparation()

    func prepare(_ item: WallpaperItem) throws -> SceneRendererBox {
        try Task.checkCancellation()
        guard let project = WallpaperEngineSceneCompatibility.resolvedProject(at: item.sourceURL) else {
            throw WallpaperContentError.cannotLoadResource(item.sourceURL)
        }
        try Task.checkCancellation()
        let properties = WorkshopPropertyValues.merging(
            manifestValues: project.manifest?.propertyValues ?? [:],
            storedDefaults: item.workshopPropertyDefaults ?? [:],
            userValues: item.workshopProperties ?? [:],
            definitions: project.manifest?.propertyDefinitions ?? []
        )
        let assetsPath = WallpaperEngineSceneAssets.locate()?.path
        try Task.checkCancellation()
        let renderer = try Renderer(pkgPath: project.url.path, assetsPath: assetsPath)
        guard !Task.isCancelled else {
            renderer.stop()
            throw CancellationError()
        }
        if !properties.isEmpty, let data = try? JSONEncoder().encode(properties),
           let json = String(data: data, encoding: .utf8) {
            renderer.applyProperties(valuesJson: json)
        }
        return SceneRendererBox(renderer)
    }
}
