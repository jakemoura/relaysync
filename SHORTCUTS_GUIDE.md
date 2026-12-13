# RelaySync Apple Shortcuts Sync Guide

RelaySync uses Apple Shortcuts when your installation cannot access HealthKit directly. The same unsigned IPA is used for sideloading with free and paid Apple IDs; the signer must remove any permissions the signing profile does not support. TestFlight users normally sync directly to Apple Health instead.

Everything on the strap side — background Bluetooth Low Energy, WHOOP 4.0 & 5.0 / MG auto-detection, local SQLite storage, `SleepStagerV2`, clean RMSSD/SDNN HRV, and Smart Haptic Alarms — runs natively on your iPhone. Apple's built-in **Shortcuts** app then writes the exported metrics into Apple Health automatically.

---

## 1. Sideload RelaySync with a Free Apple ID

1. Download **`RelaySync-v*-unsigned.ipa`** from [GitHub Releases](../../releases).
2. Use a tool such as **AltStore**, **SideStore**, or **Sideloadly** to sign with your personal Apple ID. If the signer cannot provision the included widget, choose its option to remove the widget extension if available. The app does not need the widget for Shortcuts sync.
3. On first launch, trust your Apple ID in **Settings → General → VPN & Device Management**.
4. Complete RelaySync's 4-step Onboarding to pair your WHOOP 4.0 or 5.0 / MG strap.

---

## 2. Install the Pre-Built `RelaySyncImport` Shortcut (1 Tap!)

You **don't** have to build the Shortcut actions by hand:

1. Open RelaySync **Settings → Apple Health Sync → 3-Step Shortcut Setup** and tap **`Install RelaySyncImport`** *(or import the signed `.shortcut` attached to [GitHub Releases](../../releases))*.
2. **Tapping `Run Sync` inside RelaySync works immediately with zero folder setup** — RelaySync passes your exported JSON directly to `RelaySyncImport` and clears the pending batch once Apple Shortcuts confirms completion.
3. *(Optional — for hands-free `"When Bevel is Opened"` background sync):* In Apple Shortcuts, tap **`•••`** on **`RelaySyncImport`**, scroll to **`Get file from Shortcuts`** inside **`Otherwise`**, tap **`Shortcuts`**, and select **`On My iPhone → RelaySync`** *(RelaySync pre-creates `relaysync_sync.json` automatically on first launch)*.
4. Tap **Run Sync** once and choose **Allow** for all 8 Apple Health metrics (`Heart Rate`, `Heart Rate Variability`, `Resting Heart Rate`, `Blood Oxygen`, `Respiratory Rate`, `Steps`, `Body Temperature`, `Sleep`).
   - *Tip:* Enable **Settings → Shortcuts → Advanced → Allow Sharing Large Amounts of Data** for smooth initial imports.

*(Optional: to build or customize the Shortcut manually instead, use the action map below.)*

### Troubleshooting Folder Errors After Sideload Reinstalls

- **Using `Run Sync` inside RelaySync:** No folder is used — `Run Sync` hands the JSON straight to `RelaySyncImport` in memory.
- **Using `"When Bevel is Opened"` background automation:** Reinstalling via SideStore/AltStore can refresh the app sandbox folder ID. Either:
  1. Open **`RelaySyncImport`** in Apple Shortcuts and re-select **`On My iPhone → RelaySync`** inside the **`Get File`** step (inside **`Otherwise`**), **or**
  2. Replace **`Get File`** inside **`Otherwise`** with RelaySync's native **`Export Latest RelaySync Data`** action (no folder needed).

<details>
<summary>Manual Shortcut Action Reference (Optional)</summary>

RelaySync registers a native Shortcuts action (**`Export Latest RelaySync Data`**) that reads your local SQLite store and returns newly exported samples directly to the next action. This setup doesn't need a folder selected in Shortcuts. Use it on its own, without tapping **Export Now** or **Run Shortcut** first: exporting twice can leave the second export empty.

