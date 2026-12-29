#!/bin/zsh
set -e
cd "${0:A:h}/.."
mkdir -p build
source <(sed -n '/^CORE=/,/^FLAGS=/p' build-ui.sh)
swiftc "${FLAGS[@]}" -parse-as-library -D MATRIX_TESTS "${CORE[@]}" tools/mixer-bench.swift "${FW[@]}" -o build/mixer-bench
build/mixer-bench "${1:-600}"
