#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
icons=build/icon/G3Mixer.iconset
mkdir -p "$icons"
for n in 16 32 128 256 512; do
  sips -z "$n" "$n" assets/G3Mixer.png --out "$icons/icon_${n}x${n}.png" >/dev/null
  sips -z "$((2*n))" "$((2*n))" assets/G3Mixer.png --out "$icons/icon_${n}x${n}@2x.png" >/dev/null
done
iconutil -c icns "$icons" -o build/icon/G3Mixer.icns
