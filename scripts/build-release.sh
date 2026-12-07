#!/usr/bin/env bash
# Builds a Developer ID-signed arm64 Release copy of Flotilla.app with hardened
# runtime and a secure timestamp.
#
# Build strategy: `xcodegen generate` + `xcodebuild build -configuration Release`
# with signing settings passed directly on the `xcodebuild` command line
# (`CODE_SIGN_STYLE=Manual`, `CODE_SIGN_IDENTITY`, `DEVELOPMENT_TEAM`,
# `ENABLE_HARDENED_RUNTIME=YES`, `OTHER_CODE_SIGN_FLAGS=--timestamp`,
# `CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO`).
# Command-line build settings outrank `Config/Signing.xcconfig` and any local
# `Config/Local.xcconfig`, so release builds never depend on a developer's local
# signing file and do not need an Xcode Apple ID login or ExportOptions.plist.
#
# Environment overrides:
#   FLOTILLA_APP            Destination .app bundle path (default: $PWD/.build/Flotilla.app)
#   FLOTILLA_SIGN_IDENTITY  Developer ID Application name or SHA-1 (default: first match in keychain)
#   FLOTILLA_TEAM_ID        10-char Apple Team ID (default: parsed from the chosen keychain identity)
#   FLOTILLA_SCHEME         Xcode scheme name (default: Flotilla)
set -euo pipefail

cd "$(dirname "$0")/.."
root="$PWD"

BUNDLE_ID="com.timgailey.flotilla"
SCHEME="${FLOTILLA_SCHEME:-Flotilla}"
APP="${FLOTILLA_APP:-$root/.build/Flotilla.app}"
DERIVED="$root/.build/derived-release"

case "$APP" in
  /*.app) ;;
  *) echo "FLOTILLA_APP must be an absolute path ending in .app: $APP" >&2; exit 1 ;;
esac

if [ -e "$APP" ] || [ -L "$APP" ]; then
  existing=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$APP/Contents/Info.plist" 2>/dev/null || true)
  if [ -L "$APP" ] || [ "$existing" != "$BUNDLE_ID" ]; then
    echo "Refusing to replace an unrecognized app at $APP" >&2
    exit 1
  fi
fi

identities=$(security find-identity -v -p codesigning)
if [ -n "${FLOTILLA_SIGN_IDENTITY:-}" ]; then
  IDENTITY="$FLOTILLA_SIGN_IDENTITY"
  matched_line=$(printf '%s\n' "$identities" | grep -F "$IDENTITY" | head -n 1 || true)
else
  matched_line=$(printf '%s\n' "$identities" | grep 'Developer ID Application:' | head -n 1 || true)
  IDENTITY=$(printf '%s\n' "$matched_line" | awk -F'"' '{print $2}')
fi

if [ -z "$IDENTITY" ]; then
  echo "Release builds need a Developer ID Application identity in the keychain (or set FLOTILLA_SIGN_IDENTITY)." >&2
  exit 1
fi

TEAM_ID="${FLOTILLA_TEAM_ID:-$(printf '%s\n' "$matched_line" | sed -n 's/.*(\([A-Z0-9]\{10\}\))".*/\1/p')}"
if [ -z "$TEAM_ID" ]; then
  echo "Could not extract 10-character DEVELOPMENT_TEAM from identity '$IDENTITY'; set FLOTILLA_TEAM_ID." >&2
  exit 1
fi

command -v xcodegen >/dev/null 2>&1 || {
  echo "xcodegen is required (brew install xcodegen)." >&2
  exit 1
}

xcodegen generate --quiet

rm -rf "$DERIVED"
mkdir -p "$DERIVED" "$(dirname "$APP")"

# Command-line settings outrank Config/Signing.xcconfig and Config/Local.xcconfig.
# Flotilla.app is signed in place during the Release build (do not mutate the bundle afterward).
xcodebuild \
  -project "$root/Flotilla.xcodeproj" \
  -scheme "$SCHEME" \
  -configuration Release \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$DERIVED" \
  ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=NO \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="$IDENTITY" \
  DEVELOPMENT_TEAM="$TEAM_ID" \
  PROVISIONING_PROFILE_SPECIFIER="" \
  ENABLE_HARDENED_RUNTIME=YES \
  OTHER_CODE_SIGN_FLAGS="--timestamp" \
  CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
  build

BUILT_APP="$DERIVED/Build/Products/Release/Flotilla.app"
if [ ! -d "$BUILT_APP" ]; then
  echo "Expected built app at $BUILT_APP" >&2
  exit 1
fi

rm -rf "$APP"
ditto "$BUILT_APP" "$APP"

version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")
if [ -z "$version" ]; then
  echo "Could not read CFBundleShortVersionString from $APP/Contents/Info.plist" >&2
  exit 1
fi

binary="$APP/Contents/MacOS/Flotilla"
arch=$(lipo -archs "$binary")
if [ "$arch" != "arm64" ]; then
  echo "Expected arm64 binary, got '$arch': $binary" >&2
  exit 1
fi

# Verify minimum macOS deployment target matches Info.plist (26.0).
xcrun vtool -show-build "$binary" | awk '/minos/ { ok = ($2 + 0 <= 26) } END { exit !ok }' || {
  echo "Unexpected minos deployment target in $binary" >&2
  exit 1
}

sign_info=$(codesign -dvv "$APP" 2>&1)
printf '%s\n' "$sign_info" | grep -q '^Authority=Developer ID Application:' || {
  echo "Release builds must be signed with a Developer ID Application certificate." >&2
  exit 1
}
printf '%s\n' "$sign_info" | grep -q 'flags=.*runtime' || {
  echo "Release build is missing hardened runtime flag." >&2
  exit 1
}
printf '%s\n' "$sign_info" | grep -q '^Timestamp=' || {
  echo "Release build is missing a secure timestamp." >&2
  exit 1
}

# `xcodebuild build` injects com.apple.security.get-task-allow unless told not to, and the
# notary service rejects any executable that carries it.
entitlements=$(codesign -d --entitlements - --xml "$APP" 2>/dev/null)
if printf '%s' "$entitlements" | grep -q 'get-task-allow'; then
  echo "Release build carries com.apple.security.get-task-allow; notarization would reject it." >&2
  exit 1
fi

codesign --verify --deep --strict --verbose=2 "$APP"

echo "Built $APP v$version ($BUNDLE_ID, arm64, signed: $IDENTITY)"
