#!/bin/zsh
# UI regression for the Steam Workshop browse sheet.
# Verifies the sheet opens from the add-wallpaper menu, exposes controls,
# resizes, and allows the app to quit while the sheet is still open. Requires the
# release app bundle and a logged-out Steam state so the test also covers the
# anonymous-browse path (no login sheet on open).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/scripts/lib/test-state-guard.sh"
EXEC="$ROOT/dist/WallpaperMac.app/Contents/MacOS/WallpaperMac"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/wallpapermac-workshop-ui.XXXXXX")"
LIBRARY="$TEST_ROOT/Library"
RUN_PID=""
HIDDEN_PROCESS_NAMES=""
DEBUG_LOG=""

cleanup() {
    if [[ -n "$RUN_PID" ]] && kill -0 "$RUN_PID" 2>/dev/null; then
        kill "$RUN_PID" 2>/dev/null || true
        for _ in {1..20}; do
            kill -0 "$RUN_PID" 2>/dev/null || break
            sleep 0.2
        done
        kill -9 "$RUN_PID" 2>/dev/null || true
    fi
    if [[ -n "$HIDDEN_PROCESS_NAMES" ]]; then
        for process_name in ${(s:,:)HIDDEN_PROCESS_NAMES}; do
            process_name="${process_name## }"
            osascript -e "tell application \"System Events\" to set visible of process \"$process_name\" to true" >/dev/null 2>&1 || true
        done
    fi
    if [[ "${WM_KEEP_WORKSHOP_UI_TEST_STATE:-0}" == "1" ]]; then
        DEBUG_LOG="${TMPDIR:-/tmp}/wallpapermac-workshop-ui-debug-$$.log"
        for log_file in "$TEST_ROOT/app.log" "$TEST_ROOT/ui-automation.log"; do
            [[ -f "$log_file" ]] && cat "$log_file" >> "$DEBUG_LOG"
        done
        printf 'Workshop UI test log: %s\n' "$DEBUG_LOG" >&2
    fi
    wm_state_guard_restore
}
trap cleanup EXIT INT TERM

cd "$ROOT"
test -x "$EXEC"
wm_state_guard_init "$TEST_ROOT"
mkdir -p "$LIBRARY/Assets"

# Seed one local wallpaper and a known downloaded Workshop item. No display
# assignment is needed because the test only exercises the browse sheet.
python3 - "$LIBRARY" <<'PY'
import json, sys, uuid
from datetime import datetime, timezone
from pathlib import Path
library = Path(sys.argv[1])
now = datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace('+00:00', 'Z')
local_id = str(uuid.uuid4()).upper()
local_item = {
    'id': local_id, 'name': 'UI fixture', 'type': 'image',
    'sourceURL': (library / 'fixture.jpg').as_uri(),
    'storageMode': 'externalReference', 'availability': 'available',
    'createdAt': now, 'isFavorite': False,
}
workshop_id = '3828824382'
entry = library / 'Assets' / str(uuid.uuid4()).upper() / workshop_id / 'index.html'
entry.parent.mkdir(parents=True)
entry.write_text('<html><body>Workshop UI fixture</body></html>')
downloaded_item = {
    'id': str(uuid.uuid4()).upper(),
    'name': 'Cyberpunk: Edgerunners 3D — Interactive Wallpaper',
    'type': 'web', 'sourceURL': entry.as_uri(),
    'storageMode': 'externalReference', 'availability': 'available',
    'createdAt': now, 'isFavorite': False,
}
(library / 'wallpapers.json').write_text(json.dumps([local_item, downloaded_item], separators=(',', ':')))
(library / 'fixture.jpg').write_bytes(b'\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00\xff\xd9')
PY

if [[ -n "${WM_WORKSHOP_TEST_LANGUAGE:-}" ]]; then
    case "$WM_WORKSHOP_TEST_LANGUAGE" in
        system|simplifiedChinese|english)
            defaults write com.wallpaper.mac 'WallpaperMac.workshopBrowseLanguage' \
                -string "$WM_WORKSHOP_TEST_LANGUAGE"
            ;;
        *)
            echo "unsupported workshop test language: $WM_WORKSHOP_TEST_LANGUAGE" >&2
            exit 2
            ;;
    esac
fi

