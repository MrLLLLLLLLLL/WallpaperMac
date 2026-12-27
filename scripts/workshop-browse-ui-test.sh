#!/bin/zsh
# UI regression for the embedded Steam Workshop workspace and its type filters.
# Uses a temporary library and restores the user's preferences on every exit.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/scripts/lib/test-state-guard.sh"
APP="$ROOT/dist/WallpaperMac.app"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/wallpapermac-workshop-ui.XXXXXX")"
LIBRARY="$TEST_ROOT/Library"
RUN_PID=""
DEBUG_LOG=""

cleanup() {
    # A failed accessibility query must never skip restoration under set -e.
    set +e
    if [[ -n "$RUN_PID" ]] && kill -0 "$RUN_PID" 2>/dev/null; then
        kill "$RUN_PID" 2>/dev/null || true
        for _ in {1..20}; do
            kill -0 "$RUN_PID" 2>/dev/null || break
            sleep 0.2
        done
        kill -9 "$RUN_PID" 2>/dev/null || true
    fi
    if [[ "${WM_KEEP_WORKSHOP_UI_TEST_STATE:-0}" == "1" ]]; then
        DEBUG_LOG="${TMPDIR:-/tmp}/wallpapermac-workshop-ui-debug-$$.log"
        [[ -f "$TEST_ROOT/app.log" ]] && cat "$TEST_ROOT/app.log" > "$DEBUG_LOG"
        [[ -f "$TEST_ROOT/ui-screenshot.png" ]] && cp "$TEST_ROOT/ui-screenshot.png" "$DEBUG_LOG.png"
        for stage in web-added video-removed scene-removed; do
            [[ -f "$TEST_ROOT/$stage.png" ]] && cp "$TEST_ROOT/$stage.png" "$DEBUG_LOG.$stage.png"
        done
        [[ -f "$TEST_ROOT/ui-automation.log" ]] && cat "$TEST_ROOT/ui-automation.log" >> "$DEBUG_LOG"
        printf 'Workshop UI test log: %s\n' "$DEBUG_LOG" >&2
    fi
    wm_state_guard_restore
}
trap cleanup EXIT INT TERM

cd "$ROOT"
test -d "$APP"
test -x "$APP/Contents/MacOS/WallpaperMac"
if pgrep -x WallpaperMac >/dev/null; then
    echo 'WallpaperMac is already running; refusing to start an isolated UI test' >&2
    exit 1
fi
wm_state_guard_init "$TEST_ROOT"
mkdir -p "$LIBRARY/Assets"

# Seed an isolated minimal library. The test never reads or writes the real
# wallpaper library.
python3 - "$LIBRARY" <<'PY'
import json, sys, uuid
from datetime import datetime, timezone
from pathlib import Path
library = Path(sys.argv[1])
now = datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace('+00:00', 'Z')
item = {
    'id': str(uuid.uuid4()).upper(), 'name': 'UI fixture', 'type': 'image',
    'sourceURL': (library / 'fixture.jpg').as_uri(),
    'storageMode': 'externalReference', 'availability': 'available',
    'createdAt': now, 'isFavorite': False,
}
(library / 'wallpapers.json').write_text(json.dumps([item], separators=(',', ':')))
(library / 'fixture.jpg').write_bytes(b'\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00\xff\xd9')
PY

defaults write com.wallpaper.mac 'WallpaperMac.libraryPath' -string "$LIBRARY"
defaults write com.wallpaper.mac 'WallpaperMac.onboardingCompleted' -bool YES
defaults write com.wallpaper.mac 'WallpaperMac.workshopBrowseLanguage' -string simplifiedChinese

open -n "$APP" >"$TEST_ROOT/app.log" 2>&1
for _ in {1..60}; do
    RUN_PID="$(pgrep -x WallpaperMac | tail -n 1 || true)"
    [[ -n "$RUN_PID" ]] && break
    sleep 0.5
done
if [[ -z "$RUN_PID" ]]; then
    echo 'WallpaperMac app process did not appear after open -n' >&2
    cat "$TEST_ROOT/app.log" >&2
    exit 1
fi

cat > "$TEST_ROOT/ax-control.swift" <<'SWIFT'
import ApplicationServices
import Foundation

let arguments = CommandLine.arguments
let pid = pid_t(arguments[1])!
let action = arguments[2]
let target = arguments[3]
let app = AXUIElementCreateApplication(pid)
AXUIElementSetMessagingTimeout(app, 2.0)

func attribute(_ element: AXUIElement, _ key: String) -> Any? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
    return value
}

let labelAttributes: [String] = [
    kAXDescriptionAttribute as String,
    kAXTitleAttribute as String,
    kAXIdentifierAttribute as String,
    kAXHelpAttribute as String,
]

func labels(_ element: AXUIElement) -> [String] {
    labelAttributes.compactMap { attribute(element, $0) as? String }
}

var visited = 0
func find(_ element: AXUIElement, depth: Int = 0) -> AXUIElement? {
    visited += 1
    guard visited < 5000, depth < 24 else { return nil }
    if labels(element).contains(where: { $0.localizedCaseInsensitiveContains(target) }) { return element }
    guard let children = attribute(element, kAXChildrenAttribute as String) as? [AXUIElement] else { return nil }
    for child in children {
        if let match = find(child, depth: depth + 1) { return match }
    }
    return nil
}

guard let element = find(app) else {
    fputs("AX control not found: \(target) (visited \(visited))\n", stderr)
    exit(3)
}

