import SwiftUI
import UIKit

private struct ExportedBundleItem: Identifiable {
    let id = UUID()
    let url: URL
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

struct SettingsView: View {
    @EnvironmentObject var coordinator: SyncCoordinator
    @State private var showDisconnectConfirm = false
    @State private var isExporting = false
    @State private var exportError: String?
    @State private var exportedBundle: ExportedBundleItem?
    @State private var showOnboardingGuide = false
    @State private var showShortcutsTutorial = false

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
                dataExportSection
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
            "Disconnect this strap?",
            isPresented: $showDisconnectConfirm,
            titleVisibility: .visible
        ) {
            Button("Disconnect Strap", role: .destructive) {
                coordinator.ble.disconnect(userInitiated: true)
            }
            Button("Scan for Different Strap") {
                coordinator.ble.scanForNewStrap()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Apple Health data already written will stay intact.")
        }
        .sheet(item: $exportedBundle) { item in
            ActivityShareSheet(items: [item.url])
        }
        .fullScreenCover(isPresented: $showOnboardingGuide) {
            OnboardingView()
                .environmentObject(coordinator)
        }
        .sheet(isPresented: $showShortcutsTutorial) {
            ShortcutsTutorialView()
                .environmentObject(coordinator)
        }
    }

    // MARK: - Strap & BLE

    private var strapSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Strap")
                .font(DesignTokens.sectionTitle)
                .foregroundStyle(DesignTokens.inkPrimary)

