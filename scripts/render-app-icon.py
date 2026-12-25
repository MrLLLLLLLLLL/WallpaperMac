#!/usr/bin/env python3
"""Package the original transparent artwork as a multi-resolution macOS icon."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "Assets" / "WallpaperMacLogo.png"
OUTPUT = ROOT / "Assets" / "AppIcon.icns"

if not SOURCE.is_file():
    raise SystemExit(f"missing logo source: {SOURCE}")

# macOS requires both 1x and 2x representations. Keep the previous icon
# intact until every representation has been converted successfully.
with tempfile.TemporaryDirectory(prefix=".icon-", dir=OUTPUT.parent) as temp:
    iconset = Path(temp) / "AppIcon.iconset"
    iconset.mkdir()
    for points in (16, 32, 128, 256, 512):
        for scale, suffix in ((1, ""), (2, "@2x")):
            size = str(points * scale)
            output = iconset / f"icon_{points}x{points}{suffix}.png"
            subprocess.run(
                ["/usr/bin/sips", "-z", size, size, str(SOURCE), "--out", str(output)],
                check=True, stdout=subprocess.DEVNULL,
            )
    result = Path(temp) / OUTPUT.name
    subprocess.run(["/usr/bin/iconutil", "-c", "icns", str(iconset), "-o", str(result)], check=True)
    result.replace(OUTPUT)

print(f"generated {OUTPUT}")
