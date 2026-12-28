#!/bin/zsh
# Prepare signed GitHub Release assets locally. Never publish or export the private key.
set -euo pipefail
cd "${0:A:h}/.."
app=${1:-build/dist/G3Mixer.app}
out=${2:-build/release}
plist="$app/Contents/Info.plist"
version=$(plutil -extract CFBundleShortVersionString raw "$plist")
[[ $version =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]]
[[ $(plutil -extract SURequireSignedFeed raw "$plist") == true ]]
[[ $(plutil -extract SUPublicEDKey raw "$plist") == "$(build/sparkle/bin/generate_keys --account local.g3.mixer -p)" ]] || { echo 'Missing or mismatched Keychain signing key'; exit 1; }
codesign --verify --strict --deep "$app"
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
file="G3Mixer-$version.zip"
ditto -c -k --sequesterRsrc --keepParent "$app" "$temp/$file"
build/sparkle/bin/generate_appcast --account local.g3.mixer --maximum-deltas 0 \
  --download-url-prefix "https://github.com/mainpatrul/G3Mixer/releases/download/v$version/" "$temp"
build/sparkle/bin/sign_update --account local.g3.mixer --verify "$temp/appcast.xml"
signature=$(python3 - "$temp/appcast.xml" "$version" "$file" <<'PY'
import os,sys,xml.etree.ElementTree as ET
feed,version,name=sys.argv[1:]
node=ET.parse(feed).find('./channel/item/enclosure')
assert node.get('url') == f'https://github.com/mainpatrul/G3Mixer/releases/download/v{version}/{name}'
assert int(node.get('length')) == os.path.getsize(os.path.join(os.path.dirname(feed),name))
print(node.attrib['{http://www.andymatuschak.org/xml-namespaces/sparkle}edSignature'])
PY
)
build/sparkle/bin/sign_update --account local.g3.mixer --verify "$temp/$file" "$signature"
mkdir -p "$out"
mv "$temp/$file" "$temp/appcast.xml" "$out/"
