import Flutter
import CoreFoundation
import HealthKit
import UIKit

// Per-type WRITE authorization status → Dart. The `health` plugin cannot read
// write auth on iOS (HealthKit hides it from the plugin by design), but
// HKHealthStore.authorizationStatus(for:) DOES answer for the share side —
// only READ denial is withheld, so an app can tell "granted"/"denied"/
// "not yet asked" apart for writes, which is exactly what a settings screen
// needs. Without this, a revoked grant only surfaced as a silently skipped
// export.
//
// `authorizationStatus` is synchronous and never prompts, so this is safe to
// call on app resume and on every settings-screen open.

enum HealthAuthBridge {
  private static let channelName = "openstrap/health_auth"
  private static let store = HKHealthStore()
  // Main queue only. A timed-out Dart call may still be retiring old slots.
  private static var writing = false
  private static let measurements: Set<String> = [
    "hrv", "rmssd", "wrist_temperature", "oxygen_saturation"
  ]
  private static var pendingMeasurements = Set<String>()

  static var canPresentAuthorization: Bool {
    let app = UIApplication.shared
    return app.applicationState == .active && app.connectedScenes.contains {
      $0 is UIWindowScene && $0.delegate is SceneDelegate && $0.activationState == .foregroundActive
    }
  }

  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: channelName, binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "requestWrite":
        guard HKHealthStore.isHealthDataAvailable(),
              let args = call.arguments as? [String: Any],
              let keys = args["types"] as? [String],
              !keys.isEmpty, keys.allSatisfy(enabled) else {
          result(false)
          return
        }
        let types = Set(keys.compactMap { objectType(for: $0) }.filter {
          store.authorizationStatus(for: $0) == .notDetermined
        })
        // A decided or unsupported type needs no sheet. Dart reads each
        // actual status afterwards; completing the request is not a grant.
        guard !types.isEmpty else {
          result(true)
          return
        }
        guard canPresentAuthorization else {
          result(false)
          return
        }
        store.requestAuthorization(toShare: types, read: nil) { completed, error in
          DispatchQueue.main.async { result(completed && error == nil) }
        }
      case "legacyIntervals":
        legacyIntervals(call.arguments, result: result)
      case "saveHrvWindow":
        guard let args = call.arguments as? [String: Any],
              let key = args["type"] as? String, key == "hrv" || key == "rmssd" else {
          result("invalid")
          return
        }
        saveMeasurement(args, key: key, result: result) { type, value, start, end, metadata in
          HKQuantitySample(
            type: type, quantity: HKQuantity(unit: .secondUnit(with: .milli), doubleValue: value),
            start: start, end: end, metadata: metadata)
        }
      case "saveOxygenSaturation":
        guard HKHealthStore.isHealthDataAvailable(),
              let type = objectType(for: "oxygen_saturation") as? HKQuantityType else {
          result("unsupported")
          return
        }
        saveOxygen(call.arguments, type: type, prefs: .standard,
          now: Int(Date().timeIntervalSince1970 * 1000),
          authorization: { store.authorizationStatus(for: $0) },
          save: { sample, completion in store.save(sample, withCompletion: completion) },
          result: result)
      case "saveMeasurement":
        saveMeasurement(call.arguments, key: "wrist_temperature", result: result) {
          type, value, start, end, metadata in
          var info = metadata
          info[HKMetadataKeyBodyTemperatureSensorLocation] =
            NSNumber(value: HKBodyTemperatureSensorLocation.other.rawValue)
          info["RelaySyncTemperatureSite"] = "Wrist skin"
          return HKQuantitySample(
            type: type, quantity: HKQuantity(unit: .degreeCelsius(), doubleValue: value),
            start: start, end: end, metadata: info)
        }
      case "saveVitals":
        guard !writing else {
          result(false)
          return
        }
        writing = true
        saveVitals(call.arguments) { value in
          writing = false
          result(value)
        }
      case "writeStatus":
        let args = call.arguments as? [String: Any] ?? [:]
        let keys = args["types"] as? [String] ?? []
        var out: [[String: Any]] = []
        for key in keys {
          guard HKHealthStore.isHealthDataAvailable(), let type = objectType(for: key) else {
            out.append(["type": key, "status": "unsupported"])
            continue
          }
          out.append([
            "type": key,
            "status": statusString(store.authorizationStatus(for: type)),
          ])
        }
        result(out)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  static func isLegacyWrite(source: String, own: String, identifier: String?, version: String?) -> Bool {
    source == own && (identifier?.hasPrefix("wbs:") == true || version?.hasPrefix("1.") == true)
  }

