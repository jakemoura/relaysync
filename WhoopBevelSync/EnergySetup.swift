import Foundation
import HealthKit
import StrandAnalytics

struct EnergySetup: Codable, Equatable {
    enum RestingChoice: CaseIterable { case off, strap, strapAndSleep, allDay }

    // The first calorie profiles had only a combined pulse/resting switch.
    var enabled = false
    private struct Choices: Codable, Equatable {
        let resting: Bool
        let sleepStart: Int?
        let allDayStart: Int?
        let pulseStart: Int?
        let healthPulseStart: Int?
        // Keep the persisted key for step consent on existing installations.
        let walkingStart: Int?

        // Read the former source picker and preview flag until the next explicit save.
        enum LegacySource: String, Codable { case off, pulse, walking }
        var active: LegacySource?
        var activeStart: Int?
        var estimateSteps: Bool?
    }
    private var choices: Choices?
    private(set) var pastAllDay: IndexSet?
    var pounds = ""
    var feet = ""
    var inches = ""
    var age = ""
    var sex = ""

    init(weight: HKQuantity? = nil, height: HKQuantity? = nil, birthday: DateComponents? = nil,
         sex: HKBiologicalSex? = nil, now: Date = Date()) {
        let format = FloatingPointFormatStyle<Double>.number.grouping(.never).precision(.fractionLength(0...1))
        if let lb = weight?.doubleValue(for: .pound()), lb.isFinite, lb > 0 {
            pounds = lb.formatted(format)
        }
        if let value = height?.doubleValue(for: .inch()), (0...120).contains(value) {
            let total = (value * 10).rounded() / 10
            feet = String(Int(total / 12))
            inches = total.truncatingRemainder(dividingBy: 12).formatted(format)
        }
        let calendar = Calendar(identifier: .gregorian)
        if let birthday, birthday.year != nil, birthday.month != nil, birthday.day != nil,
           birthday.isValidDate(in: calendar), let date = calendar.date(from: birthday),
           let years = calendar.dateComponents([.year], from: date, to: now).year {
            age = String(years)
        }
        if sex == .male { self.sex = "male" }
        if sex == .female { self.sex = "female" }
    }

    mutating func useAvailableValues(from health: EnergySetup) {
        if !health.pounds.isEmpty { pounds = health.pounds }
        if !health.feet.isEmpty {
            feet = health.feet
            inches = health.inches
        }
        if !health.age.isEmpty { age = health.age }
        if !health.sex.isEmpty { sex = health.sex }
    }

    private var weightPounds: Double? {
        Double(pounds.replacingOccurrences(of: ",", with: "."))
    }

    private var totalInches: Double? {
        guard let feet = Int(feet), let inches = Double(inches.replacingOccurrences(of: ",", with: ".")),
              (0..<12).contains(inches) else { return nil }
        return Double(feet) * 12 + inches
    }

    var profile: EnergyProfile? {
        guard let age = Int(age), let weightPounds, let totalInches else { return nil }
        return EnergyProfile(age: age, sex: sex, weightKg: weightPounds * 0.45359237, heightCm: totalInches * 2.54)
    }

    var estimatesResting: Bool { choices?.resting ?? enabled }
    var estimatesActive: Bool { pulseStart != nil || walkingStart != nil }
    var allDayStart: Int? { estimatesResting ? choices?.allDayStart : nil }
    var sleepStart: Int? { estimatesResting && allDayStart == nil ? choices?.sleepStart : nil }
    var healthPulseStart: Int? { pulseStart == nil ? nil : choices?.healthPulseStart }

    var restingChoice: RestingChoice {
        guard estimatesResting else { return .off }
        if allDayStart != nil { return .allDay }
        return sleepStart == nil ? .strap : .strapAndSleep
    }

    var pulseStart: Int? {
        guard let choices else { return enabled ? 0 : nil }
        guard let source = choices.active else { return choices.pulseStart }
        return source == .pulse ? choices.activeStart ?? 0 : nil
    }

    var walkingStart: Int? {
        guard let choices, let source = choices.active else { return choices?.walkingStart }
        return source == .walking && choices.estimateSteps == true ? choices.activeStart : nil
    }

    mutating func choose(resting: Bool, active: Bool, sleep: Bool = false, at timestamp: Int) {
        choose(resting: resting ? (sleep ? .strapAndSleep : .strap) : .off, active: active, at: timestamp)
    }

