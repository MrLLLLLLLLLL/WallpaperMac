#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MODE="${1:-quick}"
if (( $# > 0 )); then
    shift
fi

usage() {
    cat <<'EOF'
Usage:
  ./scripts/test.sh core [name-fragment]  Run all or matching core tests
  ./scripts/test.sh quick [name-fragment] Validate template, build, then run core tests
  ./scripts/test.sh list                  List core test names
  ./scripts/test.sh ui                    Run the Workshop browse UI regression
  ./scripts/test.sh release               Run the complete release gate

Examples:
  ./scripts/test.sh core "browse query"
  ./scripts/test.sh quick "web wallpaper"
EOF
}

case "$MODE" in
    core)
        (( $# <= 1 )) || { usage >&2; exit 2; }
        cd "$ROOT"
        ./scripts/build-scene-renderer.sh
        if (( $# == 1 )); then
            swift run WallpaperMacCoreTests --filter "$1"
        else
            swift run WallpaperMacCoreTests
        fi
        ;;
    quick)
        (( $# <= 1 )) || { usage >&2; exit 2; }
        cd "$ROOT"
        ./scripts/validate-web-wallpaper-template.sh
        ./scripts/build-scene-renderer.sh
        swift build
        swift build --product WallpaperMacCoreTests
        if (( $# == 1 )); then
            "$ROOT/.build/debug/WallpaperMacCoreTests" --filter "$1"
        else
            "$ROOT/.build/debug/WallpaperMacCoreTests"
        fi
        ;;
    list)
        (( $# == 0 )) || { usage >&2; exit 2; }
        cd "$ROOT"
        ./scripts/build-scene-renderer.sh
        swift run WallpaperMacCoreTests --list
        ;;
    ui)
        (( $# == 0 )) || { usage >&2; exit 2; }
        "$ROOT/scripts/workshop-browse-ui-test.sh"
        ;;
    release)
        (( $# == 0 )) || { usage >&2; exit 2; }
        "$ROOT/scripts/test-release.sh"
        ;;
    -h|--help|help)
        usage
        ;;
    *)
        usage >&2
        exit 2
        ;;
esac
