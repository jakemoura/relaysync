import SwiftUI
import UIKit

/// First-launch setup flow for RelaySync (Nocturnal Obsidian instrument aesthetic).
/// Walks new users through:
///   1. Coexist vs. Standalone (no WHOOP subscription) mode
///   2. Apple Health permissions & HRV export format (RMSSD vs. SDNN)
///   3. Live WHOOP 4.0 & 5.0 / MG Bluetooth pairing (auto-detected)
///   4. Bevel quick-setup checklist + optional skin temperature export
struct OnboardingView: View {
    @EnvironmentObject var coordinator: SyncCoordinator
    @Environment(\.dismiss) private var dismiss

    @State private var flow = OnboardingFlowState()
    @State private var isRequestingHealth = false
    @State private var showShortcutsTutorial = false
    private let totalSteps = OnboardingFlowState.totalSteps

    var body: some View {
        ZStack {
            AmbientGlassCanvas()

            VStack(spacing: 0) {
                headerBar
                    .padding(.horizontal, DesignTokens.pagePadding)
                    .padding(.top, 12)
                    .padding(.bottom, 10)

                ScrollView(showsIndicators: false) {
                    VStack(spacing: 18) {
                        switch flow.step {
                        case 0:
                            modeStep
                        case 1:
                            healthStep
                        case 2:
                            strapStep
                        default:
                            bevelStep
                        }
                    }
                    .padding(.horizontal, DesignTokens.pagePadding)
                    .padding(.top, 8)
                    .padding(.bottom, 24)
                    .animation(.easeOut(duration: 0.22), value: flow.step)
                }

                bottomBar
                    .padding(.horizontal, DesignTokens.pagePadding)
                    .padding(.top, 10)
                    .padding(.bottom, 18)
            }
        }
        .preferredColorScheme(.dark)
        .tint(DesignTokens.signalTeal)
        .sheet(isPresented: $showShortcutsTutorial) {
            ShortcutsTutorialView()
                .environmentObject(coordinator)
        }
    }

    // MARK: - Header Progress + Skip

