import Flutter
import HealthKit
import UIKit
import XCTest
import AppIntents
@testable import Runner

@MainActor
class RunnerTests: XCTestCase {

  func testLegacyOverlapRequiresOurOwnSourceAndOldWriter() {
    func legacy(_ source: String, _ id: String?, _ version: String?) -> Bool {
      HealthAuthBridge.isLegacyWrite(source: source, own: "fixture", identifier: id, version: version)
    }
    XCTAssertTrue(legacy("fixture", "wbs:steps:123", nil))
    XCTAssertTrue(legacy("fixture", nil, "1.5.16"))
    XCTAssertFalse(legacy("watch", "wbs:steps:123", "1.5.16"))
    XCTAssertFalse(legacy("fixture", "relaysync.steps.2026-07-30.0", "2.5.0"))
    XCTAssertFalse(legacy("fixture", nil, "2.5.0"))
  }

  private func oxygenArgs(_ end: Int) -> [String: Any] {
    [
      "type": "oxygen_saturation", "day": "2026-08-01", "value": 97.5,
      "startTime": end - 14_400_000, "endTime": end - 14_400_000, "consentFrom": end - 28_800_000,
      "source": "band", "deviceFamily": "gen5", "method": "overnight_spo2_v2",
      "version": end
    ]
  }

  func testOxygenAcceptsOnlyConsentedCompletedEstimatesForTheLocalWakeDay() throws {
    let end = 1_785_571_200_000 // 08:00 UTC
    let consent = end - 28_800_000
    let args = oxygenArgs(end)
    let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
    var past = args
    past["consentFrom"] = end
    XCTAssertNotNil(HealthAuthBridge.oxygenNight(past, consent: end, now: end, timeZone: utc))
    XCTAssertNil(HealthAuthBridge.oxygenNight(past, consent: consent, now: end, timeZone: utc))
    for percent in [70.0, 97.5, 100.0] {
      var input = args
      input["value"] = percent
      let night = try XCTUnwrap(HealthAuthBridge.oxygenNight(input, consent: consent,
        now: end, timeZone: utc))
      XCTAssertEqual(night.fraction, percent / 100, accuracy: 1e-12)
      XCTAssertEqual(night.start, night.end)
      XCTAssertEqual(night.start, Date(timeIntervalSince1970: Double(end - 14_400_000) / 1000))
      XCTAssertLessThan(night.end, Date(timeIntervalSince1970: Double(end) / 1000))
      XCTAssertEqual(night.identifier, "relaysync.oxygen_saturation.2026-08-01")
      XCTAssertEqual(night.version, end)
    }
    func rejected(_ input: [String: Any]) {
      XCTAssertNil(HealthAuthBridge.oxygenNight(input, consent: consent, now: end, timeZone: utc))
    }
    for key in args.keys {
      var input = args
      input.removeValue(forKey: key)
      rejected(input)
    }
    let invalid: [String: [Any]] = [
      "value": [Double.nan, Double.infinity, 0.975, 69.99, 100.01, "97", true],
      "type": ["hrv"], "source": ["comparison", "synthetic", "whoop_export", "cloud_v2"],
      "deviceFamily": ["gen4", "unknown"], "method": ["raw", "score", "comparison"],
      "day": ["2026-08-02", "2026-02-30", "2026-08-01.extra"],
      "consentFrom": [0, consent - 1, true], "version": [0, -1, true, "1"],
      "startTime": [0, -1, end], "endTime": [consent, end + 1],
      "synthetic": [true], "userEntered": [true], "syncIdentifier": ["other"]
    ]
    for (key, values) in invalid {
      for value in values {
        var input = args
        input[key] = value
        rejected(input)
      }
    }
    var long = args
    long["endTime"] = end
    long["startTime"] = end - 86_400_001
    long["consentFrom"] = end - 86_400_001
    XCTAssertNil(HealthAuthBridge.oxygenNight(long, consent: end - 86_400_001, now: end, timeZone: utc))
    XCTAssertNil(HealthAuthBridge.oxygenNight(args, consent: consent, now: end,
      timeZone: try XCTUnwrap(TimeZone(secondsFromGMT: -36_000))))
  }

