#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="${SUNSET_BUILD_DIR:-$ROOT/build}"
REQUESTED_ARCH="${SUNSET_ARCH:-native}"
CONFIGURATION="${SUNSET_CONFIGURATION:-debug}"
CREATE_ZIP=0
ALLOW_NO_PYTHON="${SUNSET_ALLOW_NO_PYTHON:-0}"

die() {
  echo "error: $*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: ./build.sh [options]

Build Sunset.app for macOS.

Options:
  --arch <native|arm64|x86_64|all>  Target architecture (default: native; env: SUNSET_ARCH)
  --config <debug|release>          Swift build configuration (default: debug; env: SUNSET_CONFIGURATION)
  --release                         Shortcut for --config release
  --debug                           Shortcut for --config debug
  --zip                             Package the built .app bundle into a .zip archive
  --output-dir <dir>                Output directory (default: ./build; env: SUNSET_BUILD_DIR)
  -h, --help                        Show this help message

Environment variables:
  CODESIGN_IDENTITY                 Code signing identity (falls back to .codesign-identity, then ad-hoc "-")
  SUNSET_ALLOW_NO_PYTHON=1          Allow explicit arch builds without a bundled Python runtime
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --arch)
      [ "$#" -ge 2 ] || die "--arch requires a value"
      REQUESTED_ARCH="$2"
      shift 2
      ;;
    --config)
      [ "$#" -ge 2 ] || die "--config requires a value"
      CONFIGURATION="$2"
      shift 2
      ;;
    --release)
      CONFIGURATION="release"
      shift
      ;;
    --debug)
      CONFIGURATION="debug"
      shift
      ;;
    --zip)
      CREATE_ZIP=1
      shift
      ;;
    --output-dir)
      [ "$#" -ge 2 ] || die "--output-dir requires a value"
      BUILD_DIR="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown option: $1 (run with --help for usage)"
      ;;
  esac
done

case "$CONFIGURATION" in
  debug|release) ;;
  *) die "unsupported configuration: $CONFIGURATION (expected debug or release)" ;;
esac

if [ "$REQUESTED_ARCH" = "all" ]; then
  EXTRA_ARGS=(--config "$CONFIGURATION" --output-dir "$BUILD_DIR")
  if [ "$CREATE_ZIP" -eq 1 ]; then
    EXTRA_ARGS+=(--zip)
  fi
  "$0" --arch arm64 "${EXTRA_ARGS[@]}"
  "$0" --arch x86_64 "${EXTRA_ARGS[@]}"
  exit 0
fi

SDK="$(xcrun --sdk macosx --show-sdk-path)"
HOST_ARCH="$(uname -m)"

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
    die "unsupported architecture: $TARGET_ARCH"
    ;;
esac

PY_BUNDLE_SRC="$ROOT/python/bundle-$TARGET_ARCH"
if [ ! -d "$PY_BUNDLE_SRC" ] && [ "$TARGET_ARCH" = "$HOST_ARCH" ] && [ -d "$ROOT/python/bundle" ]; then
  PY_BUNDLE_SRC="$ROOT/python/bundle"
fi

if [ -d "$PY_BUNDLE_SRC" ]; then
  [ -x "$PY_BUNDLE_SRC/bin/python3" ] || die "Python runtime is missing bin/python3: $PY_BUNDLE_SRC"
  RUNTIME_INFO="$(file -bL "$PY_BUNDLE_SRC/bin/python3")"
  if ! printf '%s' "$RUNTIME_INFO" | grep -q "$TARGET_ARCH"; then
    echo "error: Python runtime at $PY_BUNDLE_SRC is not $TARGET_ARCH" >&2
    echo "       Build it with: ./bundle-python.sh --arch $TARGET_ARCH" >&2
    exit 1
  fi
elif [ "$REQUESTED_ARCH" != "native" ] && [ "$ALLOW_NO_PYTHON" != "1" ]; then
  echo "error: no Python runtime for $TARGET_ARCH at $PY_BUNDLE_SRC" >&2
  echo "       Build one with: ./bundle-python.sh --arch $TARGET_ARCH" >&2
  exit 1
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Inter" "$APP/Contents/Resources/Licenses"

SWIFTC_FLAGS=(
  -parse-as-library
  -sdk "$SDK"
  -target "$TARGET"
)
if [ "$CONFIGURATION" = "release" ]; then
  SWIFTC_FLAGS+=(-O)
fi

SWIFT_SOURCES=("$ROOT"/Sources/*.swift)

echo "Building Sunset ($CONFIGURATION) for $TARGET"
xcrun swiftc \
  "${SWIFTC_FLAGS[@]}" \
  "${SWIFT_SOURCES[@]}" \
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
# ./bundle-python.sh. Dev builds can still fall back to python/venv.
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
  echo "      Build one with: ./bundle-python.sh"
fi

# Prefer explicit env var, then a local gitignored file, then ad-hoc signing.
# To persist a stable identity for Keychain "Always Allow", create:
#   echo 'Apple Development: Your Name (TEAMID)' > .codesign-identity
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:-}"
if [ -z "$CODESIGN_IDENTITY" ] && [ -f "$ROOT/.codesign-identity" ]; then
  CODESIGN_IDENTITY="$(tr -d '\n' < "$ROOT/.codesign-identity" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
fi
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
codesign --force --deep --sign "$CODESIGN_IDENTITY" "$APP"

echo "Built $APP"
echo "Code signed with: $CODESIGN_IDENTITY"

if [ -x "$PY_BUNDLE_DST/bin/python3" ]; then
  echo "Bundled Python runtime: $PY_BUNDLE_DST"
elif [ ! -x "$ROOT/python/venv/bin/python3" ]; then
  echo "note: No bundled Python runtime or dev venv found."
  echo "      For a portable app: ./bundle-python.sh && ./build.sh"
  echo "      For local dev only: ./setup-python.sh"
fi

if [ "$CREATE_ZIP" -eq 1 ]; then
  ZIP_PATH="${APP%.app}.zip"
  rm -f "$ZIP_PATH"
  APP_BASENAME="$(basename "$APP")"
  if [ "$APP_BASENAME" = "Sunset.app" ]; then
    ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP_PATH"
  else
    STAGE_DIR="$(mktemp -d)"
    ditto "$APP" "$STAGE_DIR/Sunset.app"
    ditto -c -k --sequesterRsrc --keepParent "$STAGE_DIR/Sunset.app" "$ZIP_PATH"
    rm -rf "$STAGE_DIR"
  fi
  echo "Packaged $ZIP_PATH"
fi
