#!/usr/bin/env bash
set -euo pipefail

# Builds a Free-Apple-ID unsigned iOS .ipa (zero HealthKit / App Group entitlements)
# ready for AltStore, SideStore, or Sideloadly using Apple Shortcuts for Health sync.
# Output: build/RelaySync-Free-unsigned.ipa

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "Installing xcodegen via Homebrew..."
  brew install xcodegen
fi

./scripts/sign-shortcut.sh || echo "Warning: shortcut signing skipped; continuing build."

xcodegen generate

xcodebuild \
  -project RelaySync.xcodeproj \
  -scheme RelaySyncFree \
  -destination 'generic/platform=iOS' \
  -configuration Release \
  -derivedDataPath build/dd-free \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  build

APP="build/dd-free/Build/Products/Release-iphoneos/RelaySyncFree.app"
test -d "$APP" || { echo "Error: RelaySyncFree.app not found"; exit 1; }

# Replaceable ad-hoc signature with empty entitlements (zero paid capabilities required)
codesign --force --sign - \
  --entitlements WhoopBevelSync/Resources/RelaySyncFree.entitlements \
  "$APP"

rm -rf build/Payload-Free build/RelaySync-Free-unsigned.ipa
mkdir -p build/Payload-Free
cp -R "$APP" build/Payload-Free/
(cd build && mv Payload-Free Payload && zip -qr RelaySync-Free-unsigned.ipa Payload && rm -rf Payload)

echo ""
echo "Ready for AltStore / SideStore / Sideloadly (Free Apple ID): $ROOT_DIR/build/RelaySync-Free-unsigned.ipa"
