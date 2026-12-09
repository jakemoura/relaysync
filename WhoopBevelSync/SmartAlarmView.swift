import SwiftUI

struct SmartAlarmView: View {
    @EnvironmentObject var coordinator: SyncCoordinator
    @ObservedObject var alarm: SmartAlarmController

    var body: some View {
        ScrollView {
            VStack(spacing: DesignTokens.sectionGap) {
                statusAndTestPanel
                schedulePanel(
                    title: "Weekdays",
                    subtitle: "Monday – Friday",
                    schedule: $alarm.weekdayAlarm
                )
                schedulePanel(
                    title: "Weekends",
                    subtitle: "Saturday – Sunday",
                    schedule: $alarm.weekendAlarm
                )
                intensityPanel
                hapticClockPanel
                howItWorksFooter
            }
            .padding(DesignTokens.pagePadding)
        }
        .background(AmbientGlassCanvas())
        .navigationTitle("Smart Alarm")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
    }

    // MARK: - Status & Test Controls

    private var statusAndTestPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Next haptic wake")
                        .font(DesignTokens.captionFont)
                        .foregroundStyle(DesignTokens.inkSecondary)

                    if let next = alarm.nextWake() {
                        Text(nextWakeSummary(next))
                            .font(DesignTokens.secondaryMetric)
                            .foregroundStyle(DesignTokens.inkPrimary)
                    } else {
                        Text("Off")
                            .font(DesignTokens.secondaryMetric)
                            .foregroundStyle(DesignTokens.inkTertiary)
                    }
                }

                Spacer()

                if alarm.isRinging {
                    Text("Buzzing")
                        .font(DesignTokens.captionFont)
                        .foregroundStyle(DesignTokens.signalLive)
                } else if let armed = alarm.strapArmedFor {
                    Text("RTC \(armed.formatted(date: .omitted, time: .shortened))")
                        .font(DesignTokens.monoLogFont)
                        .foregroundStyle(DesignTokens.signalLive)
                } else if alarm.nextWake() != nil {
                    Text("Pending BLE")
                        .font(DesignTokens.monoLogFont)
                        .foregroundStyle(DesignTokens.inkTertiary)
                }
            }
            .padding(16)

            if let note = alarm.lastWakeNote {
                Text(note)
                    .font(DesignTokens.monoLogFont)
                    .foregroundStyle(DesignTokens.inkSecondary)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
            }

            Rectangle()
                .fill(DesignTokens.hairline)
                .frame(height: 1)

            HStack(spacing: 10) {
                Button {
                    alarm.testBuzz()
                } label: {
                    Text("Test Buzz")
                        .font(DesignTokens.bodyMedium)
                        .foregroundStyle(coordinator.ble.isReadyForCommands ? DesignTokens.inkPrimary : DesignTokens.inkTertiary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(DesignTokens.surfaceElevated, in: RoundedRectangle(cornerRadius: DesignTokens.controlRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignTokens.controlRadius, style: .continuous)
                                .strokeBorder(DesignTokens.hairlineStrong, lineWidth: 1)
                        )
                }
                .disabled(!coordinator.ble.isReadyForCommands)

                Button {
                    alarm.stopAlarm()
                } label: {
                    Text("Stop Haptics")
                        .font(DesignTokens.bodyMedium)
                        .foregroundStyle(alarm.isRinging ? DesignTokens.signalError : DesignTokens.inkSecondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(
                            alarm.isRinging ? DesignTokens.signalErrorMuted : DesignTokens.surfaceElevated,
                            in: RoundedRectangle(cornerRadius: DesignTokens.controlRadius, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignTokens.controlRadius, style: .continuous)
                                .strokeBorder(alarm.isRinging ? DesignTokens.signalError.opacity(0.4) : DesignTokens.hairlineStrong, lineWidth: 1)
                        )
                }
                .disabled(!coordinator.ble.isReadyForCommands)
            }
            .padding(16)
        }
        .instrumentPanel()
    }

    // MARK: - Schedule Card (Weekday / Weekend)

    private func schedulePanel(
        title: String,
        subtitle: String,
        schedule: Binding<SmartAlarmController.AlarmSchedule>
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Toggle(isOn: schedule.enabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(DesignTokens.bodyMedium)
                        .foregroundStyle(DesignTokens.inkPrimary)
                    Text(subtitle)
                        .font(DesignTokens.captionFont)
                        .foregroundStyle(DesignTokens.inkSecondary)
                }
            }
            .tint(DesignTokens.signalLive)
            .padding(16)

            if schedule.wrappedValue.enabled {
                Rectangle()
                    .fill(DesignTokens.hairline)
                    .frame(height: 1)

                HStack {
                    Text("Latest wake")
                        .font(DesignTokens.bodyFont)
                        .foregroundStyle(DesignTokens.inkSecondary)
                    Spacer()
                    DatePicker(
                        "Latest wake",
                        selection: schedule.timeDate,
                        displayedComponents: .hourAndMinute
                    )
                    .labelsHidden()
                    .colorScheme(.dark)
                    .tint(DesignTokens.signalLive)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                Rectangle()
                    .fill(DesignTokens.hairline)
                    .frame(height: 1)

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Smart wake window")
                            .font(DesignTokens.captionFont)
                            .foregroundStyle(DesignTokens.inkSecondary)
                        Spacer()
                        Text(windowRangeLabel(schedule.wrappedValue))
                            .font(DesignTokens.monoLogFont)
                            .foregroundStyle(DesignTokens.inkPrimary)
                    }

                    Picker("Window", selection: schedule.smartWindowMinutes) {
                        ForEach(SmartAlarmController.smartWindowOptions, id: \.self) { mins in
                            Text(mins == 0 ? "Exact" : "\(mins)m").tag(mins)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                .padding(16)
            }
        }
        .instrumentPanel()
    }

    // MARK: - Intensity

    private var intensityPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Vibration strength")
                .font(DesignTokens.bodyMedium)
                .foregroundStyle(DesignTokens.inkPrimary)

            Picker("Intensity", selection: $alarm.intensity) {
                ForEach(SmartAlarmController.BuzzIntensity.allCases) { level in
                    Text(level.label).tag(level)
                }
            }
            .pickerStyle(.segmented)
        }
        .padding(16)
        .instrumentPanel()
    }

    private var hapticClockPanel: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Haptic clock")
                    .font(DesignTokens.bodyMedium)
                    .foregroundStyle(DesignTokens.inkPrimary)
                Text("Buzzes the time on your wrist in the dark (long = tens, short = units).")
                    .font(DesignTokens.captionFont)
                    .foregroundStyle(DesignTokens.inkSecondary)
            }
            Spacer()
            Button {
                alarm.buzzCurrentTime()
            } label: {
                Text("Buzz Time")
                    .font(DesignTokens.captionFont.weight(.semibold))
                    .foregroundStyle(coordinator.ble.isReadyForCommands ? DesignTokens.inkPrimary : DesignTokens.inkTertiary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(DesignTokens.surfaceElevated, in: RoundedRectangle(cornerRadius: DesignTokens.controlRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.controlRadius, style: .continuous)
                            .strokeBorder(DesignTokens.hairlineStrong, lineWidth: 1)
                    )
            }
            .disabled(!coordinator.ble.isReadyForCommands)
        }
        .padding(16)
        .instrumentPanel()
    }

    private var howItWorksFooter: some View {
        Text("RelaySync arms your strap's hardware clock for your latest wake time as a fail-safe, and watches live overnight HR inside the smart window to wake you gently as you surface into light sleep.")
            .font(DesignTokens.captionFont)
            .foregroundStyle(DesignTokens.inkTertiary)
            .padding(.horizontal, 4)
    }

    // MARK: - Formatting

    private func nextWakeSummary(_ next: SmartAlarmController.NextWake) -> String {
        let dayStr = next.latestWake.formatted(.dateTime.weekday(.abbreviated))
        let endStr = next.latestWake.formatted(date: .omitted, time: .shortened)
        if next.smartWindowMinutes > 0 {
            let startStr = next.windowStart.formatted(date: .omitted, time: .shortened)
            return "\(dayStr) · \(startStr)–\(endStr)"
        }
        return "\(dayStr) · \(endStr)"
    }

    private func windowRangeLabel(_ s: SmartAlarmController.AlarmSchedule) -> String {
        let end = s.timeDate
        if s.smartWindowMinutes == 0 {
            return end.formatted(date: .omitted, time: .shortened)
        }
        let start = end.addingTimeInterval(-Double(s.smartWindowMinutes * 60))
        return "\(start.formatted(date: .omitted, time: .shortened))–\(end.formatted(date: .omitted, time: .shortened))"
    }
}
