#!/bin/zsh -f
# No package scripts. Printing and AirScan setup are separate user actions.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
export COPYFILE_DISABLE=1
cd "${0:A:h:h}"
work=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/g3010-package.XXXXXXXX")
trap '/bin/rm -rf -- "$work"' EXIT
version=$(dist/g3010 --version)
version="${version#g3010 }"
[[ "$version" == <->.<->.<-> ]] || exit 1
name="G3010-$version"
root="$work/payload"
/bin/mkdir -p "$root/usr/local/bin"
/usr/bin/install -m 755 dist/g3010 "$root/usr/local/bin/g3010"
/usr/bin/pkgbuild --root "$root" --install-location / --ownership recommended \
    --identifier local.g3010.tools --version "$version" "$work/$name.pkg"
/usr/sbin/pkgutil --expand-full "$work/$name.pkg" "$work/expanded"
[[ ! -e "$work/expanded/Scripts" ]]
/usr/bin/cmp dist/g3010 "$work/expanded/Payload/usr/local/bin/g3010"
artifacts=("$name.pkg")
if [[ -d .git || -f .git ]] && /usr/bin/git diff --quiet HEAD -- && \
    [[ -z "$(/usr/bin/git ls-files --others --exclude-standard)" ]]; then
    /usr/bin/git archive --format=zip --prefix="$name/" --output="$work/$name-source.zip" HEAD
    artifacts+=("$name-source.zip")
else
    print 'Source ZIP requires a clean Git checkout. Packaging local changes only.'
fi
for artifact in "${artifacts[@]}"; do
    /usr/bin/install -m 644 "$work/$artifact" "dist/$artifact"
done
cd dist
/usr/bin/shasum -a 256 g3010 "${artifacts[@]}" > SHA256SUMS
/usr/bin/shasum -a 256 -c SHA256SUMS
