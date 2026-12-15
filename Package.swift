// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "WallpaperMac",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "WallpaperMac", targets: ["WallpaperMac"]),
        .executable(name: "WallpaperMacCoreTests", targets: ["WallpaperMacCoreTests"]),
        .library(name: "WallpaperMacCore", targets: ["WallpaperMacCore"])
    ],
    targets: [
        .executableTarget(
            name: "WallpaperMac",
            dependencies: ["WallpaperMacCore", "SceneBridge"]
        ),
        .executableTarget(
            name: "WallpaperMacCoreTests",
            dependencies: ["WallpaperMacCore", "SceneBridge"]
        ),
        .target(
            name: "WallpaperMacCore"
        ),
        .systemLibrary(
            name: "SceneRendererFFI",
            path: "Sources/SceneRendererBridge/FFI"
        ),
        .target(
            name: "SceneBridge",
            dependencies: ["SceneRendererFFI"],
            path: "Sources/SceneRendererBridge",
            exclude: ["FFI"],
            linkerSettings: [
                .unsafeFlags([
                    "-L", Context.packageDirectory + "/Vendor/SceneRenderer/target/release",
                    "-lscene_renderer",
                ]),
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreText"),
                .linkedFramework("Foundation"),
                .linkedFramework("Metal"),
                .linkedFramework("QuartzCore"),
            ]
        )
    ]
)
