<img src="assets/images/icon.png" width="96" height="96" alt="">

# RelaySync for iPhone

Connect a WHOOP strap over Bluetooth, see your readings on your iPhone and
choose what to send to Apple Health for apps like Bevel. RelaySync is free.
You don't need a RelaySync account, a server or a subscription to RelaySync.

**2.5.4 is built on OpenStrap Edge.** The app uses [OpenStrap Edge](https://github.com/OpenStrap/edge)
for Bluetooth, storage and on-device analysis, with a Flutter interface and
native iOS integrations (including a native Liquid Glass tab bar, HealthKit
bridges, background Bluetooth restore and native iOS pickers). It no longer
uses the NOOP Swift packages from 1.x.

- **TestFlight Public Beta:** Join [RelaySynced on TestFlight](https://testflight.apple.com/join/GDs62UXV) (uses the original **RelaySynced** listing; update via **TestFlight → RelaySynced → Update**).
- **Sideloading:** Download the unsigned `.ipa` for **v2.5.4** from [GitHub Releases](https://github.com/jakemoura/relaysync/releases/latest) and re-sign with SignTools using a profile with HealthKit and App Groups (`group.com.jakemoura.relaysync.shared`).

[Upgrading from 1.x](#upgrading-from-1x) · [Setup](#setup) · [Apple Health](#apple-health-and-bevel) · [Build from source](#build-from-source) · [Privacy](PRIVACY.md)

## Upgrading from 1.x

**In-app history starts fresh the day you upgrade.** Your 1.x history won't
appear in RelaySync 2.5. Anything already saved to Apple Health stays there.
Readings that never synced to Apple Health won't be added from the old app.
Your strap may still supply earlier readings when you sync.

Update in place rather than uninstalling. Pairing, alarms and sharing choices
don't transfer from 1.x. Choose what to share again during setup.

If the 1.x database is still on this iPhone, use **Settings → Backup & Debug →
Export 1.x data**. Choose a passphrase, save the encrypted ZIP privately
and keep the passphrase separately. Use an AES-compatible ZIP reader.
Neither this archive nor a 1.x diagnostic ZIP is a 2.5 restore file.
For a new 2.5 copy use **Settings → Backup & Debug → Export** instead.

The old Apple Health entries stay in place. When sharing is enabled,
RelaySync checks its own earlier writes before sending past readings.
If a 1.x entry overlaps a new interval of the same type, RelaySync skips
that interval rather than estimating a partial value. Another app’s
overlapping readings do not block sharing.

The public beta uses the original **RelaySynced** listing in TestFlight
([join Public Beta](https://testflight.apple.com/join/GDs62UXV)).
When an update is available, use **TestFlight → RelaySynced → Update**.
For sideloading, use the **v2.5.4** unsigned `.ipa` under [GitHub Releases](https://github.com/jakemoura/relaysync/releases/latest) — older downloads labeled 1.x contain the previous Swift app, not this rewrite.

**Strap history works differently.** There is no Companion App Mode.
On WHOOP 5.0 and MG, confirming a saved batch can let the strap
clear it before another app downloads it. **If the band is disconnected
from the WHOOP app, do not reconnect it to sync.** An automatic firmware
update could block data access. If WHOOP is already syncing, let it finish
before pairing with RelaySync. WHOOP 4.0 history is read-only.
Firmware and strap access restrictions can affect what is available. A live
heart rate does not mean every past reading has transferred.

## Setup

The one-time setup opens for new installs **and when you upgrade from 1.x**,
even if you finished setup in the old app. If interrupted, it resumes at the
last saved step. Once you finish or select **Skip setup**, it won't appear
again on the next launch.

1. Open RelaySync and follow the Bluetooth pairing steps. Check the band shown.
2. Review your profile and units, or tap **Import from Apple Health** right in
   Step 2 to pull your height, weight, age (date of birth) and biological sex
   with read-only access. Weight is needed for active calories; resting energy
   also uses height, age and sex. Once opted in, RelaySync silently refreshes
   these body stats at most every six hours on launch or return (you can toggle
   periodic updates off anytime in **Settings → Edit profile**).
3. Review Apple Health measurements. With no saved choices, all supported
   measurements start checked (11 total with a paired WHOOP 5.0 or MG;
   workouts and weight stay excluded). Uncheck anything you don't want, then
   confirm in one Apple Health sheet, or continue without sharing.
4. Choose a background sync interval. iOS schedules background work, so an
   interval is a preference, not a guaranteed delivery time.

You can revisit these choices in **Settings**. The app also includes local
backup, import and app lock. Keep exports private: they can contain health data.

## What's new in 2.5.4

- **Morning Preliminary sleep lock fixed:** Normal unpruned morning syncs that
  refine sleep duration after you wake up now settle cleanly out of
  **Preliminary** instead of locking the day in a disputed state, and mornings
  already stuck in Preliminary auto-recover on launch — unlocking overnight HRV
  (RMSSD & SDNN), skin temperature, blood oxygen, **End Sleep** and Apple
  Health export while keeping pruning and failure safety guards intact.
- **WHOOP 5.0 blood oxygen (SpO₂) reliability:** Fixed SpO₂ capture drops when
  history begins before observer readiness, when intermediate metadata/padding
  frames arrive, or when an individual page has a counter gap or short replay
  (preserving clean bursts without weakening trim or competing-client safety).
- **Backup & Debug → Collect logs:** Renamed **Settings → Backup** to
  **Backup & Debug** across all 10 locales and added a local-only
  **Diagnostics → Collect logs** action that packages sync logs, device details
  and local app events into an unencrypted ZIP via the iOS Share Sheet after
  explicit pre-share disclosure (no health database, no automatic upload).
- **End Sleep while Preliminary (2.5.3):** **End Sleep** appears on today's
  **Preliminary** Overnight card once a non-future wake edge is detected and no
  sync is active, letting you confirm wake-up early without waiting for an hour
  of post-wake data.
- **Settings feedback link (2.5.2):** Added **Feedback → Report an issue** at
  the bottom of **Settings**, opening [GitHub Issues](https://github.com/jakemoura/relaysync/issues)
  in a browser or app without sending health data or telemetry.
- **Apple Health body-stats import & periodic refresh (2.5.1):** Pull height,
  weight, age (from date of birth) and biological sex from Apple Health directly
  in Setup Step 2 or **Settings → Edit profile**, with automatic 6-hour refreshes
  on app launch/resume and an opt-out toggle.
- **Faster setup defaults & SpO₂/HRV upgrades (2.5.0):** Step 3 lists all
  supported Apple Health writes immediately with all 11 supported metrics
  selected by default when a WHOOP 5.0 or MG is paired; standard local WHOOP
  5.0/MG SpO₂ capture with automatic past-and-new Apple Health backfill;
  5-minute overnight and daytime HRV matching OpenStrap; and native iOS Sleep
  Editor tools.

| Tab | What you can do |
| --- | --- |
| **Today** | See live heart rate and a moving trace, strap steps and calorie estimates. **Last Night** groups sleep stages, overnight HRV, resting heart rate, breathing, oxygen and wrist temperature when available. |
| **History** | Tap the metric name to switch between sleep, heart rate, HRV, respiratory rate, blood oxygen, resting heart rate, steps and calories. Compare 7, 30 or 90 days and select a day to inspect its reading. |
| **Alarms** | Set and manage alarms on a supported strap. |
| **Settings** | Manage your band, profile, units, background sync, data and sharing permissions. **Feedback → Report an issue** opens [GitHub Issues](https://github.com/jakemoura/relaysync/issues) without sending health data. |

Tap a tab to switch immediately, or swipe left or right across a main screen.
Swipe right inside a detail page to go back. Charts and sliders keep their
own gestures. The native tab bar stays in place and uses Liquid Glass on
iOS 26 and later. The app icon now matches the coral mark beside RelaySync.

History keeps your selected metric, date and range between tabs. Saving a
profile change refreshes the affected calorie readings and chart without
requiring a new strap sync. Active energy is estimated from strap steps and
weight, not workouts. Resting energy is estimated from your body profile.
Missing data is different from a measured zero.

## Apple Health and Bevel

Sharing starts off. In **Settings → Apple Health**, select only the
measurements you want, confirm the choice and grant iOS permission.
RelaySync can share eligible heart rate, resting heart rate, breathing rate,
sleep stages, steps, HRV, temperature, blood oxygen and energy estimates.
You don't need an Apple Shortcut for this flow.

- **Profile import:** Separately, you can read height, weight, date of birth
  (to calculate age) and sex from Apple Health. A successful import with
  usable data enables automatic refresh on launch or return, at most every
  six hours. Turn it off to keep your current values without further reads.
  This does not read steps or workouts, or write your profile back to Health.
  The opt-in and refresh timer do not travel in backups.
- **Sleep:** Overnight readings can appear while sleep is still provisional.
  If you go back to sleep, a later sync can revise the night. Sleep is grouped
  by the local wake date. An interrupted transfer does not confirm wake-up.
  When you're up for the day, choose **End Sleep** on today's **Preliminary**
  card once the detected wake time arrives. Review the times and confirm
  to lock the night early. If the strap still has data to send or the
  readings changed, finish syncing and review the updated night first.
  In Sleep History, use the iOS date and time wheels to add a nap or change
  sleep times. You can still edit or reset a locked night.
- **HRV:** History distinguishes overnight RMSSD and SDNN. Today's **Latest
  SDNN** is a completed five-minute value from the local sync history, not a
  live measurement. Apple Health SDNN and Recovery HRV (RMSSD, iOS 27 or later)
  have independent switches. By default, sharing covers new readings only.
  Confirm **Sync past HRV readings** in **Settings → Apple Health** to include
  eligible five-minute readings still on this iPhone for the selected types.
  **Entire Sleep** averages valid five-minute RMSSD readings from the main
  sleep period, excluding naps and gaps.
- **Blood oxygen:** RelaySync records readings from your paired primary
  WHOOP 5.0 automatically during normal syncs, even in the background.
  A nightly estimate can appear under **Preliminary**. Sharing starts off.
  Confirming **Blood Oxygen** in setup or **Settings → Apple Health**
  shares eligible past and new nights. Each estimate is dated at the sleep
  midpoint, or one second before wake if the midpoint falls on the previous
  day. A midnight wake has no earlier point that day and is not sent.
  Turning sharing off keeps local history and existing Apple Health entries.
  No Apple Watch reading is substituted for a missing strap reading.
- **Temperature:** Wrist skin temperature is shared as Body Temperature.
  It is not a core temperature measurement.
- **Apple Watch:** Keep workouts on your watch. RelaySync does not read,
  record or edit workouts. It does not drop its own readings because another
  source overlaps. Choose the sources you prefer in Bevel.

Eligible updates are sent as data becomes available, subject to iOS background
limits. **Apple Health sync history** shows attempts, failures and confirmed
sends. A confirmation does not prove a sample is still in Health or that Bevel
has imported it. Turning off sharing does not delete previously sent samples.

## History safety and troubleshooting

RelaySync saves readings locally before acknowledging a history batch.
On iPhone it withholds clearance when the transfer shows a count shortfall,
duplicate console frames, a checksum failure or dropped frames. Out-of-order
counters alone do not prevent a complete batch from saving. These checks
cannot guarantee recovery of data that is no longer on the strap.

If data is missing, check the selected day and metric, then compare the local
reading with the sync history and your iOS permissions. Don't reset the strap
or delete the app to troubleshoot a gap. When reporting a problem, include
the app build, iOS version, strap model and steps to reproduce. **Never post
raw logs, backups, device identifiers or health records in a public issue.**

## Build from source

Use macOS, a stable Xcode with the iOS and watchOS SDKs, Flutter **3.41.6**
and CocoaPods. The iOS project uses the shared `Runner` scheme. For your own
device, copy `ios/Config/Signing.xcconfig.example` to `ios/Config/Signing.xcconfig`
and set your own team, app, widget and shared group identifiers. Enable the
corresponding capabilities, including HealthKit and App Groups. Never commit
the local signing file.

```sh
flutter pub get --enforce-lockfile
flutter gen-l10n
(cd ios && pod install --deployment)
open ios/Runner.xcworkspace
```

Use `lib/main.dart` for the app. Run the `Runner` test action in Xcode for
native integration. For focused Flutter checks:

```sh
flutter test test/relay_shell_test.dart test/relay_sleep_history_test.dart
flutter test test/gen5_wiring_test.dart
```

The simulator cannot establish real Bluetooth transfers or Apple Health
delivery. The upstream guides describe Edge and may include features that
are not exposed in RelaySync.

## Source and attribution

RelaySync 2.5.4 is a modified fork of [OpenStrap Edge at f1bfd8d](https://github.com/OpenStrap/edge/tree/f1bfd8dd88ab9babca7c787951ece4001fd91551),
updated January 2, 2027. The current code is licensed under the
[GNU AGPL v3](LICENSE). See [NOTICE](NOTICE), [asset and data credits](NOTICE.md)
and [trademarks](TRADEMARKS.md). Third-party assets retain their own licenses.
The app is free to use. RelaySync is independent of OpenStrap, WHOOP, Apple
and Bevel. It is not a medical device.

The [previous Swift source](https://github.com/jakemoura/relaysync/tree/5fe65210776358079daba47535d05d9d38e934c0)
retains its [original license](https://github.com/jakemoura/relaysync/blob/5fe65210776358079daba47535d05d9d38e934c0/LICENSE)
and [NOOP attribution](https://github.com/jakemoura/relaysync/blob/5fe65210776358079daba47535d05d9d38e934c0/ATTRIBUTION.md).
The license for this rewrite does not relicense earlier versions.
