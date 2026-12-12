import SwiftUI

/// Nocturnal obsidian hardware design system for RelaySync.
/// Inspired by precision bedside/wearable instrumentation: deep `#070709` obsidian canvas,
/// sculpted dark panels with delicate top specular rims, warm ivory `#F3F2EE` primary ink,
/// and restrained semantic signals (`#4ADE80` live, `#7BD5C4` HRV, `#68BEFF` sleep, `#F29B54` alarm, `#B197FC` nap).
enum DesignTokens {
    // MARK: - Surface & Canvas Colors
    static let canvas = Color(red: 7 / 255, green: 7 / 255, blue: 9 / 255)                 // #070709
    static let surfaceTop = Color(red: 21 / 255, green: 21 / 255, blue: 27 / 255)          // #15151B
    static let surfaceBottom = Color(red: 13 / 255, green: 13 / 255, blue: 18 / 255)       // #0D0D12
    static let surface = Color(red: 16 / 255, green: 16 / 255, blue: 22 / 255)             // #101016
    static let surfaceElevated = Color(red: 26 / 255, green: 26 / 255, blue: 34 / 255)     // #1A1A22
    static let surfaceWell = Color(red: 10 / 255, green: 10 / 255, blue: 14 / 255)         // #0A0A0E

    // MARK: - Hairlines & Specular Rim
    static let hairline = Color.white.opacity(0.08)
    static let hairlineStrong = Color.white.opacity(0.15)
    static let specularTop = Color.white.opacity(0.14)
    static let specularEdge = Color.white.opacity(0.05)

    // MARK: - Warm Parchment Typography Ink
    static let inkPrimary = Color(red: 243 / 255, green: 242 / 255, blue: 238 / 255)       // #F3F2EE
    static let inkSecondary = Color(red: 166 / 255, green: 164 / 255, blue: 174 / 255)     // #A6A4AE
    static let inkTertiary = Color(red: 131 / 255, green: 129 / 255, blue: 141 / 255)      // #83818D

    // MARK: - Restrained Nocturnal Semantic Signals
    static let signalLive = Color(red: 74 / 255, green: 222 / 255, blue: 128 / 255)        // #4ADE80 (Connected / RHR)
    static let signalLiveSoft = Color(red: 74 / 255, green: 222 / 255, blue: 128 / 255).opacity(0.14)
    static let signalTeal = Color(red: 123 / 255, green: 213 / 255, blue: 196 / 255)       // #7BD5C4 (HRV / Resp)
    static let signalTealSoft = Color(red: 123 / 255, green: 213 / 255, blue: 196 / 255).opacity(0.14)
    static let signalCool = Color(red: 104 / 255, green: 190 / 255, blue: 255 / 255)       // #68BEFF (Sleep)
    static let signalCoolSoft = Color(red: 104 / 255, green: 190 / 255, blue: 255 / 255).opacity(0.14)
    static let signalWarn = Color(red: 242 / 255, green: 155 / 255, blue: 84 / 255)        // #F29B54 (Warm / Alarm)
    static let signalWarnSoft = Color(red: 242 / 255, green: 155 / 255, blue: 84 / 255).opacity(0.15)
    static let signalMoon = Color(red: 177 / 255, green: 151 / 255, blue: 252 / 255)       // #B197FC (SpO2 / Nap)
    static let signalMoonSoft = Color(red: 177 / 255, green: 151 / 255, blue: 252 / 255).opacity(0.15)
    static let signalError = Color(red: 251 / 255, green: 113 / 255, blue: 133 / 255)      // #FB7185 (Error)
    static let signalErrorSoft = Color(red: 251 / 255, green: 113 / 255, blue: 133 / 255).opacity(0.14)

    // Backwards-compatible aliases
    static let signalLiveMuted = signalLiveSoft
    static let ambientEmerald = signalTeal.opacity(0.065)
    static let ambientSlate = signalCool.opacity(0.045)

    // MARK: - Typography
    static let dialHeroFont = Font.system(size: 60, weight: .light, design: .default).monospacedDigit()
    static let liveHRFont = Font.system(size: 52, weight: .light, design: .default).monospacedDigit()
    static let secondaryMetric = Font.system(size: 22, weight: .regular, design: .default).monospacedDigit()
    static let tileMetric = Font.system(size: 21, weight: .medium, design: .default).monospacedDigit()
    static let ledgerValue = Font.system(size: 16, weight: .medium, design: .default).monospacedDigit()
    static let sectionTitle = Font.system(size: 15, weight: .semibold, design: .default)
    static let bodyFont = Font.system(size: 15, weight: .regular, design: .default)
    static let bodyMedium = Font.system(size: 15, weight: .medium, design: .default)
    static let captionFont = Font.system(size: 12.5, weight: .regular, design: .default)
    static let microFont = Font.system(size: 11.5, weight: .medium, design: .default)
    static let monoLogFont = Font.system(size: 11.5, weight: .regular, design: .monospaced)