    mutating func choose(resting: RestingChoice, active: Bool, at timestamp: Int) {
        // Preserve prior consent, but never backfill a newly enabled signal or a private preview.
        let firstMinute = (timestamp + 59) / 60 * 60
        let completed = timestamp / 60 * 60
        if resting != .allDay, let start = allDayStart, start < completed {
            // Protect full estimates on a later strap replay without extending consent.
            pastAllDay = (pastAllDay ?? []).union(IndexSet(integersIn: start..<completed))
        }
        choices = Choices(resting: resting != .off,
                          sleepStart: resting == .strapAndSleep ? sleepStart ?? firstMinute : nil,
                          allDayStart: resting == .allDay ? allDayStart ?? firstMinute : nil,
                          pulseStart: active ? pulseStart ?? firstMinute : nil,
                          healthPulseStart: active ? healthPulseStart ?? firstMinute : nil,
                          walkingStart: active ? walkingStart ?? firstMinute : nil)
        enabled = false
    }

    var exportTypes: Set<HKQuantityType> {
        var types = Set<HKQuantityType>()
        if estimatesResting { types.insert(EnergyExport.resting) }
        if estimatesActive { types.insert(EnergyExport.active) }
        return types
    }

    var activeProfile: EnergyProfile? { exportTypes.isEmpty ? nil : profile }

    func permissionNotice(allowed: Set<HKQuantityType>) -> String? {
        let denied = exportTypes.subtracting(allowed)
        var missing: [String] = []
        if denied.contains(EnergyExport.resting) { missing.append("Resting Energy") }
        if denied.contains(EnergyExport.active) { missing.append("Active Energy") }
        guard !missing.isEmpty else { return nil }
        return "Allow RelaySync to write \(missing.joined(separator: " and ")) in Apple Health to sync those estimates."
    }

    // Keep personal details out of file sharing, diagnostics and cloud backups.
    static let directory = URL.applicationSupportDirectory.appending(path: "Energy", directoryHint: .isDirectory)

    static func load(in directory: URL = directory) throws -> Self? {
        let data: Data
        do {
            data = try Data(contentsOf: directory.appending(path: "profile.json"))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        let saved = try JSONDecoder().decode(Self.self, from: data)
        guard saved.profile != nil else { throw InvalidProfile() }
        return saved
    }

    func save(in directory: URL = Self.directory) throws {
        guard profile != nil else { throw InvalidProfile() }
        try Self.saveProtected(self, named: "profile.json", in: directory)
    }

    static func saveProtected(_ value: some Encodable, named name: String, in directory: URL) throws {
        var folder = directory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        try JSONEncoder().encode(value).write(to: folder.appending(path: name),
                                             options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    struct InvalidProfile: LocalizedError {
        var errorDescription: String? {
            "Check your weight, height, age (18 or older) and sex. Enter inches from 0 to less than 12."
        }
    }

    func measurementEdits(from original: EnergySetup, at date: Date = Date()) throws -> [HKQuantitySample] {
        guard profile != nil, let weightPounds, let totalInches else { throw InvalidProfile() }
        var edits: [HKQuantitySample] = []
        let metadata = [HKMetadataKeyWasUserEntered: true]
        if weightPounds != original.weightPounds {
            edits.append(HKQuantitySample(type: HKQuantityType(.bodyMass),
                                          quantity: HKQuantity(unit: .pound(), doubleValue: weightPounds),
                                          start: date, end: date, metadata: metadata))
        }
        if totalInches != original.totalInches {
            edits.append(HKQuantitySample(type: HKQuantityType(.height),
                                          quantity: HKQuantity(unit: .inch(), doubleValue: totalInches),
                                          start: date, end: date, metadata: metadata))
        }
        return edits
    }

    @MainActor
    func writeMeasurements(from original: EnergySetup,
                           allowed: (HKQuantityType) -> Bool,
                           save: ([HKQuantitySample]) async throws -> Void) async throws -> [String] {
        guard !exportTypes.isEmpty else { return [] }
        var unavailable: [String] = []
        let permitted = try measurementEdits(from: original).filter { sample in
            if allowed(sample.quantityType) { return true }
            unavailable.append(sample.quantityType == HKQuantityType(.bodyMass) ? "Weight" : "Height")
            return false
        }
        if !permitted.isEmpty { try await save(permitted) }
        return unavailable
    }
}
