# RelaySync — Design System (`DESIGN.md`)

## Visual World
**Nocturnal obsidian biometric instrument** (Operate mode), aligned with Orion Deck's calm bedside/wearable aesthetic: deep `#070709` obsidian canvas, sculpted dark obsidian panels (`#15151B → #0D0D12`) with crisp top specular hairlines, warm parchment ivory ink (`#F3F2EE`), a live pulsing heartbeat hero paired with a smooth 1 Hz cardiac rhythm waveform (never a rotary dial), and restrained nocturnal semantic signals.

## Color Tokens
| Token | Hex / Value | Role |
|---|---|---|
| `canvas` | `#070709` | Deep OLED obsidian canvas |
| `surfaceTop` / `surfaceBottom` | `#15151B → #0D0D12` | Sculpted instrument panel gradient |
| `surfaceElevated` | `#1A1A22` | Secondary pills and subtle controls |
| `surfaceWell` | `#0A0A0E` | Recessed inputs and dial groove |
| `hairline` | `rgba(255, 255, 255, 0.08)` | 1px structural dividers and panel rims |
| `specularTop` | `rgba(255, 255, 255, 0.14)` | Delicate overhead rim highlight |
| `inkPrimary` | `#F3F2EE` | Primary readings, headings, ivory primary CTA fill |
| `inkSecondary` | `#A6A4AE` | Secondary labels, timestamps, metadata |
| `inkTertiary` | `#83818D` | Captions, units, inactive states |
| `signalLive` | `#4ADE80` | Active connection, RTC armed, Resting HR |
| `signalTeal` | `#7BD5C4` | HRV (RMSSD), Respiratory Rate, active tint |
| `signalCool` | `#68BEFF` | Sleep, Window HRV (SDNN), 45m timer |
| `signalWarn` | `#F29B54` | Smart Haptic Alarm, Skin Temp, low battery |
| `signalMoon` | `#B197FC` | Blood Oxygen (SpO₂), 20m Nap preset |
| `signalError` | `#FB7185` | Sync errors and destructive actions |

## Typography
- **Primary face:** System Sans (`SF Pro`) with `.monospacedDigit()` on every live readout, metric, countdown, and timestamp.
- **Hero dial numeral:** `60pt` Light (`-1.8pt` tracking), tabular digits.
- **Secondary HRV / Overnight metrics:** `21–22pt` Regular/Medium, tabular digits.
- **Diagnostic log & firmware:** System Monospace (`SF Mono`, `11.5pt`).

## Structural Rules
- Version number lives exclusively in **Settings → About** — never in the main navigation bar.
- No muddy full-screen glass wash or nested cards; every section is a single sculpted obsidian panel separated by `14pt` vertical rhythm and `1px` hairline dividers.
- High-contrast warm ivory pill (`#F3F2EE` fill / `#070709` ink) reserved for primary actions (`Sync Now`, `Allow`, `Test Buzz`, `Add Alarm`).
- Native iOS navigation (`NavigationStack`, `NavigationLink`, `.toolbarBackground(.automatic)`), native pickers/toggles, and inline expandable composers instead of gratuitous modals.
