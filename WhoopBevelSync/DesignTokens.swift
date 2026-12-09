import SwiftUI

/// Single source of truth for WhoopBevelSync's "Precision Dark Instrument — Liquid Glass" design system.
/// Uses native iOS 26 Liquid Glass (`.glassEffect`) when available, with a specular `.ultraThinMaterial`
/// refractive fallback on iOS 17–18.
enum DesignTokens {

    // MARK: - Surfaces & Ambient Depth
    static let canvas          = Color(red: 0.020, green: 0.027, blue: 0.039) // #05070A
    static let ambientEmerald  = Color(red: 0.063, green: 0.725, blue: 0.506).opacity(0.32)
    static let ambientSlate    = Color(red: 0.145, green: 0.340, blue: 0.560).opacity(0.30)
    static let surface         = Color(red: 0.063, green: 0.086, blue: 0.118).opacity(0.58)
    static let surfaceElevated = Color(red: 0.110, green: 0.149, blue: 0.200).opacity(0.72)

    // MARK: - Specular Rim & Hairlines
    static let hairline        = Color(red: 0.910, green: 0.941, blue: 0.973).opacity(0.12)
    static let hairlineStrong  = Color(red: 0.910, green: 0.941, blue: 0.973).opacity(0.26)
    static let specularTop     = Color.white.opacity(0.42)
    static let specularEdge    = Color.white.opacity(0.10)

    // MARK: - Ink
    static let inkPrimary      = Color(red: 0.953, green: 0.969, blue: 0.984) // #F3F7FB
    static let inkSecondary    = Color(red: 0.706, green: 0.761, blue: 0.816) // #B4C2D0
    static let inkTertiary     = Color(red: 0.553, green: 0.620, blue: 0.690) // #8D9EB0

    // MARK: - Semantic Signals
    static let signalLive      = Color(red: 0.204, green: 0.827, blue: 0.600) // #34D399
    static let signalLiveMuted = Color(red: 0.063, green: 0.725, blue: 0.506).opacity(0.18)
    static let signalWarn      = Color(red: 0.961, green: 0.620, blue: 0.043) // #F59E0B
    static let signalWarnMuted = Color(red: 0.961, green: 0.620, blue: 0.043).opacity(0.14)
    static let signalError     = Color(red: 0.937, green: 0.267, blue: 0.267) // #EF4444
    static let signalErrorMuted = Color(red: 0.937, green: 0.267, blue: 0.267).opacity(0.14)

    // MARK: - Layout & Radius
    static let cornerRadius: CGFloat = 20
    static let controlRadius: CGFloat = 12
    static let pagePadding: CGFloat = 16
    static let sectionGap: CGFloat = 16

    // MARK: - Typography
    static let liveHRFont      = Font.system(size: 54, weight: .semibold, design: .default).monospacedDigit()
    static let secondaryMetric = Font.system(size: 24, weight: .semibold, design: .default).monospacedDigit()
    static let ledgerValue     = Font.system(size: 17, weight: .semibold, design: .default).monospacedDigit()
    static let bodyFont        = Font.system(size: 15, weight: .regular, design: .default)
    static let bodyMedium      = Font.system(size: 15, weight: .medium, design: .default)
    static let captionFont     = Font.system(size: 13, weight: .regular, design: .default)
    static let monoLogFont     = Font.system(size: 12, weight: .regular, design: .monospaced)
}

/// Subtle OLED ambient depth field behind Liquid Glass panels so glass surfaces have real light to refract.
struct AmbientGlassCanvas: View {
    var body: some View {
        ZStack {
            DesignTokens.canvas
            RadialGradient(
                colors: [DesignTokens.ambientEmerald, .clear],
                center: .topTrailing,
                startRadius: 10,
                endRadius: 340
            )
            RadialGradient(
                colors: [DesignTokens.ambientSlate, .clear],
                center: .bottomLeading,
                startRadius: 10,
                endRadius: 380
            )
        }
        .ignoresSafeArea()
    }
}

private struct LiquidGlassPanelModifier: ViewModifier {
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            content
                .glassEffect(.regular, in: shape)
        } else {
            fallbackGlass(content: content, shape: shape)
        }
        #else
        fallbackGlass(content: content, shape: shape)
        #endif
    }

    @ViewBuilder
    private func fallbackGlass(content: Content, shape: RoundedRectangle) -> some View {
        content
            .background(DesignTokens.surface, in: shape)
            .background(.ultraThinMaterial, in: shape)
            .overlay(
                shape.strokeBorder(
                    LinearGradient(
                        colors: [DesignTokens.specularTop, DesignTokens.specularEdge, DesignTokens.hairline],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
            )
    }
}

private struct LiquidGlassControlModifier: ViewModifier {
    let tint: Color?

    func body(content: Content) -> some View {
        let shape = Capsule(style: .continuous)
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            if let tint {
                content.glassEffect(.regular.tint(tint).interactive(), in: shape)
            } else {
                content.glassEffect(.regular.interactive(), in: shape)
            }
        } else {
            fallbackControl(content: content, shape: shape)
        }
        #else
        fallbackControl(content: content, shape: shape)
        #endif
    }

    @ViewBuilder
    private func fallbackControl(content: Content, shape: Capsule) -> some View {
        content
            .background(tint ?? DesignTokens.surfaceElevated, in: shape)
            .overlay(
                shape.strokeBorder(
                    LinearGradient(
                        colors: [DesignTokens.specularTop, DesignTokens.hairline],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
            )
    }
}

extension View {
    /// Applies a native iOS 26 Liquid Glass panel (with specular `.ultraThinMaterial` fallback on iOS 17–18).
    func instrumentPanel() -> some View {
        modifier(LiquidGlassPanelModifier(cornerRadius: DesignTokens.cornerRadius))
    }

    /// Applies an interactive Liquid Glass capsule to primary/secondary controls.
    func liquidGlassControl(tint: Color? = nil) -> some View {
        modifier(LiquidGlassControlModifier(tint: tint))
    }
}