            infoRow("Device", coordinator.ble.strapName ?? "Not paired")
            infoRow("Model", coordinator.ble.hasConfirmedFamily ? StrapProtocolAdapter.displayName(for: coordinator.ble.detectedFamily) : "Auto (4.0 / 5.0)", mono: true)
            infoRow("State", coordinator.ble.state.label)
            infoRow("Firmware", coordinator.ble.firmwareVersion ?? "—", mono: true)
            infoRow("Serial", coordinator.ble.serialNumber ?? "—", mono: true)
            infoRow("Last offload", coordinator.ble.lastOffloadAt.map { $0.formatted(date: .omitted, time: .shortened) } ?? "—", mono: true)
            infoRow("Stored (24h)", "\(coordinator.diagHR24h.formatted()) HR · \(coordinator.diagRR24h.formatted()) RR", mono: true)
            infoRow("Battery", coordinator.ble.batteryPct.map { "\($0)%" } ?? "—", mono: true)

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            HStack(spacing: 10) {
                Button {
                    coordinator.ble.startConnecting()
                } label: {
                    Text(coordinator.ble.state.isActive ? "Reconnect" : "Scan & Connect")
                        .font(DesignTokens.captionFont.weight(.medium))
                        .foregroundStyle(DesignTokens.inkPrimary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .liquidGlassControl()
                }

                Spacer()

                if coordinator.ble.strapName != nil || coordinator.ble.state.isActive {
                    Button("Disconnect", role: .destructive) {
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
                    Text(coordinator.liveCadence.label)
                        .font(DesignTokens.microFont.monospacedDigit())
                        .foregroundStyle(DesignTokens.signalTeal)
                }
                Picker("Live sync cadence", selection: $coordinator.liveCadence) {
                    ForEach(SyncCoordinator.LiveCadence.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                Text("Controls how often live heart rate and R-R heartbeat series flush to Apple Health while connected.")
                    .font(DesignTokens.microFont)
                    .foregroundStyle(DesignTokens.inkTertiary)
            }

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: $coordinator.coexistWithWhoopApp) {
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
                Toggle(isOn: $coordinator.includeSleep) {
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

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Apple Health HRV format")
                        .font(DesignTokens.bodyFont)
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
                        ? "Recommended for Bevel & WHOOP parity. Writes clean, Malik-filtered whole-night & daytime RMSSD (matching WHOOP, Oura & Garmin) alongside beat-to-beat Heartbeat Series."
                        : "Writes 60-second-window SDNN anchored to slow-wave Deep Sleep overnight (preventing REM heart-rate drift from inflating SDNN). Daytime Stress HRV stays continuous."
                )
                .font(DesignTokens.microFont)
                .foregroundStyle(DesignTokens.inkTertiary)
            }

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: $coordinator.includeBodyTemp) {
                    Text("Export overnight skin temperature")
                        .font(DesignTokens.bodyFont)
                        .foregroundStyle(DesignTokens.inkPrimary)
                }
                .tint(DesignTokens.signalLive)
                Text("Writes overnight skin temperature as Apple Health Body Temperature so Bevel displays it when Temperature Method is set to Body.")
                    .font(DesignTokens.microFont)
                    .foregroundStyle(DesignTokens.inkTertiary)
            }

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: $coordinator.includeWorkouts) {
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
                    Task { await coordinator.rescoreAndSyncFull(days: 14) }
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

            Toggle(isOn: Binding(
                get: { coordinator.monitor.lowBatteryAlertsEnabled },
                set: { coordinator.monitor.lowBatteryAlertsEnabled = $0 }
            )) {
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

            Toggle(isOn: Binding(
                get: { coordinator.monitor.staleSyncAlertEnabled },
                set: { coordinator.monitor.staleSyncAlertEnabled = $0 }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Stale sync warning (8h+)")
                        .font(DesignTokens.bodyFont)
                        .foregroundStyle(DesignTokens.inkPrimary)
                    Text("Alerts you if no data has synced from your strap for over 8 hours.")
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

            checklistStep("1", "Bevel → Data Sources → Heart Rate Variability → Apple Health → HRV Method → RMSSD, and ensure RelaySync is visible (eye icon ON).")
            checklistStep("2", "Bevel → Settings → Calculation → Temperature Method → Body (reads RelaySync's overnight skin temperature).")
            checklistStep("3", "Bevel → Data Sources → Sleep → drag RelaySync to the top so Sleep stages come from RelaySync.")
            checklistStep("4", "Keep Apple Watch as your workout recorder with \"Export auto-detected workouts\" OFF above.")

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            HStack(spacing: 10) {
                Button {
                    showOnboardingGuide = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 12, weight: .semibold))
                        Text("Replay Setup Guide")
                            .font(DesignTokens.captionFont.weight(.medium))
                    }
                    .foregroundStyle(DesignTokens.inkPrimary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .liquidGlassControl()
                }

                Button {
                    showShortcutsTutorial = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 12, weight: .semibold))
                        Text("Shortcuts Sync")
                            .font(DesignTokens.captionFont.weight(.medium))
                    }
                    .foregroundStyle(DesignTokens.signalTeal)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .liquidGlassControl(
                        tint: DesignTokens.signalTealSoft,
                        borderTint: DesignTokens.signalTeal.opacity(0.32)
                    )
                }
                Spacer()
            }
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

    // MARK: - Diagnostic Data Export

    private var dataExportSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Data export")
                .font(DesignTokens.sectionTitle)
                .foregroundStyle(DesignTokens.inkPrimary)

            Text("Exports a single .zip containing your full local SQLite backup (raw 1 Hz heart rate, beat-to-beat R-R, sleep stages, motion, steps, SpO₂, respiratory rate, skin temp, and workouts) plus a 14-day summary & 5-min HRV diagnostic report. Zero credentials included.")
                .font(DesignTokens.microFont)
                .foregroundStyle(DesignTokens.inkTertiary)
                .fixedSize(horizontal: false, vertical: true)

            if let exportError {
                Text(exportError)
                    .font(DesignTokens.microFont)
                    .foregroundStyle(DesignTokens.signalError)
            }

            HStack(spacing: 10) {
                Button {
                    guard !isExporting else { return }
                    isExporting = true
                    exportError = nil
                    Task {
                        do {
                            let url = try await coordinator.exportDiagnosticBundle()
                            exportedBundle = ExportedBundleItem(url: url)
                        } catch {
                            exportError = "Export failed: \(error.localizedDescription)"
                        }
                        isExporting = false
                    }
                } label: {
                    HStack(spacing: 8) {
                        if isExporting {
                            ProgressView()
                                .controlSize(.small)
                                .tint(DesignTokens.inkPrimary)
                        } else {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        Text(isExporting ? "Packaging…" : "Export All Data (.zip)")
                            .font(DesignTokens.captionFont.weight(.medium))
                    }
                    .foregroundStyle(isExporting ? DesignTokens.inkTertiary : DesignTokens.inkPrimary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .liquidGlassControl(
                        tint: DesignTokens.signalTealSoft,
                        borderTint: DesignTokens.signalTeal.opacity(0.32)
                    )
                }
                .disabled(isExporting)

                Spacer()
            }
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel()
    }

    // MARK: - Diagnostic Sync Log

    private var syncLogSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Sync log")
                    .font(DesignTokens.sectionTitle)
                    .foregroundStyle(DesignTokens.inkPrimary)
                Spacer()
                Text("\(coordinator.logs.count) entries")
                    .font(DesignTokens.microFont.monospacedDigit())
                    .foregroundStyle(DesignTokens.inkTertiary)
            }

            if coordinator.logs.isEmpty {
                Text("No events yet.")
                    .font(DesignTokens.monoLogFont)
                    .foregroundStyle(DesignTokens.inkTertiary)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(coordinator.logs.prefix(25).enumerated()), id: \.offset) { _, line in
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
