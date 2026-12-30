#!/bin/zsh -f
# SwiftPM on newer Xcode versions raises the deployment target of universal
# builds. Compile the two slices explicitly to keep the macOS 11 minimum.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
cd "${0:A:h:h}"
work=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/g3010-build.XXXXXXXX")
trap '/bin/rm -r -- "$work"' EXIT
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
    /usr/bin/xcrun swiftc "${flags[@]}" -I "$slice" -L "$slice" -lG3010Kit \
        -parse-as-library -module-name G3010App -Xlinker -dead_strip -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
        -o "$slice/G3010App" Sources/G3010App/*.swift
done
app="$work/G3010.app"
contents="$app/Contents"
/bin/mkdir -p "$contents/MacOS" "$contents/Resources" "$work/G3010.iconset"
for program in g3010 G3010App; do
    binary="$contents/MacOS/$program"
    /usr/bin/lipo -create "$work/arm64/$program" "$work/x86_64/$program" -output "$binary"
    for arch in arm64 x86_64; do
        /usr/bin/lipo -verify_arch "$arch" "$binary"
    done
done
# On Big Sur the Swift concurrency runtime used by SwiftUI is supplied by
# the developer toolchain. Prefer the system copy on newer operating systems.
compiler=$(/usr/bin/xcrun --find swiftc)
/bin/mkdir "$contents/Frameworks" "$work/runtime"
/usr/bin/xcrun swift-stdlib-tool --copy --platform macosx --sign - \
    --source-libraries "${compiler:h:h}/lib/swift-5.5/macosx" \
    --scan-executable "$contents/MacOS/G3010App" --destination "$work/runtime"
# swift-stdlib-tool may also keep an unsigned backup. Ship only the library.
/usr/bin/install -m 755 "$work/runtime/libswift_Concurrency.dylib" "$contents/Frameworks/"
/usr/bin/lipo -verify_arch arm64 "$contents/Frameworks/libswift_Concurrency.dylib"
/usr/bin/lipo -verify_arch x86_64 "$contents/Frameworks/libswift_Concurrency.dylib"
helper="$contents/MacOS/g3010"
/usr/bin/codesign --force --sign - --identifier local.g3010.cli --timestamp=none "$helper"
version=$("$helper" --version)
version="${version#g3010 }"
[[ "$version" == <->.<->.<-> ]] || exit 1
/bin/cp tools/Info.plist "$contents/Info.plist"
/usr/bin/plutil -insert CFBundleShortVersionString -string "$version" "$contents/Info.plist"
/usr/bin/plutil -insert CFBundleVersion -string "$version" "$contents/Info.plist"
/usr/bin/xcrun swiftc -parse-as-library tools/Icon.swift Sources/G3010App/PrinterArt.swift -o "$work/icon"
"$work/icon" "$work/G3010.iconset"
/usr/bin/iconutil -c icns "$work/G3010.iconset" -o "$contents/Resources/G3010.icns"
/usr/bin/codesign --force --sign - --timestamp=none "$app"
/usr/bin/codesign --verify --deep --strict --all-architectures "$app"
/usr/bin/install -m 755 "$helper" dist/g3010
# Build a fresh bundle. Merging into a previous app can preserve stale code.
if [[ -e dist/G3010.app || -L dist/G3010.app ]]; then
    [[ ! -L dist/G3010.app && "$(/usr/bin/plutil -extract CFBundleIdentifier raw dist/G3010.app/Contents/Info.plist)" == local.g3010.desktop ]] || exit 1
    /bin/mv dist/G3010.app "$work/previous.app"
fi
/usr/bin/ditto "$app" dist/G3010.app
/usr/bin/diff -qr "$app" dist/G3010.app
print "Built dist/G3010.app and dist/g3010 ($version)"
