# RelaySync

**Live WHOOP 4.0 & 5.0 / MG → Apple Health bridge for Bevel** — a lightweight, dark-mode iOS 17+ companion app with auto-detected 4.0/5.0 support, guided onboarding, on-wrist smart haptic alarms, WHOOP-matched RMSSD HRV, local SQLite backup, and zero cloud dependency.

**[Latest release and download](https://github.com/jakemoura/relaysync/releases/latest)** · **[Installation options](#installation)**

> **Attribution & License:** RelaySync is built directly on the open-source Swift packages from **[`ryanbr/noop`](https://github.com/ryanbr/noop)** (`Copyright 2026 NoopApp`) and is released under the **[PolyForm Noncommercial License 1.0.0](LICENSE)** (personal / noncommercial use only). See [`ATTRIBUTION.md`](ATTRIBUTION.md) for complete provenance.

---

## Why RelaySync?

WHOOP straps record continuous 1 Hz heart rate, beat-to-beat R-R intervals, sleep, steps, and overnight vitals — but official Apple Health sync only updates after sleep and omits beat-to-beat `HKHeartbeatSeriesSample` data.

**RelaySync** connects directly to your WHOOP 4.0 or 5.0 / MG over Bluetooth. It records data on your iPhone throughout the day and sends it to Apple Health for **Bevel**, either directly or through Apple Shortcuts, while coexisting with the official WHOOP app and an Apple Watch.

---

## Key Features

### Live Biometric Sync to Apple Health
- **1 Hz Cardiac Stream & Live Waveform:** Real-time heart rate, rolling beat-to-beat RMSSD, windowed SDNN, and live rhythm graph.
- **HRV:** Direct sync writes SDNN and heartbeat series. On iOS 27 or later, separate permission allows Recovery HRV (RMSSD) from recorded sleep. The Shortcut route keeps its RMSSD/SDNN selector.
- **Optional calories:** In Settings → Calorie profile, choose Active Energy, Resting Energy or both. Resting Energy can cover strap time, strap time plus sleep, or all day starting at the next full minute. These are estimates. RelaySync keeps its own estimates when Watch data or workouts overlap. Compare each source separately in Health.
- **`SleepStagerV2` + Motion-Aware Wake:** Uses `noop`'s V2 cardiorespiratory HMM sleep stager and motion-aware wake refinement for accurate **Deep / REM / Core / Awake** staging.
- **Full Overnight Vitals & Sleep:** Exports staged Sleep Analysis (`In Bed`, `Awake`, `REM`, `Core`, `Deep`), Resting Heart Rate, Respiratory Rate, Blood Oxygen (SpO₂), incremental Steps, and optional Skin Temperature (`Body Temperature`).
- **1-Tap Diagnostic Data Export (`.zip`):** Exports your WAL-checkpointed local SQLite backup plus a 14-day metrics & 5-min HRV diagnostic summary directly via the iOS Share Sheet (zero credentials).

### Coexistence-First Design
- **Companion App Mode (default on):** Let the official WHOOP app download history. Only turn this off for direct downloads: RelaySync can clear saved readings before the official app receives them. WHOOP 4.0 downloads now verify stored readings before acknowledging them.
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

The table describes **direct Apple Health sync**. With Apple Shortcuts, supported metrics are written when the shortcut runs, for example when you open Bevel. Shortcuts does not export raw beat-to-beat samples. See the [Apple Shortcuts setup guide](SHORTCUTS_GUIDE.md) for supported metrics.

| Metric | Apple Health Type | Sync Cadence | Bevel Usage |
|---|---|---|---|
| **Heart Rate** | `.heartRate` (1-min mean) | Live (`1m` / `5m` / `15m`) | Strain, Stress, Sleep HR |
| **Beat-to-Beat R-R** | `HKHeartbeatSeriesSample` | Live (5-min clean buckets) | Apple Health Beat-to-Beat |
| **HRV** | SDNN and optional Recovery HRV on iOS 27+ | Live SDNN / overnight RMSSD | Recovery & Stress HRV |
| **Steps** | `.stepCount` (5.0 / MG) | Live | Daily Steps |
| **Sleep Stages** *(toggle)* | `.sleepAnalysis` | On offload / wake | Sleep Score & Recovery window |
| **Resting Heart Rate** | `.restingHeartRate` | On offload / wake | Recovery & Health Monitor |
| **Respiratory Rate** | `.respiratoryRate` | On offload / wake | Health Monitor |
| **Blood Oxygen** | `.oxygenSaturation` | On offload / wake | Health Monitor |
| **Skin Temp** *(opt-in)* | `.bodyTemperature` | On offload / wake | Bevel Temperature (**Body**)* |
| **Workouts** *(default OFF)* | `HKWorkout` | On offload | Strain (keep OFF w/ Apple Watch) |
| **Calories** *(opt-in)* | Active Energy and Resting Energy | On sync | Separate from workout export |

*\*Apple restricts `.appleSleepingWristTemperature` to Apple Watch only and throws an uncatchable runtime exception if requested by third-party apps. Enable **Export overnight skin temperature** in RelaySync Settings and set **Bevel → Settings → Calculation → Temperature Method → Body**.*

---

## Recommended Bevel Configuration

1. **Bevel → Data Sources → Heart Rate Variability → Apple Health**
   - **HRV Method:** `RMSSD`
   - Make sure **RelaySync** (direct sync) or **Shortcuts** (Shortcut sync) is visible *(eye icon ON)*
2. **Bevel → Settings → Customization → Calculation**
   - **Temperature Method:** `Body` *(reads RelaySync's overnight skin temperature)*
3. **Bevel → Data Sources → Sleep**
   - Drag **RelaySync** or **Shortcuts**, whichever writes your data, to `#1` *(keep official **WHOOP** below as backup if using Companion App Mode)*
4. **Workouts & Active Energy:** Keep **Apple Watch** at `#1` *(and leave RelaySync's **Export auto-detected workouts** OFF)*

---

## Installation

Starting with [v1.4.1](https://github.com/jakemoura/relaysync/releases/tag/v1.4.1), there is one RelaySync app, not separate Free and Full builds. It uses direct Apple Health sync when the installed app is signed with HealthKit access. If that signing permission is missing, it guides you through Apple Shortcuts instead. Denying Apple Health access in iOS does not switch the app to Shortcuts.

### Recommended — TestFlight

Install RelaySync from a TestFlight invitation. No sideloading or developer account is needed for testers. Allow RelaySync to access Apple Health during setup for direct sync.

### Optional — Sideload the Unsigned `.ipa`

1. Download `RelaySync-v*-unsigned.ipa` from the [latest GitHub release](https://github.com/jakemoura/relaysync/releases/latest). The file must be signed before it can be installed; it is not a TestFlight upload.
2. With a free Apple ID, use a sideloader that removes unsupported signing permissions. If your signer cannot sign the included widget, remove the widget extension if your signer offers that option.
3. Follow RelaySync's setup prompts. For a free-ID install without HealthKit, use the [Apple Shortcuts setup guide](SHORTCUTS_GUIDE.md), including how to sync automatically when Bevel opens. A paid Apple Developer account can use direct sync and the widget if the signing profiles include HealthKit and App Groups, respectively.

### Build from Source (Xcode + XcodeGen)
```bash
brew install xcodegen
cp Config/BundleIdSecrets.example.xcconfig Config/BundleIdSecrets.xcconfig
# Edit Config/BundleIdSecrets.xcconfig with your BUNDLE_ID_PREFIX & DEVELOPMENT_TEAM
xcodegen generate
open RelaySync.xcodeproj
```
Select your Team under **Signing & Capabilities** for both `RelaySync` and `RelaySyncWidget`, then run (**⌘R**).

The app bundles the signed `WhoopBevelSync/Resources/RelaySyncImport.shortcut`. GitHub releases use that same file. When changing the Shortcut, run `./scripts/sign-shortcut.sh` on macOS and commit both the generated template and the signed resource. Keep the setup question's folder blank so each user can choose their own.

---

## Developer Workflow (Simulator Preview & Automated QA)

### Instant Mac iOS Simulator Preview (no signing required)
Launch RelaySync directly in the macOS iOS Simulator with realistic live 1 Hz telemetry (`-PREVIEW_MOCK`) in seconds:
```bash
./scripts/preview-sim.sh
```

### Automated Unit Tests & Release Pipeline
Every release is gated by `RelaySyncTests`, covering the choice between direct HealthKit and Shortcuts, export and onboarding, strap detection, HRV filtering, and alarm planning:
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
