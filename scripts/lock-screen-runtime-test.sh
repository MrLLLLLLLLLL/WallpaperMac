#!/bin/zsh
# Uses the production sync service and encoder with isolated stores and mocked
# system wallpaper calls. Does not require Accessibility or lock the session.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/wallpapermac-lock-test.XXXXXX")"
trap 'rm -rf -- "$TEST_ROOT"' EXIT
mkdir -p "$TEST_ROOT/Home"
cd "$ROOT"
./scripts/build-scene-renderer.sh
swift build --product WallpaperMac
BIN="$(swift build --show-bin-path)"
# Use SwiftPM's current link inputs. Incremental builds leave deleted sources'
# object files behind, so expanding *.swift.o can link obsolete code.
grep -v '/ApplicationMain\.swift\.o$' "$BIN/WallpaperMac.product/Objects.LinkFileList" > "$TEST_ROOT/objects"
swiftc -parse-as-library -I "$BIN/Modules" \
    -Xcc "-fmodule-map-file=$ROOT/Sources/SceneRendererBridge/FFI/module.modulemap" \
    -L "$ROOT/Vendor/SceneRenderer/target/release" -lscene_renderer \
    -framework AppKit -framework AVFoundation -framework CoreMedia -framework CoreVideo \
    -framework VideoToolbox -framework WebKit -framework Metal -framework CoreText -framework QuartzCore \
    -framework ApplicationServices -framework ScreenCaptureKit -framework ServiceManagement -framework Carbon \
    "$ROOT/scripts/lib/lock-screen-cache-probe.swift" \
    "$ROOT/scripts/lib/lock-screen-runtime-probe.swift" -Xlinker -filelist -Xlinker "$TEST_ROOT/objects" \
    -o "$TEST_ROOT/lock-screen-probe"
env HOME="$TEST_ROOT/Home" CFFIXED_USER_HOME="$TEST_ROOT/Home" "$TEST_ROOT/lock-screen-probe" "$TEST_ROOT"
