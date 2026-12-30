#!/bin/zsh -f
# SwiftPM on newer Xcode versions raises the deployment target of universal
# builds. Compile the two slices explicitly to keep the macOS 11 minimum.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
cd "${0:A:h:h}"
work=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/g3010-build.XXXXXXXX")
trap '/bin/rm -rf -- "$work"' EXIT
/bin/mkdir -p dist
for arch in arm64 x86_64; do
    slice="$work/$arch"
    /bin/mkdir "$slice"
    flags=(-swift-version 6 -O -whole-module-optimization -warnings-as-errors
           -target "$arch-apple-macos11.0" -module-cache-path "$work/cache")
    /usr/bin/xcrun swiftc "${flags[@]}" -parse-as-library -module-name G3010Kit \
        -emit-module -emit-module-path "$slice/G3010Kit.swiftmodule" \
        -emit-library -static -o "$slice/libG3010Kit.a" Sources/G3010Kit/**/*.swift
    /usr/bin/xcrun swiftc "${flags[@]}" -I "$slice" -L "$slice" -lG3010Kit \
        -o "$slice/g3010" Sources/g3010/main.swift
done
/usr/bin/lipo -create "$work/arm64/g3010" "$work/x86_64/g3010" -output "$work/g3010"
/usr/bin/lipo -verify_arch arm64 "$work/g3010"
/usr/bin/lipo -verify_arch x86_64 "$work/g3010"
/usr/bin/codesign --force --sign - --identifier local.g3010.cli --timestamp=none "$work/g3010"
/usr/bin/codesign --verify --strict --all-architectures "$work/g3010"
"$work/g3010" --version
/usr/bin/install -m 755 "$work/g3010" dist/g3010
