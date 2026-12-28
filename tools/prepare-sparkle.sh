#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
mkdir -p build
archive=build/sparkle/archive
digest=d1ab0b72bb04127d1bc3c530a65521a69399149c772d18937e4b5a18a73ade98
temp=$(mktemp -d build/sparkle.XXXXXX)
trap 'rm -rf "$temp"' EXIT
if [[ -f $archive ]] && echo "$digest  $archive" | shasum -a 256 -c - >/dev/null; then
    cp "$archive" "$temp/archive"
else
    curl -fsSL --retry 3 https://github.com/sparkle-project/Sparkle/releases/download/2.11.1/Sparkle-2.11.1.tar.xz -o "$temp/archive"
fi
echo "$digest  $temp/archive" | shasum -a 256 -c -
tar xf "$temp/archive" -C "$temp"
codesign --verify --deep --strict "$temp/Sparkle.framework"
rm -rf build/sparkle
mv "$temp" build/sparkle
