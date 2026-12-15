# Vendored Scene renderer

This directory contains the `SceneRenderer` Rust library from
`NOOB-3301/LiveWallpaper` at commit `566acde`. It renders Wallpaper Engine
Scene projects with Metal. The source is licensed under the MIT License in
this directory. The generated Swift bridge under `Sources/SceneRendererBridge`
comes from the same upstream commit and has the same license.

`scripts/build-scene-renderer.sh` builds the static library and regenerates the
UniFFI bridge. The application still targets macOS 13; the Rust library is
built for the same deployment target.
