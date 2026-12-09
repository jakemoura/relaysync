# WhoopBevelSync — Design System (`DESIGN.md`)

## Visual World
**Precision dark instrument** (Operate mode). Designed to sit natively beside Bevel and WHOOP hardware on an OLED iPhone: true near-black canvas, hairline-ruled tabular data, one restrained semantic accent for live signal, zero decorative chrome.

## Color Tokens
| Token | Hex / Value | Role |
|---|---|---|
| `canvas` | `#07090B` | Primary OLED background |
| `surface` | `#0E1217` | Primary instrument panel / grouped row background |
| `surfaceElevated` | `#151B23` | Active/pressed controls, segmented selection |
| `hairline` | `rgba(232, 240, 248, 0.08)` | 1px structural dividers and panel borders |
| `hairlineStrong` | `rgba(232, 240, 248, 0.16)` | Focused or emphasized dividers |
| `inkPrimary` | `#F2F6FA` | Primary readings, headings, labels (>15:1 on canvas) |
| `inkSecondary` | `#8E9BAA` | Secondary labels, timestamps, metadata (~6.7:1 on canvas) |
| `inkTertiary` | `#788799` | Units, subtle captions (>=5.1:1 WCAG AA on surface) |
| `signalLive` | `#10B981` | Single live accent: active connection, primary Sync action, live pulse |
| `signalLiveMuted` | `rgba(16, 185, 129, 0.12)` | Subtle tint behind live badges/controls |
| `signalWarn` | `#F59E0B` | Pairing hint or HealthKit authorization required |
| `signalError` | `#EF4444` | Genuine sync errors and destructive Disconnect action |

## Typography
- **Primary face:** System Sans (`SF Pro`) with `.monospacedDigit()` on every numeric reading, timestamp, and percentage so live 1 Hz updates never jitter horizontally.
- **Monospace face:** System Monospace (`SF Mono`) strictly for firmware versions and the diagnostic sync log — never as decorative styling.
- **Hierarchy:**
  - Live HR readout: `52pt` Semibold, tabular digits, tight tracking (`-0.03em`)
  - Secondary live HRV readout: `24pt` Semibold, tabular digits
  - Ledger row values: `17pt` Semibold, tabular digits
  - Row labels & body: `15pt` Regular
  - Captions & units: `13pt` Regular, sentence case (no tracked all-caps eyebrows)

## Structural Rules
- No 2x3 equal-size card grids or rainbow SF Symbol icons.
- No decorative status dots; connection state is communicated through crisp typography, hairline framing, and the single emerald signal.
- No nested cards; panels sit directly on `canvas` separated by `16pt` vertical rhythm and `1px` `hairline` rules.
- No modal sheets for routine settings or setup; use native push navigation (`NavigationLink`) and inline actionable banners for missing permissions or pairing recovery.
