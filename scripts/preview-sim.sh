#!/usr/bin/env bash
set -euo pipefail

# Instantly builds and launches RelaySync inside the macOS iOS Simulator with live mock telemetry
# (-PREVIEW_MOCK) so you can inspect UI, rhythm waveform, overnight vitals, and one-time alarms
# in ~10 seconds without signing or sideloading onto an iPhone.
#
# Usage:
#   ./scripts/preview-sim.sh

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

# Temporarily stash local BundleIdSecrets.xcconfig so simulator bundle ID is consistently com.relaysync.app
STASH=""
cleanup() {
  if [[ -n "$STASH" && -f "$STASH" ]]; then
    mv "$STASH" Config/BundleIdSecrets.xcconfig
  fi
}
trap cleanup EXIT

if [[ -f Config/BundleIdSecrets.xcconfig ]]; then
  STASH="/tmp/BundleIdSecrets.sim.$$.xcconfig"
  mv Config/BundleIdSecrets.xcconfig "$STASH"
fi

echo "==> Generating Xcode project..."
xcodegen generate >/dev/null

echo "==> Finding iPhone Simulator..."
SIM_ID=$(xcodebuild -showdestinations -project WhoopBevelSync.xcodeproj -scheme WhoopBevelSync 2>/dev/null \
  | grep 'platform:iOS Simulator' | grep 'iPhone' | head -1 | sed -E 's/.*id:([^,}]+).*/\1/')
test -n "$SIM_ID" || { echo "Error: No iPhone Simulator destination found."; exit 1; }

echo "==> Building RelaySync for iOS Simulator ($SIM_ID)..."
xcodebuild build \
  -project WhoopBevelSync.xcodeproj \
  -scheme WhoopBevelSync \
  -destination "platform=iOS Simulator,id=$SIM_ID" \
  -configuration Debug \
  -derivedDataPath build/dd-sim \
  CODE_SIGNING_IDENTITY="-" \
  CODE_SIGN_STYLE=Manual \
  DEVELOPMENT_TEAM="" \
  | tail -n 20

APP_PATH="build/dd-sim/Build/Products/Debug-iphonesimulator/RelaySync.app"
test -d "$APP_PATH" || { echo "Error: Built app not found at $APP_PATH"; exit 1; }

echo "==> Booting Simulator & launching RelaySync (Preview Mock Mode)..."
DEV_DIR=$(xcode-select -p)
XCODE_ROOT="$(cd "$DEV_DIR/../.." && pwd)"
SIM_APP=$(find "$XCODE_ROOT" /Library/Developer -maxdepth 5 -name "Simulator.app" 2>/dev/null | head -1 || true)
xcrun simctl boot "$SIM_ID" 2>/dev/null || true
if [[ -n "$SIM_APP" ]]; then
  open "$SIM_APP"
fi
xcrun simctl install "$SIM_ID" "$APP_PATH"
xcrun simctl terminate "$SIM_ID" com.relaysync.app 2>/dev/null || true
xcrun simctl launch "$SIM_ID" com.relaysync.app -PREVIEW_MOCK

if [[ -z "$SIM_APP" ]]; then
  sleep 2
  xcrun simctl io "$SIM_ID" screenshot /tmp/relaysync-sim.png 2>/dev/null && open /tmp/relaysync-sim.png || true
fi

echo "==> RelaySync is live in the iOS Simulator!"
