import SwiftUI
import UIKit

/// Visual 3-step setup sheet for syncing RelaySync to Apple Health via Apple Shortcuts.
/// Designed for 60-second scannability with advanced troubleshooting tucked inside a DisclosureGroup.
struct ShortcutsTutorialView: View {
    @EnvironmentObject var coordinator: SyncCoordinator
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss

    @State private var isExporting = false
    @State private var isRunningShortcut = false
    @State private var copiedKey: String?
    @State private var resetConfirmed = false
    @State private var showAdvanced = false
    @State private var shortcutFileToShare: SharedShortcutFile?

    private struct SharedShortcutFile: Identifiable {
        let id = UUID()
        let url: URL
    }

    private let metricChips: [(icon: String, label: String, tint: Color)] = [
        ("heart.fill", "1m HR", DesignTokens.signalLive),
        ("waveform.path.ecg", "HRV", DesignTokens.signalTeal),
        ("bolt.heart.fill", "RHR", DesignTokens.signalLive),
        ("drop.fill", "SpO₂", DesignTokens.signalMoon),
        ("lungs.fill", "Resp", DesignTokens.signalTeal),
        ("thermometer.medium", "Temp", DesignTokens.signalWarn),
        ("figure.walk", "Steps", DesignTokens.inkSecondary),
        ("bed.double.fill", "Sleep", DesignTokens.signalCool),
    ]

    private let jsonKeys: [(key: String, metric: String, unit: String)] = [
        ("hrv", "Heart Rate Variability", "ms"),
        ("heart_rate", "Heart Rate (1m)", "bpm"),
        ("resting_hr", "Resting Heart Rate", "bpm"),
        ("spo2", "Oxygen Saturation", "%"),
        ("respiratory_rate", "Respiratory Rate", "br/min"),
        ("steps", "Steps (5.0 / MG)", "count"),
        ("body_temp_f", "Body Temperature", "°F"),
        ("sleep", "Sleep Stages", "start/end"),
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: DesignTokens.sectionGap) {
                    liveBridgeHeroCard
                    step1InstallCard
                    step2PermissionsCard
                    step3AutomationCard
                    advancedTroubleshootingCard
                }
                .padding(.horizontal, DesignTokens.pagePadding)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
            .background(AmbientGlassCanvas())
            .navigationTitle("Shortcut Setup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.automatic, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .font(DesignTokens.bodyMedium)
                        .foregroundStyle(DesignTokens.inkPrimary)
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(DesignTokens.signalTeal)
        .sheet(item: $shortcutFileToShare) { item in
            ShortcutActivitySheet(activityItems: [item.url])
                .ignoresSafeArea()
        }
    }

    // MARK: - Top Live Status & Quick Run Hero

    private var liveBridgeHeroCard: some View {
        let hasError = coordinator.lastShortcutExportError != nil

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(hasError ? DesignTokens.signalError : DesignTokens.signalTeal)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Auto-Sync Ready")
                        .font(DesignTokens.sectionTitle)
                        .foregroundStyle(DesignTokens.inkPrimary)
                    Text("Updates automatically in background · No manual export needed")
                        .font(DesignTokens.microFont)
                        .foregroundStyle(DesignTokens.inkSecondary)
                }

                Spacer(minLength: 0)

