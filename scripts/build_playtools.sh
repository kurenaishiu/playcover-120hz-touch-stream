#!/usr/bin/env bash
set -euo pipefail

# Build patched PlayTools.framework directly with swiftc + clang + vtool (Mac Catalyst)
# Usage:
#   PT_REPO=/path/to/PlayTools \
#   SRPC_REPO=/path/to/SwordRPC \
#   ORIG_FW="$HOME/Library/Frameworks/PlayTools.framework.orig" \
#   ./scripts/build_playtools.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

PT_REPO="${PT_REPO:-$ROOT_DIR/upstream/PlayTools}"
SRPC_REPO="${SRPC_REPO:-$ROOT_DIR/upstream/SwordRPC}"
SRPC_BUILD="${SRPC_BUILD:-$SRPC_REPO/.build/arm64-apple-ios/release}"
ORIG_FW="${ORIG_FW:-$ROOT_DIR/PlayTools.framework.orig}"
BUILD="${BUILD_DIR:-$ROOT_DIR/build_pt}"

if [ ! -d "$PT_REPO" ]; then
  echo "PlayTools repo not found at $PT_REPO (set PT_REPO=/path/to/PlayTools)" >&2
  exit 1
fi
if [ ! -d "$ORIG_FW" ]; then
  echo "Original PlayTools.framework backup not found at $ORIG_FW (set ORIG_FW=/path/to/PlayTools.framework.orig)" >&2
  exit 1
fi

rm -rf "$BUILD"
mkdir -p "$BUILD/obj_m" "$BUILD/PlayTools"

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
SWIFTC="$(xcrun --sdk iphoneos --find swiftc)"
CLANG="$(xcrun --sdk iphoneos --find clang)"
AR="$(xcrun --sdk iphoneos --find ar)"
TARGET="arm64-apple-ios15.0"

echo "[1/4] Archiving prebuilt Atomics objects..."
ATOMICS_OBJS=()
while IFS= read -r f; do
  ATOMICS_OBJS+=("$f")
done < <(find "$SRPC_BUILD/Atomics.build" "$SRPC_BUILD/_AtomicsShims.build" -name "*.o" | sort)
"$AR" rcs "$BUILD/libAtomics.a" "${ATOMICS_OBJS[@]}"

echo "[2/4] Compiling PlayTools Swift sources..."
PT_SWIFT_SOURCES=()
while IFS= read -r f; do
  PT_SWIFT_SOURCES+=("$f")
done < <(find "$PT_REPO/PlayTools" -name "*.swift" | sort)
PT_SWIFT_SOURCES+=("$PT_REPO/Plugin.swift")

"$SWIFTC" \
  -sdk "$SDK" \
  -target "$TARGET" \
  -swift-version 5 \
  -O \
  -wmo \
  -module-name PlayTools \
  -parse-as-library \
  -import-objc-header "$PT_REPO/PlayTools/PlayTools.h" \
  -I "$SRPC_BUILD/Modules" \
  -I "$SRPC_REPO/.build/checkouts/swift-atomics/Sources/_AtomicsShims/include" \
  -Xcc "-fmodule-map-file=$SRPC_REPO/.build/checkouts/swift-atomics/Sources/_AtomicsShims/include/module.modulemap" \
  -I "$PT_REPO/PlayTools" \
  -I "$PT_REPO/PlayTools/Controls/PTFakeTouch" \
  -I "$PT_REPO/PlayTools/Controls/PTFakeTouch/Additions" \
  -I "$PT_REPO/PlayTools/MysticRunes" \
  -I "$PT_REPO/PlayTools/Utils" \
  -emit-objc-header \
  -emit-objc-header-path "$BUILD/PlayTools/PlayTools-Swift.h" \
  -emit-module \
  -emit-module-path "$BUILD/PlayTools.swiftmodule" \
  -emit-object \
  -o "$BUILD/PlayTools_swift.o" \
  "${PT_SWIFT_SOURCES[@]}"

echo "[3/4] Compiling PlayTools Objective-C sources..."
OBJC_OBJS=()
while IFS= read -r f; do
  base="$(basename "$f" .m)"
  obj="$BUILD/obj_m/${base}.o"
  "$CLANG" \
    -isysroot "$SDK" \
    -target "$TARGET" \
    -O2 \
    -fobjc-arc \
    -fobjc-weak \
    -fmodules \
    -I "$BUILD" \
    -I "$PT_REPO/PlayTools" \
    -I "$PT_REPO/PlayTools/Controls/PTFakeTouch" \
    -I "$PT_REPO/PlayTools/Controls/PTFakeTouch/Additions" \
    -I "$PT_REPO/PlayTools/MysticRunes" \
    -I "$PT_REPO/PlayTools/Utils" \
    -c "$f" -o "$obj"
  OBJC_OBJS+=("$obj")
done < <(find "$PT_REPO/PlayTools" -name "*.m" | sort)

echo "[4/4] Linking PlayTools dylib and packaging versioned framework..."
"$SWIFTC" \
  -sdk "$SDK" \
  -target "$TARGET" \
  -Xlinker -dylib \
  -Xlinker -install_name -Xlinker "@rpath/PlayTools.framework/PlayTools" \
  -Xlinker -compatibility_version -Xlinker 1.0 \
  -Xlinker -current_version -Xlinker 1.0 \
  -Xlinker -rpath -Xlinker "@executable_path/Frameworks" \
  -Xlinker -rpath -Xlinker "@loader_path/Frameworks" \
  "$BUILD/PlayTools_swift.o" \
  "${OBJC_OBJS[@]}" \
  "$BUILD/libAtomics.a" \
  -framework UIKit \
  -framework Foundation \
  -framework IOKit \
  -framework CoreGraphics \
  -framework QuartzCore \
  -framework GameController \
  -framework AVFAudio \
  -framework Security \
  -lsqlite3 \
  -lc++ \
  -o "$BUILD/PlayTools_bin"

# PlayCover loads PlayTools inside Mac Catalyst (iOS-on-Mac) apps
vtool -set-build-version maccatalyst 11.0 14.0 -replace -output "$BUILD/PlayTools_bin" "$BUILD/PlayTools_bin"

cp -a "$ORIG_FW" "$BUILD/PlayTools.framework"
rm -rf "$BUILD/PlayTools.framework/Versions/A/_CodeSignature"
cp -f "$BUILD/PlayTools_bin" "$BUILD/PlayTools.framework/Versions/A/PlayTools"
chmod 755 "$BUILD/PlayTools.framework/Versions/A/PlayTools"
codesign --force --deep --sign - "$BUILD/PlayTools.framework"

echo "Built and signed: $BUILD/PlayTools.framework"
