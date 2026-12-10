import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var coordinator: SyncCoordinator

    var body: some View {
        ScrollView {
            VStack(spacing: DesignTokens.sectionGap) {
                syncPreferencesPanel
                strapControlsPanel
                bevelChecklistPanel
                diagnosticLogPanel
                appVersionFooter
            }
            .padding(DesignTokens.pagePadding)
        }
        .background(AmbientGlassCanvas())
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.automatic, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
    }

    // MARK: - Sync Preferences

    private var syncPreferencesPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Live sync cadence")
                .font(DesignTokens.bodyMedium)
                .foregroundStyle(DesignTokens.inkPrimary)
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 10)

            Picker("Cadence", selection: $coordinator.liveCadence) {
                ForEach(SyncCoordinator.LiveCadence.allCases) { cadence in
                    Text(cadence.label).tag(cadence)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.bottom, 14)

            panelDivider

            Toggle(isOn: $coordinator.coexistWithWhoopApp) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Coexist with official WHOOP app")
                        .font(DesignTokens.bodyFont)
                        .foregroundStyle(DesignTokens.inkPrimary)
                    Text("Captures strap history passively without trimming flash so both WHOOP and Bevel get 100% of your sleep & vitals. Turn off only if you uninstall/stop using the WHOOP app.")
                        .font(DesignTokens.captionFont)
                        .foregroundStyle(DesignTokens.inkSecondary)
                }
            }
            .tint(DesignTokens.signalLive)
            .padding(16)

            panelDivider

            Toggle(isOn: $coordinator.includeSleep) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Export sleep stages")
                        .font(DesignTokens.bodyFont)
                        .foregroundStyle(DesignTokens.inkPrimary)
                    Text("Turn off if the official WHOOP app is already writing Sleep to Apple Health so Bevel never sees duplicates.")
                        .font(DesignTokens.captionFont)
                        .foregroundStyle(DesignTokens.inkSecondary)
                }
            }
            .tint(DesignTokens.signalLive)
            .padding(16)

            panelDivider

            Toggle(isOn: $coordinator.deepSleepHrvOnly) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("WHOOP-style Deep Sleep HRV")
                        .font(DesignTokens.bodyFont)
                        .foregroundStyle(DesignTokens.inkPrimary)
                    Text("Anchors overnight HRV to Deep sleep (matching WHOOP & Apple Watch baselines) while keeping daytime Stress live.")
                        .font(DesignTokens.captionFont)
                        .foregroundStyle(DesignTokens.inkSecondary)
                }
            }
            .tint(DesignTokens.signalLive)
            .padding(16)

            panelDivider

            Toggle(isOn: $coordinator.includeBodyTemp) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Export skin temp as Body Temperature")
                        .font(DesignTokens.bodyFont)
                        .foregroundStyle(DesignTokens.inkPrimary)
                    Text("Apple restricts Wrist Temperature to Apple Watch. Enable this and select Body Temperature in Bevel.")
                        .font(DesignTokens.captionFont)
                        .foregroundStyle(DesignTokens.inkSecondary)
                }
            }
            .tint(DesignTokens.signalLive)
            .padding(16)

            panelDivider

            Toggle(isOn: $coordinator.includeWorkouts) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Export auto-detected workouts")
                        .font(DesignTokens.bodyFont)
                        .foregroundStyle(DesignTokens.inkPrimary)
                    Text("Keep off if you use Apple Watch for workouts so activities don't duplicate in Apple Health.")
                        .font(DesignTokens.captionFont)
                        .foregroundStyle(DesignTokens.inkSecondary)
                }
            }
            .tint(DesignTokens.signalLive)
            .padding(16)

            panelDivider

            Toggle(isOn: Binding(
                get: { coordinator.monitor.lowBatteryAlertsEnabled },
                set: { coordinator.monitor.lowBatteryAlertsEnabled = $0 }
            )) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Low-battery alerts (20% / 10%)")
                        .font(DesignTokens.bodyFont)
                        .foregroundStyle(DesignTokens.inkPrimary)
                    Text("Notifies once per charge cycle so your strap never dies mid-sleep.")
                        .font(DesignTokens.captionFont)
                        .foregroundStyle(DesignTokens.inkSecondary)
                }
            }
            .tint(DesignTokens.signalLive)
            .padding(16)

            panelDivider

            Toggle(isOn: Binding(
                get: { coordinator.monitor.staleSyncAlertEnabled },
                set: { coordinator.monitor.staleSyncAlertEnabled = $0 }
            )) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Stale-sync alert (8h)")
                        .font(DesignTokens.bodyFont)
                        .foregroundStyle(DesignTokens.inkPrimary)
                    Text("Nudges you if no strap data arrives for 8 hours (for example after an iPhone reboot).")
                        .font(DesignTokens.captionFont)
                        .foregroundStyle(DesignTokens.inkSecondary)
                }
            }
            .tint(DesignTokens.signalLive)
            .padding(16)
        }
        .instrumentPanel()
    }

    // MARK: - Strap Controls

    private var strapControlsPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Strap connection")
                    .font(DesignTokens.bodyMedium)
                    .foregroundStyle(DesignTokens.inkPrimary)
                Spacer()
                HStack(spacing: 8) {
                    if let fw = coordinator.ble.firmwareVersion {
                        Text("fw \(fw)")
                            .font(DesignTokens.monoLogFont)
                            .foregroundStyle(DesignTokens.inkSecondary)
                    }
                    if let serial = coordinator.ble.serialNumber {
                        Text(serial)
                            .font(DesignTokens.monoLogFont)
                            .foregroundStyle(DesignTokens.inkTertiary)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)

            panelDivider

            HStack(spacing: 10) {
                Button {
                    coordinator.ble.scanForNewStrap()
                } label: {
                    Text("Re-pair strap")
                        .font(DesignTokens.bodyMedium)
                        .foregroundStyle(DesignTokens.inkPrimary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(DesignTokens.surfaceElevated, in: RoundedRectangle(cornerRadius: DesignTokens.controlRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignTokens.controlRadius, style: .continuous)
                                .strokeBorder(DesignTokens.hairlineStrong, lineWidth: 1)
                        )
                }

                Button(role: .destructive) {
                    coordinator.ble.disconnect(userInitiated: true)
                } label: {
                    Text("Disconnect")
                        .font(DesignTokens.bodyMedium)
                        .foregroundStyle(DesignTokens.signalError)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(DesignTokens.signalErrorMuted, in: RoundedRectangle(cornerRadius: DesignTokens.controlRadius, style: .continuous))
                }
            }
            .padding(16)
        }
        .instrumentPanel()
    }

    // MARK: - WHOOP 5.0 + Bevel Setup Checklist

    private var bevelChecklistPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("WHOOP 5.0 and Bevel setup")
                .font(DesignTokens.bodyMedium)
                .foregroundStyle(DesignTokens.inkPrimary)
                .padding(.horizontal, 16)
                .padding(.vertical, 14)

            panelDivider
            checklistRow("1. Free strap", "Force-quit the official WHOOP app, forget WHOOP in iOS Bluetooth settings, and tap the strap until its LEDs pulse blue.")
            panelDivider
            checklistRow("2. Bevel HRV", "Bevel → Data Sources → Heart Rate Variability → Apple Health → set HRV Method to RMSSD (reads our live Heartbeat Series) and Use Data From to Entire Sleep.")
            panelDivider
            checklistRow("3. Bevel Sleep", "Bevel → Data Sources → Sleep → Apple Health → Edit Priority → drag Whoop → Health to the top.")
            panelDivider
            checklistRow("4. Background sync", "Keep Background App Refresh enabled and leave this app in the app switcher so CoreBluetooth state restoration keeps live sync running overnight.")
        }
        .instrumentPanel()
    }

    private func checklistRow(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(DesignTokens.bodyMedium)
                .foregroundStyle(DesignTokens.inkPrimary)
            Text(detail)
                .font(DesignTokens.captionFont)
                .foregroundStyle(DesignTokens.inkSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: - Diagnostic Sync Log

    private var diagnosticLogPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Live sync log")
                    .font(DesignTokens.bodyMedium)
                    .foregroundStyle(DesignTokens.inkPrimary)
                Spacer()
                Text("\(coordinator.logs.count) events")
                    .font(DesignTokens.captionFont.monospacedDigit())
                    .foregroundStyle(DesignTokens.inkTertiary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)

            panelDivider

            if coordinator.logs.isEmpty {
                Text("No BLE or HealthKit events recorded yet.")
                    .font(DesignTokens.captionFont)
                    .foregroundStyle(DesignTokens.inkTertiary)
                    .padding(16)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(coordinator.logs.prefix(40), id: \.self) { line in
                        Text(line)
                            .font(DesignTokens.monoLogFont)
                            .foregroundStyle(DesignTokens.inkSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(16)
            }
        }
        .instrumentPanel()
    }

    private var appVersionFooter: some View {
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return Text("RelaySync v\(ver) (Build \(build))")
            .font(DesignTokens.monoLogFont)
            .foregroundStyle(DesignTokens.inkTertiary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.top, 4)
            .padding(.bottom, 12)
    }

    private var panelDivider: some View {
        Rectangle()
            .fill(DesignTokens.hairline)
            .frame(height: 1)
            .padding(.leading, 16)
    }
}
