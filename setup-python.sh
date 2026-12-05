#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
VENV="$ROOT/python/venv"

die() {
  echo "error: $*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: ./setup-python.sh [options]

Create a local development Python virtualenv at python/venv and install requirements.txt.

Options:
  -h, --help  Show this help message

Environment variables:
  SUNSET_PYTHON  Path to a specific Python 3 interpreter
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown option: $1 (run with --help for usage)"
      ;;
  esac
done

# atproto supports a wide range of Python versions. Prefer a stable 3.12/3.13
# interpreter, but fall back to the system python3 if that is what is available.
PYTHON_BIN="${SUNSET_PYTHON:-}"
if [ -z "$PYTHON_BIN" ]; then
  for candidate in python3.13 python3.12 python3.14 python3; do
    if command -v "$candidate" >/dev/null 2>&1; then
      PYTHON_BIN="$(command -v "$candidate")"
      break
    fi
  done
fi

[ -n "$PYTHON_BIN" ] || die "no Python 3 interpreter found"

if [ ! -x "$VENV/bin/python3" ]; then
  echo "Creating Python venv at $VENV with $PYTHON_BIN"
  rm -rf "$VENV"
  "$PYTHON_BIN" -m venv "$VENV"
fi

"$VENV/bin/python3" -m pip install --upgrade pip
"$VENV/bin/python3" -m pip install --upgrade -r "$ROOT/requirements.txt"

echo
echo "Python bridge environment ready."
echo "Run ./build.sh, open build/Sunset.app, and sign in with your Bluesky handle and app password."
