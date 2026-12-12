import SwiftUI
import UIKit

/// Interactive step-by-step tutorial for syncing RelaySync to Apple Health via Apple Shortcuts
/// (zero paid Apple Developer account required). Highlights the hands-free "When Bevel is Opened"
/// Personal Automation trigger and provides live Export / Run Shortcut / Reset controls.
struct ShortcutsTutorialView: View {
    @EnvironmentObject var coordinator: SyncCoordinator
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss

    @State private var isExporting = false
    @State private var copiedKey: String?
    @State private var resetConfirmed = false
    @State private var shortcutFileToShare: SharedShortcutFile?

    private struct SharedShortcutFile: Identifiable {
        let id = UUID()
        let url: URL
    }

    private let jsonKeys: [(key: String, metric: String, unit: String)] = [
        ("hrv", "Heart Rate Variability", "ms"),
        ("heart_rate", "Heart Rate", "bpm"),
        ("resting_hr", "Resting Heart Rate", "bpm"),
        ("spo2", "Blood Oxygen", "%"),
        ("respiratory_rate", "Respiratory Rate", "breaths/min"),
        ("steps", "Steps (5.0 / MG)", "count"),
        ("body_temp_f", "Body Temperature", "°F"),
        ("sleep", "Sleep (stage/start/end)", "category"),
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: DesignTokens.sectionGap) {
                    bridgeStatusCard
                    installShortcutCard
                    bevelAutomationCard
                    buildShortcutCard
                    jsonReferenceCard
                    tipsCard
                }
                .padding(.horizontal, DesignTokens.pagePadding)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
            .background(AmbientGlassCanvas())
            .navigationTitle("Apple Shortcuts Sync")
            .navigationBarTitleDisplayMode(.inline)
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

    // MARK: - 1-Tap Pre-Built Shortcut Installer