1. Open Apple **Shortcuts** → tap **`+`** → name the shortcut **`RelaySyncImport`** to match RelaySync's **Run Shortcut** button. If the broken copy has that name, rename it first.
2. **Action 1:** Search **RelaySync** → add **`Export Latest RelaySync Data`**.
3. **Action 2:** Add **`Get Dictionary from Input`** *(takes Action 1's output)*.
4. Add a loop for each metric you want in Apple Health & Bevel (start with **`hrv`**, **`heart_rate`**, **`resting_hr`**, **`spo2`**, **`respiratory_rate`**, **`steps`**, **`body_temp_f`**, **`sleep`**):
   - **`Get Dictionary Value`** → Key: `hrv` in `Dictionary`
   - **`Repeat with Each`** item in `Dictionary Value`
     - **`Get Dictionary Value`** → Key: `value` in `Repeat Item`
     - **`Log Health Sample`**
       - **Type:** `Heart Rate Variability`
       - **Value:** Select the **Dictionary Value** output from the action inside the loop *(Unit: `ms`)*
       - **Date:** `Repeat Item` → tap variable → **Get Value for Key** → `date`
   - **End Repeat**
5. Repeat Step 4 for the other keys:

| JSON Key | Apple Health Type | Item Keys | Unit |
|---|---|---|---|
| `hrv` | Heart Rate Variability | `value`, `date` | `ms` |
| `heart_rate` | Heart Rate | `value`, `date` | `count/min` |
| `resting_hr` | Resting Heart Rate | `value`, `date` | `count/min` |
| `spo2` | Blood Oxygen | `value`, `date` | `%` |
| `respiratory_rate` | Respiratory Rate | `value`, `date` | `count/min` |
| `steps` | Steps *(WHOOP 5.0 / MG only)* | `value`, `date` | `count` |
| `body_temp_f` | Body Temperature *(if Skin Temp ON)* | `value`, `date` | `°F` |
| `sleep` | Sleep | `stage`, `start`, `end` | Category |

6. Tap **Play** once manually and choose **Always Allow** for Apple Health access.
   - *Tip:* Enable **Settings → Shortcuts → Advanced → Allow Sharing Large Amounts of Data** for smooth 7-day initial imports.

</details>

---

## 3. Set Up Automatic Sync "When Bevel is Opened" (Recommended!)

Make syncing completely hands-free so Bevel always has fresh RelaySync data the second you open it:

1. Open Apple **Shortcuts** → tap the **Automation** tab → tap **`+`**.
2. Choose **App** → tap **Choose** → select **Bevel**.
3. Select **Is Opened** and **Run Immediately** *(turn **Notify When Run** OFF)*.
4. Tap **Next** → choose **`RelaySyncImport`** → tap **Done**.

### Bonus Automations (Optional)
- **Sleep → Waking Up** (*Run Immediately = ON*) — logs overnight Sleep, HRV, Resting HR, SpO₂, and Temp as soon as you wake up.
- **App → RelaySync → Is Closed** (*Run Immediately = ON*) — flushes fresh data whenever you leave RelaySync.

> **Why not a 3 AM Time-of-Day trigger?** iOS encrypts and locks Apple Health writes while your iPhone screen is passcode-locked. Triggers that fire while unlocked (**When Bevel is Opened**, **Waking Up**, **RelaySync Closed**) always succeed cleanly.

---

## 4. Recommended Bevel Settings

- **HRV:** `Bevel → Data Sources → Heart Rate Variability → Apple Health → HRV Method → RMSSD`
- **Sleep:** `Bevel → Data Sources → Sleep` → place **Shortcuts** above Apple Watch (if you don't wear Watch to bed)
- **Skin Temp:** `Bevel → Settings → Calculation → Temperature Method → Body` *(with **Export overnight skin temperature** ON in RelaySync Settings)*
