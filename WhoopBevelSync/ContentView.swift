import SwiftUI
import UIKit
import WhoopStore

struct ContentView: View {
    @EnvironmentObject var coordinator: SyncCoordinator
    @Environment(\.scenePhase) private var scenePhase
    @State private var openCustomAlarmSheet = false
    @State private var showOnboarding = false
    @Environment(\.openURL) private var openURL
    @State private var showShortcutsTutorial = false
    @State private var isRunningShortcut = false

    @State private var showCalorieReview = false
    #if DEBUG && targetEnvironment(simulator)
    @State private var showProfilePreview = EnergySetupView.previewInvalidProfile
    #endif

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: DesignTokens.sectionGap) {
                    if coordinator.health.syncRoute == .shortcuts {
                        shortcutsBridgeBanner
                    } else if coordinator.health.showsHealthAccessCard {
                        HealthAccessView()
                            .padding(DesignTokens.panelPadding)
                            .instrumentPanel(glowTint: DesignTokens.signalWarn)
                    }
                    if coordinator.ble.state == .scanning || coordinator.ble.state == .disconnected {
                        pairingHintBanner
                    }

                    liveTelemetryInstrument
                    overnightPanel
                    smartAlarmCard

                    if let err = coordinator.syncError {
                        errorBanner(err)
                    } else if let hint = coordinator.ble.bondingHint {
                        errorBanner(hint)
                    }
                }
                .padding(.horizontal, DesignTokens.pagePadding)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .background(AmbientGlassCanvas())
            .navigationTitle("RelaySync")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.automatic, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        SettingsView()
                    } label: {
                        Image(systemName: "gearshape")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(DesignTokens.inkPrimary)
                    }
                    .accessibilityLabel("Settings")
                }
            }
            .navigationDestination(isPresented: $openCustomAlarmSheet) {
                SmartAlarmView(initiallyExpandCustom: true)
            }
        }
        .tint(DesignTokens.signalTeal)
        .onChange(of: scenePhase, initial: true) { _, phase in
            guard phase == .active else { return }
            switch coordinator.launchSetup {
            case .walkthrough: showOnboarding = true
            case .calorieReview: showCalorieReview = coordinator.health.syncRoute == .direct
            case nil: break
            }
        }
        .fullScreenCover(isPresented: $showOnboarding) {
            OnboardingView(showCalorieReview: coordinator.health.syncRoute == .direct &&
                           coordinator.launchSetup == .walkthrough(showCalorieReview: true))
                .environmentObject(coordinator)
        }
        .sheet(isPresented: $showShortcutsTutorial) {
            ShortcutsTutorialView()
        }
        .sheet(isPresented: $showCalorieReview) {
            CalorieSetupReview()
        }
        #if DEBUG && targetEnvironment(simulator)
        .sheet(isPresented: $showProfilePreview) { EnergySetupView() }
        #endif
    }

    // MARK: - Hero Live Telemetry Instrument

    private var liveTelemetryInstrument: some View {
        let isLive = coordinator.ble.state.isActive
        let battery = coordinator.ble.batteryPct
        let lowBattery = (battery ?? 100) <= 20

        return VStack(spacing: 0) {
            // Top bar: Live status pill + Battery pill
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(isLive ? DesignTokens.signalLive : DesignTokens.inkTertiary)
                        .frame(width: 6.5, height: 6.5)
                    Text(coordinator.ble.state.label)
                        .font(DesignTokens.microFont)
                        .foregroundStyle(isLive ? DesignTokens.signalLive : DesignTokens.inkSecondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    Capsule().fill(isLive ? DesignTokens.signalLiveSoft : Color.white.opacity(0.05))
                )
                .overlay(
                    Capsule().strokeBorder(
                        isLive ? DesignTokens.signalLive.opacity(0.30) : DesignTokens.hairline,
                        lineWidth: 1
                    )
                )

                Spacer()

                HStack(spacing: 5) {
                    Image(systemName: batteryIconName(for: battery))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(lowBattery ? DesignTokens.signalWarn : DesignTokens.signalLive)
                    Text(battery.map { "\($0)%" } ?? "—")
                        .font(DesignTokens.microFont.monospacedDigit())
                        .foregroundStyle(lowBattery ? DesignTokens.signalWarn : DesignTokens.inkPrimary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.white.opacity(0.045)))
                .overlay(Capsule().strokeBorder(DesignTokens.hairline, lineWidth: 1))
            }

            // Heartbeat Hero + Paired HRV Readouts (cardiac pulse, no dial)
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        HeartbeatPulseIcon(isLive: isLive, accent: DesignTokens.signalTeal)
                        Text("Heart rate")
                            .font(DesignTokens.captionFont.weight(.medium))
                            .foregroundStyle(DesignTokens.inkSecondary)
                    }

                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(coordinator.ble.liveHeartRate.map { "\($0)" } ?? "—")
                            .font(.system(size: 64, weight: .light, design: .default).monospacedDigit())
                            .tracking(-2.4)
                            .foregroundStyle(DesignTokens.inkPrimary)
                            .contentTransition(.numericText())
                            .animation(.easeOut(duration: 0.2), value: coordinator.ble.liveHeartRate)
                        Text("bpm")
                            .font(DesignTokens.bodyFont)
                            .foregroundStyle(DesignTokens.inkTertiary)
                    }
                }

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 12) {
                    hrvStackedReadout(
                        label: "Beat HRV · RMSSD",
                        value: coordinator.rollingRmssdMs.map { "\(Int($0.rounded()))" } ?? "—",
                        accent: DesignTokens.signalTeal
                    )
                    hrvStackedReadout(
                        label: "Window · SDNN",
                        value: coordinator.rollingSdnnMs.map { "\(Int($0.rounded()))" } ?? "—",
                        accent: DesignTokens.signalCool
                    )
                }
            }
            .padding(.top, 18)
            .padding(.bottom, 14)

            // Live 1 Hz Cardiac Rhythm Waveform
            LiveRhythmWaveform(samples: coordinator.liveHRHistory, isLive: isLive)
                .padding(.bottom, 16)

            Rectangle()
                .fill(DesignTokens.hairline)
                .frame(height: 1)

            DashboardSyncBar()
                .padding(.top, 14)
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel(glowTint: isLive ? DesignTokens.signalTeal : nil)
    }

    private func hrvStackedReadout(label: String, value: String, accent: Color) -> some View {
        VStack(alignment: .trailing, spacing: 2) {
            HStack(spacing: 5) {
                Circle()
                    .fill(accent)
                    .frame(width: 5, height: 5)
                Text(label)
                    .font(DesignTokens.microFont)
                    .foregroundStyle(DesignTokens.inkTertiary)
            }
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value)
                    .font(DesignTokens.secondaryMetric)
                    .foregroundStyle(DesignTokens.inkPrimary)
                Text("ms")
                    .font(DesignTokens.microFont)
                    .foregroundStyle(DesignTokens.inkTertiary)
            }
        }
    }

    private func batteryIconName(for pct: Int?) -> String {
        guard let pct else { return "battery.0percent" }
        switch pct {
        case 85...: return "battery.100percent"
        case 60..<85: return "battery.75percent"
        case 35..<60: return "battery.50percent"
        case 15..<35: return "battery.25percent"
        default: return "battery.0percent"
        }
    }

    // MARK: - Overnight Instrument Panel

    private var overnightPanel: some View {
        let dashboard = coordinator.dashboardDaily
        let daily = dashboard.overnight

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("Overnight vitals")
                    .font(DesignTokens.sectionTitle)
                    .foregroundStyle(DesignTokens.inkPrimary)
                Spacer()
                if let day = daily?.day, let wakeDate = HealthKitWriter.date(from: day) {
                    Text(wakeDate, format: .dateTime.weekday(.abbreviated).month(.abbreviated).day())
                        .font(DesignTokens.microFont.monospacedDigit())
                        .foregroundStyle(DesignTokens.inkTertiary)
                }
            }
            .padding(.bottom, 14)

            if dashboard.incomplete {
                Text("Incomplete night: some strap readings are missing.")
                    .font(DesignTokens.captionFont)
                    .foregroundStyle(DesignTokens.signalWarn)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 12)
            }

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            HStack(spacing: 6) {
                Circle().fill(DesignTokens.signalTeal).frame(width: 5.5, height: 5.5)
                Text("Recovery HRV · RMSSD")
                    .font(DesignTokens.microFont)
                    .foregroundStyle(DesignTokens.inkSecondary)
                Spacer(minLength: 4)
                Text(coordinator.overnightRMSSDMs.map { String(format: "%.1f", $0) } ?? "—")
                    .font(DesignTokens.tileMetric)
                    .foregroundStyle(coordinator.overnightRMSSDMs == nil ? DesignTokens.inkTertiary : DesignTokens.inkPrimary)
                if coordinator.overnightRMSSDMs != nil {
                    Text("ms")
                        .font(DesignTokens.microFont)
                        .foregroundStyle(DesignTokens.inkTertiary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .accessibilityElement(children: .combine)

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            // Row 1: Resting HR | Sleep Duration
            HStack(spacing: 0) {
                overnightCell(
                    label: "Resting HR",
                    value: daily?.restingHr.map { "\($0)" } ?? "—",
                    unit: daily?.restingHr != nil ? "bpm" : nil,
                    accent: DesignTokens.signalLive
                )
                Rectangle().fill(DesignTokens.hairline).frame(width: 1)
                overnightCell(
                    label: "Sleep",
                    value: formatSleep(daily?.totalSleepMin),
                    unit: nil,
                    accent: DesignTokens.signalCool
                )
            }
            .frame(height: 68)

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            // Row 2: Respiratory Rate | Blood Oxygen
            HStack(spacing: 0) {
                overnightCell(
                    label: "Resp rate",
                    value: daily?.respRateBpm.map { String(format: "%.1f", $0) } ?? "—",
                    unit: daily?.respRateBpm != nil ? "br/m" : nil,
                    accent: DesignTokens.signalTeal
                )
                Rectangle().fill(DesignTokens.hairline).frame(width: 1)
                overnightCell(
                    label: "Blood oxygen",
                    value: daily?.spo2Pct.map { String(format: "%.1f%%", $0) } ?? "—",
                    unit: nil,
                    accent: DesignTokens.signalMoon
                )
            }
            .frame(height: 68)

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            // Row 3: Skin Temp | Steps Today
            HStack(spacing: 0) {
                overnightCell(
                    label: "Skin temp",
                    value: formatSkinTemp(daily?.skinTempC),
                    unit: nil,
                    accent: DesignTokens.signalWarn
                )
                Rectangle().fill(DesignTokens.hairline).frame(width: 1)
                overnightCell(
                    label: "Steps today",
                    value: dashboard.today?.steps.map { $0.formatted() } ?? "—",
                    unit: nil,
                    accent: DesignTokens.inkSecondary
                )
            }
            .frame(height: 68)
        }
        .padding(.horizontal, DesignTokens.panelPadding)
        .padding(.top, DesignTokens.panelPadding)
        .padding(.bottom, 6)
        .instrumentPanel()
    }

    private func overnightCell(label: String, value: String, unit: String?, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Circle()
                    .fill(accent)
                    .frame(width: 5.5, height: 5.5)
                Text(label)
                    .font(DesignTokens.microFont)
                    .foregroundStyle(DesignTokens.inkSecondary)
            }
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value)
                    .font(DesignTokens.tileMetric)
                    .foregroundStyle(value == "—" ? DesignTokens.inkTertiary : DesignTokens.inkPrimary)
                if let unit {
                    Text(unit)
                        .font(DesignTokens.microFont)
                        .foregroundStyle(DesignTokens.inkTertiary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func formatSleep(_ minutes: Double?) -> String {
        guard let minutes, minutes > 0 else { return "—" }
        let total = Int(minutes.rounded())
        let h = total / 60
        let m = total % 60
        return h > 0 ? "\(h)h \(m)m" : "\(m)m"
    }

    private func formatSkinTemp(_ tempC: Double?) -> String {
        guard let tempC, tempC > 25, tempC < 43 else { return "—" }
        let meas = Measurement(value: tempC, unit: UnitTemperature.celsius)
        let usesMetric = Locale.current.measurementSystem == .metric
        if usesMetric {
            return String(format: "%.1f °C", meas.value)
        } else {
            let f = meas.converted(to: .fahrenheit).value
            return String(format: "%.1f °F", f)
        }
    }

    // MARK: - Smart Haptic Alarm Card + 1-Tap Quick Timers

    private var smartAlarmCard: some View {
        let next = coordinator.alarm.nextWake()
        let activeOneTimeCount = coordinator.alarm.oneTimeAlarms.filter { $0.enabled && $0.fireDate > Date() }.count

        return VStack(alignment: .leading, spacing: 14) {
            NavigationLink {
                SmartAlarmView()
            } label: {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Image(systemName: next?.kind == .oneTime ? "timer" : "alarm")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(next != nil ? DesignTokens.signalWarn : DesignTokens.inkTertiary)
                            Text("Smart haptic alarm")
                                .font(DesignTokens.sectionTitle)
                                .foregroundStyle(DesignTokens.inkPrimary)
                            if activeOneTimeCount > 0 {
                                Text("\(activeOneTimeCount) one-time")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(DesignTokens.signalWarn)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(DesignTokens.signalWarnSoft))
                            }
                        }

                        if let next {
                            Text(alarmSummary(for: next))
                                .font(DesignTokens.captionFont.monospacedDigit())
                                .foregroundStyle(DesignTokens.inkSecondary)
                        } else {
                            Text("No alarm armed · Tap to configure")
                                .font(DesignTokens.captionFont)
                                .foregroundStyle(DesignTokens.inkTertiary)
                        }
                    }

                    Spacer()

                    if coordinator.alarm.isRinging {
                        Text("Buzzing")
                            .font(DesignTokens.microFont)
                            .foregroundStyle(DesignTokens.signalWarn)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(DesignTokens.signalWarnSoft))
                    } else if next != nil {
                        Text(coordinator.alarm.strapArmedFor != nil ? "On Strap" : "Armed")
                            .font(DesignTokens.microFont)
                            .foregroundStyle(DesignTokens.signalLive)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(DesignTokens.signalLiveSoft))
                    }

                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DesignTokens.inkTertiary)
                }
            }
            .buttonStyle(.plain)

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            // Quick timers and custom alarm
            HStack(spacing: 8) {
                quickTimerButton(title: "20m Nap", icon: "moon.zzz", tint: DesignTokens.signalMoon) {
                    coordinator.alarm.addQuickAdHocAlarm(minutes: 20, label: "20m Nap")
                }
                quickTimerButton(title: "45m", icon: "timer", tint: DesignTokens.signalCool) {
                    coordinator.alarm.addQuickAdHocAlarm(minutes: 45, label: "45m Timer")
                }
                quickTimerButton(title: "60m", icon: "clock", tint: DesignTokens.signalTeal) {
                    coordinator.alarm.addQuickAdHocAlarm(minutes: 60, label: "60m Timer")
                }
                quickTimerButton(title: "Custom", icon: "plus", tint: DesignTokens.signalWarn) {
                    openCustomAlarmSheet = true
                }
            }
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel()
    }

    private func quickTimerButton(title: String, icon: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(DesignTokens.inkSecondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(Color.white.opacity(0.035))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(DesignTokens.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func alarmSummary(for wake: SmartAlarmController.NextWake) -> String {
        let dayLabel: String
        if Calendar.current.isDateInToday(wake.latestWake) {
            dayLabel = "Today"
        } else if Calendar.current.isDateInTomorrow(wake.latestWake) {
            dayLabel = "Tomorrow"
        } else {
            dayLabel = wake.latestWake.formatted(.dateTime.weekday(.abbreviated))
        }
        let endStr = wake.latestWake.formatted(date: .omitted, time: .shortened)
        if wake.smartWindowMinutes > 0 {
            let startStr = wake.windowStart.formatted(date: .omitted, time: .shortened)
            return "\(wake.displayTitle) · \(dayLabel) \(startStr)–\(endStr)"
        }
        return "\(wake.displayTitle) · \(dayLabel) \(endStr)"
    }

    // MARK: - Contextual Action Banners

    private var shortcutsBridgeBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(DesignTokens.signalTeal)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Apple Health Sync · Shortcuts")
                        .font(DesignTokens.bodyMedium)
                        .foregroundStyle(DesignTokens.inkPrimary)
                    Text(coordinator.lastShortcutExportError ?? coordinator.lastShortcutExportSummary)
                        .font(DesignTokens.captionFont)
                        .foregroundStyle(coordinator.lastShortcutExportError == nil ? DesignTokens.inkSecondary : DesignTokens.signalError)
                        .lineLimit(1)
                }
                Spacer()
            }
            HStack(spacing: 10) {
                Button {
                    showShortcutsTutorial = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "list.number")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("3-Step Setup")
                    }
                    .font(DesignTokens.captionFont.weight(.medium))
                    .foregroundStyle(DesignTokens.inkPrimary)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
                    .liquidGlassControl()
                }
                Button {
                    isRunningShortcut = true
                    Task {
                        defer { isRunningShortcut = false }
                        if let result = await coordinator.exportForShortcuts(trigger: .runShortcut),
                           let url = ShortcutHealthExporter.runShortcutURL(jsonPayload: result.compactJsonString) {
                            openURL(url)
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        if isRunningShortcut {
                            ProgressView().controlSize(.mini).tint(DesignTokens.inkTertiary)
                        } else {
                            Image(systemName: "play.fill")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        Text(isRunningShortcut ? "Preparing…" : "Run Sync")
                    }
                    .frame(minHeight: 24)
                }
                .buttonStyle(IvoryActionButtonStyle(isDisabled: isRunningShortcut))
                .frame(minHeight: 44)
                .disabled(isRunningShortcut)
                Spacer()
            }
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel(glowTint: DesignTokens.signalTeal)
    }

    private var pairingHintBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "wave.3.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(DesignTokens.signalWarn)
                Text("Searching for your strap")
                    .font(DesignTokens.bodyMedium)
                    .foregroundStyle(DesignTokens.inkPrimary)
            }
            Text("If your strap doesn't appear, take it off and tap it firmly until the blue light flashes. Keep it close to your iPhone while pairing.")
                .font(DesignTokens.captionFont)
                .foregroundStyle(DesignTokens.inkSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(DesignTokens.panelPadding)
        .instrumentPanel()
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14))
                .foregroundStyle(DesignTokens.signalError)
                .padding(.top, 1)
            Text(message)
                .font(.footnote)
                .foregroundStyle(DesignTokens.signalError)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(DesignTokens.signalErrorSoft)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(DesignTokens.signalError.opacity(0.32), lineWidth: 1)
        )
    }
}

