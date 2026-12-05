#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="${SUNSET_BUILD_DIR:-$ROOT/build}"
REQUESTED_ARCH="${SUNSET_ARCH:-native}"
CONFIGURATION="${SUNSET_CONFIGURATION:-debug}"
CREATE_ZIP=0

die() {
  echo "error: $*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: ./build.sh [options]

Build native Sunset.app for macOS.

Options:
  --arch <native|arm64|x86_64|universal|all>
                                Target architecture (default: native; env: SUNSET_ARCH)
  --config <debug|release>      Swift build configuration (default: debug; env: SUNSET_CONFIGURATION)
  --release                     Shortcut for --config release
  --debug                       Shortcut for --config debug
  --zip                         Package the built .app bundle into a .zip archive
  --output-dir <dir>            Output directory (default: ./build; env: SUNSET_BUILD_DIR)
  -h, --help                    Show this help message

Environment variables:
  CODESIGN_IDENTITY             Code signing identity (falls back to .codesign-identity, then ad-hoc "-")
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

case "$REQUESTED_ARCH" in
  native)
    ARCHS=("$HOST_ARCH")
    APP="$BUILD_DIR/Sunset.app"
    ;;
  universal)
    ARCHS=(arm64 x86_64)
    APP="$BUILD_DIR/Sunset.app"
    ;;
  arm64|x86_64)
    ARCHS=("$REQUESTED_ARCH")
    APP="$BUILD_DIR/Sunset-$REQUESTED_ARCH.app"
    ;;
  *)
    die "unsupported architecture: $REQUESTED_ARCH"
    ;;
esac

SWIFT_SOURCES=("$ROOT"/Sources/*.swift)

compile_slice() {
  local arch="$1"
  local output_bin="$2"
  local target="${arch}-apple-macosx14.0"
  local flags=(
    -parse-as-library
    -sdk "$SDK"
    -target "$target"
  )
  if [ "$CONFIGURATION" = "release" ]; then
    flags+=(-O)
  fi

  echo "Building Sunset ($CONFIGURATION) for $target"
  xcrun swiftc \
    "${flags[@]}" \
    "${SWIFT_SOURCES[@]}" \
    -lsqlite3 \
    -o "$output_bin"
}

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Inter" "$APP/Contents/Resources/Licenses"

if [ "${#ARCHS[@]}" -eq 1 ]; then
  compile_slice "${ARCHS[0]}" "$APP/Contents/MacOS/Sunset"
else
  TMP_BIN_DIR="$(mktemp -d)"
  trap 'rm -rf "$TMP_BIN_DIR"' EXIT
  SLICE_BINS=()
  for arch in "${ARCHS[@]}"; do
    slice_bin="$TMP_BIN_DIR/Sunset-$arch"
    compile_slice "$arch" "$slice_bin"
    SLICE_BINS+=("$slice_bin")
  done
  echo "Creating universal binary with lipo"
  lipo -create "${SLICE_BINS[@]}" -output "$APP/Contents/MacOS/Sunset"
fi

cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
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

# Prefer explicit env var, then a local gitignored file, then ad-hoc signing.
# To persist a stable identity for Keychain "Always Allow", create:
#   echo 'Apple Development: Your Name (TEAMID)' > .codesign-identity
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:-}"
if [ -z "$CODESIGN_IDENTITY" ] && [ -f "$ROOT/.codesign-identity" ]; then
  CODESIGN_IDENTITY="$(tr -d '\n' < "$ROOT/.codesign-identity" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
fi
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
codesign --force --deep --sign "$CODESIGN_IDENTITY" "$APP"

echo "Built $APP ($(lipo -archs "$APP/Contents/MacOS/Sunset"))"
echo "Code signed with: $CODESIGN_IDENTITY"

if [ "$CREATE_ZIP" -eq 1 ]; then
  ZIP_PATH="${APP%.app}.zip"
  rm -f "$ZIP_PATH"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP_PATH"
  echo "Packaged $ZIP_PATH"
fi
