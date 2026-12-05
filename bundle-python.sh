#!/bin/bash
set -euo pipefail

# Build a relocatable Python runtime for bundling inside Sunset.app at
# Contents/Resources/python so the app can run on machines without a matching
# dev Python or atproto install.
#
# Uses python-build-standalone (astral-sh/python-build-standalone) install_only
# archives.

ROOT="$(cd "$(dirname "$0")" && pwd)"
CACHE_DIR="$ROOT/python/.bundle-cache"
HOST_ARCH="$(uname -m)"
REQUESTED_ARCH="${SUNSET_ARCH:-native}"
REQUIREMENTS="$ROOT/requirements.txt"

# Pinned python-build-standalone release and CPython version.
# Override the download URL with SUNSET_PBS_URL if needed.
PYTHON_MAJOR_MINOR="3.13"
PYTHON_VERSION="3.13.2"
PYTHON_ABI="cp313"
PBS_RELEASE="20250212"

die() {
  echo "error: $*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: ./bundle-python.sh [options]

Download and prepare a relocatable Python runtime for bundling inside Sunset.app.

Options:
  --arch <native|arm64|x86_64|all>  Target architecture (default: native; env: SUNSET_ARCH)
  -h, --help                        Show this help message

Environment variables:
  SUNSET_PBS_URL                    Override the python-build-standalone archive URL
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --arch)
      [ "$#" -ge 2 ] || die "--arch requires a value"
      REQUESTED_ARCH="$2"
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

if [ "$REQUESTED_ARCH" = "all" ]; then
  "$0" --arch arm64
  "$0" --arch x86_64
  exit 0
fi

if [ "$REQUESTED_ARCH" = "native" ]; then
  TARGET_ARCH="$HOST_ARCH"
  BUNDLE_DIR="$ROOT/python/bundle"
else
  TARGET_ARCH="$REQUESTED_ARCH"
  BUNDLE_DIR="$ROOT/python/bundle-$TARGET_ARCH"
fi

case "$TARGET_ARCH" in
  arm64)
    PBS_TRIPLE="aarch64-apple-darwin"
    PIP_PLATFORM="macosx_11_0_arm64"
    ;;
  x86_64)
    PBS_TRIPLE="x86_64-apple-darwin"
    PIP_PLATFORM="macosx_10_13_x86_64"
    ;;
  *)
    die "unsupported architecture: $TARGET_ARCH"
    ;;
esac

[ -f "$REQUIREMENTS" ] || die "requirements file not found: $REQUIREMENTS"

DEFAULT_PBS_URL="https://github.com/astral-sh/python-build-standalone/releases/download/${PBS_RELEASE}/cpython-${PYTHON_VERSION}%2B${PBS_RELEASE}-${PBS_TRIPLE}-install_only_stripped.tar.gz"
PBS_URL="${SUNSET_PBS_URL:-$DEFAULT_PBS_URL}"

ARCHIVE_NAME="$(basename "${PBS_URL%%\?*}")"
ARCHIVE_PATH="$CACHE_DIR/$ARCHIVE_NAME"

mkdir -p "$CACHE_DIR"

if [ ! -f "$ARCHIVE_PATH" ]; then
  echo "Downloading Python runtime:"
  echo "  $PBS_URL"
  TMP_ARCHIVE="$ARCHIVE_PATH.tmp"
  rm -f "$TMP_ARCHIVE"
  curl -fL --retry 3 --retry-delay 2 -o "$TMP_ARCHIVE" "$PBS_URL"
  mv "$TMP_ARCHIVE" "$ARCHIVE_PATH"
else
  echo "Using cached Python runtime archive: $ARCHIVE_PATH"
fi

echo "Preparing $TARGET_ARCH runtime at $BUNDLE_DIR"
rm -rf "$BUNDLE_DIR"
mkdir -p "$ROOT/python"

EXTRACT_DIR="$(mktemp -d "$ROOT/python/.extract.XXXXXX")"
cleanup_extract() {
  if [ -n "${EXTRACT_DIR:-}" ] && [ -d "$EXTRACT_DIR" ]; then
    rm -rf "$EXTRACT_DIR"
  fi
}
trap cleanup_extract EXIT

tar -xzf "$ARCHIVE_PATH" -C "$EXTRACT_DIR"

if [ ! -d "$EXTRACT_DIR/python" ]; then
  echo "error: expected extracted archive to contain a top-level 'python' directory" >&2
  echo "Contents of $EXTRACT_DIR:" >&2
  ls -la "$EXTRACT_DIR" >&2 || true
  exit 1
fi

mv "$EXTRACT_DIR/python" "$BUNDLE_DIR"
cleanup_extract
EXTRACT_DIR=""

PYTHON_BIN=""
for candidate in \
  "$BUNDLE_DIR/bin/python3" \
  "$BUNDLE_DIR/bin/python${PYTHON_MAJOR_MINOR}" \
  "$BUNDLE_DIR/bin/python3.13" \
  "$BUNDLE_DIR/bin/python3.12" \
  "$BUNDLE_DIR/bin/python3.14"; do
  if [ -x "$candidate" ]; then
    PYTHON_BIN="$candidate"
    break
  fi
