#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
root=$PWD
df=${DFSOURCE:-$root/vendor/DeepFilterNet}
mkdir -p "$root/build/df"
git -C "$df" archive HEAD | tar -xf - -C "$root/build/df"
cp tools/DeepFilterNet.lock build/df/Cargo.lock
cd build/df
export MACOSX_DEPLOYMENT_TARGET=14.4
export RUSTFLAGS="--remap-path-prefix=$HOME=/home/build --remap-path-prefix=$PWD=/build/df"
cargo build --locked --release --lib -p deep_filter --no-default-features --features capi -j 4
