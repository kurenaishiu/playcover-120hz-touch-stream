#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

BACKUP="${1:-$ROOT_DIR/PlayTools.framework.orig}"
TARGET="$HOME/Library/Frameworks/PlayTools.framework"

if [ ! -d "$BACKUP" ]; then
  echo "Backup not found at $BACKUP" >&2
  echo "Usage: $0 [/path/to/PlayTools.framework.orig]" >&2
  exit 1
fi

rm -rf "$TARGET"
cp -a "$BACKUP" "$TARGET"
codesign --verify --deep --strict "$TARGET"
echo "Restored and verified: $TARGET"
