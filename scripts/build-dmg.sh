#!/usr/bin/env bash
# Builds and signs the release DMG: .build/distribution/Flotilla-VERSION-arm64.dmg
#
# Volume title: "Drag Flotilla to Applications"
# Layout: Flotilla.app on the left (115, 100), Applications symlink on the right (345, 100).
#
# Resources/InstallerLayout becomes the image's .DS_Store. Finder keys icon positions by
# exact filename, so it must name "Flotilla.app" (see docs/distribution.md).
set -euo pipefail

cd "$(dirname "$0")/.."
root="$PWD"
dest="$root/.build/distribution"
layout="$root/Resources/InstallerLayout"

if [ ! -f "$layout" ]; then
  echo "Missing static Finder layout at $layout (see docs/distribution.md)." >&2
  exit 1
fi

# A layout made for another app's name would leave Flotilla.app unpositioned.
python3 - "$layout" <<'PY'
import sys
data = open(sys.argv[1], "rb").read()
expected = "Flotilla.app".encode("utf-16-be")
apps = "Applications".encode("utf-16-be")
if expected not in data or apps not in data:
    sys.stderr.write(
        f"Resources/InstallerLayout does not contain UTF-16BE entries for both 'Flotilla.app' and 'Applications'.\n"
    )
    sys.exit(1)
PY

mkdir -p "$dest"
work=$(mktemp -d "$root/.build/dmg-work.XXXXXX")
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/image"
app="$work/image/Flotilla.app"

FLOTILLA_APP="$app" "$root/scripts/build-release.sh"

version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Contents/Info.plist")
if [ -z "$version" ]; then
  echo "Could not read CFBundleShortVersionString from $app/Contents/Info.plist" >&2
  exit 1
fi

identity=$(codesign -dvv "$app" 2>&1 | sed -n 's/^Authority=\(Developer ID Application:.*\)/\1/p')
if [ -z "$identity" ]; then
  echo "Could not determine Developer ID Application identity from $app" >&2
  exit 1
fi

name="Flotilla-$version-arm64.dmg"
if [ -e "$dest/$name" ]; then
  echo "Move the existing $dest/$name aside before building another candidate." >&2
  exit 1
fi

ln -s /Applications "$work/image/Applications"
cp "$layout" "$work/image/.DS_Store"

hdiutil create \
  -quiet \
  -format UDZO \
  -fs HFS+ \
  -volname 'Drag Flotilla to Applications' \
  -srcfolder "$work/image" \
  "$work/$name"

codesign --timestamp --sign "$identity" "$work/$name"
codesign --verify --strict --verbose=2 "$work/$name"
dmg_sign_info=$(codesign -dvv "$work/$name" 2>&1)
printf '%s\n' "$dmg_sign_info" | grep -q '^Authority=Developer ID Application:' || {
  echo "DMG is not signed with a Developer ID Application certificate." >&2
  exit 1
}

hdiutil verify "$work/$name" >/dev/null

mv "$work/$name" "$dest/$name"
echo "$dest/$name"