  func testOxygenRequiresTheFlutterNumberTypesBeforeConversion() throws {
    let end = 1_785_571_200_000
    let consent = end - 28_800_000
    let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
    var args = oxygenArgs(end)
    args["value"] = NSNumber(value: 97.0)
    args["version"] = NSNumber(value: Int32(1))
    args["startTime"] = NSNumber(value: Int64(consent))
    args["endTime"] = NSNumber(value: Int64(end))
    args["consentFrom"] = NSNumber(value: Int64(consent))
    let night = try XCTUnwrap(HealthAuthBridge.oxygenNight(args, consent: consent, now: end, timeZone: utc))
    XCTAssertEqual(night.fraction, 0.97, accuracy: 1e-12)
    for key in ["startTime", "endTime", "consentFrom", "version"] {
      var wrong = args
      let integer = try XCTUnwrap(args[key] as? NSNumber)
      wrong[key] = NSNumber(value: integer.doubleValue)
      XCTAssertNil(HealthAuthBridge.oxygenNight(wrong, consent: consent, now: end, timeZone: utc), key)
    }
    for value in [NSNumber(value: 97), NSNumber(value: Float(97))] {
      args["value"] = value
      XCTAssertNil(HealthAuthBridge.oxygenNight(args, consent: consent, now: end, timeZone: utc))
    }
  }

  func testOxygenCannotInheritAnotherChoiceOrAnOldGrant() throws {
    let suite = "oxygen.consent.\(UUID().uuidString)"
    let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let key = "flutter.health_oxygen_saturation_from_ms"
    prefs.set(true, forKey: "flutter.health_sync")
    prefs.set(true, forKey: "flutter.health_share_oxygen_saturation")
    prefs.set("oxygen_saturation", forKey: "flutter.health.apple_selected_core")
    prefs.set("old", forKey: "flutter.health_direct_oxygen_scope")
    XCTAssertNil(HealthAuthBridge.oxygenConsent(prefs))
    for invalid in [true, "123", 0, -1, NSNumber(value: 1_785_571_200_000.0)] as [Any] {
      prefs.set(invalid, forKey: key)
      XCTAssertNil(HealthAuthBridge.oxygenConsent(prefs))
    }
    prefs.set(123, forKey: key)
    XCTAssertEqual(HealthAuthBridge.oxygenConsent(prefs), 123)
    for invalid in [false, 1, "true"] as [Any] {
      prefs.set(invalid, forKey: "flutter.health_sync")
      XCTAssertNil(HealthAuthBridge.oxygenConsent(prefs))
    }
  }