    private var installShortcutCard: some View {
        let destination = ShortcutHealthExporter.resolveInstallDestination()
        let hasOneTap: Bool = {
            if case .manualOnly = destination { return false }
            return true
        }()

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Step 1 · Install \"RelaySyncImport\"")
                    .font(DesignTokens.sectionTitle)
                    .foregroundStyle(DesignTokens.inkPrimary)
                Spacer()
                Text(hasOneTap ? "1-Tap" : "Template")
                    .font(DesignTokens.microFont)
                    .foregroundStyle(hasOneTap ? DesignTokens.signalLive : DesignTokens.signalTeal)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(hasOneTap ? DesignTokens.signalLiveSoft : DesignTokens.signalTealSoft))
            }

            Text(
                hasOneTap
                    ? "All 8 biometric loops (HRV, HR, Resting HR, SpO₂, Resp Rate, Steps, Skin Temp, Sleep) are pre-wired. Install in one tap — when asked on import, choose On My iPhone → RelaySync."
                    : "Download the signed RelaySyncImport.shortcut from RelaySync's GitHub Releases for 1-tap install, or build it manually below."
            )
            .font(DesignTokens.captionFont)
            .foregroundStyle(DesignTokens.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)

            if hasOneTap {
                Button {
                    tapHaptic()
                    switch destination {
                    case .iCloudURL(let url):
                        openURL(url)
                    case .bundledSignedFile(let fileURL):
                        shortcutFileToShare = SharedShortcutFile(url: fileURL)
                    case .manualOnly:
                        break
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 14, weight: .semibold))
                        Text("Install \"RelaySyncImport\" Shortcut")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(IvoryActionButtonStyle())

                if case .bundledSignedFile = destination {
                    Text("Tap Shortcuts (or Save to Files → tap file) in the share sheet to add it immediately.")
                        .font(DesignTokens.microFont)
                        .foregroundStyle(DesignTokens.inkTertiary)
                }
            }
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel(glowTint: hasOneTap ? DesignTokens.signalLive : DesignTokens.signalTeal)
    }

    // MARK: - Live Bridge Status & Quick Actions

    private var bridgeStatusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(DesignTokens.signalTeal)
                VStack(alignment: .leading, spacing: 2) {
                    Text(RelaySyncBuild.isFreeEdition ? "Free Edition · Shortcuts Bridge" : "Shortcuts Bridge Ready")
                        .font(DesignTokens.sectionTitle)
                        .foregroundStyle(DesignTokens.inkPrimary)
                    Text("No paid Apple Developer account needed")
                        .font(DesignTokens.microFont)
                        .foregroundStyle(DesignTokens.inkTertiary)
                }
            }

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            statusRow("Drop file", "On My iPhone → RelaySync → \(ShortcutHealthExporter.fileName)", mono: true)
            statusRow("Last export", coordinator.lastShortcutExportAt.map { $0.formatted(date: .omitted, time: .shortened) } ?? "Not exported yet", mono: true)
            statusRow("Last batch", coordinator.lastShortcutExportSummary, mono: true)

            if let err = coordinator.lastShortcutExportError {
                Text(err)
                    .font(DesignTokens.microFont)
                    .foregroundStyle(DesignTokens.signalError)
            }

            HStack(spacing: 10) {
                Button {
                    tapHaptic()
                    isExporting = true
                    Task {
                        _ = await coordinator.exportForShortcuts()
                        isExporting = false
                    }
                } label: {
                    HStack(spacing: 6) {
                        if isExporting {
                            ProgressView().controlSize(.mini).tint(DesignTokens.canvas)
                        } else {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        Text(isExporting ? "Exporting…" : "Export Now")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(IvoryActionButtonStyle(isDisabled: isExporting))
                .disabled(isExporting)

                Button {
                    tapHaptic()
                    Task {
                        _ = await coordinator.exportForShortcuts()
                        if let url = ShortcutHealthExporter.runShortcutURL() {
                            openURL(url)
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Run Shortcut")
                            .font(DesignTokens.captionFont.weight(.medium))
                    }
                    .foregroundStyle(DesignTokens.inkPrimary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .liquidGlassControl(
                        tint: DesignTokens.signalTealSoft,
                        borderTint: DesignTokens.signalTeal.opacity(0.35)
                    )
                }
            }

            Button {
                tapHaptic()
                coordinator.resetShortcutWatermark()
                resetConfirmed = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: resetConfirmed ? "checkmark.circle.fill" : "clock.arrow.circlepath")
                        .font(.system(size: 12))
                        .foregroundStyle(resetConfirmed ? DesignTokens.signalLive : DesignTokens.inkSecondary)
                    Text(resetConfirmed ? "Watermark cleared — next export includes last 7 days" : "Reset export watermark (re-export last 7 days)")
                        .font(DesignTokens.microFont)
                        .foregroundStyle(resetConfirmed ? DesignTokens.signalLive : DesignTokens.inkSecondary)
                }
            }
            .buttonStyle(.plain)
            .padding(.top, 2)
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel(glowTint: DesignTokens.signalTeal)
    }

    // MARK: - Part 2 (Highlighted): Automatic Sync When Bevel Is Opened

    private var bevelAutomationCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Auto-sync when Bevel opens")
                    .font(DesignTokens.sectionTitle)
                    .foregroundStyle(DesignTokens.inkPrimary)
                Spacer()
                Text("Recommended")
                    .font(DesignTokens.microFont)
                    .foregroundStyle(DesignTokens.signalLive)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(DesignTokens.signalLiveSoft))
            }

            Text("Set this 1-time Personal Automation so every time you open Bevel, fresh RelaySync data silently lands in Apple Health first — zero tapping, zero duplicates.")
                .font(DesignTokens.captionFont)
                .foregroundStyle(DesignTokens.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            tutorialStep("1", "Open Apple Shortcuts → tap the Automation tab → tap +.")
            tutorialStep("2", "Choose App → tap Choose → select Bevel.")
            tutorialStep("3", "Select Is Opened and Run Immediately (turn Notify When Run OFF).")
            tutorialStep("4", "Tap Next → select your RelaySyncImport shortcut → tap Done.")
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel(glowTint: DesignTokens.signalLive)
    }

    // MARK: - Part 1: Build the 1-Time "RelaySync Import" Shortcut

    private var buildShortcutCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Build the \"RelaySync Import\" Shortcut")
                .font(DesignTokens.sectionTitle)
                .foregroundStyle(DesignTokens.inkPrimary)

            Text("RelaySync exposes a native Shortcuts action that returns only new samples since your last run (and empty arrays when nothing is new).")
                .font(DesignTokens.captionFont)
                .foregroundStyle(DesignTokens.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            tutorialStep("1", "In Apple Shortcuts, tap + and name the shortcut exactly RelaySync Import.")
            tutorialStep("2", "Add Action #1: search RelaySync → select Export Latest RelaySync Data.")
            tutorialStep("3", "Add Action #2: search Get Dictionary from Input (it automatically uses Action #1's JSON output).")
            tutorialStep("4", "For each metric you want (start with hrv, heart_rate, resting_hr, spo2, respiratory_rate, sleep):\n• Get Dictionary Value for key (e.g. hrv) in Dictionary\n• Repeat with Each item in Dictionary Value\n• Log Health Sample → pick the matching Apple Health type, set Value = Repeat Item → value, Date = Repeat Item → date.")
            tutorialStep("5", "Run it once manually and tap Always Allow on Apple Health & Shortcuts prompts. If an export is large, enable Settings → Shortcuts → Advanced → Allow Sharing Large Amounts of Data.")
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel()
    }

    // MARK: - JSON Keys Reference (Tap to Copy)

    private var jsonReferenceCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("JSON dictionary keys")
                    .font(DesignTokens.sectionTitle)
                    .foregroundStyle(DesignTokens.inkPrimary)
                Spacer()
                if let copiedKey {
                    Text("Copied \"\(copiedKey)\"")
                        .font(DesignTokens.microFont)
                        .foregroundStyle(DesignTokens.signalLive)
                } else {
                    Text("Tap to copy")
                        .font(DesignTokens.microFont)
                        .foregroundStyle(DesignTokens.inkTertiary)
                }
            }

            ForEach(jsonKeys, id: \.key) { item in
                Button {
                    tapHaptic()
                    UIPasteboard.general.string = item.key
                    copiedKey = item.key
                } label: {
                    HStack(spacing: 10) {
                        Text(item.key)
                            .font(DesignTokens.microFont.monospaced())
                            .foregroundStyle(DesignTokens.signalTeal)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(DesignTokens.signalTealSoft))
                        Text(item.metric)
                            .font(DesignTokens.captionFont)
                            .foregroundStyle(DesignTokens.inkPrimary)
                        Spacer()
                        Text(item.unit)
                            .font(DesignTokens.microFont)
                            .foregroundStyle(DesignTokens.inkTertiary)
                    }
                    .padding(.vertical, 2)
                }
                .buttonStyle(.plain)
            }

            Rectangle().fill(DesignTokens.hairline).frame(height: 1)

            Text("Each scalar item has keys \"value\" and \"date\" (local yyyy-MM-dd HH:mm). Each \"sleep\" item has \"stage\" (In Bed / Asleep Deep / Asleep REM / Asleep Core / Awake), \"start\", and \"end\".")
                .font(DesignTokens.microFont)
                .foregroundStyle(DesignTokens.inkTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel()
    }

    // MARK: - Extra Tips

    private var tipsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Tips for rock-solid background sync")
                .font(DesignTokens.sectionTitle)
                .foregroundStyle(DesignTokens.inkPrimary)

            tutorialStep("•", "Add a second Automation for Sleep → Waking Up (Run Immediately = ON) so overnight sleep & HRV sync the moment your alarm goes off.")
            tutorialStep("•", "Why not a 3 AM Time of Day trigger? iOS locks Apple Health writes while the screen is passcode-locked — triggers that fire while unlocked (When Bevel Opens / Waking Up / RelaySync Closed) always succeed.")
            tutorialStep("•", "Zero duplicates: if nothing new has arrived since your last sync, RelaySync emits empty arrays so the Shortcut finishes in <0.1s without re-logging old samples.")
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel()
    }

    // MARK: - Helpers

    private func statusRow(_ label: String, _ value: String, mono: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(DesignTokens.captionFont)
                .foregroundStyle(DesignTokens.inkSecondary)
            Spacer()
            Text(value)
                .font(mono ? DesignTokens.microFont.monospaced() : DesignTokens.captionFont)
                .foregroundStyle(DesignTokens.inkPrimary)
                .multilineTextAlignment(.trailing)
        }
    }

    private func tutorialStep(_ badge: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(badge)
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
