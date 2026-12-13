#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_FILE="$SCRIPT_DIR/sidecar_120hz.m"
STOCK_FRAMEWORK="/Applications/PlayCover.app/Contents/Frameworks/PlayTools.framework"
DEST_FRAMEWORK="$HOME/Library/Frameworks/PlayTools.framework"

if [[ ! -d "$STOCK_FRAMEWORK" ]]; then
  echo "Error: Stock PlayTools.framework not found at $STOCK_FRAMEWORK" >&2
  exit 1
fi

SDK_PATH="$(xcrun --show-sdk-path)"
STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT

PATCHED="$STAGE_DIR/PlayTools.framework"
cp -a "$STOCK_FRAMEWORK" "$PATCHED"
mv "$PATCHED/Versions/A/PlayTools" "$PATCHED/Versions/A/PlayToolsOrig"

install_name_tool -id "@loader_path/PlayToolsOrig" "$PATCHED/Versions/A/PlayToolsOrig"
codesign --force --sign - "$PATCHED/Versions/A/PlayToolsOrig"

clang -fobjc-arc -O2 -Wall -Wextra -dynamiclib \
  -target arm64-apple-ios15.0-macabi \
  -isysroot "$SDK_PATH" \
  -iframework "$SDK_PATH/System/iOSSupport/System/Library/Frameworks" \
  -framework UIKit -framework Foundation -framework QuartzCore -framework CoreGraphics -framework Metal \
  -Wl,-install_name,@rpath/PlayTools.framework/PlayTools \
  -Wl,-reexport_library,"$PATCHED/Versions/A/PlayToolsOrig" \
  "$SRC_FILE" -o "$PATCHED/Versions/A/PlayTools"

codesign --force --deep --sign - "$PATCHED"
codesign --verify --deep --strict "$PATCHED"

mkdir -p "$HOME/Library/Frameworks"
rm -rf "$DEST_FRAMEWORK"
cp -a "$PATCHED" "$DEST_FRAMEWORK"
codesign --verify --deep --strict "$DEST_FRAMEWORK"

echo "Installed Sidecar 120Hz PlayTools wrapper to $DEST_FRAMEWORK"
otool -L "$DEST_FRAMEWORK/PlayTools" | grep PlayToolsOrig
