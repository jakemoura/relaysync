#!/usr/bin/env bash
set -euo pipefail

# Builds the single unsigned iOS .ipa for sideloading on macOS.
# Usage:
#   ./scripts/build-unsigned-ipa.sh          # Fast local build -> build/RelaySync-v1.4.2-unsigned.ipa
#   ./scripts/build-unsigned-ipa.sh --test   # Run Python + Simulator XCTests first, then build IPA

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

RUN_TESTS=false
if [[ "${1:-}" == "--test" ]]; then
  RUN_TESTS=true
fi

VER=$(grep -E 'MARKETING_VERSION:' project.yml | head -1 | sed -E 's/.*"([^"]+)".*/\1/')
BUILD=$(grep -E 'CURRENT_PROJECT_VERSION:' project.yml | head -1 | sed -E 's/.*"([^"]+)".*/\1/')

STASH=""
ENTITLEMENTS_DIR=""
cleanup() {
  if [[ -n "$STASH" && -f "$STASH" ]]; then
    mv "$STASH" Config/BundleIdSecrets.xcconfig
  fi
  if [[ -n "$ENTITLEMENTS_DIR" && -d "$ENTITLEMENTS_DIR" ]]; then
    rm -f -- "$ENTITLEMENTS_DIR/app.plist" "$ENTITLEMENTS_DIR/widget.plist"
    rmdir -- "$ENTITLEMENTS_DIR" 2>/dev/null || true
  fi
}
trap cleanup EXIT

# Ensure unsigned sideload builds always use com.relaysync.app (not TestFlight bundle ID)
if [[ -f Config/BundleIdSecrets.xcconfig ]]; then
  STASH="/tmp/BundleIdSecrets.dev.$$.xcconfig"
  mv Config/BundleIdSecrets.xcconfig "$STASH"
fi

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "Installing xcodegen via Homebrew..."
  brew install xcodegen
fi

xcodegen generate

if $RUN_TESTS; then
  echo "==> Running Python config & Shortcut contract tests..."
  python3 scripts/test_build_config.py
  python3 scripts/test_generate_shortcut.py

  echo "==> Running RelaySyncTests on iOS Simulator..."
  SIM_ID=$(xcodebuild -showdestinations -project RelaySync.xcodeproj -scheme RelaySync 2>/dev/null \
    | grep 'platform:iOS Simulator' | grep 'iPhone' | grep -v 'Duo' | head -1 | sed -E 's/.*id:([^,}]+).*/\1/')
  test -n "$SIM_ID" || { echo "Error: No iPhone Simulator destination found."; exit 1; }
  xcrun simctl boot "$SIM_ID" 2>/dev/null || true
  xcodebuild test \
    -project RelaySync.xcodeproj \
    -scheme RelaySync \
    -destination "platform=iOS Simulator,id=$SIM_ID" \
    -configuration Debug \
    -derivedDataPath build/dd-test \
    CODE_SIGNING_IDENTITY="-" \
    CODE_SIGN_STYLE=Manual \
    DEVELOPMENT_TEAM=""
fi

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

WIDGET_APPEX="$APP/PlugIns/RelaySyncWidget.appex"
test -d "$WIDGET_APPEX" || { echo "Error: RelaySyncWidget.appex not found" >&2; exit 1; }

# The generated entitlements contain build variables; ad-hoc codesign does not expand them.
PLIST_BUDDY=/usr/libexec/PlistBuddy
APP_GROUP=$("$PLIST_BUDDY" -c 'Print :AppGroupID' "$APP/Info.plist")
WIDGET_GROUP=$("$PLIST_BUDDY" -c 'Print :AppGroupID' "$WIDGET_APPEX/Info.plist")
if [[ -z "$APP_GROUP" || "$APP_GROUP" != "$WIDGET_GROUP" || "$APP_GROUP" == *'$('* ]]; then
  echo "Error: the app and widget must have the same resolved App Group ID" >&2
  exit 1
fi

ENTITLEMENTS_DIR="$(mktemp -d)"
cp WhoopBevelSync/Resources/WhoopBevelSync.entitlements "$ENTITLEMENTS_DIR/app.plist"
cp RelaySyncWidget/RelaySyncWidget.entitlements "$ENTITLEMENTS_DIR/widget.plist"
for plist in "$ENTITLEMENTS_DIR/app.plist" "$ENTITLEMENTS_DIR/widget.plist"; do
  "$PLIST_BUDDY" -c "Set :com.apple.security.application-groups:0 $APP_GROUP" "$plist"
done

# Leave capability templates in replaceable signatures, signing inside-out.
codesign --force --sign - --entitlements "$ENTITLEMENTS_DIR/widget.plist" "$WIDGET_APPEX"
codesign --force --sign - --entitlements "$ENTITLEMENTS_DIR/app.plist" "$APP"

rm -rf build/Payload build/RelaySync-unsigned.ipa "build/RelaySync-v${VER}-unsigned.ipa" build/WhoopBevelSync-unsigned.ipa
mkdir -p build/Payload
cp -R "$APP" build/Payload/
(cd build && zip -qr RelaySync-unsigned.ipa Payload)
cp build/RelaySync-unsigned.ipa "build/RelaySync-v${VER}-unsigned.ipa"

echo ""
echo "Built RelaySync v${VER} (build ${BUILD}):"
echo "  $ROOT_DIR/build/RelaySync-v${VER}-unsigned.ipa"
echo "  (AirDrop to iPhone -> SideStore -> Remove App Extensions)"
