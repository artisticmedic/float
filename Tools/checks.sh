#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
checks_dir=$(mktemp -d "${TMPDIR:-/tmp}/float-checks.XXXXXX")
trap 'rm -rf "$checks_dir"' EXIT
swiftc -D DEBUG -module-cache-path "$checks_dir/modules" \
    Sources/Float/Overlay/OverlaySession.swift \
    Sources/Float/Overlay/OverlayEditState.swift \
    Sources/Float/Discovery/ActivationHistory.swift \
    Sources/Float/Discovery/ChromeEnumerator.swift \
    Sources/Float/Raise/PrivateAPI.swift \
    Sources/Float/Capture/WindowCaptureEngine.swift \
    Sources/Float/Discovery/Subprocess.swift \
    Sources/Float/Discovery/LaneAttribution.swift \
    Sources/Float/Discovery/RegistryStore.swift \
    Sources/Float/Discovery/LabelResolver.swift \
    Sources/Float/State/SlotStore.swift \
    Sources/Float/Models/ChromeWindow.swift \
    Sources/Float/StringTrimming.swift \
    Tools/Checks/main.swift -o "$checks_dir/checks"
"$checks_dir/checks"
PYTHONDONTWRITEBYTECODE=1 python3 Tools/Checks/performance_summary.py
