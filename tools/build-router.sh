#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
SOURCE=${BLACKHOLE_SOURCE:-vendor/BlackHole}
bundle=build/router/G3Router.driver
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp tools/VirtualDriver.plist "$bundle/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier local.g3.Router' "$bundle/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleName G3Router' "$bundle/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable G3Router' "$bundle/Contents/Info.plist"
factory=DA8EFC4A-8DAA-47F9-A119-43988238CF78
/usr/libexec/PlistBuddy -c 'Delete :CFPlugInFactories' "$bundle/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :CFPlugInFactories dict' "$bundle/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFPlugInFactories:$factory string G3Router_Create" "$bundle/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFPlugInTypes:443ABAB8-E7B3-491A-B985-BEB9187030DB:0 $factory" "$bundle/Contents/Info.plist"
clang -std=gnu11 -O2 -fblocks -arch arm64 -bundle -mmacosx-version-min=14.4 \
  -I"$SOURCE/BlackHole" '-DkHas_Driver_Name_Format=0' '-DkDriver_Name="G3Router"' \
  '-DkDevice_Name="G3 Router"' '-DkPlugIn_BundleID="local.g3.Router"' \
  '-DkNumber_Of_Channels=12' '-DkEnableVolumeControl=0' \
  '-DkCanBeDefaultDevice=1' '-DkCanBeDefaultSystemDevice=0' \
  src/router/G3RouterDriver.c -framework CoreAudio -framework CoreFoundation -framework Accelerate \
  -o "$bundle/Contents/MacOS/G3Router"
cp "$SOURCE/LICENSE" "$bundle/Contents/Resources/LICENSE-BlackHole"
git -C "$SOURCE" rev-parse HEAD > "$bundle/Contents/Resources/BLACKHOLE-COMMIT"
codesign --force --sign - "$bundle"
echo "Built $bundle (not installed or selected)."
