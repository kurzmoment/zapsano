#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
zsh scripts/build-app.sh
app="$PWD/build/Zapsáno.app"
codesign --verify --strict "$app"
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
arch=$(lipo -archs "$app/Contents/MacOS/Faktura")
out="zapsano-$version-macos-$arch.dmg"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
ditto "$app" "$stage/Zapsáno.app"
ln -s /Applications "$stage/Applications"
cd build
hdiutil create -quiet -ov -format UDZO -volname "Zapsáno $version" -srcfolder "$stage" "$out"
hdiutil verify "$out"
shasum -a 256 "$out" > "$out.sha256"
