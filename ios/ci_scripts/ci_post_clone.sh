#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/../.."
if [[ ! ${APPLE_DEVELOPMENT_TEAM:-} =~ ^[A-Z0-9]{10}$ ]]; then
  echo "Set APPLE_DEVELOPMENT_TEAM to the Apple team ID in the workflow." >&2
  exit 1
fi
if [[ -e ios/Config/Signing.xcconfig ]]; then
  echo "Unexpected signing override in the checkout." >&2
  exit 1
fi
printf 'APPLE_DEVELOPMENT_TEAM = %s\n' "$APPLE_DEVELOPMENT_TEAM" > ios/Config/Signing.xcconfig

export FLUTTER_SUPPRESS_ANALYTICS=true
export COCOAPODS_DISABLE_STATS=true
export HOMEBREW_NO_AUTO_UPDATE=1
sdk="$HOME/flutter-3.41.6"
git clone --quiet --depth 1 --branch 3.41.6 https://github.com/flutter/flutter.git "$sdk"
if [[ $(git -C "$sdk" rev-parse HEAD) != db50e20168db8fee486b9abf32fc912de3bc5b6a ]]; then
  echo "Unexpected Flutter revision." >&2
  exit 1
fi
export PATH="$sdk/bin:$PATH"
flutter --no-version-check precache --ios
flutter --no-version-check pub get --enforce-lockfile
flutter --no-version-check gen-l10n

if ! command -v pod >/dev/null; then
  brew install cocoapods
fi
cd ios
pod install --deployment
cmp Podfile.lock Pods/Manifest.lock
for file in Flutter/Generated.xcconfig Flutter/ephemeral/flutter_lldbinit \
  Flutter/ephemeral/Packages/FlutterGeneratedPluginSwiftPackage/Package.swift \
  Runner/GeneratedPluginRegistrant.m Pods/Pods.xcodeproj/project.pbxproj; do
  if [[ ! -s "$file" ]]; then
    echo "Missing generated input: $file" >&2
    exit 1
  fi
done