struct DashboardSyncBar: View {
    @EnvironmentObject private var coordinator: SyncCoordinator
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let stacked = dynamicTypeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                             : AnyLayout(HStackLayout(spacing: 12))
        layout {
            if coordinator.health.syncRoute == .shortcuts {
                Text("\(coordinator.liveCadence.label) live · Shortcuts export")
                    .font(.footnote)
                    .foregroundStyle(DesignTokens.inkSecondary)
            } else if let warning = coordinator.health.syncWarning {
                Text(warning)
                    .font(.footnote)
                    .foregroundStyle(DesignTokens.signalWarn)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    Text(lastSyncHeadline)
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(DesignTokens.inkPrimary)
                    Text(coordinator.health.authState == .authorized
                         ? "\(coordinator.liveCadence.label) live · \(coordinator.health.liveSamplesWrittenToday.formatted()) synced"
                         : "Apple Health sync is off")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(DesignTokens.inkTertiary)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            if !stacked { Spacer(minLength: 8) }
            Button {
                if coordinator.ble.state.isActive {
                    Task { await coordinator.syncNow() }
                } else {
                    coordinator.ble.startConnecting()
                }
            } label: {
                HStack(spacing: 6) {
                    if coordinator.isSyncing {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(DesignTokens.canvas)
                    }
                    Text(primaryActionTitle)
                        .font(.subheadline.weight(.medium))
                }
                .fixedSize(horizontal: !stacked, vertical: true)
                .frame(maxWidth: stacked ? .infinity : nil, minHeight: 24)
            }
            .buttonStyle(IvoryActionButtonStyle(isDisabled: coordinator.isSyncing))
            .disabled(coordinator.isSyncing)
        }
    }

    private var primaryActionTitle: String {
        if coordinator.isSyncing { return "Syncing" }
        if !coordinator.ble.state.isActive { return "Connect" }
        return coordinator.health.authState == .authorized ? "Sync Now" : "Refresh"
    }

    private var lastSyncHeadline: String {
        guard coordinator.health.authState == .authorized else { return "On this iPhone only" }
        if let ts = coordinator.health.lastSyncAt {
            return "Apple Health · \(ts.formatted(date: .omitted, time: .shortened))"
        }
        return "Waiting for first sync"
    }
}
