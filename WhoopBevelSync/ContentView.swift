import SwiftUI

struct ContentView: View {
    @EnvironmentObject var coordinator: SyncCoordinator

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: DesignTokens.sectionGap) {
                    if coordinator.health.authState != .authorized {
                        healthPermissionBanner
                    }

                    if let hint = coordinator.ble.bondingHint {
                        bondingWarningBanner(hint)
                    }

                    if let err = coordinator.health.lastError {
                        errorBanner(err)
                    }

                    liveTelemetryStage
                    overnightBevelLedger
                    smartAlarmCard
                }
                .padding(DesignTokens.pagePadding)
            }
            .background(AmbientGlassCanvas())
            .navigationTitle("WHOOP 5.0")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
                    let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
                    Text("v\(ver) (\(build))")
                        .font(DesignTokens.monoLogFont)
                        .foregroundStyle(DesignTokens.inkTertiary)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        SettingsView()
                            .environmentObject(coordinator)
                    } label: {
                        Text("Settings")
                            .font(DesignTokens.bodyMedium)
                            .foregroundStyle(DesignTokens.inkPrimary)
                    }
                }
            }
        }
        .tint(DesignTokens.signalLive)
    }

    // MARK: - Live Telemetry Stage (Signature)

    private var liveTelemetryStage: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(coordinator.ble.state.label)
                    .font(DesignTokens.captionFont)
                    .foregroundStyle(coordinator.ble.state.isActive ? DesignTokens.signalLive : DesignTokens.inkSecondary)

                Spacer()

                if let battery = coordinator.ble.batteryPct {
                    Text("\(battery)% battery")
                        .font(DesignTokens.captionFont.monospacedDigit())
                        .foregroundStyle(DesignTokens.inkSecondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 16)

            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Heart rate")
                        .font(DesignTokens.captionFont)
                        .foregroundStyle(DesignTokens.inkSecondary)
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(coordinator.ble.liveHeartRate.map { "\($0)" } ?? "—")
                            .font(DesignTokens.liveHRFont)
                            .foregroundStyle(DesignTokens.inkPrimary)
                        Text("bpm")
                            .font(DesignTokens.bodyFont)
                            .foregroundStyle(DesignTokens.inkTertiary)
                    }
                }

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 12) {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("Beat variability (RMSSD)")
                            .font(DesignTokens.captionFont)
                            .foregroundStyle(DesignTokens.inkSecondary)
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(coordinator.rollingRmssdMs.map { String(format: "%.0f", $0) } ?? "—")
                                .font(DesignTokens.secondaryMetric)
                                .foregroundStyle(DesignTokens.inkPrimary)
                            Text("ms")
                                .font(DesignTokens.captionFont)
                                .foregroundStyle(DesignTokens.inkTertiary)
                        }
                    }

                    VStack(alignment: .trailing, spacing: 2) {
                        Text("Window variability (SDNN)")
                            .font(DesignTokens.captionFont)
                            .foregroundStyle(DesignTokens.inkSecondary)
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(coordinator.rollingSdnnMs.map { String(format: "%.0f", $0) } ?? "—")
                                .font(DesignTokens.secondaryMetric)
                                .foregroundStyle(DesignTokens.inkPrimary)
                            Text("ms")
                                .font(DesignTokens.captionFont)
                                .foregroundStyle(DesignTokens.inkTertiary)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 18)

            Rectangle()
                .fill(DesignTokens.hairline)
                .frame(height: 1)

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(syncStatusHeadline)
                        .font(DesignTokens.captionFont.monospacedDigit())
                        .foregroundStyle(DesignTokens.inkPrimary)
                    Text("\(coordinator.liveCadence.label) live, \(coordinator.health.liveSamplesWrittenToday) synced")
                        .font(DesignTokens.captionFont.monospacedDigit())
                        .foregroundStyle(DesignTokens.inkSecondary)
                        .lineLimit(1)
                }

                Spacer()

                if coordinator.ble.state.isActive {
                    Button {
                        Task { await coordinator.syncNow() }
                    } label: {
                        Text(coordinator.isSyncing ? "Syncing…" : "Sync now")
                            .font(DesignTokens.bodyMedium)
                            .foregroundStyle(DesignTokens.canvas)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                            .liquidGlassControl(tint: DesignTokens.signalLive)
                    }
                    .disabled(coordinator.isSyncing)
                } else {
                    Button {
                        coordinator.ble.startConnecting()
                    } label: {
                        Text("Connect")
                            .font(DesignTokens.bodyMedium)
                            .foregroundStyle(DesignTokens.canvas)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                            .liquidGlassControl(tint: DesignTokens.signalLive)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .instrumentPanel()
    }

    // MARK: - Overnight Bevel Ledger

    private var overnightBevelLedger: some View {
        let daily = coordinator.latestDaily
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Bevel overnight inputs")
                    .font(DesignTokens.bodyMedium)
                    .foregroundStyle(DesignTokens.inkPrimary)
                Spacer()
                if let lastFull = coordinator.health.lastFullWriteAt {
                    Text(lastFull.formatted(date: .omitted, time: .shortened))
                        .font(DesignTokens.captionFont.monospacedDigit())
                        .foregroundStyle(DesignTokens.inkSecondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)

            ledgerDivider

            ledgerRow(
                label: "Resting heart rate",
                value: daily?.restingHr.map { "\($0)" } ?? "—",
                unit: "bpm"
            )
            ledgerDivider
            ledgerRow(
                label: "Sleep duration",
                value: daily?.totalSleepMin.map { formatMinutes($0) } ?? "—",
                unit: ""
            )
            ledgerDivider
            ledgerRow(
                label: "Blood oxygen",
                value: daily?.spo2Pct.map { String(format: "%.1f%%", $0) } ?? "—",
                unit: ""
            )
            ledgerDivider
            ledgerRow(
                label: "Respiratory rate",
                value: daily?.respRateBpm.map { String(format: "%.1f", $0) } ?? "—",
                unit: "br/m"
            )
            ledgerDivider
            ledgerRow(
                label: "Steps today",
                value: daily?.steps.map { "\($0)" } ?? "—",
                unit: ""
            )
        }
        .instrumentPanel()
    }

    private func ledgerRow(label: String, value: String, unit: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(DesignTokens.bodyFont)
                .foregroundStyle(DesignTokens.inkSecondary)
            Spacer()
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value)
                    .font(DesignTokens.ledgerValue)
                    .foregroundStyle(value == "—" ? DesignTokens.inkTertiary : DesignTokens.inkPrimary)
                if !unit.isEmpty {
                    Text(unit)
                        .font(DesignTokens.captionFont)
                        .foregroundStyle(DesignTokens.inkTertiary)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }

    private var ledgerDivider: some View {
        Rectangle()
            .fill(DesignTokens.hairline)
            .frame(height: 1)
            .padding(.leading, 16)
    }

    // MARK: - Inline Actionable Banners

    private var healthPermissionBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Apple Health write access required")
                .font(DesignTokens.bodyMedium)
                .foregroundStyle(DesignTokens.inkPrimary)
            Text("Allow Heart Rate, Beat-to-Beat Heartbeat Series, HRV, Sleep, RHR, SpO₂, Respiratory Rate, Steps, and Workouts so Bevel receives live updates.")
                .font(DesignTokens.captionFont)
                .foregroundStyle(DesignTokens.inkSecondary)
            Button {
                Task { await coordinator.health.requestAuthorization() }
            } label: {
                Text("Authorize Apple Health")
                    .font(DesignTokens.bodyMedium)
                    .foregroundStyle(DesignTokens.canvas)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(DesignTokens.signalWarn, in: RoundedRectangle(cornerRadius: DesignTokens.controlRadius, style: .continuous))
            }
        }
        .padding(16)
        .background(DesignTokens.signalWarnMuted, in: RoundedRectangle(cornerRadius: DesignTokens.cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.cornerRadius, style: .continuous)
                .strokeBorder(DesignTokens.signalWarn.opacity(0.35), lineWidth: 1)
        )
    }

    private func bondingWarningBanner(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("WHOOP 5.0 pairing needed")
                .font(DesignTokens.bodyMedium)
                .foregroundStyle(DesignTokens.signalWarn)
            Text(message)
                .font(DesignTokens.captionFont)
                .foregroundStyle(DesignTokens.inkPrimary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(DesignTokens.signalWarnMuted, in: RoundedRectangle(cornerRadius: DesignTokens.cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.cornerRadius, style: .continuous)
                .strokeBorder(DesignTokens.signalWarn.opacity(0.35), lineWidth: 1)
        )
    }

    private func errorBanner(_ message: String) -> some View {
        Text(message)
            .font(DesignTokens.captionFont)
            .foregroundStyle(DesignTokens.signalError)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(DesignTokens.signalErrorMuted, in: RoundedRectangle(cornerRadius: DesignTokens.cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.cornerRadius, style: .continuous)
                    .strokeBorder(DesignTokens.signalError.opacity(0.35), lineWidth: 1)
            )
    }

    // MARK: - Smart Alarm Card

    private var smartAlarmCard: some View {
        NavigationLink {
            SmartAlarmView(alarm: coordinator.alarm)
                .environmentObject(coordinator)
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Smart haptic alarm")
                        .font(DesignTokens.captionFont)
                        .foregroundStyle(DesignTokens.inkSecondary)

                    if let next = coordinator.alarm.nextWake() {
                        let day = next.latestWake.formatted(.dateTime.weekday(.abbreviated))
                        let end = next.latestWake.formatted(date: .omitted, time: .shortened)
                        let window = next.smartWindowMinutes > 0
                            ? "\(next.windowStart.formatted(date: .omitted, time: .shortened))–\(end)"
                            : end
                        Text("\(next.kind.rawValue) · \(day) \(window)")
                            .font(DesignTokens.bodyMedium.monospacedDigit())
                            .foregroundStyle(DesignTokens.inkPrimary)
                    } else {
                        Text("Off · Tap to set weekday & weekend alarms")
                            .font(DesignTokens.bodyFont)
                            .foregroundStyle(DesignTokens.inkTertiary)
                    }
                }

                Spacer()

                if coordinator.alarm.isRinging {
                    Text("Buzzing")
                        .font(DesignTokens.captionFont)
                        .foregroundStyle(DesignTokens.signalLive)
                } else if coordinator.alarm.strapArmedFor != nil {
                    Text("Armed")
                        .font(DesignTokens.captionFont)
                        .foregroundStyle(DesignTokens.signalLive)
                }

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DesignTokens.inkTertiary)
            }
            .padding(16)
            .instrumentPanel()
        }
        .buttonStyle(.plain)
    }

    // MARK: - Formatting

    private var syncStatusHeadline: String {
        if let last = coordinator.health.lastLiveWriteAt {
            return "Last Apple Health push \(last.formatted(date: .omitted, time: .standard))"
        }
        return "Waiting for live strap samples"
    }

    private func formatMinutes(_ minutes: Double) -> String {
        let total = Int(minutes.rounded())
        return "\(total / 60)h \(total % 60)m"
    }
}
