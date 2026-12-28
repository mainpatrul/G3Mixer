#!/bin/zsh
set -e
cd "${0:A:h}/.."
mkdir -p build
source <(sed -n '/^CORE=/,/^FLAGS=/p' build-ui.sh)
swiftc -swift-version 5 -parse-as-library -D MATRIX_TESTS "${CORE[@]}" tools/matrix-tests.swift "${FW[@]}" -o build/matrix-tests
build/matrix-tests
