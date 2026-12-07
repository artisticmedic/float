#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
checks_dir=$(mktemp -d "${TMPDIR:-/tmp}/flotilla-checks.XXXXXX")
trap 'rm -rf "$checks_dir"' EXIT
swiftc -D DEBUG -module-cache-path "$checks_dir/modules" \
    Sources/Flotilla/Overlay/OverlaySession.swift \
    Sources/Flotilla/Overlay/OverlayEditState.swift \
    Sources/Flotilla/Discovery/ActivationHistory.swift \
    Sources/Flotilla/Discovery/ChromeEnumerator.swift \
    Sources/Flotilla/Raise/PrivateAPI.swift \
    Sources/Flotilla/Capture/WindowCaptureEngine.swift \
    Sources/Flotilla/Discovery/Subprocess.swift \
    Sources/Flotilla/Discovery/LaneAttribution.swift \
    Sources/Flotilla/Discovery/RegistryStore.swift \
    Sources/Flotilla/Discovery/LabelResolver.swift \
    Sources/Flotilla/State/SlotStore.swift \
    Sources/Flotilla/Models/ChromeWindow.swift \
    Sources/Flotilla/StringTrimming.swift \
    Tools/Checks/main.swift -o "$checks_dir/checks"
"$checks_dir/checks"
PYTHONDONTWRITEBYTECODE=1 python3 Tools/Checks/performance_summary.py
