# RelaySync

**Live WHOOP 5.0 / MG → Apple Health bridge for Bevel** — a lightweight, dark-mode iOS 17+ companion app with on-wrist smart haptic alarms, deep-sleep-calibrated HRV, local SQLite backup, and zero cloud dependency.

> **Attribution & License:** RelaySync is built directly on the open-source Swift packages from **[`ryanbr/noop`](https://github.com/ryanbr/noop)** (`Copyright 2026 NoopApp`) and is released under the **[PolyForm Noncommercial License 1.0.0](LICENSE)** (personal / noncommercial use only). See [`ATTRIBUTION.md`](ATTRIBUTION.md) for complete provenance.

---

## Why RelaySync?

WHOOP straps record continuous 1 Hz heart rate, beat-to-beat R-R intervals, sleep, steps, and overnight vitals — but official Apple Health sync only updates after sleep and omits beat-to-beat `HKHeartbeatSeriesSample` data.

**RelaySync** connects directly to your WHOOP 5.0 / MG over Bluetooth and pushes clean, Apple-Watch-grade data into Apple Health continuously throughout the day so **Bevel** (and Apple Health) stay live, accurate, and aligned with WHOOP's baseline — even while coexisting with the official WHOOP app and an Apple Watch.

---

## Key Features

### Live Biometric Sync to Apple Health
- **1 Hz Cardiac Stream & Live Waveform:** Real-time heart rate, rolling beat-to-beat RMSSD, windowed SDNN, and live rhythm graph.
- **Native Bevel RMSSD:** Writes gap-packed, Malik 20% ectopic-filtered `HKHeartbeatSeriesSample` buckets with WHOOP 5.0 `500 ms` rest-fill burst rejection so Bevel calculates native RMSSD without artificial spikes.
- **Apple Watch-Comparable SDNN:** Computes 5-minute `.heartRateVariabilitySDNN` as the median of five 60-second sub-windows after artifact filtering, preventing REM heart-rate swings from inflating SDNN.
- **WHOOP-Style Deep Sleep HRV (default ON):** Anchors overnight HRV exports to slow-wave Deep sleep (or the calmest 30% of in-sleep buckets when fewer than 20 minutes of Deep sleep are staged in HR-only Coexist nights), while keeping daytime Stress HRV continuous.
- **Full Overnight Vitals & Sleep:** Exports staged Sleep Analysis (`In Bed`, `Awake`, `REM`, `Core`, `Deep`), Resting Heart Rate, Respiratory Rate, Blood Oxygen (SpO₂), incremental Steps, and optional Skin Temperature (`Body Temperature`).

### Coexistence-First Design
- **Coexist with Official WHOOP App (default ON):** Passively shares iOS CoreBluetooth notifications without advancing the strap's historical flash trim cursor — both RelaySync and the official WHOOP app receive every overnight record.
- **Apple Watch Workout Friendly:** Auto-detected workout export is **OFF** by default so Apple Watch owns workouts cleanly with zero duplicates in Bevel or Apple Fitness.
- **On-Device SQLite Backup:** Retains 100% of your raw beat-to-beat R-R, HR, steps, and vitals locally in `whoop_bevel_sync.sqlite` — pruning only affects overnight Apple Health HRV exports, never your raw database.

### On-Wrist Smart Haptic Alarms & Utilities
- **One-Time Alarms & Quick Timers:** 1-tap `20m Nap`, `45m`, `60m`, or custom labeled one-time alarms (date, time, optional smart wake window) that auto-disarm after firing without disturbing recurring routines.
- **Weekday & Weekend Smart Alarms:** Independent Mon–Fri and Sat–Sun schedules with selectable light-sleep wake windows (`Exact`, `15m`, `20m`, `30m`).
- **Built-In Strap Clock Fail-Safe (`On Strap`):** Arms your earliest upcoming alarm directly on the WHOOP 5.0 hardware clock (`SET_ALARM_TIME`) so your wrist still buzzes even if iOS suspends the app overnight.
- **Haptic Clock (`Buzz Time`):** Buzzes the current 12-hour time silently on your wrist.
- **Strap Health Watchdog:** Quiet local notifications at ≤20% / ≤10% battery and 8h+ stale sync, plus Lock Screen & Home Screen widgets (`RelaySyncWidget`).

---

## What Syncs to Apple Health

| Metric | Apple Health Type | Sync Cadence | Bevel Usage |
|---|---|---|---|
| **Heart Rate** | `.heartRate` (1-min mean) | Live (`1m` / `5m` / `15m`) | Strain, Stress, Sleep HR |
| **Beat-to-Beat R-R** | `HKHeartbeatSeriesSample` | Live (5-min buckets; Deep/Calm during sleep) | **Bevel Native RMSSD** |
| **HRV (SDNN)** | `.heartRateVariabilitySDNN` | Live (median of 60s sub-windows) | Apple Health HRV & SDNN |
| **Steps** | `.stepCount` (delta-only) | Live | Daily Steps |
| **Sleep Stages** *(toggle)* | `.sleepAnalysis` | On offload / wake | Sleep Score & Recovery window |
| **Resting Heart Rate** | `.restingHeartRate` | On offload / wake | Recovery & Health Monitor |
| **Respiratory Rate** | `.respiratoryRate` | On offload / wake | Health Monitor |
| **Blood Oxygen** | `.oxygenSaturation` | On offload / wake | Health Monitor |
| **Skin Temp** *(opt-in)* | `.bodyTemperature` | On offload / wake | Bevel Temperature (**Body**)* |
| **Workouts** *(default OFF)* | `HKWorkout` + `.activeEnergyBurned` | On offload | Strain (keep OFF w/ Apple Watch) |

*\*Apple restricts `.appleSleepingWristTemperature` to Apple Watch only and throws an uncatchable runtime exception if requested by third-party apps. Enable **Export overnight skin temperature** in RelaySync Settings and set **Bevel → Settings → Calculation → Temperature Method → Body**.*

---

## Recommended Bevel Configuration

1. **Bevel → Settings → Customization → Calculation**
   - **HRV Method:** `RMSSD` *(reads RelaySync's beat-to-beat Heartbeat Series)*
   - **Temperature Method:** `Body` *(reads RelaySync's overnight skin temperature)*
2. **Bevel → Settings → Data Sources**
   - **HRV, Heart Rate, Sleep, RHR, Resp Rate, SpO₂, Steps:** Put **RelaySync** at `#1` *(keep official **WHOOP** at `#2` as backup if using Coexist Mode)*
   - **Workouts & Active Energy:** Keep **Apple Watch** at `#1` *(and leave RelaySync's **Export auto-detected workouts** OFF)*

---

## Installation

### Option 1 — Prebuilt Unsigned `.ipa` (SignTools / Sideloading)
1. Download the latest `RelaySync-v*-unsigned.ipa` from [**GitHub Releases**](../../releases).
2. Sign and install with **SignTools** (a paid Apple Developer account is required for iOS HealthKit entitlements).
3. Future releases share the `com.relaysync.app` bundle ID and upgrade in-place while preserving your local SQLite database and alarm schedules.

### Option 2 — Build from Source (Xcode + XcodeGen)
```bash
brew install xcodegen
cp Config/BundleIdSecrets.example.xcconfig Config/BundleIdSecrets.xcconfig
# Edit Config/BundleIdSecrets.xcconfig with your BUNDLE_ID_PREFIX & DEVELOPMENT_TEAM
xcodegen generate
open WhoopBevelSync.xcodeproj
```
Select your Team under **Signing & Capabilities** for both `WhoopBevelSync` and `RelaySyncWidget`, then run (**⌘R**). See [`TESTFLIGHT.md`](TESTFLIGHT.md) for TestFlight upload instructions.

---

## Developer Workflow (Simulator Preview & Automated QA)

### Instant Mac iOS Simulator Preview (no signing required)
Launch RelaySync directly in the macOS iOS Simulator with realistic live 1 Hz telemetry (`-PREVIEW_MOCK`) in seconds:
```bash
./scripts/preview-sim.sh
```

### Automated Unit Tests & Release Pipeline
Every release is gated by `RelaySyncTests` (`HRVExportPlannerTests` + `SmartAlarmPlannerTests` — 13 deterministic unit tests covering Malik ectopic filtering, consecutive 500ms rest-fill burst rejection, 60s-median SDNN, sparse Deep-sleep calm-30% fallback, one-time alarm precedence, and auto-disarm rules):
```bash
./scripts/qa-and-release.sh            # Run all unit tests + build unsigned IPA
./scripts/qa-and-release.sh --publish  # Run tests + build + publish GitHub Release
```

---

## Built on NOOP (`ryanbr/noop`)

All WHOOP 5.0 BLE protocol framing, CRC16-Modbus decoding, historical offload parsing, haptic payloads, GRDB/SQLite storage, sleep staging, HRV analysis, and HealthKit sleep merging live in `Packages/` lifted from **[`ryanbr/noop`](https://github.com/ryanbr/noop)**:
- `WhoopProtocol` · `WhoopStore` · `StrandAnalytics` · `StrandImport` · `OuraProtocol`

## Disclaimer & License

- **Independent, unaffiliated project:** RelaySync is not affiliated with, endorsed by, or sponsored by WHOOP, Inc., Bevel, or Apple Inc.
- **License:** [PolyForm Noncommercial License 1.0.0](LICENSE) (`Required Notice: Copyright 2026 NoopApp`).
