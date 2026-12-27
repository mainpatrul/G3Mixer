#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
SOURCE=${BLACKHOLE_SOURCE:-vendor/BlackHole}
test -f "$SOURCE/BlackHole/BlackHole.c"
mkdir -p build/virtual
for bus in Stream Chat; do
  bundle="build/virtual/G3${bus}.driver"
  mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
  cp tools/VirtualDriver.plist "$bundle/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier local.g3.${bus}" "$bundle/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleName G3${bus}" "$bundle/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleExecutable G3${bus}" "$bundle/Contents/Info.plist"
  if [[ "$bus" == Stream ]]; then
    factory=0C39FE1F-A590-44C7-B2AB-C9E42303F034
  else
    factory=E78F5426-3944-4B9D-8370-880718219915
  fi
  /usr/libexec/PlistBuddy -c 'Delete :CFPlugInFactories' "$bundle/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c 'Add :CFPlugInFactories dict' "$bundle/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Add :CFPlugInFactories:$factory string BlackHole_Create" "$bundle/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFPlugInTypes:443ABAB8-E7B3-491A-B985-BEB9187030DB:0 $factory" "$bundle/Contents/Info.plist"
  clang -O2 -fblocks -arch arm64 -bundle -mmacosx-version-min=14.4 \
    '-DkHas_Driver_Name_Format=0' "-DkDriver_Name=\"G3${bus}\"" \
    "-DkDevice_Name=\"G3 ${bus}\"" "-DkPlugIn_BundleID=\"local.g3.${bus}\"" \
    '-DkNumber_Of_Channels=2' '-DkEnableVolumeControl=0' \
    '-DkCanBeDefaultDevice=0' '-DkCanBeDefaultSystemDevice=0' \
    "$SOURCE/BlackHole/BlackHole.c" \
    -framework CoreAudio -framework CoreFoundation -framework Accelerate \
    -o "$bundle/Contents/MacOS/G3${bus}"
  cp "$SOURCE/LICENSE" "$bundle/Contents/Resources/LICENSE-BlackHole"
  codesign --force --sign - "$bundle"
done
git -C "$SOURCE" rev-parse HEAD
echo 'Built two separate GPL-3.0 BlackHole-based loopback devices in build/virtual.'
