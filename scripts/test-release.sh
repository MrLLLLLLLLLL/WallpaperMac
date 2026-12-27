#!/bin/zsh
set -euo pipefail
export WALLPAPERMAC_TEST_DISABLE_AUTO_CLEANUP=1

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/dist/WallpaperMac.app"
VERSION_FILE="$ROOT/VERSION"

if [[ ! -f "$VERSION_FILE" ]]; then
    print -u2 "Missing release version file: $VERSION_FILE"
    exit 1
fi
VERSION="$(tr -d '[:space:]' < "$VERSION_FILE")"
if [[ ! "$VERSION" =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]]; then
    print -u2 "Invalid release version: $VERSION"
    exit 1
fi
ZIP="$ROOT/dist/WallpaperMac-v${VERSION}-macOS.zip"

# Several runtime tests launch the app with a temporary library and persist
# that path into UserDefaults and Configuration/library-configuration.json.
# Snapshot both before the suite and restore them on exit so a test failure
# cannot leave the user's real library path pointing at deleted fixtures.
STATE_BACKUP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/wallpapermac-release-state.XXXXXX")"
CONFIG_DIR="$HOME/Library/Application Support/WallpaperMac/Configuration"
DEFAULTS_BACKUP="$STATE_BACKUP_DIR/defaults.plist"
CONFIG_EXISTED=0

