#!/bin/bash
# Builds the app and packs it into build/SpeakersSync-<version>.dmg
set -euo pipefail
cd "$(dirname "$0")"
./build-app.sh
version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' AppInfo.plist)"
dmg="$PWD/build/SpeakersSync-$version.dmg"
staging="$(mktemp -d)"
trap 'rm -rf "$staging"' EXIT
ditto --norsrc build/SpeakersSync.app "$staging/SpeakersSync.app"
ln -s /Applications "$staging/Applications"
hdiutil create -volname SpeakersSync -srcfolder "$staging" -format UDZO -ov "$dmg"
hdiutil verify "$dmg"
printf 'Packaged: %s\n' "$dmg"