switch action {
case "press":
    let error = AXUIElementPerformAction(element, kAXPressAction as CFString)
    guard error == .success else {
        fputs("AXPress failed for \(target): \(error.rawValue)\n", stderr)
        exit(4)
    }
    print("PRESSED")
case "value":
    if let value = attribute(element, kAXValueAttribute as String) {
        print(String(describing: value))
    } else {
        print("")
    }
default:
    fputs("unknown action\n", stderr)
    exit(2)
}
SWIFT
/usr/bin/swiftc "$TEST_ROOT/ax-control.swift" -o "$TEST_ROOT/ax-control" -framework ApplicationServices

ax_control() {
    "$TEST_ROOT/ax-control" "$RUN_PID" "$1" "$2"
}

wait_for_control() {
    local action="$1"
    local label="$2"
    for _ in {1..40}; do
        if ax_control "$action" "$label" >/dev/null 2>&1; then return 0; fi
        kill -0 "$RUN_PID" 2>/dev/null || return 1
        sleep 0.5
    done
    return 1
}

assert_control_value() {
    local label="$1"
    local expected="$2"
    local actual
    actual="$(ax_control value "$label")"
    [[ "$actual" == "$expected" ]] || {
        printf 'Expected %s to be %s, got: %s\n' "$label" "$expected" "$actual" >&2
        exit 1
    }
}

WORKSHOP_BUTTON="创意工坊"
VIDEO_BUTTON="工坊类型筛选：视频"
WEB_BUTTON="工坊类型筛选：网页"
SCENE_BUTTON="工坊类型筛选：场景"
PRESETS_BUTTON="工坊类型筛选：显示预设"

wait_for_control press "$WORKSHOP_BUTTON" || {
    echo 'Workshop navigation control is unavailable through Accessibility' >&2
    exit 1
}
sleep 1
for button in "$VIDEO_BUTTON" "$WEB_BUTTON" "$SCENE_BUTTON" "$PRESETS_BUTTON"; do
    wait_for_control value "$button" || {
        screencapture -x "$TEST_ROOT/ui-screenshot.png" >/dev/null 2>&1 || true
        printf 'Workshop type control is unavailable: %s\n' "$button" >&2
        exit 1
    }
done

# Presets are independent of normal types and require an explicit opt-in.
assert_control_value "$VIDEO_BUTTON" '未选'
assert_control_value "$SCENE_BUTTON" '未选'
assert_control_value "$WEB_BUTTON" '未选'
assert_control_value "$PRESETS_BUTTON" '未选'

ax_control press "$WEB_BUTTON" >/dev/null
sleep 0.5
assert_control_value "$WEB_BUTTON" '已选'
assert_control_value "$VIDEO_BUTTON" '未选'
assert_control_value "$SCENE_BUTTON" '未选'
assert_control_value "$PRESETS_BUTTON" '未选'

ax_control press "$PRESETS_BUTTON" >/dev/null
sleep 0.5
assert_control_value "$PRESETS_BUTTON" '已选'
assert_control_value "$WEB_BUTTON" '已选'
ax_control press "$PRESETS_BUTTON" >/dev/null
sleep 0.5
assert_control_value "$PRESETS_BUTTON" '未选'
assert_control_value "$WEB_BUTTON" '已选'

ax_control press "$VIDEO_BUTTON" >/dev/null
sleep 0.5
assert_control_value "$VIDEO_BUTTON" '已选'
assert_control_value "$WEB_BUTTON" '已选'
ax_control press "$VIDEO_BUTTON" >/dev/null
sleep 0.5
assert_control_value "$VIDEO_BUTTON" '未选'
ax_control press "$SCENE_BUTTON" >/dev/null
sleep 1
assert_control_value "$SCENE_BUTTON" '已选'
ax_control press "$SCENE_BUTTON" >/dev/null
sleep 2
assert_control_value "$SCENE_BUTTON" '未选'
assert_control_value "$WEB_BUTTON" '已选'
ax_control press "$PRESETS_BUTTON" >/dev/null
sleep 0.5
ax_control press "清除全部筛选条件" >/dev/null
sleep 0.5
assert_control_value "$PRESETS_BUTTON" '未选'
assert_control_value "$WEB_BUTTON" '未选'
sleep 4
screencapture -x "$TEST_ROOT/ui-screenshot.png" >/dev/null 2>&1 || true

# Quit from the app menu with the Workshop workspace still active.
osascript <<'AS' >/dev/null
tell application "System Events" to tell process "WallpaperMac"
    set names to name of every menu item of menu 1 of menu bar item "WallpaperMac" of menu bar 1
    if names does not contain "退出 WallpaperMac" then error "app menu has no Quit command"
    click menu item "退出 WallpaperMac" of menu 1 of menu bar item "WallpaperMac" of menu bar 1
end tell
AS

for _ in {1..60}; do
    PROCESS_STATE="$(ps -p "$RUN_PID" -o stat= 2>/dev/null | tr -d '[:space:]' || true)"
    [[ -z "$PROCESS_STATE" || "$PROCESS_STATE" == Z* ]] && break
    sleep 0.2
done
PROCESS_STATE="$(ps -p "$RUN_PID" -o stat= 2>/dev/null | tr -d '[:space:]' || true)"
if [[ -n "$PROCESS_STATE" && "$PROCESS_STATE" != Z* ]]; then
    echo "WallpaperMac did not terminate from the Workshop workspace (state: $PROCESS_STATE)" >&2
    exit 1
fi
wait "$RUN_PID" 2>/dev/null || true
RUN_PID=""

echo 'WORKSHOP_TYPE_FILTER_UI_TEST_PASSED'
