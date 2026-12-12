import SwiftUI

/// Calm, beat-paced cardiac pulse icon (replaces the thermostat dial with an authentic heart-rate motif).
/// Automatically disables pulse animation when Reduce Motion is enabled.
struct HeartbeatPulseIcon: View {
    let isLive: Bool
    let accent: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    var body: some View {
        ZStack {
            if isLive && !reduceMotion {
                Circle()
                    .stroke(accent.opacity(pulsing ? 0.0 : 0.65), lineWidth: 1.5)
                    .frame(width: 16, height: 16)
                    .scaleEffect(pulsing ? 1.75 : 0.72)
                    .animation(
                        .easeOut(duration: 0.95).repeatForever(autoreverses: false),
                        value: pulsing
                    )
            }
            Image(systemName: "heart.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isLive ? accent : DesignTokens.inkTertiary)
                .scaleEffect(isLive && !reduceMotion && pulsing ? 1.16 : 1.0)
                .animation(
                    .easeInOut(duration: 0.48).repeatForever(autoreverses: true),
                    value: pulsing
                )
        }
        .frame(width: 18, height: 18)
        .onAppear {
            if isLive { pulsing = true }
        }
        .onChange(of: isLive) { _, active in
            pulsing = active
        }
    }
}

/// Tall live Heartbeat Rhythm Waveform rendered from real `SyncCoordinator.liveHRHistory` beats.
/// Features subtle dashed reference rules, multi-stop cardiac gradient stroke, soft vertical area fill,
/// and a glowing warm-ivory leading dot at the live edge.
struct LiveRhythmWaveform: View {
    let samples: [Int]
    let isLive: Bool

    private var statsLabel: String {
        guard let lo = samples.min(), let hi = samples.max(), samples.count >= 2 else {
            return "Waiting for stream"
        }
        return "\(lo)–\(hi) bpm"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(isLive ? "Live rhythm · 1 Hz" : "Recent rhythm")
                    .font(DesignTokens.microFont)
                    .foregroundStyle(DesignTokens.inkTertiary)
                Spacer()
                Text(statsLabel)
                    .font(DesignTokens.microFont.monospacedDigit())
                    .foregroundStyle(DesignTokens.inkSecondary)
            }

            Canvas { ctx, size in
                let padY: CGFloat = 10
                let h = size.height
                let w = size.width

                // 3 subtle horizontal dashed reference lines
                for frac in [0.22, 0.52, 0.82] {
                    let y = h * frac
                    var ref = Path()
                    ref.move(to: CGPoint(x: 0, y: y))
                    ref.addLine(to: CGPoint(x: w, y: y))
                    ctx.stroke(
                        ref,
                        with: .color(Color.white.opacity(0.055)),
                        style: StrokeStyle(lineWidth: 1, dash: [3, 4])
                    )
                }

                guard samples.count >= 2 else {
                    var flat = Path()
                    flat.move(to: CGPoint(x: 0, y: h * 0.52))
                    flat.addLine(to: CGPoint(x: w, y: h * 0.52))
                    ctx.stroke(
                        flat,
                        with: .color(DesignTokens.hairlineStrong),
                        style: StrokeStyle(lineWidth: 1.4, dash: [4, 4])
                    )
                    return
                }

                let vals = samples.map { Double($0) }
                let minV = vals.min() ?? 55
                let maxV = vals.max() ?? 85
                let span = max(10.0, maxV - minV)
                let lo = minV - span * 0.22
                let hi = maxV + span * 0.22

                let points: [CGPoint] = vals.enumerated().map { idx, v in
                    let x = 2 + (CGFloat(idx) / CGFloat(max(1, vals.count - 1))) * (w - 10)
                    let norm = (v - lo) / (hi - lo)
                    let y = padY + CGFloat(1.0 - norm) * (h - padY * 2)
                    return CGPoint(x: x, y: y)
                }

                // Smooth quadratic spline through midpoints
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
                        DesignTokens.signalTeal.opacity(0.25),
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
                    startPoint: CGPoint(x: 0, y: h * 0.5),
                    endPoint: CGPoint(x: w, y: h * 0.5)
                )
                ctx.stroke(
                    linePath,
                    with: strokeGrad,
                    style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round)
                )

                // Leading live heartbeat tip dot
                if let tip = points.last {
                    ctx.fill(
                        Path(ellipseIn: CGRect(x: tip.x - 7, y: tip.y - 7, width: 14, height: 14)),
                        with: .color(DesignTokens.signalLive.opacity(isLive ? 0.24 : 0.10))
                    )
                    ctx.fill(
                        Path(ellipseIn: CGRect(x: tip.x - 3.4, y: tip.y - 3.4, width: 6.8, height: 6.8)),
                        with: .color(DesignTokens.inkPrimary)
                    )
                }
            }
            .frame(height: 86)
        }
    }
}
