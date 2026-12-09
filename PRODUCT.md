# WhoopBevelSync — Product Context

- **Product:** Lightweight native iOS 17+ utility that pairs directly with a WHOOP 5.0 / MG strap over CoreBluetooth and live-syncs biometrics into Apple Health for Bevel.
- **Platform:** iOS (SwiftUI, CoreBluetooth, HealthKit, BackgroundTasks).
- **Mode:** Operate — precision biometric instrument. The user glances at it to confirm the strap is connected, live HR/HRV is streaming to Apple Health, and overnight Bevel inputs (sleep stages, RHR, RMSSD/SDNN, SpO₂, respiratory rate) have synced.
- **Core Job:** Pair WHOOP 5.0 → grant HealthKit → keep live sync running in the background at 1/5/15 min cadence without waiting for a once-a-day export.
- **Visual Direction:** Precision dark instrument — near-black OLED (`#07090B`), crisp 1px hairlines, single electric-emerald (`#10B981`) live signal, tabular numerals, zero decorative cards or rainbow icons.