    private var headerBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                ForEach(0..<totalSteps, id: \.self) { idx in
                    Capsule()
                        .fill(
                            idx <= flow.step
                                ? (idx == flow.step ? DesignTokens.signalTeal : DesignTokens.inkPrimary.opacity(0.65))
                                : Color.white.opacity(0.12)
                        )
                        .frame(height: 3.5)
                        .animation(.easeOut(duration: 0.2), value: flow.step)
                }
            }

            Button("Skip") {
                flow.skip()
                finishOnboarding(triggerSync: flow.shouldTriggerInitialSync)
            }
            .font(DesignTokens.captionFont.weight(.medium))
            .foregroundStyle(DesignTokens.inkTertiary)
            .padding(.leading, 4)
        }
    }

    // MARK: - Step 0: Welcome & Sync Mode

    private var modeStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(DesignTokens.signalTealSoft)
                            .frame(width: 40, height: 40)
                        Circle()
                            .strokeBorder(DesignTokens.signalTeal.opacity(0.35), lineWidth: 1)
                            .frame(width: 40, height: 40)
                        HeartbeatPulseIcon(isLive: true, accent: DesignTokens.signalTeal)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("RELAYSYNC")
                            .font(DesignTokens.microFont)
                            .tracking(1.4)
                            .foregroundStyle(DesignTokens.signalTeal)
                        Text("Step 1 of \(totalSteps)")
                            .font(DesignTokens.microFont.monospacedDigit())
                            .foregroundStyle(DesignTokens.inkTertiary)
                    }
                }

                Text("Live biometrics to Apple Health")
                    .font(.system(size: 26, weight: .semibold))
                    .tracking(-0.5)
                    .foregroundStyle(DesignTokens.inkPrimary)

                Text("Choose how you wear your WHOOP 4.0 or 5.0 / MG strap. Everything stays 100% on-device with zero cloud accounts.")
                    .font(DesignTokens.bodyFont)
                    .foregroundStyle(DesignTokens.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 12) {
                modeOptionCard(
                    title: "With official WHOOP app",
                    badge: "Coexist · Default",
                    subtitle: "Passively captures live & overnight data without clearing the strap's memory, so both apps stay fully populated.",
                    selected: coordinator.coexistWithWhoopApp
                ) {
                    tapHaptic()
                    coordinator.coexistWithWhoopApp = true
                }

                modeOptionCard(
                    title: "Standalone (No WHOOP subscription)",
                    badge: "Direct Offload",
                    subtitle: "RelaySync pulls full historical flash records directly from your strap — works indefinitely without a membership.",
                    selected: !coordinator.coexistWithWhoopApp
                ) {
                    tapHaptic()
                    coordinator.coexistWithWhoopApp = false
                }
            }

            Text("You can change this anytime in Settings.")
                .font(DesignTokens.microFont)
                .foregroundStyle(DesignTokens.inkTertiary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.top, 2)
        }
    }

    private func modeOptionCard(
        title: String,
        badge: String,
        subtitle: String,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    Circle()
                        .strokeBorder(
                            selected ? DesignTokens.signalLive : DesignTokens.hairlineStrong,
                            lineWidth: 1.5
                        )
                        .frame(width: 20, height: 20)
                    if selected {
                        Circle()
                            .fill(DesignTokens.signalLive)
                            .frame(width: 10, height: 10)
                    }
                }
                .padding(.top, 2)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(title)
                            .font(DesignTokens.bodyMedium)
                            .foregroundStyle(DesignTokens.inkPrimary)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 4)
                    }

                    Text(badge)
                        .font(DesignTokens.microFont)
                        .foregroundStyle(selected ? DesignTokens.signalLive : DesignTokens.inkTertiary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule().fill(selected ? DesignTokens.signalLiveSoft : Color.white.opacity(0.05))
                        )

                    Text(subtitle)
                        .font(DesignTokens.captionFont)
                        .foregroundStyle(DesignTokens.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(DesignTokens.panelPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .instrumentPanel(glowTint: selected ? DesignTokens.signalLive : nil)
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.cornerRadius, style: .continuous)
                    .strokeBorder(
                        selected ? DesignTokens.signalLive.opacity(0.45) : Color.clear,
                        lineWidth: 1.25
                    )
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Step 1: Apple Health & HRV Format

    private var healthStep: some View {
        let authorized = coordinator.health.authState == .authorized

        return VStack(alignment: .leading, spacing: 18) {
            if RelaySyncBuild.isFreeEdition {
                stepHeader(
                    eyebrow: "STEP 2 OF \(totalSteps) · APPLE SHORTCUTS",
                    title: "Sync via Apple Shortcuts",
                    subtitle: "Free Apple ID builds sync to Apple Health through a 1-time Apple Shortcut — trigger it automatically whenever you open Bevel."
                )

                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(DesignTokens.signalTeal)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Zero Paid Developer Account")
                                .font(DesignTokens.bodyMedium)
                                .foregroundStyle(DesignTokens.inkPrimary)
                            Text("RelaySync exports only new samples (zero duplicates) and exposes a native Shortcuts action for \"When Bevel is Opened\".")
                                .font(DesignTokens.captionFont)
                                .foregroundStyle(DesignTokens.inkSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }

                    Button {
                        tapHaptic()
                        showShortcutsTutorial = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "book.pages.fill")
                                .font(.system(size: 13, weight: .semibold))
                            Text("Open Shortcuts & Bevel Tutorial")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(IvoryActionButtonStyle())
                }
                .padding(DesignTokens.panelPadding)
                .instrumentPanel(glowTint: DesignTokens.signalTeal)
            } else {
                stepHeader(
                    eyebrow: "STEP 2 OF \(totalSteps) · APPLE HEALTH",
                    title: "Connect Apple Health",
                    subtitle: "RelaySync streams 1-minute heart rate, HRV, sleep stages, steps, and overnight vitals directly into Apple Health."
                )

                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 10) {
                        Image(systemName: authorized ? "checkmark.seal.fill" : "heart.text.square.fill")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(authorized ? DesignTokens.signalLive : DesignTokens.signalTeal)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(authorized ? "Apple Health Connected" : "Permissions Required")
                                .font(DesignTokens.bodyMedium)
                                .foregroundStyle(DesignTokens.inkPrimary)
                            Text(
                                authorized
                                    ? "Ready to sync live HR, HRV, sleep, steps & vitals."
                                    : "Tap \"Turn On All\" on the Apple Health sheet so every metric syncs."
                            )
                            .font(DesignTokens.captionFont)
                            .foregroundStyle(DesignTokens.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }

                    if !authorized {
                        Button {
                            guard !isRequestingHealth else { return }
                            tapHaptic()
                            isRequestingHealth = true
                            Task {
                                await coordinator.health.requestAuthorization()
                                isRequestingHealth = false
                            }
                        } label: {
                            HStack(spacing: 8) {
                                if isRequestingHealth {
                                    ProgressView()
                                        .controlSize(.small)
                                        .tint(DesignTokens.canvas)
                                }
                                Text(isRequestingHealth ? "Requesting…" : "Grant Apple Health Access")
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(IvoryActionButtonStyle(isDisabled: isRequestingHealth))
                        .disabled(isRequestingHealth)
                    }
                }
                .padding(DesignTokens.panelPadding)
                .instrumentPanel(glowTint: authorized ? DesignTokens.signalLive : DesignTokens.signalTeal)
            }

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Apple Health HRV format")
                        .font(DesignTokens.sectionTitle)
                        .foregroundStyle(DesignTokens.inkPrimary)
                    Spacer()
                    Text(coordinator.hrvExportMode.shortLabel)
                        .font(DesignTokens.microFont.monospacedDigit())
                        .foregroundStyle(DesignTokens.signalTeal)
                }

                Picker("Apple Health HRV format", selection: $coordinator.hrvExportMode) {
                    ForEach(SyncCoordinator.HRVExportMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                Text(
                    coordinator.hrvExportMode == .rmssd
                        ? "Recommended for Bevel & WHOOP parity. Writes clean, Malik-filtered RMSSD directly into Apple Health HRV (matching WHOOP, Oura & Garmin)."
                        : "Writes 60-second SDNN anchored to slow-wave Deep Sleep overnight to avoid REM heart-rate drift."
                )
                .font(DesignTokens.captionFont)
                .foregroundStyle(DesignTokens.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(DesignTokens.panelPadding)
            .instrumentPanel()
        }
    }

    // MARK: - Step 2: Pair Strap

    private var strapStep: some View {
        let isLive = coordinator.ble.state.isActive
        let summary = OnboardingFlowState.pairingStatusSummary(
            isConnected: isLive,
            hasConfirmedFamily: coordinator.ble.hasConfirmedFamily,
            family: coordinator.ble.detectedFamily,
            strapName: coordinator.ble.strapName
        )

        return VStack(alignment: .leading, spacing: 18) {
            stepHeader(
                eyebrow: "STEP 3 OF \(totalSteps) · BLUETOOTH",
                title: "Pair your WHOOP strap",
                subtitle: "Supports WHOOP 4.0 and 5.0 / MG automatically. Keep your strap on your wrist nearby — already-paired straps connect right away."
            )

            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(isLive ? DesignTokens.signalLive : DesignTokens.signalWarn)
                        .frame(width: 8, height: 8)
                    Text(coordinator.ble.state.label)
                        .font(DesignTokens.bodyMedium)
                        .foregroundStyle(isLive ? DesignTokens.signalLive : DesignTokens.inkPrimary)
                    Spacer()
                    if let pct = coordinator.ble.batteryPct {
                        Text("\(pct)%")
                            .font(DesignTokens.microFont.monospacedDigit())
                            .foregroundStyle(DesignTokens.inkSecondary)
                    }
                }

                Text(summary.badge)
                    .font(DesignTokens.microFont)
                    .foregroundStyle(isLive ? DesignTokens.signalLive : DesignTokens.signalTeal)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        Capsule().fill(isLive ? DesignTokens.signalLiveSoft : DesignTokens.signalTealSoft)
                    )

                if isLive {
                    Rectangle().fill(DesignTokens.hairline).frame(height: 1)

                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(coordinator.ble.strapName ?? StrapProtocolAdapter.shortModelLabel(for: coordinator.ble.detectedFamily))
                                .font(DesignTokens.captionFont.weight(.medium))
                                .foregroundStyle(DesignTokens.inkSecondary)
                            Text(summary.footnote)
                                .font(DesignTokens.microFont)
                                .foregroundStyle(DesignTokens.inkTertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(coordinator.ble.liveHeartRate.map { "\($0)" } ?? "—")
                                .font(.system(size: 32, weight: .light).monospacedDigit())
                                .foregroundStyle(DesignTokens.inkPrimary)
                            Text("bpm")
                                .font(DesignTokens.captionFont)
                                .foregroundStyle(DesignTokens.inkTertiary)
                        }
                    }
                } else {
                    Text(summary.footnote)
                        .font(DesignTokens.captionFont)
                        .foregroundStyle(DesignTokens.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Button {
                        tapHaptic()
                        coordinator.ble.startConnecting()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "dot.radiowaves.left.and.right")
                                .font(.system(size: 14, weight: .semibold))
                            Text(coordinator.ble.state == .scanning ? "Scanning…" : "Scan & Connect Strap")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(IvoryActionButtonStyle(isDisabled: coordinator.ble.state == .scanning))
                    .disabled(coordinator.ble.state == .scanning)
                }
            }
            .padding(DesignTokens.panelPadding)
            .instrumentPanel(glowTint: isLive ? DesignTokens.signalLive : DesignTokens.signalCool)
        }
    }

    // MARK: - Step 3: Bevel Quick Setup

    private var bevelStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            stepHeader(
                eyebrow: "STEP 4 OF \(totalSteps) · BEVEL SETUP",
                title: "Ready for Bevel",
                subtitle: "Check these three settings inside Bevel so your Recovery, Sleep, and Health Monitor read cleanly from RelaySync."
            )

            VStack(alignment: .leading, spacing: 12) {
                checklistRow("1", "HRV", "Bevel → Data Sources → Heart Rate Variability → Apple Health → HRV Method → RMSSD, and keep RelaySync visible (eye icon ON).")
                Rectangle().fill(DesignTokens.hairline).frame(height: 1)
                checklistRow("2", "Sleep", "Bevel → Data Sources → Sleep → drag RelaySync to #1 for SleepStagerV2 stages.")
                Rectangle().fill(DesignTokens.hairline).frame(height: 1)
                checklistRow("3", "Skin Temp", "Bevel → Settings → Calculation → Temperature Method → Body (with the toggle below ON).")
            }
            .padding(DesignTokens.panelPadding)
            .instrumentPanel(glowTint: DesignTokens.signalTeal)

            VStack(alignment: .leading, spacing: 8) {
                Toggle(isOn: $coordinator.includeBodyTemp) {
                    Text("Export overnight skin temperature")
                        .font(DesignTokens.bodyMedium)
                        .foregroundStyle(DesignTokens.inkPrimary)
                }
                .tint(DesignTokens.signalLive)

                Text("Writes overnight skin temperature as Body Temperature in Apple Health for Bevel's Health Monitor. Auto-detected workouts stay OFF by default so Apple Watch owns workouts.")
                    .font(DesignTokens.microFont)
                    .foregroundStyle(DesignTokens.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(DesignTokens.panelPadding)
            .instrumentPanel()
        }
    }

    private func stepHeader(eyebrow: String, title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(eyebrow)
                .font(DesignTokens.microFont)
                .tracking(1.1)
                .foregroundStyle(DesignTokens.signalTeal)
            Text(title)
                .font(.system(size: 26, weight: .semibold))
                .tracking(-0.5)
                .foregroundStyle(DesignTokens.inkPrimary)
            Text(subtitle)
                .font(DesignTokens.bodyFont)
                .foregroundStyle(DesignTokens.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func checklistRow(_ num: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(num)
                .font(DesignTokens.microFont.monospacedDigit())
                .foregroundStyle(DesignTokens.signalTeal)
                .frame(width: 22, height: 22)
                .background(Circle().fill(DesignTokens.signalTealSoft))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(DesignTokens.bodyMedium)
                    .foregroundStyle(DesignTokens.inkPrimary)
                Text(detail)
                    .font(DesignTokens.captionFont)
                    .foregroundStyle(DesignTokens.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Bottom Action Bar

    private var bottomBar: some View {
        HStack(spacing: 12) {
            if flow.canGoBack {
                Button {
                    tapHaptic()
                    withAnimation(.easeOut(duration: 0.2)) {
                        flow.goBack()
                    }
                } label: {
                    Text("Back")
                        .font(DesignTokens.bodyMedium)
                        .foregroundStyle(DesignTokens.inkPrimary)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .liquidGlassControl()
                }
            }

            Spacer()

            Button {
                tapHaptic()
                let canSyncHealth = RelaySyncBuild.isFreeEdition || coordinator.health.authState == .authorized
                if !flow.isLastStep {
                    withAnimation(.easeOut(duration: 0.2)) {
                        flow.advance(healthAuthorized: canSyncHealth)
                    }
                } else {
                    flow.advance(healthAuthorized: canSyncHealth)
                    finishOnboarding(triggerSync: flow.shouldTriggerInitialSync)
                }
            } label: {
                HStack(spacing: 6) {
                    Text(flow.primaryButtonTitle)
                    if !flow.isLastStep {
                        Image(systemName: "arrow.right")
                            .font(.system(size: 13, weight: .semibold))
                    }
                }
            }
            .buttonStyle(IvoryActionButtonStyle())
        }
    }

    private func finishOnboarding(triggerSync: Bool) {
        coordinator.completeOnboarding()
        if triggerSync && coordinator.health.authState == .authorized {
            Task { await coordinator.syncNow() }
        }
        dismiss()
    }

    private func tapHaptic() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
}
