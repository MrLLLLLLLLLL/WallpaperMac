#!/bin/zsh
# Publishes the current VERSION as a GitHub release and immediately verifies
# the live artifacts. Run only after test-release.sh passes and the release
# commit is on main. Idempotent for re-runs: if the tag or release already
# exists it fails fast instead of creating a duplicate.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VERSION="$(tr -d '[:space:]' < VERSION)"
if [[ ! "$VERSION" =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]]; then
    print -u2 "Invalid VERSION: $VERSION"
    exit 1
fi

ZIP="dist/WallpaperMac-v${VERSION}-macOS.zip"
DMG="dist/WallpaperMac-v${VERSION}-macOS.dmg"
SUMS="dist/WallpaperMac-v${VERSION}-SHA256SUMS.txt"
PUBLIC_KEY="${WALLPAPERMAC_UPDATE_SIGNING_PUBLIC_KEY:-$ROOT/secrets/WallpaperMac.update.key.pub}"
NOTES_FILE="$(mktemp "${TMPDIR:-/tmp}/wallpapermac-release-body.XXXXXX")"
trap 'rm -f "$NOTES_FILE"' EXIT INT TERM

awk -v version="$VERSION" '
    index($0, "## [" version "] - ") == 1 { found = 1; next }
    found && index($0, "## [") == 1 { exit }
    found { print }
' CHANGELOG.md > "$NOTES_FILE"
[[ -s "$NOTES_FILE" ]] || { print -u2 "Missing CHANGELOG section for version $VERSION"; exit 1; }

for f in "$ZIP" "$ZIP.sig" "$DMG" "$SUMS"; do
    [[ -f "$f" ]] || { print -u2 "Missing release artifact: $f (run build-release.sh first)"; exit 1; }
done
command -v gh >/dev/null || { print -u2 "gh CLI is required"; exit 1; }

if [[ "${1:-}" != "--yes" ]]; then
    print -u2 "This will tag v$VERSION, push it, create a GitHub release, and verify the live artifacts."
    print -u2 "Re-run with --yes to proceed."
    exit 2
fi

# A release tag is allowed only for the commit that is already on main. This
# prevents tagging a local-only or unrelated HEAD when publishing manually.
if [[ "$(git symbolic-ref --short -q HEAD)" != "main" ]]; then
    print -u2 "publish-release.sh must run from main."
    exit 1
fi
if ! git diff --quiet || ! git diff --cached --quiet; then
    print -u2 "Working tree must be clean before publishing."
    exit 1
fi
git fetch origin main
if [[ "$(git rev-list --left-right --count HEAD...origin/main)" != $'0\t0' ]]; then
    print -u2 "HEAD is not synchronized with origin/main; push or reconcile main first."
    exit 1
fi

# Verify the local artifacts once more before publishing.
swift scripts/update-signing-tool.swift verify "$ZIP" "$ZIP.sig" "$PUBLIC_KEY"

if git rev-parse -q --verify "refs/tags/v$VERSION" >/dev/null; then
    print -u2 "Tag v$VERSION already exists."
    exit 1
fi

printf '%s\n' "== Tagging v$VERSION =="
git tag -a "v$VERSION" -m "WallpaperMac $VERSION"
git push origin "v$VERSION"

printf '%s\n' "== Creating GitHub release =="
gh release create "v$VERSION" \
    --title "WallpaperMac $VERSION" \
    --notes-file "$NOTES_FILE" \
    "$DMG" "$ZIP" "$ZIP.sig" "$SUMS"

printf '%s\n' '== Verifying live artifacts (production smoke) =='
./scripts/update-artifact-smoke.sh

printf '%s\n' "PUBLISH_RELEASE_PASSED v$VERSION"
