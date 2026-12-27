#!/bin/zsh
set -eu
cd "${0:A:h}/.."
export PATH="$PWD/.venv/bin:$PATH"
cmake -G Ninja -DCMAKE_OSX_DEPLOYMENT_TARGET=14.4 -S tools/host -B build/fx -DCMAKE_BUILD_TYPE=Release -DCMAKE_CXX_FLAGS_RELEASE="-O1 -DNDEBUG"
cmake --build build/fx -j 4
