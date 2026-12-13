#!/usr/bin/env bash
set -euo pipefail

# Runs RelaySyncTests on an available iOS Simulator, then builds the
# public unsigned IPA (using com.relaysync.app), and optionally publishes to GitHub Releases.
#
# Usage:
#   ./scripts/qa-and-release.sh             # Run QA tests + build unsigned IPA locally
#   ./scripts/qa-and-release.sh --publish   # Run QA tests + build + publish GitHub Release

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

PUBLISH=false
if [[ "${1:-}" == "--publish" ]]; then
  PUBLISH=true
fi

VER=$(grep -E 'MARKETING_VERSION:' project.yml | head -1 | sed -E 's/.*"([^"]+)".*/\1/')
BUILD=$(grep -E 'CURRENT_PROJECT_VERSION:' project.yml | head -1 | sed -E 's/.*"([^"]+)".*/\1/')
TAG="v${VER}"
IPA_OUT="build/RelaySync-${TAG}-unsigned.ipa"

# Temporarily stash local BundleIdSecrets.xcconfig so public Release IPA uses com.relaysync.app
STASH=""
cleanup() {
  if [[ -n "$STASH" && -f "$STASH" ]]; then
    mv "$STASH" Config/BundleIdSecrets.xcconfig
  fi
}
trap cleanup EXIT

if [[ -f Config/BundleIdSecrets.xcconfig ]]; then
  STASH="/tmp/BundleIdSecrets.$$.xcconfig"
  mv Config/BundleIdSecrets.xcconfig "$STASH"
fi

echo "==> Generating & signing RelaySyncImport.shortcut (bundled for 1-tap install)..."
./scripts/sign-shortcut.sh || echo "Warning: shortcut signing skipped; continuing build."

echo "==> Generating Xcode project (RelaySync ${TAG} build ${BUILD})..."
xcodegen generate

echo "==> Finding available iPhone Simulator..."
SIM_ID=$(xcodebuild -showdestinations -project RelaySync.xcodeproj -scheme RelaySync 2>/dev/null \
  | grep 'platform:iOS Simulator' | grep 'iPhone' | grep -v 'Duo' | head -1 | sed -E 's/.*id:([^,}]+).*/\1/')
test -n "$SIM_ID" || { echo "Error: No iPhone Simulator destination found."; exit 1; }

echo "==> Running RelaySyncTests on simulator $SIM_ID..."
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

echo "==> QA tests passed. Building the unsigned sideload IPA..."
./scripts/build-unsigned-ipa.sh
cp build/RelaySync-unsigned.ipa "$IPA_OUT"
echo "==> Built: $ROOT_DIR/$IPA_OUT"

if $PUBLISH; then
  PUBLIC_REPO="${PUBLIC_REPO:-jakemoura/relaysync}"
  echo "==> Publishing GitHub Release ${TAG} to ${PUBLIC_REPO}..."
  ASSETS=("$IPA_OUT")
  if [[ -f build/RelaySyncImport.shortcut ]]; then
    ASSETS+=(build/RelaySyncImport.shortcut)
  fi
  if gh release view "$TAG" --repo "$PUBLIC_REPO" >/dev/null 2>&1; then
    gh release upload "$TAG" "${ASSETS[@]}" --repo "$PUBLIC_REPO" --clobber
  else
    gh release create "$TAG" "${ASSETS[@]}" --repo "$PUBLIC_REPO" --target main --title "RelaySync ${TAG}" --generate-notes
  fi
  echo "==> Published https://github.com/${PUBLIC_REPO}/releases/tag/${TAG}"
fi
