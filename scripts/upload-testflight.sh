#!/usr/bin/env bash
# Archives RelaySync and uploads it directly to TestFlight / App Store Connect.
# Prerequisites:
#   1. Paid Apple Developer account signed into Xcode (Xcode -> Settings -> Accounts).
#   2. Config/BundleIdSecrets.xcconfig filled out with your BUNDLE_ID_PREFIX and DEVELOPMENT_TEAM.
#   3. App record created in App Store Connect with matching bundle ID: <BUNDLE_ID_PREFIX>.app
#
# Usage:
#   ./scripts/upload-testflight.sh            # archive + upload to TestFlight automatically
#   ./scripts/upload-testflight.sh --open     # archive + open in Xcode Organizer (click Distribute)
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

MODE="upload"
if [[ "${1:-}" == "--open" ]]; then
  MODE="open"
fi

if ! command -v xcodebuild >/dev/null 2>&1; then
  echo "error: xcodebuild not found. Point xcode-select to Xcode first:" >&2
  echo "  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer" >&2
  exit 1
fi

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "error: xcodegen not found. Install it with: brew install xcodegen" >&2
  exit 1
fi

if [[ ! -f Config/BundleIdSecrets.xcconfig ]]; then
  cp Config/BundleIdSecrets.example.xcconfig Config/BundleIdSecrets.xcconfig
  echo "Created Config/BundleIdSecrets.xcconfig — edit BUNDLE_ID_PREFIX and DEVELOPMENT_TEAM, then re-run." >&2
  exit 1
fi

if grep -qE 'YOURTEAMID|com\.yourname' Config/BundleIdSecrets.xcconfig; then
  echo "error: Update BUNDLE_ID_PREFIX and DEVELOPMENT_TEAM in Config/BundleIdSecrets.xcconfig first." >&2
  exit 1
fi

echo "==> Generating & signing RelaySyncImport.shortcut (bundled for 1-tap install)..."
./scripts/sign-shortcut.sh || echo "Warning: shortcut signing skipped; continuing archive."

echo "==> Generating Xcode project via XcodeGen..."
xcodegen generate

ARCHIVE_PATH="$ROOT_DIR/build/RelaySync.xcarchive"
EXPORT_PATH="$ROOT_DIR/build/TestFlightExport"
rm -rf "$ARCHIVE_PATH" "$EXPORT_PATH"

echo "==> Archiving Release build for iOS (TestFlight)..."
xcodebuild \
  -project RelaySync.xcodeproj \
  -scheme RelaySync \
  -configuration Release \
  -destination "generic/platform=iOS" \
  -archivePath "$ARCHIVE_PATH" \
  -allowProvisioningUpdates \
  archive

if [[ "$MODE" == "open" ]]; then
  echo "==> Opening archive in Xcode Organizer..."
  open "$ARCHIVE_PATH"
  exit 0
fi

echo "==> Uploading archive to App Store Connect / TestFlight..."
xcodebuild \
  -exportArchive \
  -archivePath "$ARCHIVE_PATH" \
  -exportOptionsPlist "$ROOT_DIR/Config/ExportOptions-TestFlight.plist" \
  -exportPath "$EXPORT_PATH" \
  -allowProvisioningUpdates

echo ""
echo "Done! Build uploaded to App Store Connect."
echo "Open https://appstoreconnect.apple.com -> My Apps -> RelaySync -> TestFlight."
echo "Internal testers can install as soon as Apple finishes processing (~5-10 min)."