# A previous interrupted test may have left the durable library path pointing
# at a temporary fixture. Heal it before snapshotting; otherwise this suite
# would faithfully restore the poisoned state on exit.
TEMP_ROOT="${TMPDIR:-/tmp}"
TEMP_ROOT="${TEMP_ROOT%/}"
TEMP_ROOT_REAL="$(cd "$TEMP_ROOT" 2>/dev/null && pwd -P || print -r -- "$TEMP_ROOT")"
DEFAULT_LIBRARY="$HOME/Library/Application Support/WallpaperMac/Library"
CURRENT_LIBRARY="$(defaults read com.wallpaper.mac 'WallpaperMac.libraryPath' 2>/dev/null || true)"
case "$CURRENT_LIBRARY" in
    "$TEMP_ROOT"/*|"$TEMP_ROOT_REAL"/*)
        defaults write com.wallpaper.mac 'WallpaperMac.libraryPath' -string "$DEFAULT_LIBRARY"
        rm -f "$CONFIG_DIR/library-configuration.json"
        print -u2 "Restored WallpaperMac.libraryPath after a temporary test path was found."
        ;;
esac

if [[ -d "$CONFIG_DIR" ]]; then
    CONFIG_EXISTED=1
    cp -R "$CONFIG_DIR" "$STATE_BACKUP_DIR/Configuration"
fi
if ! defaults export com.wallpaper.mac "$DEFAULTS_BACKUP" 2>/dev/null; then
    rm -f "$DEFAULTS_BACKUP"
fi

restore_app_state() {
    if [[ -s "$DEFAULTS_BACKUP" ]]; then
        defaults delete com.wallpaper.mac >/dev/null 2>&1 || true
        defaults import com.wallpaper.mac "$DEFAULTS_BACKUP" >/dev/null 2>&1 || true
    fi
    if (( CONFIG_EXISTED )); then
        if [[ -d "$STATE_BACKUP_DIR/Configuration" ]]; then
            rm -rf "$CONFIG_DIR"
            cp -R "$STATE_BACKUP_DIR/Configuration" "$CONFIG_DIR" 2>/dev/null || true
        fi
    else
        rm -rf "$CONFIG_DIR"
    fi
    # Never leave the user's durable library pointing at a temp fixture, even
    # if the snapshot itself was poisoned.
    RESTORED_LIBRARY="$(defaults read com.wallpaper.mac 'WallpaperMac.libraryPath' 2>/dev/null || true)"
    case "$RESTORED_LIBRARY" in
        "$TEMP_ROOT"/*|"$TEMP_ROOT_REAL"/*)
            defaults write com.wallpaper.mac 'WallpaperMac.libraryPath' -string "$DEFAULT_LIBRARY"
            rm -f "$CONFIG_DIR/library-configuration.json"
            print -u2 "Restored WallpaperMac.libraryPath after the test suite left a temporary path."
            ;;
    esac
    rm -rf "$STATE_BACKUP_DIR"
}
trap restore_app_state EXIT INT TERM

cd "$ROOT"
printf '%s\n' '== Web wallpaper template validation =='
./scripts/validate-web-wallpaper-template.sh

printf '%s\n' '== Native Scene renderer =='
./scripts/build-scene-renderer.sh

printf '%s\n' '== Core behavior tests =='
swift run WallpaperMacCoreTests

printf '%s\n' '== Scene audio permission behavior =='
./scripts/scene-audio-permission-test.sh

printf '%s\n' '== Update scheduling and notifications =='
./scripts/update-runtime-test.sh

printf '%s\n' '== Steam Workshop query sessions =='
./scripts/workshop-session-runtime-test.sh

printf '%s\n' '== Debug build =='
swift build

printf '%s\n' '== Release build =='
swift build -c release

printf '%s\n' '== App and ZIP packaging =='
./scripts/build-release.sh
./scripts/release-artifact-consistency-test.sh

DMG="$ROOT/dist/WallpaperMac-v${VERSION}-macOS.dmg"
SUMS="$ROOT/dist/WallpaperMac-v${VERSION}-SHA256SUMS.txt"
PUBLIC_KEY="${WALLPAPERMAC_UPDATE_SIGNING_PUBLIC_KEY:-$ROOT/secrets/WallpaperMac.update.key.pub}"
test -f "$DMG"
test -f "$ZIP.sig"
test -f "$SUMS"
swift "$ROOT/scripts/update-signing-tool.swift" verify "$ZIP" "$ZIP.sig" "$PUBLIC_KEY"
(cd "$ROOT/dist" && shasum -a 256 -c "${SUMS:t}")

printf '%s\n' '== Player runtime matrix =='
./scripts/player-runtime-test.sh
./scripts/wallpaper-fit-runtime-test.sh
./scripts/hidden-wallpapers-runtime-test.sh

printf '%s\n' '== Lock screen synchronization and recovery =='
./scripts/lock-screen-runtime-test.sh

printf '%s\n' '== Video codec compatibility =='
./scripts/video-codec-runtime-test.sh

printf '%s\n' '== Queue pause and system suspension =='
./scripts/queue-pause-runtime-test.sh

printf '%s\n' '== Queue memory regression =='
./scripts/queue-memory-regression.sh

printf '%s\n' '== Decoder failure lifecycle =='
./scripts/video-stream-failure-test.sh

printf '%s\n' '== Unknown duration AVPlayer lifecycle =='
./scripts/video-unknown-duration-runtime-test.sh

printf '%s\n' '== Streaming memory regression =='
./scripts/video-stream-memory-regression.sh

printf '%s\n' '== Web wallpaper interaction =='
./scripts/web-wallpaper-interaction-test.sh

printf '%s\n' '== Web external navigation authorization =='
./scripts/web-external-navigation-test.sh

printf '%s\n' '== Web media pause and renderer recovery =='
./scripts/web-lifecycle-runtime-test.sh

printf '%s\n' '== Install and restart handoff =='
./scripts/update-install-restart-smoke.sh

printf '%s\n' '== App smoke test =='
./scripts/smoke-app.sh

printf '%s\n' '== Bundle checks =='
test -x "$APP/Contents/MacOS/WallpaperMac"
test -f "$APP/Contents/Resources/AppIcon.icns"
cmp "$ROOT/Assets/WallpaperMacLogo.png" "$APP/Contents/Resources/WallpaperMacLogo.png"
"$ROOT/scripts/lib/release-notes.sh" "$VERSION" | cmp - "$APP/Contents/Resources/ReleaseNotes.md"
test -x "$APP/Contents/Resources/ffmpeg"
test -d "$APP/Contents/Resources/ffmpeg-libs"
"$APP/Contents/Resources/ffmpeg" -version | head -1
if /usr/bin/otool -L "$APP/Contents/Resources/ffmpeg" | /usr/bin/grep -E '/opt/homebrew|/usr/local'; then
    print -u2 "Bundled ffmpeg still references Homebrew paths"
    exit 1
fi
/usr/bin/plutil -lint "$APP/Contents/Info.plist"
WEB_CONTENT_TRANSPORT_POLICY="$(/usr/bin/plutil -extract NSAppTransportSecurity.NSAllowsArbitraryLoadsInWebContent raw -o - "$APP/Contents/Info.plist")"
[[ "$WEB_CONTENT_TRANSPORT_POLICY" == "true" ]] || {
    print -u2 "Web content transport policy is missing; HTTP web wallpapers will not load."
    exit 1
}
SHORT_VERSION="$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$APP/Contents/Info.plist")"
BUNDLE_VERSION="$(/usr/bin/plutil -extract CFBundleVersion raw -o - "$APP/Contents/Info.plist")"
[[ "$SHORT_VERSION" == "$VERSION" ]] || { print -u2 "CFBundleShortVersionString mismatch: $SHORT_VERSION != $VERSION"; exit 1; }
[[ "$BUNDLE_VERSION" == "$VERSION" ]] || { print -u2 "CFBundleVersion mismatch: $BUNDLE_VERSION != $VERSION"; exit 1; }

# Version carriers must agree, or the release is inconsistent no matter how
# green the runtime tests are.
printf '%s\n' '== Version consistency =='
FALLBACK_VERSION="$(grep -E 'developmentFallbackVersion[[:space:]]*=' "$ROOT/Sources/WallpaperMacCore/ApplicationVersionInfo.swift" | head -1 | sed -E 's/.*"([^"]+)".*/\1/')"
[[ "$FALLBACK_VERSION" == "$VERSION" ]] || {
    print -u2 "ApplicationVersionInfo.developmentFallbackVersion ($FALLBACK_VERSION) != VERSION ($VERSION)"
    exit 1
}
if ! grep -qE "^## \[$VERSION\]" "$ROOT/CHANGELOG.md"; then
    print -u2 "CHANGELOG.md has no section for $VERSION"
    exit 1
fi
if git -C "$ROOT" rev-parse -q --verify "refs/tags/v$VERSION" >/dev/null; then
    print -u2 "Tag v$VERSION already exists; bump VERSION before releasing again."
    exit 1
fi
/usr/bin/codesign --verify --deep --strict --verbose=2 "$APP"
/usr/bin/file "$APP/Contents/MacOS/WallpaperMac"
./scripts/update-atomic-swap-smoke.sh
./scripts/update-health-handshake-smoke.sh
./scripts/update-install-lock-smoke.sh
./scripts/update-artifact-smoke-test.sh
test -f "$ZIP"
/usr/bin/unzip -t "$ZIP"

printf '%s\n' '== Source hygiene =='
git diff --check

printf '%s\n' 'ALL_RELEASE_TESTS_PASSED'