  func testOxygenRechecksGrantAndSerializesOnlyTheReservedNight() throws {
    let suite = "oxygen.save.\(UUID().uuidString)"
    let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let type = try XCTUnwrap(HKObjectType.quantityType(forIdentifier: .oxygenSaturation))
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .current
    let wake = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 8, day: 1, hour: 8)))
    let end = Int(wake.timeIntervalSince1970 * 1000)
    let key = "flutter.health_oxygen_saturation_from_ms"
    var args = oxygenArgs(end)
    var grant = HKAuthorizationStatus.sharingAuthorized
    var samples: [HKQuantitySample] = []
    var finish: ((Bool, Error?) -> Void)?
    var replies: [String] = []
    func send(_ done: XCTestExpectation? = nil) {
      HealthAuthBridge.saveOxygen(args, type: type, prefs: prefs, now: end,
        authorization: { requested in
          XCTAssertEqual(requested, type)
          return grant
        }, save: { sample, completion in
          samples.append(sample)
          finish = completion
        }, result: { value in
          replies.append(value as! String)
          done?.fulfill()
        })
    }
    prefs.set(true, forKey: "flutter.health_sync")
    send()
    prefs.set(end - 28_800_000, forKey: key)
    grant = .notDetermined
    send()
    grant = .sharingDenied
    send()
    XCTAssertEqual(replies, ["disabled", "notDetermined", "denied"])
    XCTAssertTrue(samples.isEmpty)

    grant = .sharingAuthorized
    let initial = expectation(description: "initial acknowledgement")
    send(initial)
    send()
    XCTAssertEqual(replies.last, "pending")
    XCTAssertEqual(samples.count, 1)
    let sample = try XCTUnwrap(samples.first)
    XCTAssertEqual(sample.quantityType, type)
    XCTAssertEqual(sample.quantity.doubleValue(for: .percent()), 0.975, accuracy: 1e-12)
    XCTAssertEqual(sample.startDate, wake.addingTimeInterval(-14_400))
    XCTAssertEqual(sample.endDate, sample.startDate)
    XCTAssertLessThan(sample.endDate, wake)
    XCTAssertTrue(calendar.isDate(sample.startDate, inSameDayAs: wake))
    XCTAssertNil(sample.metadata?[HKMetadataKeyWasUserEntered])
    XCTAssertEqual(sample.metadata?["relaysync.oxygenMethod"] as? String,
                   "overnight_spo2_v2")
    XCTAssertEqual(sample.metadata?["relaysync.oxygenSource"] as? String, "band.gen5")
    finish?(true, nil)
    wait(for: [initial], timeout: 1)
    XCTAssertEqual(replies.last, "written")

    // Dart missed the successful callback. A retry reuses the exact slot and
    // version; only a corrected reading advances the reserved version.
    for revision in [end, end + 1, end + 2] {
      if revision == end + 1 {
        args["startTime"] = end - 12_600_000
        args["endTime"] = end - 12_600_000
      }
      if revision == end + 2 { args["value"] = 98.0 }
      args["version"] = revision
      let ack = expectation(description: "revision \(revision)")
      send(ack)
      finish?(true, nil)
      wait(for: [ack], timeout: 1)
      XCTAssertEqual(replies.last, "written")
    }
    XCTAssertEqual(samples.compactMap { $0.metadata?[HKMetadataKeySyncVersion] as? Int },
                   [end, end, end + 1, end + 2])
    XCTAssertEqual(samples.compactMap { $0.metadata?[HKMetadataKeySyncIdentifier] as? String },
                   Array(repeating: "relaysync.oxygen_saturation.2026-08-01", count: 4))
    XCTAssertEqual(samples.map(\.startDate), [sample.startDate, sample.startDate,
      wake.addingTimeInterval(-12_600), wake.addingTimeInterval(-12_600)])
    XCTAssertTrue(samples.allSatisfy { $0.startDate == $0.endDate && $0.endDate < wake })
    XCTAssertEqual(samples.last?.quantity.doubleValue(for: .percent()), 0.98)
    grant = .sharingDenied
    send()
    XCTAssertEqual(replies.last, "denied")
    XCTAssertEqual(samples.count, 4)
  }

  func testHrvWindowsUseOnlyClosedConsentedBlocksAndStablePerTypeIDs() {
    let block = 1_800_000_000_000
    func slot(_ offset: Int, _ key: String = "hrv", duration: Int = 60_000,
              consent: Int = 0, elapsed: Int = 300_000,
              args: [String: Any] = ["version": 1]) -> String? {
      HealthAuthBridge.hrvWindowSync(key: key, from: block + offset,
        to: block + offset + duration, consent: block + consent,
        now: block + elapsed, args: args)?.identifier
    }
    for key in ["hrv", "rmssd"] {
      for offset in [0, 1_000, 37_000, 120_000, 240_000] {
        XCTAssertEqual(slot(offset, key), "relaysync.\(key).window.\(block)")
      }
      XCTAssertNil(slot(241_000, key))
      XCTAssertNil(slot(500, key))
      XCTAssertNil(slot(0, key, duration: 0))
      XCTAssertNil(slot(0, key, duration: 59_999))
      XCTAssertNil(slot(0, key, duration: 60_001))
      XCTAssertNil(slot(120_000, key, consent: 1))
      XCTAssertNil(slot(0, key, consent: -block))
      XCTAssertNil(slot(0, key, elapsed: 299_999))
      XCTAssertNil(slot(300_000, key, elapsed: 299_999))
      XCTAssertNil(slot(0, key, args: ["day": "2026-08-01", "version": 1]))
      XCTAssertNil(slot(0, key, args: [:]))
      XCTAssertNil(slot(0, key, args: ["version": "1"]))
      XCTAssertNil(slot(0, key, args: ["version": 0]))
      XCTAssertNil(slot(0, key, args: ["version": -1]))
      XCTAssertEqual(slot(300_000, key, elapsed: 600_000),
                     "relaysync.\(key).window.\(block + 300_000)")
    }
    XCTAssertNil(slot(0, "sleep"))
    let summary: [String: Any] = ["version": 1, "pairCount": 5, "consentFrom": block - 1100,
      "firstIntervalStart": block - 1100, "lastBeatEnd": block + 4900]
    XCTAssertEqual(slot(0, "rmssd", duration: 300_000, consent: -1100, args: summary),
                   slot(0, "rmssd"))
    XCTAssertNil(slot(0, "rmssd", duration: 300_000, args: summary))
    var early = summary
    early["firstIntervalStart"] = block - 1101
    XCTAssertNil(slot(0, "rmssd", duration: 300_000, consent: -1100, args: early))
    XCTAssertNil(slot(0, "rmssd", duration: 300_000))
    XCTAssertNil(slot(0, "hrv", duration: 300_000, consent: -1100, args: summary))
    var sdnn: [String: Any] = ["version": 1, "nnCount": 21, "consentFrom": block,
      "firstIntervalStart": block, "lastBeatEnd": block + 21_000]
    XCTAssertEqual(slot(0, duration: 300_000, args: sdnn), slot(0))
    XCTAssertNil(slot(0, "rmssd", duration: 300_000, args: sdnn))
    XCTAssertNil(slot(0, args: sdnn))
    XCTAssertNil(slot(0, duration: 300_000, elapsed: 299_999, args: sdnn))
    for (field, value) in [("nnCount", 20), ("firstIntervalStart", block - 1),
                           ("lastBeatEnd", block + 300_000), ("pairCount", 5)] {
      var invalid = sdnn
      invalid[field] = value
      XCTAssertNil(slot(0, duration: 300_000, args: invalid))
    }
    sdnn["consentFrom"] = block - 1
    XCTAssertNil(slot(0, duration: 300_000, args: sdnn))
    XCTAssertNil(slot(0, "rmssd", consent: -1100, args: summary))
    XCTAssertNil(slot(1000, "rmssd", duration: 300_000, consent: -1100, args: summary))
  }

  func testHrvUsesDurationLimitsInSeconds() {
    XCTAssertTrue(HealthAuthBridge.permitsHrvDuration(300, minimum: 300, maximum: 300))
    XCTAssertTrue(HealthAuthBridge.permitsHrvDuration(60, minimum: nil, maximum: nil))
    XCTAssertFalse(HealthAuthBridge.permitsHrvDuration(60, minimum: 61, maximum: nil))
    XCTAssertFalse(HealthAuthBridge.permitsHrvDuration(300, minimum: nil, maximum: 299))
  }

  func testHrvRetryAndCorrectionKeepTheBlockIDAndReservedVersion() throws {
    let block = 1_800_000_000_000
    for key in ["hrv", "rmssd"] {
      let firstVersion = block + 300_000
      for revision in [firstVersion, firstVersion, firstVersion + 1] {
        let window = try XCTUnwrap(HealthAuthBridge.hrvWindowSync(
          key: key, from: block + 49_000, to: block + 109_000,
          consent: block, now: block + 600_000, args: ["version": revision]))
        XCTAssertEqual(window.identifier, "relaysync.\(key).window.\(block)")
        XCTAssertEqual(window.version, revision)
      }
    }
  }

  private func ready(_ bridge: ShortcutSyncBridge) {
    bridge.receive(FlutterMethodCall(methodName: "ready", arguments: nil)) { _ in }
  }

  func testReplyNeverTreatsMissingOrMalformedResponseAsSuccess() {
    let values: [Any?] = [nil, true, [:], ["status": "complete"],
                       ["status": "complete", "records": -1],
                       FlutterError(code: "storage", message: "Failed", details: nil)]
    for value in values {
      XCTAssertThrowsError(try ShortcutSyncReply(value))
    }
    XCTAssertEqual(try ShortcutSyncReply(["status": "complete", "records": 17]).records, 17)
    XCTAssertEqual(try ShortcutSyncReply(["status": "partial", "records": 3]).status, "partial")
  }

  func testWaitsForDartReadinessAndDispatchesOnlyOnce() async throws {
    var runs = 0
    let bridge = ShortcutSyncBridge { method, args, reply in
      XCTAssertEqual(method, "run")
      XCTAssertGreaterThan((args as! [String: Any])["budgetMs"] as! Int, 0)
      runs += 1
      reply(["status": "complete", "records": 8])
    }
    let request = Task { try await bridge.sync(timeout: 1) }
    await Task.yield()
    XCTAssertEqual(runs, 0)
    ready(bridge)
    let response = try await request.value
    XCTAssertEqual(response.records, 8)
    ready(bridge)
    XCTAssertEqual(runs, 1)
  }

  func testBuzzRelaysDartAnswerAndTimesOutWithoutOne() async {
    var methods: [String] = []
    let bridge = ShortcutSyncBridge { method, _, reply in
      methods.append(method)
      if methods.count == 1 { reply("notConnected") }
    }
    let beforeReady = await bridge.buzz(timeout: 0.2)
    XCTAssertEqual(beforeReady, .timedOut)
    XCTAssertTrue(methods.isEmpty)
    ready(bridge)
    let firstReply = await bridge.buzz(timeout: 1)
    XCTAssertEqual(firstReply, .notConnected)
    let missingReply = await bridge.buzz(timeout: 0.2)
    XCTAssertEqual(missingReply, .timedOut)
    XCTAssertEqual(methods, ["buzz", "buzz"])
  }

  func testOverlappingRequestsDoNotStartAnotherSync() async throws {
    var reply: FlutterResult?
    let bridge = ShortcutSyncBridge { _, _, result in reply = result }
    ready(bridge)
    let first = Task { try await bridge.sync(timeout: 1) }
    while reply == nil { await Task.yield() }
    let second = try await bridge.sync(timeout: 1)
    XCTAssertEqual(second.status, "alreadyRunning")
    reply?(["status": "complete", "records": 2])
    let response = try await first.value
    XCTAssertEqual(response.status, "complete")
  }

  func testDeadlineCancelsAndIgnoresLateReply() async throws {
    var runReply: FlutterResult?
    var cancelledId: String?
    let bridge = ShortcutSyncBridge { method, args, reply in
      if method == "run" { runReply = reply }
      if method == "cancel" { cancelledId = (args as? [String: Any])?["id"] as? String }
    }
    ready(bridge)
    do {
      _ = try await bridge.sync(id: "expired", timeout: 0.02)
      XCTFail("A deadline must not report completion")
    } catch let error as ShortcutSyncFailure {
      XCTAssertEqual(error.code, "timedOut")
      XCTAssertFalse(error.canIgnore)
    }
    XCTAssertEqual(cancelledId, "expired")
    runReply?(["status": "complete", "records": 99])
  }

  func testTaskCancellationIsForwardedToMatchingRequest() async throws {
    var started = false
    var cancelled = false
    let bridge = ShortcutSyncBridge { method, args, _ in
      if method == "run" { started = true }
      if method == "cancel" {
        cancelled = (args as? [String: Any])?["id"] as? String == "cancel-me"
      }
    }
    ready(bridge)
    let request = Task { try await bridge.sync(id: "cancel-me", timeout: 1) }
    while !started { await Task.yield() }
    bridge.cancel(id: "some-other-request")
    XCTAssertFalse(cancelled)
    request.cancel()
    do {
      _ = try await request.value
      XCTFail("Cancelled request completed")
    } catch let error as ShortcutSyncFailure {
      XCTAssertEqual(error.code, "cancelled")
    }
    XCTAssertTrue(cancelled)
  }

  func testMissingReadinessDoesNotDispatchALateSync() async throws {
    var dispatched = false
    let bridge = ShortcutSyncBridge { _, _, _ in dispatched = true }
    do {
      _ = try await bridge.sync(timeout: 0.02)
      XCTFail("Missing readiness must time out")
    } catch let error as ShortcutSyncFailure {
      XCTAssertEqual(error.code, "timedOut")
    }
    ready(bridge)
    XCTAssertFalse(dispatched)
  }

  func testProgressBelongsOnlyToTheActiveRequest() async throws {
    var reply: FlutterResult?
    var updates = 0
    let bridge = ShortcutSyncBridge { _, _, result in reply = result }
    ready(bridge)
    let request = Task {
      try await bridge.sync(id: "active", timeout: 5, progress: { _ in updates += 1 })
    }
    while reply == nil { await Task.yield() }
    for id in ["old", "active"] {
      bridge.receive(FlutterMethodCall(methodName: "progress",
        arguments: ["id": id, "phase": "syncing", "batches": 2])) { _ in }
    }
    XCTAssertEqual(updates, 1)
    reply?(["status": "complete", "records": 2])
    _ = try await request.value
    bridge.receive(FlutterMethodCall(methodName: "progress",
      arguments: ["id": "active"])) { _ in }
    XCTAssertEqual(updates, 1)
  }

  func testSyncIntentIgnoresOnlyOptedInConnectivityErrors() async throws {
    guard #available(iOS 16.0, *) else { throw XCTSkip("App Intents require iOS 16") }
    for code in ["bluetoothUnavailable", "bandUnreachable", "permissionDenied",
                 "notPaired", "setupRequired", "failed", "timedOut", "cancelled"] {
      for ignore in [false, true] {
        let bridge = ShortcutSyncBridge { _, _, reply in
          reply(["status": code, "records": 0])
        }
        ready(bridge)
        var intent = SyncDataIntent()
        intent.ignoreConnectivityErrors = ignore
        let shouldIgnore = ignore && ["bluetoothUnavailable", "bandUnreachable"].contains(code)
        do {
          let message = try await intent.syncMessage(using: bridge)
          XCTAssertTrue(shouldIgnore, "Unexpected suppression of \(code)")
          XCTAssertTrue(message.hasPrefix("Skipped:"))
        } catch let error as ShortcutSyncFailure {
          XCTAssertFalse(shouldIgnore, "Expected suppression of \(code)")
          XCTAssertEqual(error.code, code)
        }
      }
    }
  }

  func testRealFlutterBridgeReportsUnpairedInsteadOfFalseSuccess() async throws {
    XCTAssertNotNil((UIApplication.shared.delegate as? AppDelegate)?.sharedEngine)
    do {
      _ = try await ShortcutSyncBridge.shared.sync(timeout: 25)
      XCTFail("The clean simulator has no paired band")
    } catch let error as ShortcutSyncFailure {
      XCTAssertEqual(error.code, "notPaired")
    }
  }

  func testSiriSaysWhyANumberIsHeldBackInsteadOfAskingForASync() {
    func suite(_ kv: [String: Any]) -> UserDefaults {
      let d = UserDefaults(suiteName: "siri.pending.\(UUID().uuidString)")!
      for (k, v) in kv { d.set(v, forKey: k) }
      return d
    }
    let line = { (kv: [String: Any], ring: String, noun: String, held: Bool) in
      OpenStrapShared.pendingLine(ring: ring, noun: noun, heldOver: held, in: suite(kv))
    }
    XCTAssertEqual(
      line(["ring_recovery_state": 1, "ring_recovery_value": "Calibrating",
            "ring_recovery_sub": "2 of 4 nights", "overnight_why": ""],
           "recovery", "Readiness", true),
      "Readiness is still calibrating, 2 of 4 nights so far.")
    // A provisional score stays unspoken.
    let provisional = line(["ring_recovery_state": 1, "ring_recovery_value": "71",
                            "ring_recovery_sub": "Finishing up"],
                           "recovery", "Readiness", true)
    XCTAssertEqual(provisional, "Readiness is still finishing up. Ask again a little later.")
    XCTAssertFalse(provisional?.contains("71") ?? true)
    XCTAssertEqual(
      line(["ring_sleep_state": 2, "overnight_why": "Last night is still being worked out."],
           "sleep", "Sleep", true),
      "Last night is still being worked out.")
    // The day's strain is never held over with the night.
    XCTAssertNil(line(["overnight_why": "Last night is still being worked out."],
                      "strain", "Strain", false))
    // A snapshot from before the ring keys existed still gets the sync advice.
    XCTAssertNil(line([:], "recovery", "Readiness", true))
  }
}
