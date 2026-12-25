#!/bin/zsh
# Test the actual updater and settings UI using an isolated home, mock releases
# and a notification recorder. No permission prompt, real download or install.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/wallpapermac-update-test.XXXXXX")"
PROBE_NAME="WallpaperMac.UpdateProbe.$(/usr/bin/uuidgen)"
# cfprefsd may ignore an alternate HOME. Use a unique executable name so
# @AppStorage and UserDefaults.standard share a disposable domain.
cleanup_update_probe() {
    /usr/bin/defaults delete "$PROBE_NAME" >/dev/null 2>&1 || true
    rm -f -- "$HOME/Library/Preferences/$PROBE_NAME.plist"
    rm -rf -- "$TEST_ROOT"
}
trap cleanup_update_probe EXIT
mkdir -p "$TEST_ROOT/Home"
cd "$ROOT"
./scripts/build-scene-renderer.sh
swift build --product WallpaperMac
BIN="$(swift build --show-bin-path)"
grep -v '/ApplicationMain\.swift\.o$' "$BIN/WallpaperMac.product/Objects.LinkFileList" > "$TEST_ROOT/objects"
swiftc -parse-as-library -I "$BIN/Modules" \
    -Xcc "-fmodule-map-file=$ROOT/Sources/SceneRendererBridge/FFI/module.modulemap" \
    -L "$ROOT/Vendor/SceneRenderer/target/release" -lscene_renderer \
    -framework AppKit -framework AVFoundation -framework CoreMedia -framework CoreVideo \
    -framework VideoToolbox -framework WebKit -framework Metal -framework CoreText -framework QuartzCore \
    -framework ApplicationServices -framework ScreenCaptureKit -framework ServiceManagement -framework Carbon \
    "$ROOT/scripts/lib/update-runtime-probe.swift" -Xlinker -filelist -Xlinker "$TEST_ROOT/objects" \
    -o "$TEST_ROOT/$PROBE_NAME"
./scripts/lib/release-notes.sh "$(cat VERSION)" > "$TEST_ROOT/ReleaseNotes.md"
cp Assets/WallpaperMacLogo.png "$TEST_ROOT/WallpaperMacLogo.png"
env HOME="$TEST_ROOT/Home" CFFIXED_USER_HOME="$TEST_ROOT/Home" "$TEST_ROOT/$PROBE_NAME" "$@"
