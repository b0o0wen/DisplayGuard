#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
./build.sh
build/DisplayGuard.app/Contents/MacOS/DisplayGuard selftest
sources=()
for file in src/*.m; do
  [[ "$file" == src/main.m || "$file" == src/SelfTest.m ]] || sources+=("$file")
done
clang -fmodules -fobjc-arc -O2 -Wall -Wextra -Werror -Isrc \
    -framework IOKit -framework CoreGraphics -framework AppKit -framework ApplicationServices -framework Foundation \
    "${sources[@]}" tests/Workflow.m -o build/Workflow
build/Workflow
clang -fmodules -fobjc-arc -O2 -Wall -Wextra -Werror -Isrc \
    -framework AppKit -framework CoreGraphics -framework Foundation \
    tests/Upgrade.m src/Control.m src/GuardState.m -o build/Upgrade
DISPLAYGUARD_DATA_DIR="$(mktemp -d "$PWD/build/calibration-test-XXXXXX")" build/Upgrade
