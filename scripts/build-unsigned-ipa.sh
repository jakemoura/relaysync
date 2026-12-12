#!/usr/bin/env bash
set -euo pipefail

# Builds the single unsigned iOS .ipa for sideloading on macOS.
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
trap 'rm -f -- "$ENTITLEMENTS_DIR/app.plist" "$ENTITLEMENTS_DIR/widget.plist"; rmdir -- "$ENTITLEMENTS_DIR"' EXIT
cp WhoopBevelSync/Resources/WhoopBevelSync.entitlements "$ENTITLEMENTS_DIR/app.plist"
cp RelaySyncWidget/RelaySyncWidget.entitlements "$ENTITLEMENTS_DIR/widget.plist"
for plist in "$ENTITLEMENTS_DIR/app.plist" "$ENTITLEMENTS_DIR/widget.plist"; do
  "$PLIST_BUDDY" -c "Set :com.apple.security.application-groups:0 $APP_GROUP" "$plist"
done

# Leave capability templates in replaceable signatures, signing inside-out.
codesign --force --sign - --entitlements "$ENTITLEMENTS_DIR/widget.plist" "$WIDGET_APPEX"
codesign --force --sign - --entitlements "$ENTITLEMENTS_DIR/app.plist" "$APP"

rm -rf build/Payload build/RelaySync-unsigned.ipa build/WhoopBevelSync-unsigned.ipa
mkdir -p build/Payload
cp -R "$APP" build/Payload/
(cd build && zip -qr RelaySync-unsigned.ipa Payload)

echo ""
echo "Ready to re-sign for sideloading: $ROOT_DIR/build/RelaySync-unsigned.ipa"
