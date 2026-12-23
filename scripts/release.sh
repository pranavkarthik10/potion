#!/bin/sh
# Makes build/Potion-VERSION.zip from what is committed, with the version in package.blood. It publishes nothing,
# and ends with the commands that would.
#
# With DEVELOPER_ID="Developer ID Application: …" it is signed with that, and with NOTARY_PROFILE, a keychain
# profile of notarytool, Apple checks it. Without them macOS asks people to allow it under Privacy & Security.
set -eu
cd "$(dirname "$0")/.."
[ -z "$(git status --porcelain)" ] || { echo "Commit your changes first." >&2; exit 1; }
sh scripts/t.sh
sh scripts/bundle.sh --release
app=build/Potion.app
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
zip=build/Potion-$version.zip
pack() { rm -f "$zip"; ditto -c -k --keepParent "$app" "$zip"; }
if [ -n "${DEVELOPER_ID:-}" ]; then
  codesign --force --options runtime --timestamp --sign "$DEVELOPER_ID" "$app"
  if [ -n "${NOTARY_PROFILE:-}" ]; then
    pack
    xcrun notarytool submit "$zip" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$app"
  fi
fi
codesign --verify --strict "$app"
pack
echo "Made $zip for $(lipo -archs "$app/Contents/MacOS/potion"), SHA-256 $(shasum -a 256 "$zip" | cut -d' ' -f1)"
echo "To publish it:"
echo "  git tag v$version && git push origin v$version"
echo "  gh release create v$version $zip --title \"Potion $version\" --generate-notes"
