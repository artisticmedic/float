#!/bin/bash
# Render the overlay grid offscreen to PNGs — nothing is shown on screen.
#   Tools/snapshot.sh <out dir> [assets dir]
# Writes four.png, nine.png, rename.png, empty.png and text-only.png. Thumbnails come from
# lane1.jpg…lane9.jpg in the assets dir when given; any that are missing are drawn as stand-in pages.
set -euo pipefail
cd "$(dirname "$0")/.."
out=${1:?usage: Tools/snapshot.sh <out dir> [assets dir]}
assets=${2:-}
mkdir -p "$out"
work=$(mktemp -d "${TMPDIR:-/tmp}/flotilla-snapshot.XXXXXX")
trap 'rm -rf "$work"' EXIT
sources=$(find Sources/Flotilla -name '*.swift' ! -name FlotillaApp.swift ! -path 'Sources/Flotilla/FirstRun/*')
# shellcheck disable=SC2086
swiftc -D DEBUG -module-cache-path "$work/modules" $sources Tools/Snapshot/main.swift -o "$work/snapshot"
mkdir -p "$work/home"
for scenario in four nine rename empty text-only; do
    CFFIXED_USER_HOME="$work/home" "$work/snapshot" "$out/$scenario.png" "$scenario" ${assets:+"$assets"}
done
