#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
zsh tools/dependencies.sh --ai
zsh tools/build-df.sh
test -s build/df/target/release/libdf.dylib
test -s build/df/models/DeepFilterNet3_ll_onnx.tar.gz
zsh tools/build-virtual.sh
zsh tools/build-router.sh
G3_APP_DEST=build/dist/G3Mixer.app zsh build-ui.sh
zsh tools/package-arena.sh build/dist/G3Mixer.app
zsh tools/verify-release.sh
