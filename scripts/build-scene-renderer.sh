#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RENDERER="$ROOT/Vendor/SceneRenderer"
BRIDGE="$ROOT/Sources/SceneRendererBridge"
CARGO_BIN="${CARGO:-$(command -v cargo || true)}"

# A checkout may have a local rustup installation outside the login PATH.
if [[ -z "$CARGO_BIN" && -x "$ROOT/.build/toolchains/cargo/bin/cargo" ]]; then
    export CARGO_HOME="$ROOT/.build/toolchains/cargo"
    export RUSTUP_HOME="$ROOT/.build/toolchains/rustup"
    export PATH="$CARGO_HOME/bin:$PATH"
    CARGO_BIN="$CARGO_HOME/bin/cargo"
fi

export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.0}"
LIBRARY="$RENDERER/target/release/libscene_renderer.a"
BINDGEN="$RENDERER/target/release/uniffi-bindgen"
REGENERATE_BINDINGS=0
STAMP="$RENDERER/target/release/.wallpapermac-scene-inputs"
cd "$RENDERER"

# SwiftPM links this exact archive. Never silently fall back to a different
# target directory or an older archive left by another build.
export CARGO_TARGET_DIR="$RENDERER/target"

scene_fingerprint() {
    {
        print -r -- "$1" "$(uname -m)" "$MACOSX_DEPLOYMENT_TARGET" "${RUSTFLAGS:-}" "${RUSTUP_TOOLCHAIN:-}"
        /usr/bin/shasum -a 256 Cargo.toml Cargo.lock rust-toolchain.toml uniffi-bindgen/Cargo.toml \
            src/**/*(.) uniffi-bindgen/src/**/*(.) "$ROOT/scripts/build-scene-renderer.sh" \
            "$LIBRARY" "$BRIDGE/SceneRenderer.swift" "$BRIDGE/FFI/scene_rendererFFI.h" "$BRIDGE/FFI/module.modulemap"
    } | /usr/bin/shasum -a 256 | cut -d' ' -f1
}

if [[ -n "$CARGO_BIN" && -x "$CARGO_BIN" ]]; then
    CARGO_FLAGS=(--locked --release)
    if [[ "${OFFLINE:-0}" == "1" ]]; then
        CARGO_FLAGS+=(--offline)
    fi

    cd "$RENDERER"
    "$CARGO_BIN" build "${CARGO_FLAGS[@]}" --package scene_renderer
    "$CARGO_BIN" build "${CARGO_FLAGS[@]}" --package uniffi-bindgen
    REGENERATE_BINDINGS=1
elif [[ -n "${CARGO:-}" ]]; then
    print -u2 "CARGO points to a missing or non-executable binary: $CARGO"
    exit 1
else
    [[ -s "$STAMP" && -s "$LIBRARY" ]] || {
        print -u2 "Cargo is unavailable. Build the Scene renderer once with Rust installed."
        exit 1
    }
    compiler="$(head -n 1 "$STAMP")"
    expected="$(sed -n '2p' "$STAMP")"
    actual="$(scene_fingerprint "$compiler")"
    if [[ -z "$compiler" || -z "$actual" || "$expected" != "$actual" ]]; then
        print -u2 "Cached Scene inputs or outputs changed. Rebuild with Cargo."
        exit 1
    fi
fi

[[ -f "$LIBRARY" ]] || { print -u2 "Scene renderer library was not created."; exit 1; }

CURRENT_ARCH="$(uname -m)"
[[ "$CURRENT_ARCH" == "aarch64" ]] && CURRENT_ARCH="arm64"
LIBRARY_ARCHS="$(/usr/bin/lipo -archs "$LIBRARY" 2>/dev/null || true)"
[[ " $LIBRARY_ARCHS " == *" $CURRENT_ARCH "* ]] || {
    print -u2 "Scene renderer archive architecture '$LIBRARY_ARCHS' does not include this machine's '$CURRENT_ARCH'."
    exit 1
}

cd "$RENDERER"
if (( REGENERATE_BINDINGS )); then
    [[ -x "$BINDGEN" ]] || { print -u2 "UniFFI binding generator was not created."; exit 1; }
    GENERATED="$(mktemp -d "${TMPDIR:-/tmp}/wallpapermac-scene-bindings.XXXXXX")"
    trap 'rm -rf "$GENERATED"' EXIT INT TERM
    "$BINDGEN" generate --library "$LIBRARY" --language swift --no-format --out-dir "$GENERATED"
    sed -i '' 's/scene_rendererFFI/SceneRendererFFI/g' "$GENERATED/scene_renderer.swift"
    sed -i '' 's/^module scene_rendererFFI/module SceneRendererFFI/' "$GENERATED/scene_rendererFFI.modulemap"
    # UniFFI indents empty lines. Normalize its output before comparing it
    # with the checked-in bindings so a clean build stays reproducible.
    python3 - "$GENERATED/scene_renderer.swift" "$GENERATED/scene_rendererFFI.h" <<'PY'
from pathlib import Path
import sys

for name in sys.argv[1:]:
    path = Path(name)
    lines = path.read_bytes().splitlines()
    path.write_bytes(b"\n".join(line.rstrip() for line in lines).rstrip() + b"\n")
PY
    install_binding() {
        if ! cmp -s "$1" "$2"; then
            cp "$1" "$2"
        fi
    }
    install_binding "$GENERATED/scene_renderer.swift" "$BRIDGE/SceneRenderer.swift"
    install_binding "$GENERATED/scene_rendererFFI.h" "$BRIDGE/FFI/scene_rendererFFI.h"
    install_binding "$GENERATED/scene_rendererFFI.modulemap" "$BRIDGE/FFI/module.modulemap"
    compiler="$("$CARGO_BIN" --version) / $("${RUSTC:-rustc}" --version)"
    fingerprint="$(scene_fingerprint "$compiler")"
    printf '%s\n%s\n' "$compiler" "$fingerprint" > "$STAMP.tmp.$$"
    mv -f "$STAMP.tmp.$$" "$STAMP"
    # SwiftPM does not track external -lscene_renderer archives and skips relinking when
    # the bridge object is unchanged; nudge both executable entry points to force a relink.
    touch "$BRIDGE/SceneRenderer.swift" \
        "$ROOT/Sources/WallpaperMac/ApplicationMain.swift" \
        "$ROOT/Sources/WallpaperMacCoreTests/main.swift"
    print "Built native Scene renderer and refreshed Swift bindings."
else
    print "Using cached native Scene renderer and checked-in Swift bindings."
fi