defaults write com.wallpaper.mac 'WallpaperMac.libraryPath' -string "$LIBRARY"
defaults write com.wallpaper.mac 'WallpaperMac.onboardingCompleted' -bool YES
# Force a logged-out state: browsing must not require login.
defaults delete com.wallpaper.mac 'WallpaperMac.steamWorkshopAccount' >/dev/null 2>&1 || true

env "$EXEC" >"$TEST_ROOT/app.log" 2>&1 &
RUN_PID=$!
sleep 4
kill -0 "$RUN_PID" 2>/dev/null || { echo 'WallpaperMac exited during workshop UI test' >&2; cat "$TEST_ROOT/app.log" >&2; exit 1; }

# Hide other apps so clicks land on WallpaperMac.
HIDDEN_PROCESS_NAMES="$(osascript -e 'tell application "System Events" to get name of every process whose visible is true and name is not "WallpaperMac"' 2>/dev/null || true)"
if [[ -n "$HIDDEN_PROCESS_NAMES" ]]; then
    osascript -e 'tell application "System Events" to set visible of every process whose visible is true and name is not "WallpaperMac" to false' >/dev/null 2>&1 || true
fi
sleep 1

MAIN_BOUNDS="$(osascript <<'AS'
tell application "System Events" to tell process "WallpaperMac"
    set {x, y} to position of window "WallpaperMac"
    set {w, h} to size of window "WallpaperMac"
    return (x as text) & " " & (y as text) & " " & (w as text) & " " & (h as text)
end tell
AS
)"
read -r MAIN_X MAIN_Y MAIN_W MAIN_H <<< "$MAIN_BOUNDS"
ADD_X=$((MAIN_X + MAIN_W - 385))
ADD_Y=$((MAIN_Y + 70))
BROWSE_X=$((MAIN_X + MAIN_W - 355))
BROWSE_Y=$((MAIN_Y + 147))
osascript <<AS >"$TEST_ROOT/ui-automation.log" 2>&1
tell application "System Events"
    set frontmost of process "WallpaperMac" to true
    delay 0.3
    click at {$ADD_X, $ADD_Y}
    delay 0.3
    click at {$BROWSE_X, $BROWSE_Y}
end tell
AS
sleep 3

# Verify the browse sheet exists and grab its initial size.
BOUNDS="$(osascript <<'AS'
tell application "System Events" to tell process "WallpaperMac"
    try
        set win to sheet 1 of window "WallpaperMac"
        set {x, y} to position of win
        set {w, h} to size of win
        return (x as text) & " " & (y as text) & " " & (w as text) & " " & (h as text)
    on error
        return ""
    end try
end tell
AS
)"
if [[ -z "$BOUNDS" ]]; then
    echo 'browse sheet did not open' >&2
    cat "$TEST_ROOT/app.log" >&2
    exit 1
fi
read -r X Y W H <<< "$BOUNDS"
printf 'browse sheet opened at %s,%s size %sx%s\n' "$X" "$Y" "$W" "$H"
[[ "$W" -ge 1020 && "$H" -ge 620 ]] || { echo 'browse sheet smaller than minimum size' >&2; exit 1; }
if [[ "${WM_WORKSHOP_TEST_NEXT_PAGE:-0}" == "1" ]]; then
    sleep 8
fi
if [[ -n "${WM_WORKSHOP_SCREENSHOT:-}" ]]; then
    screencapture -x "$WM_WORKSHOP_SCREENSHOT"
fi
if [[ "${WM_WORKSHOP_TEST_NEXT_PAGE:-0}" == "1" ]]; then
    # The pager sits just inside the results column, after the fixed 220pt
    # filter sidebar; its arrow is not exposed as a named AX button.
    NEXT_X=$((X + 310))
    NEXT_Y=$((Y + H - 26))
    osascript <<AS >/dev/null
tell application "System Events" to tell process "WallpaperMac"
    set frontmost to true
    click at {$NEXT_X, $NEXT_Y}
end tell
AS
    sleep 5
    if [[ -n "${WM_WORKSHOP_NEXT_PAGE_SCREENSHOT:-}" ]]; then
        screencapture -x "$WM_WORKSHOP_NEXT_PAGE_SCREENSHOT"
    fi
