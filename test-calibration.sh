#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .build/tests
clang -std=c11 -Wall -Wextra -Werror -O2 -g -fsanitize=address,undefined \
  -I Sources/CalibrationCore/include Sources/CalibrationCore/CalibrationCore.c Tests/calibration_main.c \
  -o .build/tests/calibration-tests
.build/tests/calibration-tests
export CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache"
mkdir -p "$CLANG_MODULE_CACHE_PATH"
swiftc -module-cache-path "$CLANG_MODULE_CACHE_PATH" \
  Sources/SpeakersSync/Localization.swift Sources/SpeakersSync/CalibrationPlan.swift Tests/CalibrationPlanChecks.swift \
  -o .build/tests/calibration-plan-tests
.build/tests/calibration-plan-tests
