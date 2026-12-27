#!/bin/zsh
set -eu
cd "${0:A:h}/.."
export PATH="$PWD/.venv/bin:$PATH"
cmake -G Ninja -S tools/host -B build/fx -DCMAKE_BUILD_TYPE=Release -DCMAKE_CXX_FLAGS_RELEASE="-O1 -DNDEBUG"
cmake --build build/fx -j 4
