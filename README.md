# RelaySync — WHOOP 5.0 → Apple Health Live Sync (for Bevel)

A lightweight, dark-mode iOS 17+ companion app that pairs with a **WHOOP 5.0 / MG** strap over Bluetooth and **live-syncs** biometrics directly into **Apple Health** so **Bevel** (and Apple Health) stay continuously up to date — including beat-to-beat `HKHeartbeatSeriesSample` for native RMSSD HRV, 1-minute HR, steps, vitals, and an on-wrist Smart Haptic Alarm.

> **Noncommercial & Attribution Notice:** RelaySync is built directly on the open-source Swift packages from **[`ryanbr/noop`](https://github.com/ryanbr/noop)** (`Copyright 2026 NoopApp`) and is licensed under the **[PolyForm Noncommercial License 1.0.0](LICENSE)** (free / noncommercial use only). See [`ATTRIBUTION.md`](ATTRIBUTION.md) for full details.

---

## Built on NOOP (`ryanbr/noop`)

All WHOOP 5.0 BLE protocol parsing, CRC16-Modbus / puffin framing, historical offload decoding, haptic payloads, SQLite persistence, sleep staging, Malik ectopic-rejected HRV analysis, and HealthKit sleep-merging logic are lifted from **[`ryanbr/noop`](https://github.com/ryanbr/noop)** under `Packages/`:

- **`WhoopProtocol`** — WHOOP 5.0 `fd4b0001` puffin framing, `CLIENT_HELLO`, `Reassembler`, `extractStreams`, `extractHistoricalStreams`, `HapticPayloads`, `HapticClock`
- **`WhoopStore`** — GRDB/SQLite on-device storage (`whoop_bevel_sync.sqlite`)
- **`StrandAnalytics`** — `AnalyticsEngine`, `SleepStager`, `HRVAnalyzer` (Malik 20% ectopic rejection), `WorkoutDetector`
- **`StrandImport`** — `HealthWriteback` sleep stage clamping, bridged night merging, idempotent external UUIDs

---

## Features

- **Continuous Live Apple Health Sync:** 1-minute Heart Rate, 5-minute gap-packed Malik-filtered `HKHeartbeatSeriesSample` (for Bevel native **RMSSD**), 60-second-window `SDNN`, and incremental Steps.
- **WHOOP-Style Deep Sleep HRV (default ON):** Anchors overnight HRV to Slow-Wave / Deep sleep (with a calm-sleep fallback in Coexist Mode) so REM & tossing/turning don't inflate Bevel RMSSD ~2×, while keeping daytime Stress 100% live.
- **Coexist Mode (default ON):** Shares iOS's CoreBluetooth link passively without advancing the strap's historical flash trim cursor — so you can keep the official WHOOP app running alongside RelaySync without either app missing a night.
- **Weekday & Weekend Smart Haptic Alarm:** Dual-schedule alarm combining a hardware strap RTC fail-safe (`SET_ALARM_TIME` rev 4) with a live light-sleep wake window (15 / 20 / 30 min), selectable buzz intensity (Gentle / Medium / Strong), Test Buzz, Stop Haptics, and Haptic Clock (**Buzz Time**).
- **Strap Health Alerts:** Low-battery notifications at ≤20% and ≤10% (resets above 35%) + rolling 8-hour stale-sync watchdog.
- **Lock Screen & Home Screen Widget (`RelaySyncWidget`):** Live HR, battery, HRV, and sync status via App Group shared state.
- **Apple Watch Workout Friendly:** Auto-detected workout export is **OFF** by default so Apple Watch can own workouts cleanly with zero duplicates.

---

## What Syncs to Apple Health

| Metric | Apple Health Type | Cadence | Bevel Usage |
|---|---|---|---|
| Heart Rate | `.heartRate` (1-min avg) | **Live** (1 / 5 / 15 min) | Strain, Stress, Sleep HR |
| Beat-to-Beat R-R | `HKHeartbeatSeriesSample` | **Live** (5-min buckets, Deep/calm during sleep) | **Native Bevel RMSSD** Recovery & Stress |
| HRV (SDNN) | `.heartRateVariabilitySDNN` | **Live** (median of 60s sub-windows) | Apple Health HRV & Bevel SDNN |
| Steps | `.stepCount` (incremental delta) | **Live** | Daily Steps |
| Sleep Stages *(toggle)* | `.sleepAnalysis` (`.inBed`, `.asleepCore`, `.asleepDeep`, `.asleepREM`, `.awake`) | Offload / wake | Sleep Score & Recovery window |
| Resting HR | `.restingHeartRate` | Offload / wake | Recovery & Health Monitor |
| Blood Oxygen | `.oxygenSaturation` | Offload / wake | Health Monitor |
| Respiratory Rate | `.respiratoryRate` | Offload / wake | Health Monitor |
| Skin Temp *(opt-in)* | `.bodyTemperature` | Offload / wake | Bevel Temperature (**Body** method)* |
| Auto Workouts *(opt-in, default OFF)* | `HKWorkout` + `.activeEnergyBurned` | Offload | Strain (keep OFF if using Apple Watch) |

*\*Apple restricts `.appleSleepingWristTemperature` exclusively to Apple Watch and throws an uncatchable exception if a third-party app requests share access. Enable **Export skin temp as Body Temperature** in RelaySync Settings and set **Bevel → Temperature → Temperature method → Body**.*

---

## Install & Build

### Option 1 — Unsigned `.ipa` for SignTools / Sideloading (macOS or GitHub Actions)
1. Download the latest `RelaySync-v*-unsigned.ipa` from **Releases** (or **Actions**), **or** build it locally on macOS:
   ```bash
   brew install xcodegen
   cp Config/BundleIdSecrets.example.xcconfig Config/BundleIdSecrets.xcconfig
   # Edit Config/BundleIdSecrets.xcconfig with your BUNDLE_ID_PREFIX & DEVELOPMENT_TEAM
   ./scripts/build-unsigned-ipa.sh
   ```
2. Sign and install `build/WhoopBevelSync-unsigned.ipa` with **SignTools** (a paid Apple Developer account is required for the HealthKit entitlement).

### Option 2 — Direct Xcode Build or TestFlight
```bash
cp Config/BundleIdSecrets.example.xcconfig Config/BundleIdSecrets.xcconfig
xcodegen generate
open WhoopBevelSync.xcodeproj
```
Select your Team under **Signing & Capabilities** for both `WhoopBevelSync` and `RelaySyncWidget`, then press **⌘R**. See [`TESTFLIGHT.md`](TESTFLIGHT.md) for TestFlight upload steps.

---

## Recommended Bevel Setup

1. **Bevel → Settings → Customization → Calculation:**
   - **HRV Method:** **RMSSD** (Entire Sleep)
   - **Temperature method:** **Body** *(if exporting skin temp)*
2. **Bevel → Settings → Data Sources:**
   - **HRV, Heart Rate, Steps:** **RelaySync** #1 *(keep Apple Watch enabled for workouts/workout steps)*
   - **Sleep, RHR, Respiratory Rate, Blood Oxygen:** **RelaySync** #1 *(and **WHOOP** #2 as backup if using Coexist Mode)*
   - **Workouts & Active Energy:** **Apple Watch** #1 *(keep RelaySync's **Export auto-detected workouts** OFF)*

---

## Disclaimer & License

- **Independent, unaffiliated project:** RelaySync is not affiliated with, endorsed by, or sponsored by WHOOP, Inc., Bevel, or Apple Inc.
- **License:** [PolyForm Noncommercial License 1.0.0](LICENSE) (`Required Notice: Copyright 2026 NoopApp`). Noncommercial personal and open-source use only.