  // Write access lets the app see its own samples. Never ask for read access,
  // fetch workouts or pass identifiers or measurement values to Dart.
  private static func legacyIntervals(_ raw: Any?, result: @escaping FlutterResult) {
    let unavailable = FlutterError(code: "prior_writes_unavailable", message: nil, details: nil)
    guard let args = raw as? [String: Any],
          let keys = args["types"] as? [String], !keys.isEmpty,
          let from = args["start"] as? Int, let to = args["end"] as? Int,
          from > 0, to > from, to - from <= 26 * 3600000,
          HKHealthStore.isHealthDataAvailable() else {
      result(unavailable)
      return
    }
    let own = HKSource.default()
    var intervals: [String: [[Int]]] = [:]
    func read(_ index: Int) {
      guard index < keys.count else {
        result(intervals)
        return
      }
      let key = keys[index]
      guard let type = objectType(for: key), enabled(key),
            store.authorizationStatus(for: type) == .sharingAuthorized else {
        result(unavailable)
        return
      }
      let overnight = ["sleep", "wrist_temperature", "resting_hr", "resp_rate", "oxygen_saturation"].contains(key)
      // Include point samples exactly on the lower boundary. Dart applies
      // the precise half-open window before allocating any new slots.
      let start = Date(timeIntervalSince1970: Double(from) / 1000 - (overnight ? 86400 : 0) - 1)
      let end = Date(timeIntervalSince1970: Double(to) / 1000)
      let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
        HKQuery.predicateForObjects(from: own),
        HKQuery.predicateForSamples(withStart: start, end: end, options: [])
      ])
      let query = HKSampleQuery(sampleType: type, predicate: predicate, limit: HKObjectQueryNoLimit,
                                sortDescriptors: nil) { _, samples, error in
        guard error == nil, let samples else {
          DispatchQueue.main.async { result(unavailable) }
          return
        }
        let matches = samples.compactMap { sample -> [Int]? in
          let revision = sample.sourceRevision
          guard isLegacyWrite(source: revision.source.bundleIdentifier, own: own.bundleIdentifier,
                              identifier: sample.metadata?[HKMetadataKeySyncIdentifier] as? String,
                              version: revision.version) else { return nil }
          return [Int((sample.startDate.timeIntervalSince1970 * 1000).rounded()),
                  Int((sample.endDate.timeIntervalSince1970 * 1000).rounded())]
        }
        DispatchQueue.main.async {
          intervals[key] = matches
          read(index + 1)
        }
      }
      store.execute(query)
    }
    read(0)
  }

  // Both the grant display and the writer use this allowlist.
  private static func objectType(for key: String) -> HKSampleType? {
    switch key {
    case "sleep":
      return HKObjectType.categoryType(forIdentifier: .sleepAnalysis)
    case "steps":
      return HKObjectType.quantityType(forIdentifier: .stepCount)
    case "active_energy":
      return HKObjectType.quantityType(forIdentifier: .activeEnergyBurned)
    case "basal_energy":
      return HKObjectType.quantityType(forIdentifier: .basalEnergyBurned)
    case "resting_hr":
      return HKObjectType.quantityType(forIdentifier: .restingHeartRate)
    case "hrv":
      return HKObjectType.quantityType(forIdentifier: .heartRateVariabilitySDNN)
    case "rmssd":
      return HealthKitRmssdWriter.rmssdType()
    case "wrist_temperature":
      return HKObjectType.quantityType(forIdentifier: .bodyTemperature)
    case "oxygen_saturation":
      return HKObjectType.quantityType(forIdentifier: .oxygenSaturation)
    case "resp_rate":
      return HKObjectType.quantityType(forIdentifier: .respiratoryRate)
    case "heart_rate":
      return HKObjectType.quantityType(forIdentifier: .heartRate)
    default:
      return nil
    }
  }

  static func enabled(_ key: String) -> Bool {
    let prefs = UserDefaults.standard
    if key == "oxygen_saturation" { return oxygenConsent(prefs) != nil }
    guard prefs.bool(forKey: "flutter.health_sync") else { return false }
    if key == "hrv" || key == "rmssd" {
      return prefs.integer(forKey: "flutter.health_\(key)_from_ms") > 0
    }
    if measurements.contains(key) || key == "active_energy" || key == "basal_energy" {
      return prefs.bool(forKey: "flutter.health_share_\(key)")
    }
    guard let selection = prefs.object(forKey: "flutter.health.apple_selected_core") else {
      return true
    }
    return (selection as? String)?.components(separatedBy: ",").contains(key) == true
  }

  private static func nextVersion() -> Int {
    let versionKey = "relaysync.health.lastVersion"
    let version = max(Int(Date().timeIntervalSince1970 * 1000),
                      UserDefaults.standard.integer(forKey: versionKey) + 1)
    UserDefaults.standard.set(version, forKey: versionKey)
    return version
  }

  static func hrvWindowSync(key: String, from: Int, to: Int, consent: Int,
                            now: Int, args: [String: Any]) -> (identifier: String, version: Int)? {
    let block = from / 300_000 * 300_000
    guard key == "hrv" || key == "rmssd",
          args["day"] == nil, let version = args["version"] as? Int, version > 0,
          consent > 0, block >= consent, from % 1000 == 0,
          to > from, to - block <= 300_000,
          now >= block, now - block >= 300_000 else { return nil }
    if to - from == 300_000 {
      guard from == block,
            args["consentFrom"] as? Int == consent,
            let first = args["firstIntervalStart"] as? Int, first >= consent,
            let last = args["lastBeatEnd"] as? Int, first < last,
            last >= block, last < to else { return nil }
      if key == "hrv" {
        guard args["pairCount"] == nil, let count = args["nnCount"] as? Int,
              count >= 21, first >= block - 2400 else { return nil }
      } else {
        guard args["nnCount"] == nil, let pairs = args["pairCount"] as? Int,
              pairs >= 5 else { return nil }
      }
    } else {
      guard to - from == 60_000, args["pairCount"] == nil, args["nnCount"] == nil,
            args["firstIntervalStart"] == nil, args["lastBeatEnd"] == nil else { return nil }
    }
    return ("relaysync.\(key).window.\(block)", version)
  }

  static func permitsHrvDuration(_ seconds: TimeInterval, minimum: TimeInterval?,
                                 maximum: TimeInterval?) -> Bool {
    if let minimum = minimum, seconds < minimum { return false }
    if let maximum = maximum, seconds > maximum { return false }
    return true
  }

  // NSNumber casts coerce integral doubles and booleans. Check the Flutter
  // codec's signed Int32/Int64 or Double encoding before reading its value.
  private static func oxygenInteger(_ raw: Any?) -> Int? {
    guard let number = raw as? NSNumber,
          CFGetTypeID(number) == CFNumberGetTypeID(),
          ["i", "q"].contains(String(cString: number.objCType)) else { return nil }
    return number as? Int
  }

  static func oxygenConsent(_ prefs: UserDefaults) -> Int? {
    guard let sync = prefs.object(forKey: "flutter.health_sync") as? NSNumber,
          CFGetTypeID(sync) == CFBooleanGetTypeID(), sync.boolValue,
          let consent = oxygenInteger(prefs.object(forKey: "flutter.health_oxygen_saturation_from_ms")),
          consent > 0 else { return nil }
    return consent
  }

  static func oxygenNight(_ args: [String: Any], consent: Int, now: Int,
                          timeZone: TimeZone = .current)
    -> (identifier: String, version: Int, start: Date, end: Date, fraction: Double)? {
    // The signed Dart exporter verifies the primary night and its inputs.
    // Accept only its versioned estimate, never the comparison score or raw byte.
    guard Set(args.keys) == ["type", "day", "startTime", "endTime", "value",
                             "source", "deviceFamily", "method", "consentFrom", "version"],
          args["type"] as? String == "oxygen_saturation",
          args["source"] as? String == "band",
          args["deviceFamily"] as? String == "gen5",
          args["method"] as? String == "overnight_spo2_v2",
          let value = args["value"] as? NSNumber, String(cString: value.objCType) == "d",
          value.doubleValue.isFinite, (70...100).contains(value.doubleValue),
          let version = oxygenInteger(args["version"]), version > 0,
          consent > 0, oxygenInteger(args["consentFrom"]) == consent,
          let from = oxygenInteger(args["startTime"]), from > 0,
          let to = oxygenInteger(args["endTime"]), to >= from, to <= now,
          to - from <= 86_400_000 else { return nil }
    let start = Date(timeIntervalSince1970: Double(from) / 1000)
    let end = Date(timeIntervalSince1970: Double(to) / 1000)
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let day = String(format: "%04d-%02d-%02d", calendar.component(.year, from: end),
                     calendar.component(.month, from: end), calendar.component(.day, from: end))
    guard args["day"] as? String == day else { return nil }
    // Dart reserves one version per payload before dispatch, including retries.
    return ("relaysync.oxygen_saturation.\(day)", version, start, end, value.doubleValue / 100)
  }

  static func saveOxygen(
    _ raw: Any?, type: HKQuantityType, prefs: UserDefaults, now: Int,
    authorization: (HKQuantityType) -> HKAuthorizationStatus,
    save: (HKQuantitySample, @escaping (Bool, Error?) -> Void) -> Void,
    result: @escaping FlutterResult
  ) {
    guard let consent = oxygenConsent(prefs) else {
      result("disabled")
      return
    }
    guard type.identifier == HKQuantityTypeIdentifier.oxygenSaturation.rawValue,
          let args = raw as? [String: Any],
          let night = oxygenNight(args, consent: consent, now: now) else {
      result("invalid")
      return
    }
    let status = authorization(type)
    guard status == .sharingAuthorized else {
      result(statusString(status))
      return
    }
    let seconds = night.end.timeIntervalSince(night.start)
    guard permitsHrvDuration(seconds,
      minimum: type.isMinimumDurationRestricted ? type.minimumAllowedDuration : nil,
      maximum: type.isMaximumDurationRestricted ? type.maximumAllowedDuration : nil) else {
      result("durationRestricted")
      return
    }
    let sample = HKQuantitySample(
      type: type, quantity: HKQuantity(unit: .percent(), doubleValue: night.fraction),
      start: night.start, end: night.end, metadata: [
        HKMetadataKeySyncIdentifier: night.identifier,
        HKMetadataKeySyncVersion: night.version,
        "relaysync.oxygenMethod": "overnight_spo2_v2",
        "relaysync.oxygenSource": "band.gen5"
      ])
    submitMeasurement(sample, identifier: night.identifier, save: save, result: result)
  }

  private static func saveMeasurement(
    _ raw: Any?, key: String, result: @escaping FlutterResult,
    makeSample: (HKQuantityType, Double, Date, Date, [String: Any]) -> HKQuantitySample
  ) {
    guard let args = raw as? [String: Any],
          args["type"] as? String == key, measurements.contains(key),
          let value = args["value"] as? Double, value.isFinite,
          value > 0 || (value == 0 && ((key == "rmssd" && args["pairCount"] != nil) ||
                                      (key == "hrv" && args["nnCount"] != nil))),
          let from = args["startTime"] as? Int, let to = args["endTime"] as? Int,
          from > 0, to > from, to - from <= 86_400_000,
          to <= Int(Date().timeIntervalSince1970 * 1000)
    else {
      result("invalid")
      return
    }
    guard HKHealthStore.isHealthDataAvailable(),
          let type = objectType(for: key) as? HKQuantityType else {
      result("unsupported")
      return
    }
    guard enabled(key) else {
      result("disabled")
      return
    }
    let status = store.authorizationStatus(for: type)
    guard status == .sharingAuthorized else {
      result(statusString(status))
      return
    }
    let start = Date(timeIntervalSince1970: Double(from) / 1000)
    let end = Date(timeIntervalSince1970: Double(to) / 1000)
    let identifier: String
    let version: Int
    if key == "wrist_temperature" {
      guard let day = args["day"] as? String,
            day.range(of: "^[0-9]{4}-[0-9]{2}-[0-9]{2}$", options: .regularExpression) != nil else {
        result("invalid")
        return
      }
      identifier = "relaysync.\(key).\(day)"
      version = nextVersion()
    } else {
      let consent = UserDefaults.standard.integer(forKey: "flutter.health_\(key)_from_ms")
      guard let window = hrvWindowSync(key: key, from: from, to: to, consent: consent,
        now: Int(Date().timeIntervalSince1970 * 1000), args: args) else {
        result("invalid")
        return
      }
      guard permitsHrvDuration(end.timeIntervalSince(start),
        minimum: type.isMinimumDurationRestricted ? type.minimumAllowedDuration : nil,
        maximum: type.isMaximumDurationRestricted ? type.maximumAllowedDuration : nil) else {
        result("durationRestricted")
        return
      }
      identifier = window.identifier
      version = window.version
    }
    var metadata: [String: Any] = [
      HKMetadataKeySyncIdentifier: identifier,
      HKMetadataKeySyncVersion: version
    ]
    if key == "hrv" || key == "rmssd", to - from == 300_000 {
      // Sample dates delimit a bin, not a claim of uninterrupted capture.
      if key == "hrv" {
        metadata["relaysync.daytimeNNCount"] = args["nnCount"]
      } else {
        metadata["relaysync.daytimeQuietPairCount"] = args["pairCount"]
      }
      metadata["relaysync.firstIntervalStartMs"] = args["firstIntervalStart"]
      metadata["relaysync.lastBeatEndMs"] = args["lastBeatEnd"]
    }
    let sample = makeSample(type, value, start, end, metadata)
    submitMeasurement(sample, identifier: identifier,
      save: { sample, completion in store.save(sample, withCompletion: completion) },
      result: result)
  }

  private static func submitMeasurement(
    _ sample: HKQuantitySample, identifier: String,
    save: (HKQuantitySample, @escaping (Bool, Error?) -> Void) -> Void,
    result: @escaping FlutterResult
  ) {
    // A Dart timeout doesn't cancel a HealthKit callback. Serialize only this slot.
    guard pendingMeasurements.insert(identifier).inserted else {
      result("pending")
      return
    }
    save(sample) { saved, error in
      DispatchQueue.main.async {
        pendingMeasurements.remove(identifier)
        result(saved && error == nil ? "written" : "failed")
      }
    }
  }

  private static func saveVitals(_ raw: Any?, result: @escaping FlutterResult) {
    guard HKHealthStore.isHealthDataAvailable(),
          let args = raw as? [String: Any],
          let day = args["day"] as? String,
          day.range(of: "^[0-9]{4}-[0-9]{2}-[0-9]{2}$", options: .regularExpression) != nil,
          let rows = args["samples"] as? [[String: Any]] else {
      result(false)
      return
    }
    let version = nextVersion()
    func metadata(_ key: String, _ slot: String) -> [String: Any] {
      [
        HKMetadataKeySyncIdentifier: "relaysync.\(key).\(slot)",
        HKMetadataKeySyncVersion: version
      ]
    }
    var samples: [HKSample] = []
    var counts: [String: Int] = [:]
    var authorization: [String: Bool] = [:]
    for row in rows {
      guard let key = row["type"] as? String, !measurements.contains(key),
            let type = objectType(for: key) as? HKQuantityType,
            let ms = row["time"] as? Int,
            let value = (row["value"] as? NSNumber)?.doubleValue,
            value.isFinite, value > 0 else {
        result(false)
        return
      }
      // A grant change must not split a day's counter spans into partial slots.
      let allowed = authorization[key] ?? (store.authorizationStatus(for: type) == .sharingAuthorized)
      authorization[key] = allowed
      guard allowed, enabled(key) else {
        result(false)
        return
      }
      let start = Date(timeIntervalSince1970: Double(ms) / 1000)
      if key == "steps" || key == "active_energy" || key == "basal_energy" {
        guard let end = row["end"] as? Int, end > ms,
              key != "steps" || value.rounded() == value else {
          result(false)
          return
        }
        let index = counts[key, default: 0]
        let unit = key == "steps" ? HKUnit.count() : HKUnit.kilocalorie()
        samples.append(HKQuantitySample(
          type: type, quantity: HKQuantity(unit: unit, doubleValue: value),
          start: start, end: Date(timeIntervalSince1970: Double(end) / 1000),
          metadata: metadata(key, "\(day).\(index)")))
        counts[key] = index + 1
        continue
      }
      let minute = key == "heart_rate"
      let unit = HKUnit.count().unitDivided(by: .minute())
      // A re-derived sleep midpoint may move; the owning night does not.
      let slot = minute ? String(ms) : day
      samples.append(HKQuantitySample(
        type: type, quantity: HKQuantity(unit: unit, doubleValue: value),
        start: start, end: minute ? start.addingTimeInterval(60) : start,
        metadata: metadata(key, slot)))
    }
    if let night = args["sleep"] as? [String: Any] {
      if enabled("sleep"), let type = objectType(for: "sleep") as? HKCategoryType,
         store.authorizationStatus(for: type) == .sharingAuthorized,
         let sleep = try? HealthKitSleepWriter.buildSamples(
           night, type: type, metadata: { metadata("sleep", "\(day).\($0)") }),
         sleep.count > 1 {
        counts["sleep"] = sleep.count
        for sample in sleep { samples.append(sample) }
      } else {
        result(false)
        return
      }
    }
    guard let tails = (args["retire"] ?? [:]) as? [String: [String: Int]],
          UserDefaults.standard.bool(forKey: "flutter.health_sync"),
          !samples.isEmpty || !tails.isEmpty else {
      result(false)
      return
    }
    var pending: [(String, HKSampleType, NSPredicate)] = []
    for (key, tail) in tails {
      guard ["steps", "sleep", "active_energy", "basal_energy"].contains(key),
            let type = objectType(for: key), enabled(key),
            store.authorizationStatus(for: type) == .sharingAuthorized,
            let from = tail["from"], let to = tail["to"],
            from == counts[key, default: 0], from < to, to <= 86401,
            key != "sleep" || from > 1 ||
              (from == 0 && to > 1 && args["sleep"] == nil &&
               args["sleepRejected"] as? Bool == true) else {
        result(false)
        return
      }
      let ids = (from..<to).map { "relaysync.\(key).\(day).\($0)" }
      let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
        HKQuery.predicateForObjects(from: HKSource.default()),
        HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeySyncIdentifier, allowedValues: ids)
      ])
      pending.append((key, type, predicate))
    }
    // Never remove the old tail before the replacement is accepted. A
    // confirmed zero may have only a tail, with no new samples to save.
    func finish(_ ok: Bool) {
      guard ok, let (key, type, predicate) = pending.popLast() else {
        result(ok)
        return
      }
      guard enabled(key), store.authorizationStatus(for: type) == .sharingAuthorized else {
        result(false)
        return
      }
      store.deleteObjects(of: type, predicate: predicate) { deleted, _, error in
        DispatchQueue.main.async { finish(deleted && error == nil) }
      }
    }
    if samples.isEmpty {
      finish(true)
      return
    }
    store.save(samples) { saved, error in
      DispatchQueue.main.async { finish(saved && error == nil) }
    }
  }

  private static func statusString(_ status: HKAuthorizationStatus) -> String {
    switch status {
    case .sharingAuthorized:
      return "authorized"
    case .sharingDenied:
      return "denied"
    case .notDetermined:
      return "notDetermined"
    @unknown default:
      return "unknown"
    }
  }
}
