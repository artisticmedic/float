#!/usr/bin/env bash
# Run only after Apple's notary service returns "Accepted" for the signed DMG.
# Stapling modifies the DMG bytes, so checksums and the Homebrew cask MUST be
# generated after stapling.
#
# Usage:
#   scripts/finalize-dmg.sh .build/distribution/Flotilla-VERSION-arm64.dmg
set -euo pipefail

cd "$(dirname "$0")/.."
root="$PWD"

image="${1:?Usage: scripts/finalize-dmg.sh .build/distribution/Flotilla-VERSION-arm64.dmg}"
test -f "$image"

template="$root/Casks/flotilla.rb.template"
test -f "$template"

name=$(basename "$image")
if [[ ! "$name" =~ ^Flotilla-([0-9][0-9.]*)-arm64\.dmg$ ]]; then
  echo "Unexpected DMG filename (expected Flotilla-VERSION-arm64.dmg): $name" >&2
  exit 1
fi
version="${BASH_REMATCH[1]}"
dir=$(dirname "$image")

xcrun stapler staple "$image"
xcrun stapler validate "$image"
spctl --assess --type open --context context:primary-signature -v "$image"
hdiutil verify "$image" >/dev/null

(cd "$dir" && shasum -a 256 "$name" > SHA256SUMS)
sha256=$(shasum -a 256 "$image" | awk '{print $1}')

mkdir -p "$root/Casks"
cask_out="$root/Casks/flotilla.rb"

python3 - "$template" "$cask_out" "$version" "$sha256" <<'PY'
import pathlib, sys

template_path, out_path, version, sha256 = sys.argv[1:5]
text = pathlib.Path(template_path).read_text(encoding="utf-8")
rendered = text.replace("__VERSION__", version).replace("__SHA256__", sha256)
if "__VERSION__" in rendered or "__SHA256__" in rendered:
    sys.stderr.write("Unreplaced placeholder remained in rendered cask.\n")
    sys.exit(1)
pathlib.Path(out_path).write_text(rendered, encoding="utf-8")
PY

echo "$dir/SHA256SUMS"
echo "$cask_out"
