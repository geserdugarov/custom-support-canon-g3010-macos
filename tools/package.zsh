#!/bin/zsh -f
# No package scripts. Printing and AirScan setup are separate user actions.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
export COPYFILE_DISABLE=1
cd "${0:A:h:h}"
work=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/g3010-package.XXXXXXXX")
trap '/bin/rm -r -- "$work"' EXIT
version=$(dist/g3010 --version)
version="${version#g3010 }"
[[ "$version" == <->.<->.<-> ]] || exit 1
name="G3010-$version"
root="$work/payload"
/bin/mkdir -p "$root/usr/local/bin" "$root/Applications"
/usr/bin/ditto dist/G3010.app "$root/Applications/G3010.app"
/usr/bin/cmp dist/g3010 "$root/Applications/G3010.app/Contents/MacOS/g3010"
/usr/bin/install -m 755 dist/g3010 "$root/usr/local/bin/g3010"
/usr/bin/pkgbuild --root "$root" --component-plist tools/components.plist --install-location / --ownership recommended \
    --identifier local.g3010.tools --version "$version" "$work/$name.pkg"
/usr/sbin/pkgutil --expand-full "$work/$name.pkg" "$work/expanded"
[[ ! -e "$work/expanded/Scripts" ]]
# Inspect the expanded files. pkgutil --payload-files also lists virtual
# AppleDouble records used by Installer to carry macOS file metadata.
if [[ -n "$(/usr/bin/find "$work/expanded/Payload" -name '._*' -print)" ]]; then
    print -u2 'Unexpected AppleDouble file in expanded payload'
    exit 1
fi
/usr/bin/diff -qr "$root" "$work/expanded/Payload"
/usr/bin/codesign --verify --strict --all-architectures "$work/expanded/Payload/usr/local/bin/g3010"
/usr/bin/codesign --verify --deep --strict --all-architectures "$work/expanded/Payload/Applications/G3010.app"
/usr/bin/ditto -c -k --keepParent --norsrc dist/G3010.app "$work/$name-app.zip"
/usr/bin/ditto -x -k "$work/$name-app.zip" "$work/zip"
/usr/bin/codesign --verify --deep --strict --all-architectures "$work/zip/G3010.app"
(
    cd "$work/zip/G3010.app"
    /usr/bin/find . -type f | LC_ALL=C /usr/bin/sort > "$work/manifest"
    /usr/bin/diff -u - "$work/manifest" <<'MANIFEST'
./Contents/Frameworks/libswift_Concurrency.dylib
./Contents/Info.plist
./Contents/MacOS/G3010App
./Contents/MacOS/g3010
./Contents/Resources/G3010.icns
./Contents/_CodeSignature/CodeResources
MANIFEST
)
artifacts=("$name.pkg" "$name-app.zip")
if [[ -d .git || -f .git ]] && /usr/bin/git diff --quiet HEAD -- && \
    [[ -z "$(/usr/bin/git ls-files --others --exclude-standard)" ]]; then
    /usr/bin/git archive --format=zip --prefix="$name/" --output="$work/$name-source.zip" HEAD
    artifacts+=("$name-source.zip")
else
    print 'Source ZIP requires a clean Git checkout. Packaging local changes only.'
    # An archive that an earlier build made of a commit does not hold these
    # changes. It would lie beside the new package under the same version.
    /bin/rm -f -- "dist/$name-source.zip"
fi
for artifact in "${artifacts[@]}"; do
    /usr/bin/install -m 644 "$work/$artifact" "dist/$artifact"
done
cd dist
/usr/bin/shasum -a 256 g3010 "${artifacts[@]}" > SHA256SUMS
/usr/bin/shasum -a 256 -c SHA256SUMS
