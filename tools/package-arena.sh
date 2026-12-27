#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
app=${1:-build/console/G3Mixer.app}
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
root="$stage/root"
hal="$root/Library/Audio/Plug-Ins/HAL"
mkdir -p "$root/Applications" "$hal" build/release
codesign --verify --strict --deep "$app"
ditto "$app" "$root/Applications/G3Mixer.app"
for bundle in build/virtual/G3{Chat,Stream}.driver build/router/G3Router.driver; do
    codesign --verify --strict "$bundle"
    ditto "$bundle" "$hal/${bundle:t}"
done
pkgbuild --analyze --root "$root" "$stage/components.plist"
python3 - "$stage/components.plist" <<'PY'
import plistlib,sys
file=sys.argv[1]
items=plistlib.load(open(file,'rb'))
for item in items:
    item['BundleIsRelocatable']=False
    item['BundleOverwriteAction']='upgrade'
plistlib.dump(items,open(file,'wb'))
PY
pkgbuild --root "$root" --install-location / --component-plist "$stage/components.plist" --ownership recommended --identifier local.g3.arena.pkg --version "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" build/release/G3Mixer.pkg
pkgutil --expand-full build/release/G3Mixer.pkg "$stage/inspect"
for item in Applications/G3Mixer.app Library/Audio/Plug-Ins/HAL/G3{Router,Chat,Stream}.driver; do
    codesign --verify --strict --deep "$stage/inspect/Payload/$item"
done
cp tools/uninstall-arena.command build/release/
chmod +x build/release/uninstall-arena.command
echo "Verified app and three drivers from package payload."
