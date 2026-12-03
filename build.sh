#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$ROOT/build"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
HOST_ARCH="$(uname -m)"
REQUESTED_ARCH="${SUNSET_ARCH:-native}"

if [ "$REQUESTED_ARCH" = "all" ]; then
  SUNSET_ARCH=arm64 "$0"
  SUNSET_ARCH=x86_64 "$0"
  exit 0
fi

if [ "$REQUESTED_ARCH" = "native" ]; then
  TARGET_ARCH="$HOST_ARCH"
  APP="$BUILD_DIR/Sunset.app"
else
  TARGET_ARCH="$REQUESTED_ARCH"
  APP="$BUILD_DIR/Sunset-$TARGET_ARCH.app"
fi

case "$TARGET_ARCH" in
  arm64)
    TARGET="arm64-apple-macosx14.0"
    ;;
  x86_64)
    TARGET="x86_64-apple-macosx14.0"
    ;;
  *)
    echo "error: unsupported architecture: $TARGET_ARCH" >&2
    exit 1
    ;;
esac

PY_BUNDLE_SRC="$ROOT/python/bundle-$TARGET_ARCH"
if [ ! -d "$PY_BUNDLE_SRC" ] && [ "$TARGET_ARCH" = "$HOST_ARCH" ] && [ -d "$ROOT/python/bundle" ]; then
  PY_BUNDLE_SRC="$ROOT/python/bundle"
fi

if [ -d "$PY_BUNDLE_SRC" ]; then
  if [ ! -x "$PY_BUNDLE_SRC/bin/python3" ]; then
    echo "error: Python runtime is missing bin/python3: $PY_BUNDLE_SRC" >&2
    exit 1
  fi
  RUNTIME_INFO="$(file -bL "$PY_BUNDLE_SRC/bin/python3")"
  if ! printf '%s' "$RUNTIME_INFO" | grep -q "$TARGET_ARCH"; then
    echo "error: Python runtime at $PY_BUNDLE_SRC is not $TARGET_ARCH" >&2
    echo "       Build it with SUNSET_ARCH=$TARGET_ARCH ./Sunset/bundle-python.sh" >&2
    exit 1
  fi
elif [ "$REQUESTED_ARCH" != "native" ]; then
  echo "error: no Python runtime for $TARGET_ARCH at $PY_BUNDLE_SRC" >&2
  echo "       Build one with SUNSET_ARCH=$TARGET_ARCH ./Sunset/bundle-python.sh" >&2
  exit 1
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Inter" "$APP/Contents/Resources/Licenses"

echo "Building Sunset for $TARGET"
xcrun swiftc \
  -parse-as-library \
  -sdk "$SDK" \
  -target "$TARGET" \
  "$ROOT"/Sources/*.swift \
  -lsqlite3 \
  -o "$APP/Contents/MacOS/Sunset"

cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/Resources/bridge.py" "$APP/Contents/Resources/bridge.py"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$ROOT/Resources/AppLogo.png" "$APP/Contents/Resources/AppLogo.png"
cp "$ROOT/Resources/SunsetLogo.svg" "$APP/Contents/Resources/SunsetLogo.svg"
cp "$ROOT/Resources/Inter/"*.otf "$APP/Contents/Resources/Inter/"
cp "$ROOT/Resources/Inter/OFL.txt" "$APP/Contents/Resources/Inter/OFL.txt"
cp -R "$ROOT/Resources/Licenses/." "$APP/Contents/Resources/Licenses/"
if [ -f "$ROOT/THIRD_PARTY_NOTICES.md" ]; then
  cp "$ROOT/THIRD_PARTY_NOTICES.md" "$APP/Contents/Resources/THIRD_PARTY_NOTICES.md"
fi
if [ -f "$ROOT/LICENSE" ]; then
  cp "$ROOT/LICENSE" "$APP/Contents/Resources/LICENSE"
fi
chmod +x "$APP/Contents/Resources/bridge.py"

# Bundle a relocatable Python runtime for portable builds. Create it with
# ./Sunset/bundle-python.sh. Dev builds can still fall back to Sunset/python/venv.
PY_BUNDLE_DST="$APP/Contents/Resources/python"
if [ -d "$PY_BUNDLE_SRC" ]; then
  echo "Bundling Python runtime from $PY_BUNDLE_SRC"
  rm -rf "$PY_BUNDLE_DST"
  if command -v ditto >/dev/null 2>&1; then
    ditto "$PY_BUNDLE_SRC" "$PY_BUNDLE_DST"
  else
    cp -R "$PY_BUNDLE_SRC" "$PY_BUNDLE_DST"
  fi
  chmod -R u+w "$PY_BUNDLE_DST"
  find "$PY_BUNDLE_DST/bin" -maxdepth 1 -type f -exec chmod +x {} + 2>/dev/null || true
else
  echo "note: no Python runtime for $TARGET_ARCH at $PY_BUNDLE_SRC"
  echo "      Build one with ./Sunset/bundle-python.sh"
fi

# Prefer explicit env var, then a local gitignored file, then ad-hoc signing.
# To persist a stable identity for Keychain "Always Allow", create:
#   echo 'Apple Development: Your Name (TEAMID)' > Sunset/.codesign-identity
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:-}"
if [ -z "$CODESIGN_IDENTITY" ] && [ -f "$ROOT/.codesign-identity" ]; then
  CODESIGN_IDENTITY="$(tr -d '\n' < "$ROOT/.codesign-identity" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
fi
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
codesign --force --deep --sign "$CODESIGN_IDENTITY" "$APP"

echo "Built $APP"
echo "Code signed with: $CODESIGN_IDENTITY"
if [ -x "$PY_BUNDLE_DST/bin/python3" ] || ls "$PY_BUNDLE_DST"/bin/python3* >/dev/null 2>&1; then
  echo "Bundled Python runtime: $PY_BUNDLE_DST"
elif [ ! -x "$ROOT/python/venv/bin/python3" ]; then
  echo "note: No bundled Python runtime or dev venv found."
  echo "      For a portable app: ./Sunset/bundle-python.sh && ./Sunset/build.sh"
  echo "      For local dev only: ./Sunset/setup-python.sh"
fi
