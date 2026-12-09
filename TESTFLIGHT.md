# TestFlight Deployment Guide — RelaySync

Everything in this project is preconfigured for Apple TestFlight:
- **Neutral display name (`RelaySync`)** & trademark-clean permission prompts
- **`ITSAppUsesNonExemptEncryption = false`** (skips Export Compliance holds automatically)
- **`PrivacyInfo.xcprivacy`** (declares `UserDefaults` `CA92.1` and `FileTimestamp` `C617.1`, zero tracking, zero collected data)
- **HealthKit + Background Delivery + BLE Central** entitlements & `Info.plist` modes
- **1024×1024 App Icon** (`Bevel Relay` Liquid Glass icon) + `dSYM` symbol generation

## One-time App Store Connect setup (3 minutes)

1. Sign into **Xcode → Settings → Accounts** with your Apple Developer account.
2. Create an App ID at [developer.apple.com/account/resources/identifiers](https://developer.apple.com/account/resources/identifiers/list):
   - **Bundle ID:** `<your-prefix>.app` (e.g. `com.example.relaysync.app`)
   - **Capabilities:** check **HealthKit**
3. Create the app in [appstoreconnect.apple.com](https://appstoreconnect.apple.com) → **Apps → + New App**:
   - **Platform:** iOS
   - **Name:** `RelaySync` (or any unique neutral name you want)
   - **Bundle ID:** select the one you just created
   - **SKU:** `relaysync-01`
4. Copy and edit your local signing config:
   ```bash
   cp Config/BundleIdSecrets.example.xcconfig Config/BundleIdSecrets.xcconfig
   ```
   Set `BUNDLE_ID_PREFIX = com.example.relaysync` and `DEVELOPMENT_TEAM = <your 10-char Team ID>`.

## Archive & upload to TestFlight

Run either:
```bash
./scripts/upload-testflight.sh          # CLI archive + direct upload
```
or if you prefer clicking **Distribute App** in Xcode's GUI:
```bash
./scripts/upload-testflight.sh --open   # archives and opens Xcode Organizer
```

## Internal vs. External TestFlight

- **Internal Testing (recommended for you + close friends):**
  - No Apple Beta App Review required.
  - Build goes live ~5–10 minutes after upload and stays valid for **90 days**.
  - Add yourself / testers under **TestFlight → Internal Testing**.
- **External Testing (public link):**
  - Requires Apple Beta App Review. Keep "WHOOP" and "Bevel" out of your TestFlight description and screenshots, include a simple privacy policy URL ("All data stays on-device and writes only to Apple Health"), and keep it free/non-commercial per `LICENSE` (`PolyForm Noncommercial 1.0.0`, `Required Notice: Copyright 2026 NoopApp`).
