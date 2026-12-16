#!/bin/bash
# 在 Mac 上编译 arm64 + arm64e 双架构 dylib（未签名，注入时由自签工具重签）
set -euo pipefail
cd "$(dirname "$0")"

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
mkdir -p build

for ARCH in arm64 arm64e; do
  echo "==> 编译 $ARCH"
  xcrun --sdk iphoneos clang \
    -arch "$ARCH" \
    -isysroot "$SDK" \
    -miphoneos-version-min=15.0 \
    -fobjc-arc \
    -dynamiclib \
    -install_name "@rpath/DYAuthorName.dylib" \
    -framework Foundation \
    -framework UIKit \
    -framework Photos \
    DYAuthorName.m \
    -o "build/DYAuthorName-$ARCH.dylib"
done

lipo -create build/DYAuthorName-arm64.dylib build/DYAuthorName-arm64e.dylib \
  -output build/DYAuthorName.dylib

echo "==> 完成"
file build/DYAuthorName.dylib
ls -lh build/DYAuthorName.dylib
