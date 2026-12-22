import HealthKit
import SwiftUI
import UIKit

struct OnboardingView: View {
    @EnvironmentObject var coordinator: SyncCoordinator
    @Environment(\.dismiss) private var dismiss

    @State private var flow = OnboardingFlowState()
    @State private var showCalorieReview: Bool
    @State private var showShortcutsTutorial = false
    private let totalSteps = OnboardingFlowState.totalSteps

    init(showCalorieReview: Bool = false) {
        _showCalorieReview = State(initialValue: showCalorieReview)
    }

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
                            syncReviewStep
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
        .sheet(isPresented: $showCalorieReview) {
            CalorieSetupReview()
        }
        .sheet(isPresented: $showShortcutsTutorial) {
            ShortcutsTutorialView()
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

                Text("RelaySync connects to compatible 4.0, 5.0 and MG straps over Bluetooth.")
                    .font(DesignTokens.bodyFont)
                    .foregroundStyle(DesignTokens.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(coordinator.preserveStrapHistory ? "Companion App Mode is on" : "Companion App Mode is off")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(DesignTokens.inkPrimary)
                Text(coordinator.historyInstructions)
                    .font(.footnote)
                    .foregroundStyle(DesignTokens.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
                .padding(DesignTokens.panelPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
                .instrumentPanel(glowTint: DesignTokens.signalLive)
        }
    }

    // MARK: - Step 1: Apple Health & Overnight HRV

    private var healthStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            if coordinator.health.syncRoute == .shortcuts {
                stepHeader(
                    eyebrow: "STEP 2 OF \(totalSteps) · APPLE SHORTCUTS",
                    title: "60-Second Shortcut Setup",
                    subtitle: "Syncs 1-minute HR, HRV, SpO₂, sleep & vitals to Apple Health automatically."
                )

                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(DesignTokens.signalTeal)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("3 quick steps · Zero duplicates")
                                .font(DesignTokens.bodyMedium)
                                .foregroundStyle(DesignTokens.inkPrimary)
                            Text("1. Install Shortcut · 2. Allow Health · 3. Auto-run on Bevel open.")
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
                            Image(systemName: "list.number")
                                .font(.system(size: 13, weight: .semibold))
                            Text("Open 3-Step Shortcut Setup")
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
                    title: "Choose what to share",
                    subtitle: "With your permission, RelaySync saves heart rate, HRV, sleep stages, steps and overnight vitals directly to Apple Health."
                )

                VStack(alignment: .leading, spacing: 14) {
                    BodyTemperatureToggle(health: coordinator.health)
                    Rectangle().fill(DesignTokens.hairline).frame(height: 1)
                    HealthAccessView()
                }
                .padding(DesignTokens.panelPadding)
                .instrumentPanel(glowTint: DesignTokens.signalTeal)

                CalorieProfileRow()
                    .padding(DesignTokens.panelPadding)
                    .instrumentPanel()

                OvernightHRVPicker(deepSleepOnly: $coordinator.deepSleepHrvOnly)
                    .padding(DesignTokens.panelPadding)
                    .instrumentPanel()
            }
        }
    }

    // MARK: - Step 2: Pair Strap

    private var strapStep: some View {
        let isLive = coordinator.ble.state.isActive
        let summary = OnboardingFlowState.pairingStatusSummary(
            isConnected: isLive,
            hasConfirmedFamily: coordinator.ble.hasConfirmedFamily,
            family: coordinator.ble.detectedFamily
        )

        return VStack(alignment: .leading, spacing: 18) {
            stepHeader(
                eyebrow: "STEP 3 OF \(totalSteps) · BLUETOOTH",
                title: "Pair your strap",
                subtitle: "Turn on Bluetooth and keep your strap close to your iPhone. RelaySync looks for a previously paired strap first."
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
                        Text(summary.footnote)
                            .font(DesignTokens.captionFont)
                            .foregroundStyle(DesignTokens.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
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

    // MARK: - Step 3: Review sync settings

    private var syncReviewStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            stepHeader(
                eyebrow: "STEP 4 OF \(totalSteps) · SYNC SETTINGS",
                title: "Before your first sync",
                subtitle: "You can change these choices in Settings at any time."
            )

            VStack(alignment: .leading, spacing: 12) {
                checklistRow("1", "Apple Health", coordinator.health.syncRoute == .shortcuts
                             ? "Run the import shortcut to save new measurements to Apple Health."
                             : coordinator.health.authState == .authorized
                             ? "Only the measurements you allowed will sync."
                             : "Sync is off. You can still use RelaySync on this iPhone.")
                Rectangle().fill(DesignTokens.hairline).frame(height: 1)
                checklistRow("2", "History", coordinator.historyInstructions)
                Rectangle().fill(DesignTokens.hairline).frame(height: 1)
                if coordinator.health.syncRoute == .shortcuts {
                    checklistRow("3", "Shortcuts", "Review your HRV formula and optional measurements in Settings.")
                } else {
                    checklistRow("3", "Workouts", "If another app records your workouts, leave automatic workout export off to avoid duplicates.")
                    Rectangle().fill(DesignTokens.hairline).frame(height: 1)
                    checklistRow("4", "Skin temperature", coordinator.health.bodyTemperatureAccess == .sharingAuthorized
                                 ? "Apple Health gets one overnight skin reading as Body Temperature. This is not core body temperature."
                                 : "Not shared. Export requires a 5.0 or MG strap, Export Body Temperature and permission in Apple Health.")
                }
            }
            .padding(DesignTokens.panelPadding)
            .instrumentPanel(glowTint: DesignTokens.signalTeal)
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
                let canSyncHealth = coordinator.health.syncRoute == .shortcuts || coordinator.health.authState == .authorized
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
                    Text(flow.isLastStep && coordinator.health.authState != .authorized ? "Finish" : flow.primaryButtonTitle)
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
        coordinator.completeLaunchSetup()
        if triggerSync {
            Task { await coordinator.syncNow() }
        }
        dismiss()
    }

    private func tapHaptic() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
}

struct CalorieSetupReview: View {
    @EnvironmentObject private var coordinator: SyncCoordinator
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var reviewing = false

    var body: some View {
        if reviewing {
            EnergySetupView()
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: DesignTokens.sectionGap) {
                    Text("Calorie estimates")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(DesignTokens.inkPrimary)
                        .accessibilityAddTraits(.isHeader)
                    Text("**Resting Energy** estimates calories at rest. **Active Energy** estimates calories above rest. Share either, both or neither with Apple Health.")
                    Text("**Not now** keeps your sharing settings. If Active Energy is on, syncing can revise RelaySync's earlier estimates for times you allowed.")
                    Text("Health may ask for access when you review your profile. Changes start when you save.")
                        .font(.subheadline)
                    Button {
                        reviewing = true
                    } label: {
                        Text("Review calorie profile")
                            .font(.body.weight(.medium))
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, minHeight: 26)
                    }
                    .buttonStyle(IvoryActionButtonStyle())
                    Button {
                        dismiss()
                    } label: {
                        Text("Not now")
                            .foregroundStyle(DesignTokens.inkPrimary)
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .contentShape(Rectangle())
                    }
                }
                .foregroundStyle(DesignTokens.inkSecondary)
                .padding(24)
            }
            .background(AmbientGlassCanvas())
            .presentationDetents(dynamicTypeSize.isAccessibilitySize ? [.large] : [.height(470), .large])
            .presentationDragIndicator(.visible)
            .onAppear { coordinator.calorieReviewPresented() }
        }
    }
}
