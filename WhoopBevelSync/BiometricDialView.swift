import SwiftUI

/// Sculptural 240° live Heart Rate dial modeled after precision bedside/wearable hardware:
/// 45 radial tick marks, recessed obsidian groove, multi-stop thermal/cardiac gradient sweep,
/// warm-ivory indicator pip, and a light-weight `60pt` tabular readout at center.
struct BiometricDialView: View {
    let bpm: Int?
    let isLive: Bool
    let statusCaption: String

    private let minBpm: Double = 45
    private let maxBpm: Double = 155
    /// 240° sweep centered vertically: starts at 150° (bottom-left) and sweeps clockwise to 390° (bottom-right).
    private let startDeg: Double = 150
    private let sweepDeg: Double = 240

    private var normalizedProgress: Double {
        guard let bpm else { return 0 }
        let clamped = min(max(Double(bpm), minBpm), maxBpm)
        return (clamped - minBpm) / (maxBpm - minBpm)
    }

    private var activeAccent: Color {
        guard let bpm, isLive else { return DesignTokens.inkTertiary }
        switch bpm {
        case ..<68: return DesignTokens.signalCool
        case 68..<88: return DesignTokens.signalTeal
        case 88..<115: return DesignTokens.signalLive
        default: return DesignTokens.signalWarn
        }
    }

    var body: some View {
        ZStack {
            // Subtle ambient radial halo behind the dial
            Circle()
                .fill(
                    RadialGradient(
                        colors: [activeAccent.opacity(isLive ? 0.14 : 0.04), .clear],
                        center: .center,
                        startRadius: 12,
                        endRadius: 118
                    )
                )
                .frame(width: 236, height: 236)

            Canvas { ctx, size in
                let center = CGPoint(x: size.width / 2, y: size.height / 2 + 12)
                let radius: CGFloat = 94
                let endDeg = startDeg + sweepDeg
                let activeDeg = startDeg + normalizedProgress * sweepDeg

                // 1. Recessed obsidian outer groove
                var groove = Path()
                groove.addArc(
                    center: center,
                    radius: radius,
                    startAngle: .degrees(startDeg),
                    endAngle: .degrees(endDeg),
                    clockwise: false
                )
                ctx.stroke(
                    groove,
                    with: .color(Color.black.opacity(0.72)),
                    style: StrokeStyle(lineWidth: 13, lineCap: .round)
                )
                ctx.stroke(
                    groove,
                    with: .color(Color.white.opacity(0.085)),
                    style: StrokeStyle(lineWidth: 7.5, lineCap: .round)
                )

                // 2. Active gradient sweep + soft luminous halo
                if bpm != nil && normalizedProgress > 0.01 {
                    var activeArc = Path()
                    activeArc.addArc(
                        center: center,
                        radius: radius,
                        startAngle: .degrees(startDeg),
                        endAngle: .degrees(activeDeg),
                        clockwise: false
                    )
                    let arcGradient = GraphicsContext.Shading.linearGradient(
                        Gradient(colors: [
                            DesignTokens.signalCool,
                            DesignTokens.signalTeal,
                            DesignTokens.signalLive,
                            DesignTokens.signalWarn
                        ]),
                        startPoint: CGPoint(x: center.x - radius, y: center.y + radius * 0.5),
                        endPoint: CGPoint(x: center.x + radius, y: center.y - radius * 0.4)
                    )
                    var haloCtx = ctx
                    haloCtx.opacity = isLive ? 0.24 : 0.09
                    haloCtx.stroke(
                        activeArc,
                        with: arcGradient,
                        style: StrokeStyle(lineWidth: 15, lineCap: .round)
                    )
                    var coreCtx = ctx
                    coreCtx.opacity = isLive ? 0.98 : 0.55
                    coreCtx.stroke(
                        activeArc,
                        with: arcGradient,
                        style: StrokeStyle(lineWidth: 7.5, lineCap: .round)
                    )
                }

                // 3. 45 delicate radial tick marks inside the ring
                let totalTicks = 44
                for i in 0...totalTicks {
                    let t = Double(i) / Double(totalTicks)
                    let deg = startDeg + t * sweepDeg
                    let rad = deg * .pi / 180.0
                    let isMajor = (i % 4 == 0)
                    let innerR: CGFloat = isMajor ? radius - 19 : radius - 15
                    let outerR: CGFloat = radius - 10.5
                    let p1 = CGPoint(
                        x: center.x + cos(rad) * innerR,
                        y: center.y + sin(rad) * innerR
                    )
                    let p2 = CGPoint(
                        x: center.x + cos(rad) * outerR,
                        y: center.y + sin(rad) * outerR
                    )
                    var tick = Path()
                    tick.move(to: p1)
                    tick.addLine(to: p2)

                    let isActiveTick = bpm != nil && deg <= activeDeg + 0.5
                    let tickColor: Color = isActiveTick
                        ? activeAccent.opacity(isLive ? (isMajor ? 0.90 : 0.55) : 0.40)
                        : Color.white.opacity(isMajor ? 0.24 : 0.11)
                    ctx.stroke(
                        tick,
                        with: .color(tickColor),
                        style: StrokeStyle(lineWidth: isMajor ? 1.5 : 1.0, lineCap: .round)
                    )
                }

                // 4. Sculpted warm-ivory indicator pip on the live arc tip
                if bpm != nil {
                    let tipRad = activeDeg * .pi / 180.0
                    let knobCenter = CGPoint(
                        x: center.x + cos(tipRad) * radius,
                        y: center.y + sin(tipRad) * radius
                    )
                    let outerDot = CGRect(x: knobCenter.x - 9.5, y: knobCenter.y - 9.5, width: 19, height: 19)
                    let ringDot = CGRect(x: knobCenter.x - 7.5, y: knobCenter.y - 7.5, width: 15, height: 15)
                    let coreDot = CGRect(x: knobCenter.x - 3.2, y: knobCenter.y - 3.2, width: 6.4, height: 6.4)
                    ctx.fill(Path(ellipseIn: outerDot), with: .color(Color.black.opacity(0.85)))
                    ctx.fill(Path(ellipseIn: ringDot), with: .color(DesignTokens.inkPrimary))
                    ctx.fill(Path(ellipseIn: coreDot), with: .color(activeAccent))
                }
            }
            .frame(width: 244, height: 212)

            // Center numerical readout
            VStack(spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(bpm.map { "\($0)" } ?? "—")
                        .font(DesignTokens.dialHeroFont)
                        .tracking(-1.8)
                        .foregroundStyle(DesignTokens.inkPrimary)
                        .contentTransition(.numericText())
                        .animation(.easeOut(duration: 0.2), value: bpm)
                }

                Text("bpm")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(DesignTokens.inkSecondary)

                HStack(spacing: 5) {
                    Circle()
                        .fill(isLive ? activeAccent : DesignTokens.inkTertiary)
                        .frame(width: 5.5, height: 5.5)
                    Text(statusCaption)
                        .font(DesignTokens.microFont)
                        .foregroundStyle(DesignTokens.inkTertiary)
                }
                .padding(.top, 6)
            }
            .offset(y: 12)
        }
        .frame(height: 204)
    }
}

