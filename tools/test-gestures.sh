#!/bin/zsh
cd "${0:A:h}/.." || exit 1
mkdir -p build
set -e
source <(sed -n '/^CORE=/,/^FLAGS=/p' build-ui.sh)
swiftc -swift-version 5 -parse-as-library -D STUDIO_PREVIEW "${CORE[@]}" src/G3App/{MixerController,ContentView,StudioPanels,ArenaView}.swift tools/drag-test.swift -framework SwiftUI "${FW[@]}" -o build/drag-panels
build/drag-panels --drag-test
build/drag-panels --eq-test
