import HealthKit
import SwiftUI

extension SyncCoordinator {
    var historyInstructions: String {
        preserveStrapHistory
            ? "Open the companion app to sync. RelaySync leaves your strap history intact."
            : "RelaySync downloads history directly. The companion app may miss those readings."
    }
}

struct SyncToggleRow: View {
    let icon: String
    let tint: Color
    let title: String
    let subtitle: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack(spacing: 11) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 28, height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(tint.opacity(0.14))
                    )
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(title)
                        .font(DesignTokens.bodyFont)
                        .foregroundStyle(DesignTokens.inkPrimary)
                    Text(subtitle)
                        .font(DesignTokens.microFont)
                        .foregroundStyle(DesignTokens.inkTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .tint(DesignTokens.signalLive)
    }
}

struct BodyTemperatureToggle: View {
    @ObservedObject var health: HealthKitWriter

    var body: some View {
        SyncToggleRow(
            icon: "thermometer.medium",
            tint: DesignTokens.signalWarn,
            title: "Export Body Temperature",
            subtitle: detail,
            isOn: health.supportsBodyTemperature ? $health.includeBodyTemp : .constant(false)
        )
        .disabled(!health.supportsBodyTemperature || health.authState == .unavailable)
    }

    private var detail: String {
        guard health.supportsBodyTemperature else {
            return "4.0 skin temperature is an estimate. Only 5.0 and MG can share it."
        }
        if health.bodyTemperatureAccess == .sharingDenied {
            return "Sharing is off in Health. Allow Body Temperature there to save wrist skin readings."
        }
        if health.bodyTemperatureAccess == .notDetermined {
            return "Tap Allow Apple Health to share wrist skin temperature, not core body temperature."
        }
        return "5.0 and MG: save one overnight skin reading to Apple Health. This is not core body temperature."
    }
}

struct OvernightHRVPicker: View {
    @Binding var deepSleepOnly: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Overnight heart rate variability")
                .font(DesignTokens.bodyMedium)
                .foregroundStyle(DesignTokens.inkPrimary)
            Picker("Overnight heart rate variability", selection: $deepSleepOnly) {
                Text("Full night").tag(false)
                Text("Quiet sleep").tag(true)
            }
            .pickerStyle(.segmented)
            Text(deepSleepOnly
                 ? "Save SDNN and heartbeat intervals during deep sleep, or the calmest periods if deep sleep is limited."
                 : "Save SDNN and heartbeat intervals throughout the night.")
                .font(DesignTokens.captionFont)
                .foregroundStyle(DesignTokens.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(recoveryDetail)
                .font(DesignTokens.captionFont)
                .foregroundStyle(DesignTokens.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var recoveryDetail: String {
        if #available(iOS 27.0, *) {
            return "Recovery HRV (RMSSD) uses all recorded sleep in either mode. It has its own Apple Health permission."
        }
        return "Recovery HRV (RMSSD) uses all recorded sleep in either mode. Saving it to Apple Health requires iOS 27 or later."
    }
}

struct HealthAccessView: View {
    @EnvironmentObject var coordinator: SyncCoordinator
    @State private var isRequesting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(status.title, systemImage: "heart.text.square.fill")
                .font(DesignTokens.bodyMedium)
                .foregroundStyle(DesignTokens.inkPrimary)
            Text(status.detail)
                .font(DesignTokens.captionFont)
                .foregroundStyle(DesignTokens.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)

            if coordinator.health.canRequestHealthAccess {
                Button {
                    isRequesting = true
                    Task {
                        defer { isRequesting = false }
                        await coordinator.health.requestAuthorization()
                    }
                } label: {
                    Text(isRequesting ? "Requesting..." : "Allow Apple Health")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(IvoryActionButtonStyle(isDisabled: isRequesting))
                .disabled(isRequesting)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var status: (title: String, detail: String) {
        let health = coordinator.health
        switch health.authState {
        case .unavailable:
            return ("Apple Health unavailable", "This device or installation doesn't support Health access. You can still record data on this iPhone.")
        case .denied:
            return ("Apple Health access is off", "To resume syncing, allow RelaySync to write data in the Health app's sharing settings.")
        case .unknown:
            return ("Connect Apple Health", "Choose which measurements RelaySync can save to Apple Health. You can change permissions later.")
        case .authorized:
            if let warning = health.syncWarning {
                return ("Apple Health sync incomplete", health.lastError ?? warning)
            }
            if health.bodyTemperatureAccess == .notDetermined {
                return ("Share Body Temperature", "Allow Body Temperature for overnight skin readings, then tap Sync Now. Your other readings still sync.")
            }
            if health.showsHealthAccessCard {
                return ("Share Recovery HRV", "To add overnight RMSSD to Apple Health, allow Recovery HRV, then tap Sync Now. Your other readings still sync.")
            }
            let detail = health.lastSyncAt.map { "Last sync \($0.formatted(date: .abbreviated, time: .shortened))" }
            return ("Apple Health connected", detail ?? "Waiting for the first sync.")
        }
    }
}
