#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
mkdir -p vendor
fetch_dependency() {
  local dir="vendor/$1" repo="https://github.com/$2.git" rev="$3"
  if [[ ! -e "$dir" ]]; then
    git init -q "$dir"
    git -C "$dir" remote add origin "$repo"
    git -C "$dir" fetch --depth 1 origin "$rev"
    git -C "$dir" checkout --detach FETCH_HEAD
  fi
  [[ "$(git -C "$dir" rev-parse HEAD)" == "$rev" ]] || { echo "Check revision of $dir (expected $rev)" >&2; exit 1; }
}
fetch_dependency JUCE juce-framework/JUCE 51a8a6d7aeae7326956d747737ccf1575e61e209
fetch_dependency pluginterfaces steinbergmedia/vst3_pluginterfaces 4f547e8e102b47de4a8b8aaf343c73b700786372
fetch_dependency BlackHole ExistentialAudio/BlackHole fd80bb03a7e64de91f95698acff67168d28ab195
if [[ ${1:-} == --ai ]]; then
  fetch_dependency DeepFilterNet Rikorose/DeepFilterNet 7b14b895fe7fc42cab72b4a4c1e49c982bd6404b
fi