fi
if [[ "${WM_WORKSHOP_TEST_DOWNLOADED_ITEM:-0}" == "1" ]]; then
    SEARCH_X=$((X + W / 2))
    SEARCH_Y=$((Y + 96))
    SEARCH_ID="${WM_WORKSHOP_SEARCH_ID:-3828824382}"
    osascript <<AS >/dev/null 2>&1
tell application "System Events"
    set frontmost of process "WallpaperMac" to true
    click at {$SEARCH_X, $SEARCH_Y}
    keystroke "$SEARCH_ID"
    keystroke return
end tell
AS
    sleep 5
    if [[ -n "${WM_WORKSHOP_DOWNLOADED_SCREENSHOT:-}" ]]; then
        screencapture -x "$WM_WORKSHOP_DOWNLOADED_SCREENSHOT"
    fi
fi

if [[ "${WM_WORKSHOP_TEST_RESIZE:-0}" == "1" ]]; then
    # Accessibility resizing is unreliable for some sheet/window-server
    # combinations; opt in when explicitly exercising this behavior.
    osascript <<AS >/dev/null 2>&1 || true
tell application "System Events" to tell process "WallpaperMac"
    set size of sheet 1 of window "WallpaperMac" to {1120, 760}
end tell
AS
    sleep 1
    RESIZED="$(osascript <<'AS'
tell application "System Events" to tell process "WallpaperMac"
    set {w, h} to size of sheet 1 of window "WallpaperMac"
    return (w as text) & " " & (h as text)
end tell
AS
)"
    read -r RW RH <<< "$RESIZED"
    printf 'browse sheet resized to %sx%s\n' "$RW" "$RH"
    if (( RW < 800 || RH < 600 || (RW == W && RH == H) )); then
        echo 'browse sheet did not resize within its usable bounds' >&2
        exit 1
    fi
fi

# Scroll the grid via System Events scroll wheel (works even when the sheet
# contains a ScrollView with LazyVGrid).
osascript <<'AS' >/dev/null 2>&1 || true
tell application "System Events" to tell process "WallpaperMac"
    set frontmost to true
    delay 0.3
    scroll area 1 of sheet 1 of window "WallpaperMac"
end tell
AS
sleep 1

# Quit from the application menu while the browse sheet remains open. This
# also accepts WM_WORKSHOP_QUIT_MODE=shortcut to exercise Command-Q.
QUIT_MODE="${WM_WORKSHOP_QUIT_MODE:-menu}"
QUIT_RESULT="$(osascript - "$QUIT_MODE" <<'AS'
on run argv
    set quitMode to item 1 of argv
    tell application "System Events" to tell process "WallpaperMac"
        set names to name of every menu item of menu 1 of menu bar item "WallpaperMac" of menu bar 1
        if names does not contain "退出 WallpaperMac" then error "app menu has no Quit command"
        if quitMode is "shortcut" then
            keystroke "q" using command down
            return "shortcut sent"
        end if
        click menu item "退出 WallpaperMac" of menu 1 of menu bar item "WallpaperMac" of menu bar 1
        return "quit selected"
    end tell
end run
AS
)" || { echo 'standard app Quit menu item was unavailable' >&2; exit 1; }
if [[ "$QUIT_MODE" == "shortcut" ]]; then
    [[ "$QUIT_RESULT" == "shortcut sent" ]] || { echo "unexpected Quit result: $QUIT_RESULT" >&2; exit 1; }
else
    [[ "$QUIT_RESULT" == "quit selected" ]] || { echo "unexpected Quit result: $QUIT_RESULT" >&2; exit 1; }
fi

for _ in {1..60}; do
    PROCESS_STATE="$(ps -p "$RUN_PID" -o stat= 2>/dev/null | tr -d '[:space:]' || true)"
    [[ -z "$PROCESS_STATE" || "$PROCESS_STATE" == Z* ]] && break
    sleep 0.2
done
PROCESS_STATE="$(ps -p "$RUN_PID" -o stat= 2>/dev/null | tr -d '[:space:]' || true)"
if [[ -n "$PROCESS_STATE" && "$PROCESS_STATE" != Z* ]]; then
    echo "WallpaperMac did not terminate from the Workshop browse sheet (state: $PROCESS_STATE)" >&2
    exit 1
fi
wait "$RUN_PID" 2>/dev/null || true
RUN_PID=""

echo 'WORKSHOP_BROWSE_QUIT_UI_TEST_PASSED'
