#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
pkg=${1:-build/release/G3Mixer.pkg}
pkgutil --expand-full "$pkg" "$stage/check"
root="$stage/check/Payload"
app="$root/Applications/G3Mixer.app"
hal="$root/Library/Audio/Plug-Ins/HAL"
codesign --verify --deep --strict "$app"
for driver in G3Router G3Chat G3Stream; do
    codesign --verify --deep --strict "$hal/$driver.driver"
done
test -s "$app/Contents/Resources/G3Mixer.icns"
for file in LICENSE THIRD_PARTY_NOTICES.md LICENSES/AGPL-3.0-only.txt LICENSES/Rust.txt JUCE/juce_audio_processors/format_types/VST3_SDK/LICENSE.txt; do
    test -s "$app/Contents/Resources/Licenses/$file"
done
test -s "$app/Contents/Resources/DeepFilterNet3_ll_onnx.tar.gz"
for binary in "$app"/Contents/MacOS/{G3Mixer,g3-host-guard,g3-fx,g3-vst-host} "$app/Contents/Frameworks/libdf.dylib" "$hal"/*.driver/Contents/MacOS/*; do
    lipo "$binary" -verify_arch arm64
    minos=$(otool -l "$binary" | awk '/minos / {print $2}')
    echo "${binary:t} · macOS $minos"
    python3 -c 'import sys; assert tuple(map(int,sys.argv[1].split(".")[:2])) <= (14,4)' "$minos"
    if LC_ALL=C grep -aFq "$HOME/" "$binary"; then echo "Local path in ${binary:t}"; exit 1; fi
done
shasum -a 256 "$pkg"
