set -eu
export PATH="$PWD/.venv/bin:$PATH"
export CMAKE_BUILD_PARALLEL_LEVEL=4
cmake -G Ninja -S tools/fixture -B build/fixture -DCMAKE_BUILD_TYPE=Release -DCMAKE_CXX_FLAGS_RELEASE="-O0 -DNDEBUG"
cmake --build build/fixture --target Gain_VST3