/// Smooth live Heart Rate spline ribbon rendered from real `SyncCoordinator.liveHRHistory` beats.
struct LiveRhythmRibbon: View {
    let samples: [Int]

    private var statsLabel: String {
        guard let lo = samples.min(), let hi = samples.max(), samples.count >= 2 else {
            return "Waiting for stream"
        }
        return "\(lo)–\(hi) bpm"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Recent rhythm")
                    .font(DesignTokens.microFont)
                    .foregroundStyle(DesignTokens.inkTertiary)
                Spacer()
                Text(statsLabel)
                    .font(DesignTokens.microFont.monospacedDigit())
                    .foregroundStyle(DesignTokens.inkSecondary)
            }

            Canvas { ctx, size in
                let padY: CGFloat = 6
                let h = size.height
                let w = size.width

                guard samples.count >= 2 else {
                    var flat = Path()
                    flat.move(to: CGPoint(x: 0, y: h * 0.55))
                    flat.addLine(to: CGPoint(x: w, y: h * 0.55))
                    ctx.stroke(
                        flat,
                        with: .color(DesignTokens.hairlineStrong),
                        style: StrokeStyle(lineWidth: 1.2, dash: [3, 4])
                    )
                    return
                }

                let vals = samples.map { Double($0) }
                let minV = vals.min() ?? 50
                let maxV = vals.max() ?? 90
                let span = max(10.0, maxV - minV)
                let lo = minV - span * 0.18
                let hi = maxV + span * 0.18

                let points: [CGPoint] = vals.enumerated().map { idx, v in
                    let x = (CGFloat(idx) / CGFloat(max(1, vals.count - 1))) * (w - 6) + 2
                    let norm = (v - lo) / (hi - lo)
                    let y = padY + CGFloat(1.0 - norm) * (h - padY * 2)
                    return CGPoint(x: x, y: y)
                }

                // Smooth quadratic/Catmull-Rom curve
                var linePath = Path()
                linePath.move(to: points[0])
                for i in 1..<points.count {
                    let prev = points[i - 1]
                    let curr = points[i]
                    let mid = CGPoint(x: (prev.x + curr.x) / 2, y: (prev.y + curr.y) / 2)
                    if i == 1 {
                        linePath.addLine(to: mid)
                    } else {
                        linePath.addQuadCurve(to: mid, control: prev)
                    }
                    if i == points.count - 1 {
                        linePath.addQuadCurve(to: curr, control: prev)
                    }
                }

                var areaPath = linePath
                if let last = points.last, let first = points.first {
                    areaPath.addLine(to: CGPoint(x: last.x, y: h))
                    areaPath.addLine(to: CGPoint(x: first.x, y: h))
                    areaPath.closeSubpath()
                }

                let areaFill = GraphicsContext.Shading.linearGradient(
                    Gradient(colors: [
                        DesignTokens.signalTeal.opacity(0.22),
                        DesignTokens.signalCool.opacity(0.05),
                        Color.clear
                    ]),
                    startPoint: CGPoint(x: 0, y: 0),
                    endPoint: CGPoint(x: 0, y: h)
                )
                ctx.fill(areaPath, with: areaFill)

                let strokeGrad = GraphicsContext.Shading.linearGradient(
                    Gradient(colors: [
                        DesignTokens.signalCool,
                        DesignTokens.signalTeal,
                        DesignTokens.signalLive
                    ]),
                    startPoint: CGPoint(x: 0, y: h),
                    endPoint: CGPoint(x: w, y: 0)
                )
                ctx.stroke(
                    linePath,
                    with: strokeGrad,
                    style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round)
                )

                // Live tip dot
                if let tip = points.last {
                    ctx.fill(
                        Path(ellipseIn: CGRect(x: tip.x - 5.5, y: tip.y - 5.5, width: 11, height: 11)),
                        with: .color(DesignTokens.signalTeal.opacity(0.26))
                    )
                    ctx.fill(
                        Path(ellipseIn: CGRect(x: tip.x - 3, y: tip.y - 3, width: 6, height: 6)),
                        with: .color(DesignTokens.inkPrimary)
                    )
                }
            }
            .frame(height: 44)
        }
    }
}
