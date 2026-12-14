#!/usr/bin/env bash
# Xcode Cloud pre-xcodebuild verification hook for RelaySync.
# Verifies generated Xcode project, signing xcconfig presence, and guards
# against accidentally archiving a development-suffixed build for TestFlight.
set -euo pipefail

ACTION="${CI_XCODEBUILD_ACTION:-}"
if [[ "$ACTION" == "test-without-building" ]]; then
  echo "==> Skipping source/project checks for Xcode Cloud test-without-building phase."
  exit 0
fi

REPO_ROOT="${CI_PRIMARY_REPOSITORY_PATH:-$(cd "$(dirname "$0")/.." && pwd)}"
cd "$REPO_ROOT"

if [[ ! -f RelaySync.xcodeproj/project.pbxproj ]]; then
  echo "error: RelaySync.xcodeproj/project.pbxproj is missing before xcodebuild." >&2
  exit 1
fi

if [[ ! -f RelaySync.xcodeproj/xcshareddata/xcschemes/RelaySync.xcscheme ]]; then
  echo "error: Shared scheme RelaySync.xcscheme is missing." >&2
  exit 1
fi

if [[ ! -f Config/BundleIdSecrets.xcconfig ]]; then
  echo "error: Config/BundleIdSecrets.xcconfig was not created by ci_post_clone.sh." >&2
  exit 1
fi

if [[ "$ACTION" == *"archive"* && "${ALLOW_DEV_ARCHIVE:-0}" != "1" ]]; then
  if grep -qE 'PRODUCT_NAME:\s*".*-Dev"|PRODUCT_NAME:\s*.*-Dev' project.yml; then
    echo "error: Refusing to archive a development-suffixed build for TestFlight." >&2
    echo "Archive workflows must run from main or a release tag (or set ALLOW_DEV_ARCHIVE=1 to override)." >&2
    exit 1
  fi
  if ! grep -qE '^DEVELOPMENT_TEAM\s*=\s*[A-Z0-9]{10}' Config/BundleIdSecrets.xcconfig; then
    echo "error: Config/BundleIdSecrets.xcconfig does not contain a valid 10-character DEVELOPMENT_TEAM for archiving." >&2
    exit 1
  fi
fi

echo "==> ci_pre_xcodebuild.sh checks passed (action=${ACTION:-unspecified})."
