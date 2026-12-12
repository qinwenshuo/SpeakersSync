#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .build/tests
clang -fobjc-arc -std=c11 -Wall -Wextra -Werror -O1 -g -fsanitize=address,undefined \
  -I Sources/DSP/include -I Sources/CalibrationCore/include Sources/DSP/DSP.m Sources/CalibrationCore/CalibrationCore.c Tests/main.c \
  -mmacosx-version-min=14.2 -framework Foundation -framework AudioToolbox -framework CoreAudio -o .build/tests/dsp-tests
.build/tests/dsp-tests
