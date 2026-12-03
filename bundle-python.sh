#!/bin/bash
set -euo pipefail

# Build a relocatable Python runtime for bundling inside Sunset.app at
# Contents/Resources/python so the app can run on machines without a matching
# dev Python or atproto install.
#
# Uses python-build-standalone (astral-sh/python-build-standalone) install_only
# archives. Override the download URL with SUNSET_PBS_URL if needed.

ROOT="$(cd "$(dirname "$0")" && pwd)"
BUNDLE_DIR="$ROOT/python/bundle"
CACHE_DIR="$ROOT/python/.bundle-cache"

ARCH="$(uname -m)"
case "$ARCH" in
  arm64)  PBS_TRIPLE="aarch64-apple-darwin" ;;
  x86_64) PBS_TRIPLE="x86_64-apple-darwin" ;;
  *)
    echo "error: unsupported architecture: $ARCH" >&2
    exit 1
    ;;
esac

# Pinned python-build-standalone release/CPython version (known-good URL shape).
# Override with SUNSET_PBS_URL for a different release, arch, or Python version.
DEFAULT_PBS_URL="https://github.com/astral-sh/python-build-standalone/releases/download/20250212/cpython-3.13.2%2B20250212-${PBS_TRIPLE}-install_only_stripped.tar.gz"
PBS_URL="${SUNSET_PBS_URL:-$DEFAULT_PBS_URL}"

ARCHIVE_NAME="$(basename "${PBS_URL%%\?*}")"
ARCHIVE_PATH="$CACHE_DIR/$ARCHIVE_NAME"

mkdir -p "$CACHE_DIR"

if [ ! -f "$ARCHIVE_PATH" ]; then
  echo "Downloading Python runtime:"
  echo "  $PBS_URL"
  TMP_ARCHIVE="$ARCHIVE_PATH.tmp"
  curl -fL --retry 3 --retry-delay 2 -o "$TMP_ARCHIVE" "$PBS_URL"
  mv "$TMP_ARCHIVE" "$ARCHIVE_PATH"
else
  echo "Using cached Python runtime archive: $ARCHIVE_PATH"
fi

echo "Preparing bundled runtime at $BUNDLE_DIR"
rm -rf "$BUNDLE_DIR"
mkdir -p "$ROOT/python"

EXTRACT_DIR="$(mktemp -d "$ROOT/python/.extract.XXXXXX")"
cleanup_extract() { rm -rf "$EXTRACT_DIR"; }
trap cleanup_extract EXIT

tar -xzf "$ARCHIVE_PATH" -C "$EXTRACT_DIR"

if [ ! -d "$EXTRACT_DIR/python" ]; then
  echo "error: expected extracted archive to contain a top-level 'python' directory" >&2
  echo "Contents of $EXTRACT_DIR:" >&2
  ls -la "$EXTRACT_DIR" >&2 || true
  exit 1
fi

mv "$EXTRACT_DIR/python" "$BUNDLE_DIR"
trap - EXIT
cleanup_extract

PYTHON_BIN=""
for candidate in "$BUNDLE_DIR/bin/python3" "$BUNDLE_DIR/bin/python3.13" "$BUNDLE_DIR/bin/python3.12" "$BUNDLE_DIR/bin/python3.14"; do
  if [ -x "$candidate" ]; then
    PYTHON_BIN="$candidate"
    break
  fi
done

if [ -z "$PYTHON_BIN" ]; then
  echo "error: bundled python3 executable not found in $BUNDLE_DIR/bin" >&2
  exit 1
fi

echo "Using bundled interpreter: $PYTHON_BIN"
"$PYTHON_BIN" --version

if ! "$PYTHON_BIN" -m pip --version >/dev/null 2>&1; then
  echo "Bootstrapping pip in bundled runtime"
  "$PYTHON_BIN" -m ensurepip --upgrade || true
fi

"$PYTHON_BIN" -m pip install --upgrade pip setuptools wheel
"$PYTHON_BIN" -m pip install "atproto==0.0.75"

PYTHONDONTWRITEBYTECODE=1 "$PYTHON_BIN" - <<'PY'
from importlib.metadata import version

import atproto

print(f"atproto {version('atproto')}: {atproto.__file__}")
PY

# Remove common build/cache artifacts to keep the bundle smaller.
find "$BUNDLE_DIR" -type d -name '__pycache__' -prune -exec rm -rf {} + 2>/dev/null || true
find "$BUNDLE_DIR" -type f \( -name '*.pyc' -o -name '*.pyo' \) -delete 2>/dev/null || true

echo
echo "Bundled Python runtime ready: $BUNDLE_DIR"
echo "Next: ./Sunset/build.sh (will copy it into Sunset.app/Contents/Resources/python)"