done

[ -n "$PYTHON_BIN" ] || die "bundled python3 executable not found in $BUNDLE_DIR/bin"

if ! file -bL "$PYTHON_BIN" | grep -q "$TARGET_ARCH"; then
  die "extracted Python binary does not match $TARGET_ARCH: $PYTHON_BIN"
fi

SITE_PACKAGES="$BUNDLE_DIR/lib/python${PYTHON_MAJOR_MINOR}/site-packages"
if [ ! -d "$SITE_PACKAGES" ]; then
  for dir in "$BUNDLE_DIR"/lib/python3.*/site-packages; do
    if [ -d "$dir" ]; then
      SITE_PACKAGES="$dir"
      break
    fi
  done
fi
[ -d "$SITE_PACKAGES" ] || die "site-packages not found in $BUNDLE_DIR"

if [ "$TARGET_ARCH" = "$HOST_ARCH" ]; then
  echo "Using bundled interpreter: $PYTHON_BIN"
  "$PYTHON_BIN" --version

  if ! "$PYTHON_BIN" -m pip --version >/dev/null 2>&1; then
    echo "Bootstrapping pip in bundled runtime"
    "$PYTHON_BIN" -m ensurepip --upgrade || true
  fi

  "$PYTHON_BIN" -m pip install --upgrade -r "$REQUIREMENTS"

  PYTHONDONTWRITEBYTECODE=1 "$PYTHON_BIN" - <<'PY'
from importlib.metadata import version

import atproto

print(f"atproto {version('atproto')}: {atproto.__file__}")
PY
else
  echo "Cross-installing $TARGET_ARCH packages from $HOST_ARCH"

  HOST_PYTHON=""
  for candidate in \
    "$ROOT/python/venv/bin/python3" \
    "$ROOT/python/bundle/bin/python3" \
    "$ROOT/python/bundle-$HOST_ARCH/bin/python3"; do
    if [ -x "$candidate" ] && "$candidate" -m pip --version >/dev/null 2>&1; then
      HOST_PYTHON="$candidate"
      break
    fi
  done

  if [ -z "$HOST_PYTHON" ] && command -v python3 >/dev/null 2>&1; then
    if python3 -m pip --version >/dev/null 2>&1; then
      HOST_PYTHON="$(command -v python3)"
    fi
  fi

  [ -n "$HOST_PYTHON" ] || die "cross builds need a host Python with pip"

  echo "Using host interpreter: $HOST_PYTHON"
  "$HOST_PYTHON" --version

  find "$SITE_PACKAGES" -maxdepth 1 \( -name 'pip' -o -name 'pip-*.dist-info' \) -exec rm -rf {} + 2>/dev/null || true
  find "$BUNDLE_DIR/bin" -maxdepth 1 -name 'pip*' -delete 2>/dev/null || true

  "$HOST_PYTHON" -m pip install \
    --target "$SITE_PACKAGES" \
    --platform "$PIP_PLATFORM" \
    --python-version "$PYTHON_MAJOR_MINOR" \
    --implementation cp \
    --abi "$PYTHON_ABI" \
    --only-binary=:all: \
    --ignore-installed \
    -r "$REQUIREMENTS"

  "$HOST_PYTHON" - "$SITE_PACKAGES" <<'PY'
import sys
from importlib.metadata import distributions

site = sys.argv[1]
versions = {
    dist.metadata["Name"].lower().replace("_", "-"): dist.version
    for dist in distributions(path=[site])
}
required = ["atproto", "cryptography", "pydantic-core", "libipld", "websockets", "zstandard", "pip"]
missing = [name for name in required if name not in versions]
if missing:
    raise SystemExit(f"missing packages: {', '.join(missing)}")
print("Verified packages:", ", ".join(f"{name} {versions[name]}" for name in required))
PY

  NATIVE_EXTENSION=""
  while IFS= read -r ext; do
    NATIVE_EXTENSION="$ext"
    break
  done < <(find "$SITE_PACKAGES" -type f -name '*.so')

  if [ -n "$NATIVE_EXTENSION" ] && ! file "$NATIVE_EXTENSION" | grep -q "$TARGET_ARCH"; then
    die "native extension does not match $TARGET_ARCH: $NATIVE_EXTENSION"
  fi
fi

# Remove common build/cache artifacts to keep the bundle smaller.
find "$BUNDLE_DIR" -type d -name '__pycache__' -prune -exec rm -rf {} + 2>/dev/null || true
find "$BUNDLE_DIR" -type f \( -name '*.pyc' -o -name '*.pyo' \) -delete 2>/dev/null || true

echo
echo "Bundled Python runtime ready: $BUNDLE_DIR"
if [ "$REQUESTED_ARCH" = "native" ]; then
  echo "Next: ./build.sh"
else
  echo "Next: ./build.sh --arch $TARGET_ARCH"
fi
