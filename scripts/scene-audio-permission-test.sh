#!/bin/zsh
# Exercises the production permission flow with a mock tap and an isolated
# preferences domain. Does not request macOS permissions or record sound.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/wallpapermac-audio-test.XXXXXX")"
trap 'rm -rf -- "$TEST_ROOT"' EXIT
mkdir -p "$TEST_ROOT/Home"
/usr/bin/swiftc -parse-as-library \
    "$ROOT/Sources/WallpaperMac/SceneAudioSource.swift" \
    "$ROOT/scripts/lib/scene-audio-permission-probe.swift" \
    -o "$TEST_ROOT/probe"
/usr/bin/codesign --force --sign - --timestamp=none "$TEST_ROOT/probe" 2>/dev/null
env HOME="$TEST_ROOT/Home" CFFIXED_USER_HOME="$TEST_ROOT/Home" "$TEST_ROOT/probe"
