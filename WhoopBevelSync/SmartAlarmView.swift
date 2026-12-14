import SwiftUI
import UIKit

struct SmartAlarmView: View {
    @EnvironmentObject var coordinator: SyncCoordinator

    var initiallyExpandCustom: Bool = false

    @State private var showCustomComposer = false
    @State private var customLabel = ""
    @State private var customDate: Date = SmartAlarmPlanner.nextOccurrence(hour: 6, minute: 0)
    @State private var customSmartWindow: Int = 0

    var body: some View {
        ScrollView {
            VStack(spacing: DesignTokens.sectionGap) {
                statusCard
                adHocAlarmsCard
                scheduleCard(
                    title: "Weekday alarm",
                    subtitle: "Monday – Friday",
                    schedule: Binding(
                        get: { coordinator.alarm.weekdayAlarm },
                        set: { coordinator.alarm.weekdayAlarm = $0 }
                    )
                )
                scheduleCard(
                    title: "Weekend alarm",
                    subtitle: "Saturday – Sunday",
                    schedule: Binding(
                        get: { coordinator.alarm.weekendAlarm },
                        set: { coordinator.alarm.weekendAlarm = $0 }
                    )
                )
                intensityCard
                hapticClockCard
                howItWorksCard
            }
            .padding(.horizontal, DesignTokens.pagePadding)
            .padding(.top, 10)
            .padding(.bottom, 28)
        }
        .background(AmbientGlassCanvas())
        .navigationTitle("Smart Alarm")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.automatic, for: .navigationBar)
        .onAppear {
            if initiallyExpandCustom && !showCustomComposer {
                showCustomComposer = true
            }
        }
    }

    // MARK: - Active Status & Controls

    private var statusCard: some View {
        let next = coordinator.alarm.nextWake()

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(next == nil ? "Alarm off" : "Next haptic wake")
                        .font(DesignTokens.captionFont)
                        .foregroundStyle(DesignTokens.inkSecondary)

                    if let next {
                        Text(nextWakeHeadline(next))
                            .font(.system(size: 20, weight: .medium).monospacedDigit())
                            .foregroundStyle(DesignTokens.inkPrimary)
                        Text(nextWakeSubtitle(next))
                            .font(DesignTokens.captionFont.monospacedDigit())
                            .foregroundStyle(DesignTokens.inkSecondary)
                    } else {
                        Text("No alarms enabled")
                            .font(.system(size: 19, weight: .medium))
                            .foregroundStyle(DesignTokens.inkTertiary)
                    }
                }
                Spacer()
                if coordinator.alarm.strapArmedFor != nil {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(DesignTokens.signalLive)
                            .frame(width: 6, height: 6)
                        Text("On Strap")
                            .font(DesignTokens.microFont)
                            .foregroundStyle(DesignTokens.signalLive)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(DesignTokens.signalLiveSoft))
                }
            }

            if let note = coordinator.alarm.lastWakeNote {
                Text(note)
                    .font(DesignTokens.microFont)
                    .foregroundStyle(DesignTokens.inkTertiary)
            }

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            HStack(spacing: 10) {
                Button {
                    _ = coordinator.alarm.testBuzz()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "waveform")
                            .font(.system(size: 13, weight: .medium))
                        Text("Test Buzz")
                    }
                }
                .buttonStyle(IvoryActionButtonStyle(isDisabled: !coordinator.ble.isReadyForCommands))
                .disabled(!coordinator.ble.isReadyForCommands)

                if coordinator.alarm.canStopHaptics {
                    Button {
                        coordinator.alarm.stopAlarm()
                    } label: {
                        Text("Stop")
                            .font(DesignTokens.bodyMedium)
                            .foregroundStyle(DesignTokens.signalError)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .liquidGlassControl(
                                tint: DesignTokens.signalErrorSoft,
                                borderTint: DesignTokens.signalError.opacity(0.35)
                            )
                    }
                } else {
                    Button {
                        coordinator.alarm.syncAlarmToStrap()
                    } label: {
                        Text("Sync to Strap")
                            .font(DesignTokens.captionFont.weight(.medium))
                            .foregroundStyle(
                                coordinator.ble.isReadyForCommands ? DesignTokens.inkPrimary : DesignTokens.inkTertiary
                            )
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .liquidGlassControl()
                    }
                    .disabled(!coordinator.ble.isReadyForCommands)
                }

                Spacer()
            }
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel(glowTint: next != nil ? DesignTokens.signalWarn : nil)
    }

    // MARK: - One-Time Alarms

    private var adHocAlarmsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("One-time alarms")
                        .font(DesignTokens.sectionTitle)
                        .foregroundStyle(DesignTokens.inkPrimary)
                    Text("Quick timers & single wakes · Auto-disarm after firing")
                        .font(DesignTokens.microFont)
                        .foregroundStyle(DesignTokens.inkTertiary)
                }
                Spacer()
            }

            // 4-column quick presets + Custom composer toggle
            HStack(spacing: 8) {
                presetPill(title: "20m Nap", icon: "moon.zzz", tint: DesignTokens.signalMoon) {
                    coordinator.alarm.addQuickAdHocAlarm(minutes: 20, label: "20m Nap")
                }
                presetPill(title: "45m", icon: "timer", tint: DesignTokens.signalCool) {
                    coordinator.alarm.addQuickAdHocAlarm(minutes: 45, label: "45m Timer")
                }
                presetPill(title: "60m", icon: "clock", tint: DesignTokens.signalTeal) {
                    coordinator.alarm.addQuickAdHocAlarm(minutes: 60, label: "60m Timer")
                }
                presetPill(
                    title: showCustomComposer ? "Close" : "Custom",
                    icon: showCustomComposer ? "xmark" : "plus",
                    tint: DesignTokens.signalWarn,
                    highlighted: showCustomComposer
                ) {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        if !showCustomComposer {
                            customDate = defaultCustomDate()
                        }
                        showCustomComposer.toggle()
                    }
                }
            }

            // Inline Custom Ad-Hoc Composer (no extra modal required)
            if showCustomComposer {
                VStack(alignment: .leading, spacing: 12) {
                    Rectangle().fill(DesignTokens.hairline).frame(height: 1)

                    TextField("Label (e.g. Early shift, Flight, Nap)", text: $customLabel)
                        .font(DesignTokens.bodyFont)
                        .foregroundStyle(DesignTokens.inkPrimary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(DesignTokens.surfaceWell)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(DesignTokens.hairlineStrong, lineWidth: 1)
                        )

                    DatePicker(
                        "Wake time",
                        selection: $customDate,
                        in: Date()...,
                        displayedComponents: [.date, .hourAndMinute]
                    )
                    .font(DesignTokens.bodyFont)
                    .foregroundStyle(DesignTokens.inkPrimary)
                    .tint(DesignTokens.signalWarn)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Smart wake window")
                            .font(DesignTokens.microFont)
                            .foregroundStyle(DesignTokens.inkSecondary)
                        Picker("Smart window", selection: $customSmartWindow) {
                            ForEach(SmartAlarmController.smartWindowOptions, id: \.self) { mins in
                                Text(mins == 0 ? "Exact" : "\(mins) min").tag(mins)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    HStack(spacing: 10) {
                        Button {
                            coordinator.alarm.addOneTimeAlarm(
                                label: customLabel,
                                fireDate: customDate,
                                smartWindowMinutes: customSmartWindow
                            )
                            customLabel = ""
                            customSmartWindow = 0
                            withAnimation(.easeInOut(duration: 0.2)) {
                                showCustomComposer = false
                            }
                        } label: {
                            Text("Add Alarm")
                        }
                        .buttonStyle(IvoryActionButtonStyle())

                        Button("Cancel") {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                showCustomComposer = false
                            }
                        }
                        .font(DesignTokens.captionFont.weight(.medium))
                        .foregroundStyle(DesignTokens.inkSecondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)

                        Spacer()
                    }
                    .padding(.top, 2)
                }
            }

            // Saved One-Time Alarms List
            if !coordinator.alarm.oneTimeAlarms.isEmpty {
                Rectangle().fill(DesignTokens.hairline).frame(height: 1)

                VStack(spacing: 0) {
                    ForEach(Array(coordinator.alarm.oneTimeAlarms.enumerated()), id: \.element.id) { idx, item in
                        if idx > 0 {
                            Rectangle().fill(DesignTokens.hairline).frame(height: 1)
                        }
                        oneTimeAlarmRow(item)
                    }
                }
            }
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel()
    }

    private func presetPill(
        title: String,
        icon: String,
        tint: Color,
        highlighted: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(highlighted ? DesignTokens.inkPrimary : DesignTokens.inkSecondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(highlighted ? tint.opacity(0.16) : Color.white.opacity(0.035))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(highlighted ? tint.opacity(0.45) : DesignTokens.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func oneTimeAlarmRow(_ item: SmartAlarmController.OneTimeAlarm) -> some View {
        let isPast = item.fireDate <= Date()
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.displayLabel)
                        .font(DesignTokens.bodyMedium)
                        .foregroundStyle(item.enabled ? DesignTokens.inkPrimary : DesignTokens.inkTertiary)
                    if item.smartWindowMinutes > 0 {
                        Text("\(item.smartWindowMinutes)m smart")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(DesignTokens.signalTeal)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(DesignTokens.signalTealSoft))
                    }
                }
                HStack(spacing: 6) {
                    Text(formatOneTimeDate(item.fireDate))
                        .font(DesignTokens.captionFont.monospacedDigit())
                        .foregroundStyle(DesignTokens.inkSecondary)
                    if item.enabled && !isPast {
                        Text("·")
                            .foregroundStyle(DesignTokens.inkTertiary)
                        Text(item.fireDate, style: .relative)
                            .font(DesignTokens.microFont.monospacedDigit())
                            .foregroundStyle(DesignTokens.signalWarn)
                    }
                }
            }

            Spacer()

            Toggle("", isOn: Binding(
                get: { item.enabled },
                set: { coordinator.alarm.toggleOneTimeAlarm(id: item.id, enabled: $0) }
            ))
            .labelsHidden()
            .tint(DesignTokens.signalWarn)

            Button {
                coordinator.alarm.deleteOneTimeAlarm(id: item.id)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(DesignTokens.inkTertiary)
                    .frame(width: 34, height: 34)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Delete \(item.displayLabel)")
        }
        .padding(.vertical, 10)
    }

    private func formatOneTimeDate(_ date: Date) -> String {
        let timeStr = date.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(date) {
            return "Today · \(timeStr)"
        }
        if Calendar.current.isDateInTomorrow(date) {
            return "Tomorrow · \(timeStr)"
        }
        return "\(date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())) · \(timeStr)"
    }

    private func defaultCustomDate() -> Date {
        let now = Date()
        let cal = Calendar.current
        // Default to 1 hour from now rounded to nearest 5 minutes
        let plusHour = now.addingTimeInterval(3600)
        var comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: plusHour)
        let m = comps.minute ?? 0
        comps.minute = ((m + 4) / 5) * 5
        comps.second = 0
        return cal.date(from: comps) ?? plusHour
    }

    // MARK: - Recurring Weekday / Weekend Schedule Card

    private func scheduleCard(
        title: String,
        subtitle: String,
        schedule: Binding<SmartAlarmController.AlarmSchedule>
    ) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(DesignTokens.sectionTitle)
                        .foregroundStyle(DesignTokens.inkPrimary)
                    Text(subtitle)
                        .font(DesignTokens.microFont)
                        .foregroundStyle(DesignTokens.inkTertiary)
                }
                Spacer()
                Toggle("", isOn: schedule.enabled)
                    .labelsHidden()
                    .tint(DesignTokens.signalLive)
            }

            if schedule.wrappedValue.enabled {
                Rectangle().fill(DesignTokens.hairline).frame(height: 1)

                DatePicker(
                    "Latest wake time",
                    selection: schedule.timeDate,
                    displayedComponents: .hourAndMinute
                )
                .font(DesignTokens.bodyFont)
                .foregroundStyle(DesignTokens.inkPrimary)
                .tint(DesignTokens.signalTeal)

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Smart wake window")
                            .font(DesignTokens.captionFont)
                            .foregroundStyle(DesignTokens.inkSecondary)
                        Spacer()
                        Text(windowSummary(schedule.wrappedValue))
                            .font(DesignTokens.microFont.monospacedDigit())
                            .foregroundStyle(DesignTokens.signalTeal)
                    }

                    Picker("Smart window", selection: schedule.smartWindowMinutes) {
                        ForEach(SmartAlarmController.smartWindowOptions, id: \.self) { mins in
                            Text(mins == 0 ? "Exact" : "\(mins) min").tag(mins)
                        }
                    }
                    .pickerStyle(.segmented)
                }
            }
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel()
    }

    private func windowSummary(_ s: SmartAlarmController.AlarmSchedule) -> String {
        let end = s.timeDate
        if s.smartWindowMinutes == 0 {
            return "Exact at \(end.formatted(date: .omitted, time: .shortened))"
        }
        let start = end.addingTimeInterval(-Double(s.smartWindowMinutes * 60))
        return "\(start.formatted(date: .omitted, time: .shortened)) – \(end.formatted(date: .omitted, time: .shortened))"
    }

    // MARK: - Vibration Intensity

    private var intensityCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Vibration strength")
                .font(DesignTokens.sectionTitle)
                .foregroundStyle(DesignTokens.inkPrimary)

            Picker(
                "Vibration strength",
                selection: Binding(
                    get: { coordinator.alarm.intensity },
                    set: { coordinator.alarm.intensity = $0 }
                )
            ) {
                ForEach(SmartAlarmController.BuzzIntensity.allCases) { level in
                    Text(level.label).tag(level)
                }
            }
            .pickerStyle(.segmented)

            Text("Applied when RelaySync triggers smart wake windows or one-time alarms over Bluetooth.")
                .font(DesignTokens.microFont)
                .foregroundStyle(DesignTokens.inkTertiary)
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel()
    }

    // MARK: - Haptic Clock

    private var hapticClockCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Haptic clock")
                        .font(DesignTokens.sectionTitle)
                        .foregroundStyle(DesignTokens.inkPrimary)
                    Text("Buzzes the current 12-hour time on your wrist without looking at a screen.")
                        .font(DesignTokens.microFont)
                        .foregroundStyle(DesignTokens.inkTertiary)
                }
                Spacer(minLength: 10)
                Button {
                    coordinator.alarm.buzzCurrentTime()
                } label: {
                    Text("Buzz Time")
                        .font(DesignTokens.captionFont.weight(.medium))
                        .foregroundStyle(
                            coordinator.ble.isReadyForCommands ? DesignTokens.inkPrimary : DesignTokens.inkTertiary
                        )
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .liquidGlassControl()
                }
                .disabled(!coordinator.ble.isReadyForCommands || coordinator.alarm.isRinging)
            }
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel()
    }

    // MARK: - How It Works

    private var howItWorksCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Two-layer wrist wake")
                .font(DesignTokens.sectionTitle)
                .foregroundStyle(DesignTokens.inkPrimary)
            Text("1. Built-in strap clock backup: RelaySync saves your earliest upcoming alarm directly onto your WHOOP strap so it still buzzes even if your iPhone disconnects or pauses the app overnight.")
                .font(DesignTokens.captionFont)
                .foregroundStyle(DesignTokens.inkSecondary)
            Text("2. Smart light-sleep window: When a smart window is enabled, RelaySync watches your live heart rate rise above your overnight baseline and wakes you smoothly during light sleep.")
                .font(DesignTokens.captionFont)
                .foregroundStyle(DesignTokens.inkSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(DesignTokens.panelPadding)
        .instrumentPanel()
    }

    private func nextWakeHeadline(_ wake: SmartAlarmController.NextWake) -> String {
        let day: String
        if Calendar.current.isDateInToday(wake.latestWake) {
            day = "Today"
        } else if Calendar.current.isDateInTomorrow(wake.latestWake) {
            day = "Tomorrow"
        } else {
            day = wake.latestWake.formatted(.dateTime.weekday(.wide))
        }
        return "\(wake.displayTitle) · \(day)"
    }

    private func nextWakeSubtitle(_ wake: SmartAlarmController.NextWake) -> String {
        let end = wake.latestWake.formatted(date: .omitted, time: .shortened)
        if wake.smartWindowMinutes > 0 {
            let start = wake.windowStart.formatted(date: .omitted, time: .shortened)
            return "Smart window \(start) – \(end)"
        }
        return "Exact wake at \(end)"
    }
}
