#!/bin/bash
# Regenerate Resources/AppIcon.icns (and a 1024 px PNG master in .build/make-icon) from FleetMark.swift.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/make-icon
swiftc -parse-as-library -module-cache-path .build/make-icon/modules \
    Tools/make-icon.swift Sources/Flotilla/FleetMark.swift -o .build/make-icon/make-icon
.build/make-icon/make-icon "$PWD"
