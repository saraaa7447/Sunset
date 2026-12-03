#!/bin/bash
set -euo pipefail

# Build a relocatable Python runtime for bundling inside Sunset.app at
# Contents/Resources/python so the app can run on machines without a matching
# dev Python or atproto install.
#
# Uses python-build-standalone (astral-sh/python-build-standalone) install_only
# archives. Set SUNSET_ARCH to arm64, x86_64, or all. The default is the native
# architecture. Override the download URL with SUNSET_PBS_URL if needed.

ROOT="$(cd "$(dirname "$0")" && pwd)"
CACHE_DIR="$ROOT/python/.bundle-cache"
HOST_ARCH="$(uname -m)"
REQUESTED_ARCH="${SUNSET_ARCH:-native}"
REQUIREMENTS="$ROOT/requirements.txt"

if [ "$REQUESTED_ARCH" = "all" ]; then
  SUNSET_ARCH=arm64 "$0"
  SUNSET_ARCH=x86_64 "$0"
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
    echo "error: unsupported architecture: $TARGET_ARCH" >&2
    exit 1
    ;;
esac

if [ ! -f "$REQUIREMENTS" ]; then
  echo "error: requirements file not found: $REQUIREMENTS" >&2
  exit 1
fi

# Pinned python-build-standalone release and CPython version.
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

echo "Preparing $TARGET_ARCH runtime at $BUNDLE_DIR"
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

SITE_PACKAGES="$BUNDLE_DIR/lib/python3.13/site-packages"
if [ ! -d "$SITE_PACKAGES" ]; then
  echo "error: site-packages not found in $BUNDLE_DIR" >&2
  exit 1
fi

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

  if [ -z "$HOST_PYTHON" ]; then
    echo "error: cross builds need a host Python with pip" >&2
    exit 1
  fi

  echo "Using host interpreter: $HOST_PYTHON"
  "$HOST_PYTHON" --version

  find "$SITE_PACKAGES" -maxdepth 1 \( -name 'pip' -o -name 'pip-*.dist-info' \) -exec rm -rf {} + 2>/dev/null || true
  find "$BUNDLE_DIR/bin" -maxdepth 1 -name 'pip*' -delete 2>/dev/null || true

  "$HOST_PYTHON" -m pip install \
    --target "$SITE_PACKAGES" \
    --platform "$PIP_PLATFORM" \
    --python-version 3.13 \
    --implementation cp \
    --abi cp313 \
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

  NATIVE_EXTENSION="$(find "$SITE_PACKAGES" -type f -name '*.so' | head -n 1)"
  if [ -n "$NATIVE_EXTENSION" ] && ! file "$NATIVE_EXTENSION" | grep -q "$TARGET_ARCH"; then
    echo "error: native extension does not match $TARGET_ARCH: $NATIVE_EXTENSION" >&2
    exit 1
  fi
fi

# Remove common build/cache artifacts to keep the bundle smaller.
find "$BUNDLE_DIR" -type d -name '__pycache__' -prune -exec rm -rf {} + 2>/dev/null || true
find "$BUNDLE_DIR" -type f \( -name '*.pyc' -o -name '*.pyo' \) -delete 2>/dev/null || true

echo
echo "Bundled Python runtime ready: $BUNDLE_DIR"
if [ "$REQUESTED_ARCH" = "native" ]; then
  echo "Next: ./Sunset/build.sh"
else
  echo "Next: SUNSET_ARCH=$TARGET_ARCH ./Sunset/build.sh"
fi
