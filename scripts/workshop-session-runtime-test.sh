#!/bin/zsh
# Exercise Steam query routing without opening the real library or signing in.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/wallpapermac-workshop.XXXXXXXX")"
trap 'rm -rf -- "$TEST_ROOT"' EXIT
mkdir -p "$TEST_ROOT/Home" "$TEST_ROOT/Temp"
cd "$ROOT"
./scripts/build-scene-renderer.sh
swift build --product WallpaperMac
BIN="$(swift build --show-bin-path)"
grep '/WallpaperMacCore.build/.*swift.o$' "$BIN/WallpaperMac.product/Objects.LinkFileList" > "$TEST_ROOT/objects"
swiftc -parse-as-library -I "$BIN/Modules" -framework AppKit -framework WebKit \
    -Xlinker -filelist -Xlinker "$TEST_ROOT/objects" \
    Sources/WallpaperMac/SteamCommunityPageRequest.swift \
    Sources/WallpaperMac/SteamWorkshopSession.swift \
    scripts/lib/workshop-session-runtime-probe.swift -o "$TEST_ROOT/workshop-probe"
env HOME="$TEST_ROOT/Home" CFFIXED_USER_HOME="$TEST_ROOT/Home" TMPDIR="$TEST_ROOT/Temp" "$TEST_ROOT/workshop-probe"
