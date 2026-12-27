#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
dest=$1/Licenses
mkdir -p "$dest"
cp LICENSE THIRD_PARTY_NOTICES.md "$dest/"
mkdir -p "$dest/LICENSES"
cp LICENSES/*.txt "$dest/LICENSES/"
juceModules=vendor/JUCE/modules
sdk=juce_audio_processors/format_types/VST3_SDK
for file in "$sdk"/{,base/,public.sdk/,pluginterfaces/}LICENSE.txt \
    juce_graphics/fonts/harfbuzz/COPYING juce_graphics/unicode/sheenbidi/LICENSE \
    juce_graphics/image_formats/{jpglib/README,pnglib/LICENSE} \
    'juce_graphics/image_formats/jpglib/changes to libjpeg for JUCE.txt' \
    juce_core/zip/zlib/README; do
    mkdir -p "$dest/JUCE/${file:h}"
    cp "$juceModules/$file" "$dest/JUCE/$file"
done
