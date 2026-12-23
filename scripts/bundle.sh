#!/bin/sh
# Builds Potion.app in build/.
set -e
export PATH="$HOME/.blood/bin:$PATH"
cd "$(dirname "$0")/.."
app=build/Potion.app
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
# The packages it needs, downloaded the first time.
blood pkg fetch --offline >/dev/null 2>&1 || blood pkg fetch
blood build potion.main -o build/potion
if [ ! -f assets/icon.icns ] || [ assets/icon.svg -nt assets/icon.icns ]; then
  swift scripts/icon.swift assets/icon.svg build/icon.iconset
  iconutil -c icns build/icon.iconset -o assets/icon.icns
fi
cp build/potion "$app/Contents/MacOS/potion"
cp assets/Info.plist "$app/Contents/Info.plist"
cp assets/icon.icns "$app/Contents/Resources/icon.icns"
cp LICENSE NOTICES.md "$app/Contents/Resources/"
codesign --force --sign - "$app"
echo "Built $app"
