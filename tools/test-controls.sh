#!/bin/zsh
set -e
cd "${0:A:h}/.."
mkdir -p build/controls
if [[ ! -d build/fixture/Gain_artefacts/Release/VST3/Gain.vst3 ]]; then zsh tools/build-fixture.sh; fi
source <(sed -n '/^CORE=/,/^FLAGS=/p' build-ui.sh)
swiftc -swift-version 5 -parse-as-library -D STUDIO_PREVIEW -D MATRIX_TESTS "${CORE[@]}" src/G3App/{MixerController,ContentView,StudioPanels,ArenaView}.swift tools/controls-tests.swift -framework SwiftUI "${FW[@]}" -o build/controls/test
build/controls/test
