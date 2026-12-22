import AppIntents
import Foundation
import WhoopProtocol
import WhoopStore

/// Native Apple Shortcuts action (`AppIntent`) that does not require direct HealthKit access.
///
/// Running this action inside an Apple Shortcut (including a "When Bevel is Opened"
/// Personal Automation with Run Immediately = ON) refreshes `Documents/relaysync_sync.json`
/// from RelaySync's local SQLite store and returns the JSON payload directly so the next
/// action (`Get Dictionary from Input`) can log every new sample into Apple Health with
/// zero duplicates.
struct ExportRelaySyncDataIntent: AppIntent {
    #if DEBUG
    static var title: LocalizedStringResource = "Export Latest RelaySync-Dev Data"
    #else
    static var title: LocalizedStringResource = "Export Latest RelaySync Data"
    #endif
    static var description = IntentDescription(
        "Exports newly collected heart rate, HRV, sleep, steps, and overnight vitals from RelaySync as JSON for Health sync."
    )
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dbURL = docs.appendingPathComponent("whoop_bevel_sync.sqlite")

        let defaults = UserDefaults.standard
        let family: DeviceFamily
        if let raw = defaults.string(forKey: "wbs.lastDetectedFamily"),
           let parsed = DeviceFamily(rawValue: raw) {
            family = parsed
        } else {
            family = .whoop5
        }

        let exportRmssd = (defaults.string(forKey: "wbs.hrvExportMode") ?? "rmssd") == "rmssd"
        let includeBodyTemp = defaults.bool(forKey: "wbs.includeBodyTemp")
        let includeSpo2 = defaults.object(forKey: "wbs.includeSpo2") == nil
            ? true
            : defaults.bool(forKey: "wbs.includeSpo2")
        let includeSleep = defaults.object(forKey: "wbs.includeSleep") == nil
            ? true
            : defaults.bool(forKey: "wbs.includeSleep")

        guard FileManager.default.fileExists(atPath: dbURL.path) else {
            let empty = ShortcutHealthExportPayload.empty(
                generatedAt: ShortcutHealthExporter.formatLocalTimestamp(Int(Date().timeIntervalSince1970)),
                hrvFormat: exportRmssd ? "RMSSD" : "SDNN",
                strapModel: StrapProtocolAdapter.displayName(for: family)
            )
            let data = try JSONEncoder().encode(empty)
            let str = String(data: data, encoding: .utf8) ?? "{\"has_new_data\":false}"
            return .result(value: str)
        }

        let store = try await WhoopStore(path: dbURL.path)
        let result = try await ShortcutHealthExporter.export(
            source: store,
            deviceId: StrapProtocolAdapter.storeDeviceId(for: family),
            computedDeviceId: StrapProtocolAdapter.computedDeviceId(for: family),
            family: family,
            defaults: defaults,
            directory: docs,
            exportHrvAsRmssd: exportRmssd,
            includeBodyTemp: includeBodyTemp,
            includeSpo2: includeSpo2,
            includeSleep: includeSleep,
            consumePendingFile: true
        )
        return .result(value: result.jsonString)
    }
}

/// Exposes RelaySync's Shortcuts actions automatically inside the Apple Shortcuts gallery & Siri.
struct RelaySyncShortcutsProvider: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ExportRelaySyncDataIntent(),
            phrases: [
                "Export latest \(.applicationName) data",
                "Sync \(.applicationName) health data",
            ],
            shortTitle: "Export RelaySync Data",
            systemImageName: "waveform.path.ecg"
        )
    }
}
