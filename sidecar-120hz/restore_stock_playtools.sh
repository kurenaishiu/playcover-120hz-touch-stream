#!/usr/bin/env bash
set -euo pipefail

STOCK_FRAMEWORK="/Applications/PlayCover.app/Contents/Frameworks/PlayTools.framework"
DEST_FRAMEWORK="$HOME/Library/Frameworks/PlayTools.framework"

if [[ ! -d "$STOCK_FRAMEWORK" ]]; then
  echo "Error: Stock PlayTools.framework not found at $STOCK_FRAMEWORK" >&2
  exit 1
fi

mkdir -p "$HOME/Library/Frameworks"
rm -rf "$DEST_FRAMEWORK"
cp -a "$STOCK_FRAMEWORK" "$DEST_FRAMEWORK"
codesign --verify --deep --strict "$DEST_FRAMEWORK"

echo "Restored stock PlayTools.framework to $DEST_FRAMEWORK"
