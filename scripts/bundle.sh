#!/bin/sh
# Builds Potion.app in build/, with the version in package.blood. What is passed on goes to `blood build`.
set -e
export PATH="$HOME/.blood/bin:$PATH"
cd "$(dirname "$0")/.."
version=$(sed -n 's/^ *version: *"\([^"]*\)".*/\1/p' package.blood | head -1)
[ -n "$version" ] || { echo "package.blood has no version" >&2; exit 1; }
app=build/Potion.app
# The packages it needs, downloaded the first time.
blood pkg fetch --offline >/dev/null 2>&1 || blood pkg fetch
blood build potion.main "$@" -o build/potion
if [ ! -f assets/icon.icns ] || [ assets/icon.svg -nt assets/icon.icns ]; then
  swift scripts/icon.swift assets/icon.svg build/icon.iconset
  iconutil -c icns build/icon.iconset -o assets/icon.icns
fi
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp build/potion "$app/Contents/MacOS/potion"
cp assets/Info.plist "$app/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$version" "$app/Contents/Info.plist"
plutil -replace CFBundleVersion -string "${version%%[-+]*}" "$app/Contents/Info.plist"
cp assets/icon.icns "$app/Contents/Resources/icon.icns"
cp LICENSE NOTICES.md "$app/Contents/Resources/"
codesign --force --sign - "$app"
echo "Built $app $version"
