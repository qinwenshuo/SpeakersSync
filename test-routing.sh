#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .build/tests .build/module-cache
export CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache"
swiftc -module-cache-path "$CLANG_MODULE_CACHE_PATH" \
  Sources/SpeakersSync/Localization.swift Sources/SpeakersSync/Devices.swift Tests/RouteChecks.swift \
  -o .build/tests/routing-checks
.build/tests/routing-checks
