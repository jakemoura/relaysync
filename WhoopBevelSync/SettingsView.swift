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

private struct SettingsDocument: View {
    let filename: String
    @State private var contents = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if filename == "NOTICE" {
                    Text("[Source license on GitHub](https://github.com/jakemoura/relaysync/blob/main/LICENSE)")
                }
                Text(verbatim: contents)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(DesignTokens.pagePadding)
        }
        .task {
            do {
                let url = Bundle.main.bundleURL.appendingPathComponent(filename)
                contents = try String(contentsOf: url, encoding: .utf8)
            } catch {
                contents = "Could not open the document: \(error.localizedDescription)"
            }
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var coordinator: SyncCoordinator
    @State private var showDisconnectConfirm = false
    @State private var confirmDirectDownload = false
    @State private var isExporting = false
    @State private var exportError: String?
    @State private var exportedBundle: ExportedBundleItem?
    @State private var showOnboardingGuide = false

    @Environment(\.openURL) private var openURL
    @State private var showShortcutsTutorial = false
    @State private var isRunningShortcut = false
    @State private var showBevelChecklist = false

    private var appVersionLabel: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "v\(short) (Build \(build))"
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
        }
    }

    // MARK: - Strap & BLE

    private var strapSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Strap")
                .font(DesignTokens.sectionTitle)
                .foregroundStyle(DesignTokens.inkPrimary)

            infoRow("Model", coordinator.ble.strapName ?? "Not paired")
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

    // MARK: - Apple Health Sync

    private var syncPreferencesSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Apple Health Sync")
                .font(DesignTokens.sectionTitle)
                .foregroundStyle(DesignTokens.inkPrimary)

            if coordinator.health.syncRoute == .shortcuts {
                HStack(spacing: 8) {
                    Button {
                        showShortcutsTutorial = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "list.number")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text("3-Step Setup")
                                .font(DesignTokens.captionFont.weight(.medium))
                        }
                        .foregroundStyle(DesignTokens.inkPrimary)
                        .padding(.horizontal, 13)
                        .frame(minHeight: 44)
                        .liquidGlassControl(
                            tint: DesignTokens.signalTealSoft,
                            borderTint: DesignTokens.signalTeal.opacity(0.35)
                        )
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
                                .font(DesignTokens.captionFont.weight(.semibold))
                        }
                        .foregroundStyle(isRunningShortcut ? DesignTokens.inkTertiary : DesignTokens.canvas)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .background(Capsule().fill(isRunningShortcut ? DesignTokens.surfaceElevated : DesignTokens.inkPrimary))
                    }
                    .disabled(isRunningShortcut)
                }
            } else {
                HealthAccessView()
            }

            HStack(spacing: 8) {
                Button {
                    showOnboardingGuide = true
                } label: {
                    Label("Setup Walkthrough", systemImage: "sparkles")
                        .font(DesignTokens.captionFont.weight(.medium))
                        .foregroundStyle(DesignTokens.inkPrimary)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .liquidGlassControl()
                }
                if coordinator.health.authState == .authorized {
                    Spacer()

                    Button {
                        Task { await coordinator.rescoreAndSyncFull(days: 14) }
                    } label: {
                        Text(coordinator.isSyncing ? "Syncing…" : "Re-sync 14d")
                            .font(DesignTokens.microFont)
                            .foregroundStyle(coordinator.isSyncing ? DesignTokens.inkTertiary : DesignTokens.inkSecondary)
                            .padding(.horizontal, 11)
                            .frame(minHeight: 44)
                            .liquidGlassControl()
                    }
                    .disabled(coordinator.isSyncing)
                }
            }

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            // Compact Segmented Controls
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Live sync interval")
                        .font(DesignTokens.captionFont)
                        .foregroundStyle(DesignTokens.inkSecondary)
                    Spacer()
                    Text(coordinator.liveCadence.label)
                        .font(DesignTokens.microFont.monospacedDigit())
                        .foregroundStyle(DesignTokens.signalTeal)
                }
                Picker("Live sync interval", selection: $coordinator.liveCadence) {
                    ForEach(SyncCoordinator.LiveCadence.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
                .pickerStyle(.segmented)

                if coordinator.health.syncRoute == .shortcuts {
                    Picker("HRV formula", selection: $coordinator.hrvExportMode) {
                        ForEach(SyncCoordinator.HRVExportMode.allCases) { mode in
                            Text(mode.shortLabel).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                } else {
                    OvernightHRVPicker(deepSleepOnly: $coordinator.deepSleepHrvOnly)
                }
            }

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            VStack(alignment: .leading, spacing: 6) {
                Toggle("Companion App Mode", isOn: Binding(
                    get: { coordinator.preserveStrapHistory },
                    set: { enabled in
                        if enabled {
                            coordinator.preserveStrapHistory = true
                        } else {
                            confirmDirectDownload = true
                        }
                    }
                ))
                .font(.subheadline.weight(.medium))
                .foregroundStyle(DesignTokens.inkPrimary)
                .tint(DesignTokens.signalLive)
                .frame(minHeight: 44)
                .accessibilityHint(coordinator.historyInstructions)
                Text(coordinator.historyInstructions)
                    .font(.footnote)
                    .foregroundStyle(DesignTokens.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .alert("Turn off Companion App Mode?", isPresented: $confirmDirectDownload) {
                Button("Cancel", role: .cancel) {}
                Button("Turn Off", role: .destructive) {
                    coordinator.preserveStrapHistory = false
                }
            } message: {
                Text("After RelaySync saves readings, it can clear them from your strap. The companion app may miss those readings.")
            }

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            SyncToggleRow(
                icon: "bed.double.fill",
                tint: DesignTokens.signalCool,
                title: "Sleep stages",
                subtitle: "Core, Deep, REM & Awake intervals",
                isOn: $coordinator.includeSleep
            )

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            SyncToggleRow(
                icon: "drop.fill",
                tint: DesignTokens.signalMoon,
                title: "Blood oxygen (SpO₂)",
                subtitle: "Overnight sleep oxygen saturation",
                isOn: $coordinator.includeSpo2
            )

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            if coordinator.health.syncRoute == .shortcuts {
                SyncToggleRow(
                    icon: "thermometer.medium",
                    tint: DesignTokens.signalWarn,
                    title: "Overnight skin temp",
                    subtitle: "Saved as Body Temperature for Bevel",
                    isOn: Binding(get: { coordinator.health.includeBodyTemp },
                                  set: { coordinator.health.includeBodyTemp = $0 })
                )
            } else {
                BodyTemperatureToggle(health: coordinator.health)

                Rectangle().fill(DesignTokens.hairline).frame(height: 1)

                CalorieProfileRow()

                Rectangle().fill(DesignTokens.hairline).frame(height: 1)

                SyncToggleRow(
                    icon: "figure.run",
                    tint: DesignTokens.inkSecondary,
                    title: "Auto-detected workouts",
                    subtitle: "Steps and calories work without this. Leave off if your Apple Watch records workouts.",
                    isOn: $coordinator.includeWorkouts
                )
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

    // MARK: - Bevel Match Settings

    private var bevelSetupSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            DisclosureGroup(isExpanded: $showBevelChecklist) {
                VStack(alignment: .leading, spacing: 10) {
                    Rectangle().fill(DesignTokens.hairline).frame(height: 1)
                        .padding(.top, 4)

                    bevelSettingRow(
                        icon: "waveform.path.ecg",
                        title: "HRV Method",
                        path: "Data Sources → HRV",
                        value: "RMSSD",
                        tint: DesignTokens.signalTeal
                    )
                    bevelSettingRow(
                        icon: "bed.double.fill",
                        title: "Sleep Priority",
                        path: "Data Sources → Sleep",
                        value: "RelaySync #1",
                        tint: DesignTokens.signalCool
                    )
                    bevelSettingRow(
                        icon: "thermometer.medium",
                        title: "Temperature",
                        path: "Calculation → Method",
                        value: "Body",
                        tint: DesignTokens.signalWarn
                    )
                    bevelSettingRow(
                        icon: "applewatch",
                        title: "Workouts",
                        path: "Avoid duplicates",
                        value: "Apple Watch",
                        tint: DesignTokens.signalLive
                    )
                }
            } label: {
                HStack {
                    Text("Bevel setup checklist")
                        .font(DesignTokens.sectionTitle)
                        .foregroundStyle(DesignTokens.inkPrimary)
                    Spacer()
                    Text("4 settings")
                        .font(DesignTokens.microFont)
                        .foregroundStyle(DesignTokens.inkTertiary)
                }
            }
            .tint(DesignTokens.inkSecondary)

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            HStack(spacing: 10) {
                Button {
                    showShortcutsTutorial = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 12, weight: .semibold))
                        Text("Shortcut Guide")
                            .font(DesignTokens.captionFont.weight(.medium))
                    }
                    .foregroundStyle(DesignTokens.signalTeal)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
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

    private func bevelSettingRow(
        icon: String,
        title: String,
        path: String,
        value: String,
        tint: Color
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 24, height: 24)
                .background(Circle().fill(tint.opacity(0.14)))

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(DesignTokens.captionFont.weight(.medium))
                    .foregroundStyle(DesignTokens.inkPrimary)
                Text(path)
                    .font(DesignTokens.microFont)
                    .foregroundStyle(DesignTokens.inkTertiary)
            }

            Spacer()

            Text(value)
                .font(DesignTokens.microFont.monospacedDigit())
                .foregroundStyle(tint)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(tint.opacity(0.14)))
        }
    }

    // MARK: - Diagnostic Data Export

    private var dataExportSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Data export")
                .font(DesignTokens.sectionTitle)
                .foregroundStyle(DesignTokens.inkPrimary)

            Text("This ZIP contains your full RelaySync history, a 14-day summary, strap serial number and sync logs. It isn't password protected. Only share it with someone you trust.")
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

            infoRow("App", Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "RelaySync")
            infoRow("Version", appVersionLabel, mono: true)

            NavigationLink("Privacy Policy") {
                SettingsDocument(filename: "PrivacyPolicy.txt").navigationTitle("Privacy Policy")
            }
            NavigationLink("Licenses and Notices") {
                SettingsDocument(filename: "NOTICE").navigationTitle("Licenses and Notices")
            }

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            Text("Measurements are estimates for personal fitness, not for diagnosis or treatment.")
                .font(DesignTokens.captionFont)
                .foregroundStyle(DesignTokens.inkSecondary)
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
