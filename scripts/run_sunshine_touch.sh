#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

PATCHED_BIN="${SUNSHINE_BIN:-$ROOT_DIR/upstream/Sunshine/build/sunshine}"
CONF="${SUNSHINE_CONF:-$HOME/.config/sunshine/sunshine.conf}"

if [ ! -x "$PATCHED_BIN" ]; then
  echo "Patched sunshine binary not found at $PATCHED_BIN" >&2
  echo "Set SUNSHINE_BIN=/path/to/sunshine if located elsewhere." >&2
  exit 1
fi

echo "Stopping stock Sunshine (if running)..."
brew services stop sunshine >/dev/null 2>&1 || true
pkill -x sunshine >/dev/null 2>&1 || true
sleep 1

echo "Starting patched Sunshine..."
echo "Press Ctrl+C to stop."
exec "$PATCHED_BIN" "$CONF" "$@"
