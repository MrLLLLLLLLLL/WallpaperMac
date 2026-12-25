#!/bin/zsh
# Use the same Markdown in the installed app and the GitHub release.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
VERSION="$1"
awk -v version="$VERSION" '
    index($0, "## [" version "] - ") == 1 { found = 1; next }
    found && index($0, "## [") == 1 { exit }
    found {
        if ($0 ~ /[^[:space:]]/) hasContent = 1
        if ($0 == "添加了新的功能：" || $0 == "修复了已知问题：" || $0 == "优化了使用体验：") {
            print "### " $0 "\n"
        } else {
            print
        }
    }
    END {
        if (!hasContent) {
            print "Missing CHANGELOG section for version " version > "/dev/stderr"
            exit 1
        }
    }
' "$ROOT/CHANGELOG.md"
