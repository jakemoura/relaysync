import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var coordinator: SyncCoordinator
    @State private var showDisconnectConfirm = false

    private var appVersionLabel: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "v\(short) (Build \(build))"
    }

    private var bundleIdLabel: String {
        Bundle.main.bundleIdentifier ?? "com.relaysync.app"
    }

    var body: some View {
        ScrollView {
            VStack(spacing: DesignTokens.sectionGap) {
                strapSection
                syncPreferencesSection
                notificationsSection
                bevelSetupSection
                syncLogSection
                aboutSection
            }
            .padding(.horizontal, DesignTokens.pagePadding)
            .padding(.top, 10)
            .padding(.bottom, 28)
        }
        .background(AmbientGlassCanvas())
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.automatic, for: .navigationBar)
        .confirmationDialog(
            "Forget and disconnect this strap?",
            isPresented: $showDisconnectConfirm,
            titleVisibility: .visible
        ) {
            Button("Forget Strap", role: .destructive) {
                coordinator.ble.forgetStrap()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Local Apple Health data already written will stay intact.")
        }
    }

    // MARK: - Strap & BLE

    private var strapSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Strap")
                .font(DesignTokens.sectionTitle)
                .foregroundStyle(DesignTokens.inkPrimary)

            infoRow("Device", coordinator.ble.connectedDeviceName ?? "Not paired")
            infoRow("State", coordinator.ble.state.label)
            infoRow("Firmware", coordinator.ble.firmwareVersion ?? "—", mono: true)
            infoRow("Hardware", coordinator.ble.hardwareVersion ?? "—", mono: true)
            infoRow("Strap clock", coordinator.ble.strapClockOffsetSec.map { "\($0)s offset" } ?? "—", mono: true)
            infoRow("History pull", "\(coordinator.ble.historyRecordsPulled.formatted()) records", mono: true)
            infoRow("Stored (24h)", "\(coordinator.diagHR24h.formatted()) HR · \(coordinator.diagRR24h.formatted()) RR", mono: true)
            infoRow("Battery", coordinator.ble.batteryPct.map { "\($0)%" } ?? "—", mono: true)

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            HStack(spacing: 10) {
                Button {
                    coordinator.ble.start()
                } label: {
                    Text(coordinator.ble.state.isActive ? "Reconnect" : "Scan & Connect")
                        .font(DesignTokens.captionFont.weight(.medium))
                        .foregroundStyle(DesignTokens.inkPrimary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .liquidGlassControl()
                }

                Spacer()

                if coordinator.ble.connectedDeviceName != nil {
                    Button("Forget Strap", role: .destructive) {
                        showDisconnectConfirm = true
                    }
                    .font(DesignTokens.captionFont.weight(.medium))
                    .foregroundStyle(DesignTokens.signalError)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .liquidGlassControl(
                        tint: DesignTokens.signalErrorSoft,
                        borderTint: DesignTokens.signalError.opacity(0.32)
                    )
                }
            }
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel()
    }

    // MARK: - Sync & Coexistence Preferences

    private var syncPreferencesSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Apple Health & Bevel sync")
                .font(DesignTokens.sectionTitle)
                .foregroundStyle(DesignTokens.inkPrimary)

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Live sync cadence")
                        .font(DesignTokens.bodyFont)
                        .foregroundStyle(DesignTokens.inkPrimary)
                    Spacer()
                    Text(coordinator.liveCadenceLabel)
                        .font(DesignTokens.microFont.monospacedDigit())
                        .foregroundStyle(DesignTokens.signalTeal)
                }
                Picker("Live sync cadence", selection: $coordinator.liveSyncIntervalSec) {
                    Text("1 min").tag(60)
                    Text("5 min").tag(300)
                    Text("15 min").tag(900)
                }
                .pickerStyle(.segmented)
                Text("Controls how often live heart rate and R-R heartbeat series flush to Apple Health while connected.")
                    .font(DesignTokens.microFont)
                    .foregroundStyle(DesignTokens.inkTertiary)
            }

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: $coordinator.coexistWithOfficialWhoopApp) {
                    Text("Coexist with official WHOOP app")
                        .font(DesignTokens.bodyFont)
                        .foregroundStyle(DesignTokens.inkPrimary)
                }
                .tint(DesignTokens.signalLive)
                Text("When ON (recommended if you keep the official WHOOP app), RelaySync never advances the strap's flash trim cursor so the official WHOOP app still receives every overnight record. Turn OFF only if you stop using the official WHOOP app.")
                    .font(DesignTokens.microFont)
                    .foregroundStyle(DesignTokens.inkTertiary)
            }

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: $coordinator.exportSleepToHealth) {
                    Text("Export sleep stages to Apple Health")
                        .font(DesignTokens.bodyFont)
                        .foregroundStyle(DesignTokens.inkPrimary)
                }
                .tint(DesignTokens.signalLive)
                Text("Keep ON to feed Bevel live from RelaySync as your primary sleep source, or turn OFF if you want the official WHOOP app to be the sole sleep writer.")
                    .font(DesignTokens.microFont)
                    .foregroundStyle(DesignTokens.inkTertiary)
            }

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: $coordinator.deepSleepHrvOnly) {
                    Text("WHOOP-style Deep Sleep HRV")
                        .font(DesignTokens.bodyFont)
                        .foregroundStyle(DesignTokens.inkPrimary)
                }
                .tint(DesignTokens.signalLive)
                Text("Exports overnight HRV during slow-wave Deep Sleep (or the calmest 30% of HR-only sleep) so Bevel's overnight HRV tracks WHOOP's baseline without REM spikes. Daytime Stress HRV stays continuous.")
                    .font(DesignTokens.microFont)
                    .foregroundStyle(DesignTokens.inkTertiary)
            }

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: $coordinator.exportWorkoutsToHealth) {
                    Text("Export auto-detected workouts")
                        .font(DesignTokens.bodyFont)
                        .foregroundStyle(DesignTokens.inkPrimary)
                }
                .tint(DesignTokens.signalLive)
                Text("Keep OFF when recording workouts on Apple Watch to avoid duplicate sessions in Bevel and Apple Fitness.")
                    .font(DesignTokens.microFont)
                    .foregroundStyle(DesignTokens.inkTertiary)
            }

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            HStack(spacing: 10) {
                Button {
                    coordinator.resyncLast14Days()
                } label: {
                    Text("Rescore & Backfill 14 Days")
                        .font(DesignTokens.captionFont.weight(.medium))
                        .foregroundStyle(coordinator.isSyncing ? DesignTokens.inkTertiary : DesignTokens.inkPrimary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .liquidGlassControl()
                }
                .disabled(coordinator.isSyncing)

                Spacer()
            }
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel()
    }

    // MARK: - Strap Battery & Stale Alerts

    private var notificationsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Strap notifications")
                .font(DesignTokens.sectionTitle)
                .foregroundStyle(DesignTokens.inkPrimary)

            Toggle(isOn: $coordinator.monitor.lowBatteryAlertsEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Low battery alert (≤20%)")
                        .font(DesignTokens.bodyFont)
                        .foregroundStyle(DesignTokens.inkPrimary)
                    Text("Notifies you before bed if your strap drops to 20% or below.")
                        .font(DesignTokens.microFont)
                        .foregroundStyle(DesignTokens.inkTertiary)
                }
            }
            .tint(DesignTokens.signalLive)

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            Toggle(isOn: $coordinator.monitor.staleSyncAlertsEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Stale sync warning (4h+)")
                        .font(DesignTokens.bodyFont)
                        .foregroundStyle(DesignTokens.inkPrimary)
                    Text("Alerts you if no data has synced from your strap for over 4 hours.")
                        .font(DesignTokens.microFont)
                        .foregroundStyle(DesignTokens.inkTertiary)
                }
            }
            .tint(DesignTokens.signalLive)
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel()
    }

    // MARK: - Bevel Setup Checklist

    private var bevelSetupSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Bevel configuration checklist")
                .font(DesignTokens.sectionTitle)
                .foregroundStyle(DesignTokens.inkPrimary)

            checklistStep("1", "Bevel → Settings → Calculation → HRV Method → RMSSD (reads RelaySync's beat-to-beat Heartbeat Series).")
            checklistStep("2", "Bevel → Settings → Calculation → Temperature Method → Body (reads RelaySync's overnight skin temperature).")
            checklistStep("3", "Bevel → Settings → Data Sources → Sleep & HRV → drag RelaySync to the top.")
            checklistStep("4", "Keep Apple Watch as your workout recorder with \"Export auto-detected workouts\" OFF above.")
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel()
    }

    private func checklistStep(_ num: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(num)
                .font(DesignTokens.microFont.monospacedDigit())
                .foregroundStyle(DesignTokens.signalTeal)
                .frame(width: 20, height: 20)
                .background(Circle().fill(DesignTokens.signalTealSoft))
            Text(text)
                .font(DesignTokens.captionFont)
                .foregroundStyle(DesignTokens.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Diagnostic Sync Log

    private var syncLogSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Sync log")
                    .font(DesignTokens.sectionTitle)
                    .foregroundStyle(DesignTokens.inkPrimary)
                Spacer()
                Text("\(coordinator.syncLog.count) entries")
                    .font(DesignTokens.microFont.monospacedDigit())
                    .foregroundStyle(DesignTokens.inkTertiary)
            }

            if coordinator.syncLog.isEmpty {
                Text("No events yet.")
                    .font(DesignTokens.monoLogFont)
                    .foregroundStyle(DesignTokens.inkTertiary)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(coordinator.syncLog.prefix(25).enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(DesignTokens.monoLogFont)
                            .foregroundStyle(DesignTokens.inkSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel()
    }

    // MARK: - About & Version (Version lives cleanly here, never on main screen)

    private var aboutSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("About")
                .font(DesignTokens.sectionTitle)
                .foregroundStyle(DesignTokens.inkPrimary)

            infoRow("App", "RelaySync")
            infoRow("Version", appVersionLabel, mono: true)
            infoRow("Bundle ID", bundleIdLabel, mono: true)

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            Text("Built on open-source WHOOP BLE & analytics packages from ryanbr/noop (PolyForm Noncommercial 1.0.0 · Copyright 2026 NoopApp).")
                .font(DesignTokens.microFont)
                .foregroundStyle(DesignTokens.inkTertiary)
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel()
    }

    private func infoRow(_ label: String, _ value: String, mono: Bool = false) -> some View {
        HStack {
            Text(label)
                .font(DesignTokens.captionFont)
                .foregroundStyle(DesignTokens.inkSecondary)
            Spacer()
            Text(value)
                .font(mono ? DesignTokens.monoLogFont : DesignTokens.captionFont)
                .foregroundStyle(DesignTokens.inkPrimary)
        }
    }
}