                if let ts = coordinator.lastShortcutExportAt {
                    Text(ts.formatted(date: .omitted, time: .shortened))
                        .font(DesignTokens.microFont.monospacedDigit())
                        .foregroundStyle(DesignTokens.signalLive)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(DesignTokens.signalLiveSoft))
                }
            }

            HStack(spacing: 8) {
                Circle()
                    .fill(hasError ? DesignTokens.signalError : DesignTokens.signalLive)
                    .frame(width: 6, height: 6)
                Text(coordinator.lastShortcutExportError ?? coordinator.lastShortcutExportSummary)
                    .font(DesignTokens.microFont.monospacedDigit())
                    .foregroundStyle(hasError ? DesignTokens.signalError : DesignTokens.inkSecondary)
                    .lineLimit(2)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(DesignTokens.surfaceWell)
            )

            HStack(spacing: 10) {
                Button {
                    tapHaptic()
                    isRunningShortcut = true
                    Task {
                        defer { isRunningShortcut = false }
                        if let result = await coordinator.exportForShortcuts(trigger: .runShortcut),
                           let url = ShortcutHealthExporter.runShortcutURL(jsonPayload: result.compactJsonString) {
                            openURL(url)
                        }
                    }
                } label: {
                    HStack(spacing: 7) {
                        if isRunningShortcut {
                            ProgressView().controlSize(.mini).tint(DesignTokens.inkTertiary)
                        } else {
                            Image(systemName: "play.fill")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        Text(isRunningShortcut ? "Preparing…" : "Run RelaySyncImport")
                    }
                    .frame(maxWidth: .infinity, minHeight: 24)
                }
                .buttonStyle(IvoryActionButtonStyle(isDisabled: isRunningShortcut))
                .frame(minHeight: 44)
                .disabled(isRunningShortcut)

                Button {
                    tapHaptic()
                    isExporting = true
                    Task {
                        _ = await coordinator.exportForShortcuts()
                        isExporting = false
                    }
                } label: {
                    HStack(spacing: 5) {
                        if isExporting {
                            ProgressView().controlSize(.mini).tint(DesignTokens.inkPrimary)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        Text(isExporting ? "Updating" : "Refresh")
                            .font(DesignTokens.captionFont.weight(.medium))
                    }
                    .foregroundStyle(DesignTokens.inkPrimary)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
                    .liquidGlassControl()
                }
                .disabled(isExporting)
            }
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel(glowTint: DesignTokens.signalTeal)
    }

    // MARK: - Step 1: Install

    private static let installDestination = ShortcutHealthExporter.resolveInstallDestination()

    private var step1InstallCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            stepHeaderRow(
                number: "1",
                title: "Step 1 · Add the Shortcut",
                pill: "Once",
                tint: DesignTokens.signalLive
            )

            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: 6),
                    GridItem(.flexible(), spacing: 6),
                    GridItem(.flexible(), spacing: 6),
                    GridItem(.flexible(), spacing: 6),
                ],
                spacing: 6
            ) {
                ForEach(metricChips, id: \.label) { chip in
                    HStack(spacing: 4) {
                        Image(systemName: chip.icon)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(chip.tint)
                        Text(chip.label)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(DesignTokens.inkPrimary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(DesignTokens.surfaceWell)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(DesignTokens.hairline, lineWidth: 1)
                    )
                }
            }

            switch Self.installDestination {
            case .bundledSignedFile(let fileURL):
                Button {
                    tapHaptic()
                    shortcutFileToShare = SharedShortcutFile(url: fileURL)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 14, weight: .semibold))
                        Text("Install RelaySyncImport")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(IvoryActionButtonStyle())

                Text("Open in Shortcuts, or tap Save to Files and open the saved file there.")
                    .font(DesignTokens.microFont)
                    .foregroundStyle(DesignTokens.inkSecondary)
            case .manualOnly:
                Text("The bundled Shortcut is unavailable. [Download RelaySyncImport from GitHub](https://github.com/jakemoura/relaysync/releases/latest/download/RelaySyncImport.shortcut) and open it in Files.")
                    .font(DesignTokens.captionFont)
                    .foregroundStyle(DesignTokens.signalWarn)
            }

            HStack(spacing: 8) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DesignTokens.signalTeal)
                Text("For Bevel auto-sync, choose On My iPhone → RelaySync during setup. Run Sync normally needs no folder.")
                    .font(DesignTokens.microFont)
                    .foregroundStyle(DesignTokens.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(DesignTokens.signalTealSoft.opacity(0.6))
            )
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel()
    }

    // MARK: - Step 2: First-Run Apple Health Approval

    private var step2PermissionsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            stepHeaderRow(
                number: "2",
                title: "Step 2 · Allow Apple Health",
                pill: "Once",
                tint: DesignTokens.signalTeal
            )

            HStack(spacing: 8) {
                visualMiniCard(
                    icon: "play.circle.fill",
                    title: "Run Once",
                    subtitle: "Tap above",
                    tint: DesignTokens.signalTeal
                )
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(DesignTokens.inkTertiary)
                visualMiniCard(
                    icon: "checklist",
                    title: "Turn On All",
                    subtitle: "All 8 metrics",
                    tint: DesignTokens.signalCool
                )
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(DesignTokens.inkTertiary)
                visualMiniCard(
                    icon: "heart.circle.fill",
                    title: "Tap Allow",
                    subtitle: "Upper right",
                    tint: DesignTokens.signalLive
                )
            }
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel()
    }

    // MARK: - Step 3: Hands-Free Bevel Automation

    private var step3AutomationCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            stepHeaderRow(
                number: "3",
                title: "Step 3 · Auto-Sync on Bevel Open",
                pill: "Hands-Free",
                tint: DesignTokens.signalCool
            )

            automationRow("1", label: "Shortcuts → Automation", value: "Tap +", tint: DesignTokens.signalTeal)
            automationRow("2", label: "Trigger", value: "App → Bevel (Is Opened)", tint: DesignTokens.signalCool)
            automationRow("3", label: "Timing", value: "Run Immediately · Notify OFF", tint: DesignTokens.signalLive)
            automationRow("4", label: "Shortcut", value: "RelaySyncImport", tint: DesignTokens.signalMoon)
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel()
    }

    // MARK: - Collapsible Troubleshooting & Advanced Reference

    private var advancedTroubleshootingCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            DisclosureGroup(isExpanded: $showAdvanced) {
                VStack(alignment: .leading, spacing: 14) {
                    Rectangle().fill(DesignTokens.hairline).frame(height: 1)
                        .padding(.top, 4)

                    // Backfill / Reset button
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Backfill older samples")
                            .font(DesignTokens.captionFont.weight(.medium))
                            .foregroundStyle(DesignTokens.inkPrimary)

                        Button {
                            tapHaptic()
                            coordinator.resetShortcutWatermark()
                            resetConfirmed = true
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: resetConfirmed ? "checkmark.circle.fill" : "clock.arrow.circlepath")
                                    .font(.system(size: 12, weight: .semibold))
                                Text(resetConfirmed ? "Bookmark reset — next sync includes 24h HR + 7d vitals" : "Reset Export Bookmark (24h HR + 7d vitals)")
                                    .font(DesignTokens.microFont)
                            }
                            .foregroundStyle(resetConfirmed ? DesignTokens.signalLive : DesignTokens.inkPrimary)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                            .liquidGlassControl(
                                tint: resetConfirmed ? DesignTokens.signalLiveSoft : nil,
                                borderTint: resetConfirmed ? DesignTokens.signalLive.opacity(0.35) : nil
                            )
                        }
                    }

                    Rectangle().fill(DesignTokens.hairline).frame(height: 1)

                    // Reinstall folder fix
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Folder error after reinstalling?")
                            .font(DesignTokens.captionFont.weight(.medium))
                            .foregroundStyle(DesignTokens.inkPrimary)
                        Text("• Run Sync inside RelaySync needs no folder.\n• For Bevel auto-sync, re-select On My iPhone → RelaySync in Get File, or replace Get File inside Otherwise with Export Latest RelaySync Data.")
                            .font(DesignTokens.microFont)
                            .foregroundStyle(DesignTokens.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Rectangle().fill(DesignTokens.hairline).frame(height: 1)

                    // JSON Keys Reference
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("JSON keys (tap to copy)")
                                .font(DesignTokens.captionFont.weight(.medium))
                                .foregroundStyle(DesignTokens.inkPrimary)
                            Spacer()
                            if let copiedKey {
                                Text("Copied \(copiedKey)")
                                    .font(DesignTokens.microFont)
                                    .foregroundStyle(DesignTokens.signalLive)
                            }
                        }

                        ForEach(jsonKeys, id: \.key) { item in
                            Button {
                                tapHaptic()
                                UIPasteboard.general.string = item.key
                                copiedKey = item.key
                            } label: {
                                HStack(spacing: 8) {
                                    Text(item.key)
                                        .font(DesignTokens.microFont.monospaced())
                                        .foregroundStyle(DesignTokens.signalTeal)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .fill(DesignTokens.signalTealSoft)
                                        )
                                    Text(item.metric)
                                        .font(DesignTokens.microFont)
                                        .foregroundStyle(DesignTokens.inkSecondary)
                                    Spacer()
                                    Text(item.unit)
                                        .font(DesignTokens.microFont)
                                        .foregroundStyle(DesignTokens.inkTertiary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: "wrench.and.screwdriver")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DesignTokens.inkSecondary)
                    Text("Troubleshooting & Advanced")
                        .font(DesignTokens.bodyMedium)
                        .foregroundStyle(DesignTokens.inkPrimary)
                }
            }
            .tint(DesignTokens.inkSecondary)
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel()
    }

    // MARK: - Visual Helpers

    private func stepHeaderRow(number: String, title: String, pill: String, tint: Color) -> some View {
        HStack(spacing: 9) {
            Text(number)
                .font(DesignTokens.microFont.monospacedDigit())
                .foregroundStyle(tint)
                .frame(width: 22, height: 22)
                .background(Circle().fill(tint.opacity(0.16)))

            Text(title)
                .font(DesignTokens.sectionTitle)
                .foregroundStyle(DesignTokens.inkPrimary)

            Spacer()

            Text(pill)
                .font(DesignTokens.microFont)
                .foregroundStyle(tint)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(tint.opacity(0.14)))
        }
    }

    private func visualMiniCard(icon: String, title: String, subtitle: String, tint: Color) -> some View {
        VStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(tint)
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(DesignTokens.inkPrimary)
                .lineLimit(1)
            Text(subtitle)
                .font(.system(size: 10.5, weight: .regular))
                .foregroundStyle(DesignTokens.inkTertiary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .padding(.horizontal, 4)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(DesignTokens.surfaceWell)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(DesignTokens.hairline, lineWidth: 1)
        )
    }

    private func automationRow(_ step: String, label: String, value: String, tint: Color) -> some View {
        HStack(spacing: 9) {
            Text(step)
                .font(DesignTokens.microFont.monospacedDigit())
                .foregroundStyle(DesignTokens.inkTertiary)
                .frame(width: 18, alignment: .leading)

            Text(label)
                .font(DesignTokens.captionFont)
                .foregroundStyle(DesignTokens.inkSecondary)

            Spacer(minLength: 6)

            Text(value)
                .font(DesignTokens.microFont)
                .foregroundStyle(tint)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(tint.opacity(0.14)))
        }
    }

    private func tapHaptic() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
}

private struct ShortcutActivitySheet: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
