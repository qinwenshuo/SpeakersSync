#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
build_args=(--build-system native --disable-sandbox --cache-path "$PWD/.build/cache" --config-path "$PWD/.build/config" --security-path "$PWD/.build/security" -c release)
swift build "${build_args[@]}"
bin_dir="$(swift build "${build_args[@]}" --show-bin-path)"
app="$PWD/build/DualSpeakerSync.app"
mkdir -p "$app/Contents/MacOS"
cp "$bin_dir/DualSpeakerSync" "$app/Contents/MacOS/DualSpeakerSync"
cp AppInfo.plist "$app/Contents/Info.plist"
# Finder / synced folders may add metadata that codesign rejects.
xattr -cr "$app"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
printf 'Built: %s\nLaunch: open "%s"\n' "$app" "$app"