    // MARK: - Layout
    static let pagePadding: CGFloat = 16
    static let sectionGap: CGFloat = 14
    static let panelPadding: CGFloat = 18
    static let cornerRadius: CGFloat = 24
    static let controlCornerRadius: CGFloat = 14
}

/// Deep nocturnal obsidian canvas with an understated overhead specular horizon — no muddy wash.
struct AmbientGlassCanvas: View {
    var body: some View {
        ZStack {
            DesignTokens.canvas
            RadialGradient(
                colors: [Color.white.opacity(0.032), .clear],
                center: UnitPoint(x: 0.5, y: -0.05),
                startRadius: 10,
                endRadius: 360
            )
            RadialGradient(
                colors: [DesignTokens.ambientEmerald, .clear],
                center: UnitPoint(x: 0.85, y: 0.14),
                startRadius: 10,
                endRadius: 280
            )
            RadialGradient(
                colors: [DesignTokens.ambientSlate, .clear],
                center: UnitPoint(x: 0.12, y: 0.85),
                startRadius: 10,
                endRadius: 300
            )
        }
        .ignoresSafeArea()
    }
}

/// Sculpted obsidian hardware panel matching Orion Deck's elevated surface language:
/// vertical obsidian gradient, crisp hairline rim, subtle top specular highlight, and deep shadow.
struct ObsidianPanelModifier: ViewModifier {
    var cornerRadius: CGFloat = DesignTokens.cornerRadius
    var glowTint: Color? = nil

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background {
                ZStack {
                    LinearGradient(
                        colors: [DesignTokens.surfaceTop, DesignTokens.surfaceBottom],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    if let glowTint {
                        RadialGradient(
                            colors: [glowTint.opacity(0.11), .clear],
                            center: UnitPoint(x: 0.5, y: 0.25),
                            startRadius: 6,
                            endRadius: 210
                        )
                    }
                }
                .clipShape(shape)
            }
            .overlay(
                shape.strokeBorder(
                    LinearGradient(
                        colors: [DesignTokens.specularTop, DesignTokens.specularEdge, DesignTokens.hairline],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
            )
            .shadow(color: Color.black.opacity(0.45), radius: 18, x: 0, y: 10)
    }
}

/// Subtle obsidian pill control for secondary actions and badges.
struct ObsidianControlModifier: ViewModifier {
    var tint: Color? = nil
    var borderTint: Color? = nil

    func body(content: Content) -> some View {
        let shape = Capsule()
        content
            .background(tint ?? DesignTokens.surfaceElevated, in: shape)
            .overlay(
                shape.strokeBorder(
                    borderTint ?? DesignTokens.hairlineStrong,
                    lineWidth: 1
                )
            )
    }
}

/// High-contrast warm ivory primary action capsule (`#F3F2EE` fill, `#0A0A0D` obsidian ink).
struct IvoryActionButtonStyle: ButtonStyle {
    var isDisabled: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(DesignTokens.bodyMedium)
            .foregroundStyle(isDisabled ? DesignTokens.inkTertiary : DesignTokens.canvas)
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .background(
                Capsule().fill(isDisabled ? DesignTokens.surfaceElevated : DesignTokens.inkPrimary)
            )
            .overlay(
                Capsule().strokeBorder(
                    isDisabled ? DesignTokens.hairline : Color.white.opacity(0.3),
                    lineWidth: 1
                )
            )
            .scaleEffect(configuration.isPressed && !isDisabled ? 0.96 : 1.0)
            .opacity(configuration.isPressed && !isDisabled ? 0.9 : 1.0)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

extension View {
    func instrumentPanel(glowTint: Color? = nil) -> some View {
        modifier(ObsidianPanelModifier(cornerRadius: DesignTokens.cornerRadius, glowTint: glowTint))
    }

    func liquidGlassControl(tint: Color? = nil, borderTint: Color? = nil) -> some View {
        modifier(ObsidianControlModifier(tint: tint, borderTint: borderTint))
    }
}
