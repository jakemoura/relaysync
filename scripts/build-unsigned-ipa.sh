#!/usr/bin/env bash
set -euo pipefail

# Builds a SignTools-ready unsigned iOS .ipa locally on macOS.
# Output: build/RelaySync-unsigned.ipa

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "Installing xcodegen via Homebrew..."
  brew install xcodegen
fi

xcodegen generate

xcodebuild \
  -project RelaySync.xcodeproj \
  -scheme RelaySync \
  -destination 'generic/platform=iOS' \
  -configuration Release \
  -derivedDataPath build/dd \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  build

APP="build/dd/Build/Products/Release-iphoneos/RelaySync.app"
test -d "$APP" || { echo "Error: RelaySync.app not found"; exit 1; }

# Preserve widget & main app entitlements in replaceable ad-hoc signatures (inside-out) so SignTools carries them into the signed IPA.
WIDGET_APPEX="$APP/PlugIns/RelaySyncWidget.appex"
if [[ -d "$WIDGET_APPEX" ]]; then
  codesign --force --sign - \
    --entitlements RelaySyncWidget/RelaySyncWidget.entitlements \
    "$WIDGET_APPEX"
fi

codesign --force --sign - \
  --entitlements WhoopBevelSync/Resources/WhoopBevelSync.entitlements \
  "$APP"

rm -rf build/Payload build/RelaySync-unsigned.ipa build/WhoopBevelSync-unsigned.ipa
mkdir -p build/Payload
cp -R "$APP" build/Payload/
(cd build && zip -qr RelaySync-unsigned.ipa Payload)

echo ""
echo "Ready for SignTools: $ROOT_DIR/build/RelaySync-unsigned.ipa"
