#!/bin/zsh
# Builds G3Mixer.app (SwiftUI GUI) and the CLI helpers g3d / g3vol.
set -e
cd "$(dirname "$0")"

export MACOSX_DEPLOYMENT_TARGET=14.4
APP=${G3_APP_DEST:-build/console/G3Mixer.app}
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
zsh tools/build-icon.sh
zsh tools/prepare-sparkle.sh
mkdir -p "$APP/Contents/Frameworks"
rm -rf "$APP/Contents/Frameworks/Sparkle.framework"
ditto build/sparkle/Sparkle.framework "$APP/Contents/Frameworks/Sparkle.framework"
cp build/icon/G3Mixer.icns "$APP/Contents/Resources/"
DFSOURCE=${DFSOURCE:-build/df}
DFMODEL=${DFMODEL:-$DFSOURCE/models/DeepFilterNet3_ll_onnx.tar.gz}
if test -f "$DFSOURCE/target/release/libdf.dylib" && test -f "$DFMODEL"; then
  mkdir -p "$APP/Contents/Frameworks"
  cp "$DFSOURCE/target/release/libdf.dylib" "$APP/Contents/Frameworks/"
  cp "$DFMODEL" "$APP/Contents/Resources/DeepFilterNet3_ll_onnx.tar.gz"
  cp "$DFSOURCE/LICENSE-MIT" "$DFSOURCE/LICENSE-APACHE" "$APP/Contents/Resources/"
  install_name_tool -id @rpath/libdf.dylib "$APP/Contents/Frameworks/libdf.dylib"
  codesign --force --sign - "$APP/Contents/Frameworks/libdf.dylib"
fi
cp src/G3App/Info.plist "$APP/Contents/Info.plist"

clang++ -std=c++17 -Ivendor -O2 tools/vst-host.mm -framework Foundation -o "$APP/Contents/MacOS/g3-vst-host"
codesign --force --sign - "$APP/Contents/MacOS/g3-vst-host"
cp vendor/pluginterfaces/LICENSE.txt "$APP/Contents/Resources/LICENSE-VST3.txt"
zsh tools/build-fx.sh
cp build/fx/g3-fx "$APP/Contents/MacOS/"
codesign --force --sign - "$APP/Contents/MacOS/g3-fx"
cp vendor/JUCE/LICENSE.md "$APP/Contents/Resources/LICENSE-JUCE.md"
zsh tools/copy-notices.sh "$APP/Contents/Resources"
CORE=(src/VirtualChannels.swift src/G3App/ProfileArchive.swift src/G3App/ReleaseCheck.swift src/Studio.swift src/VSTWorker.swift src/G3Audio.swift src/TapMixer.swift src/AppMixer.swift src/G3HID.swift src/G3Config.swift src/MatrixState.swift src/MatrixEngine.swift src/DeepFilterProcessor.swift src/G3HostClient.swift)
FW=(-framework AppKit -framework CoreAudio -framework AudioToolbox -framework IOKit -framework AVFoundation)
FLAGS=(-target arm64-apple-macosx14.4 -O -swift-version 5)

swiftc "${FLAGS[@]}" -parse-as-library src/G3HostProtocol.swift src/VirtualChannels.swift tools/host-guard.swift \
  -framework IOKit -o "$APP/Contents/MacOS/g3-host-guard"
codesign --force --sign - "$APP/Contents/MacOS/g3-host-guard"

swiftc "${FLAGS[@]}" -parse-as-library \
  -o "$APP/Contents/MacOS/G3Mixer" \
  "${CORE[@]}" \
  src/G3App/MixerController.swift src/G3App/ContentView.swift src/G3App/StudioPanels.swift src/G3App/ArenaView.swift src/G3App/main.swift \
  -framework SwiftUI -F build/sparkle -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks "${FW[@]}"

swiftc "${FLAGS[@]}" -o build/g3d \
  "${CORE[@]}" src/G3Daemon.swift src/g3d/main.swift "${FW[@]}"

swiftc "${FLAGS[@]}" -o build/g3vol \
  "${CORE[@]}" src/g3vol/main.swift "${FW[@]}"

codesign --force --sign - "$APP"
echo "built $APP, build/g3d, build/g3vol"
