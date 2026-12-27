#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
SOURCE=${BLACKHOLE_SOURCE:-vendor/BlackHole}
mkdir -p build/router
clang -std=gnu11 -g -O1 -fblocks -fsanitize=address,undefined -fno-omit-frame-pointer \
  -Wno-format-extra-args -I"$SOURCE/BlackHole" '-DkNumber_Of_Channels=12' \
  '-DkDriver_Name="G3Router"' '-DkDevice_Name="G3 Router"' '-DkHas_Driver_Name_Format=0' \
  tools/router-tests.c -framework CoreAudio -framework CoreFoundation -framework Accelerate \
  -o build/router/router-tests
build/router/router-tests
