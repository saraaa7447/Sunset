#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
SOURCE="${1:-$ROOT/../sunset.png}"
RESOURCES="$ROOT/Resources"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

if [ ! -f "$SOURCE" ]; then
  echo "error: logo source not found at $SOURCE" >&2
  exit 1
fi

# Allow an SVG source for convenience; qlmanage is available on every macOS
# install and renders it at a useful resolution.
if [[ "$SOURCE" == *.svg ]]; then
  qlmanage -t -s 1024 -o "$TMP" "$SOURCE" >/dev/null 2>&1
  RASTER="$TMP/$(basename "$SOURCE").png"
else
  RASTER="$SOURCE"
fi

if [ ! -f "$RASTER" ]; then
  echo "error: could not rasterize $SOURCE" >&2
  exit 1
fi

xcrun swiftc "$ROOT/Tools/ComposeIcon.swift" -o "$TMP/ComposeIcon"

"$TMP/ComposeIcon" logo "$RASTER" "$TMP/AppLogo-1024.png"
"$TMP/ComposeIcon" icon "$RASTER" "$TMP/AppIcon-1024.png"

sips -z 512 512 "$TMP/AppLogo-1024.png" --out "$RESOURCES/AppLogo.png" >/dev/null

ICONSET="$TMP/AppIcon.iconset"
mkdir -p "$ICONSET"

for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$TMP/AppIcon-1024.png" \
    --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
  sips -z "$((size * 2))" "$((size * 2))" "$TMP/AppIcon-1024.png" \
    --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done

iconutil -c icns "$ICONSET" -o "$RESOURCES/AppIcon.icns"

echo "Wrote $RESOURCES/AppIcon.icns"
echo "Wrote $RESOURCES/AppLogo.png"
