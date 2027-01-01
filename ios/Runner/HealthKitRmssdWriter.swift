import Flutter
import HealthKit
import UIKit

// HealthKit RMSSD availability and permission. HealthAuthBridge saves the
// individual windows for both HRV types. There is no per-night writer.
//
// The identifier is built from its raw string, not the SDK symbol: the symbol
// exists only in the iOS 27 SDK, and this file must still compile on older
// Xcode. Below iOS 27 the type lookup returns nil and every call answers
// "unsupported".

enum HealthKitRmssdWriter {
  private static let channelName = "openstrap/healthkit_rmssd"
  private static let store = HKHealthStore()
  private static let identifier = HKQuantityTypeIdentifier(
    rawValue: "HKQuantityTypeIdentifierHeartRateVariabilityRMSSD"
  )

  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: channelName, binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "status":
        guard let type = rmssdType() else {
          result("unsupported")
          return
        }
        result(statusString(store.authorizationStatus(for: type)))
      case "requestAuthorization":
        guard let type = rmssdType() else {
          result("unsupported")
          return
        }
        guard HealthAuthBridge.enabled("rmssd") else {
          result("disabled")
          return
        }
        let current = store.authorizationStatus(for: type)
        guard current == .notDetermined else {
          result(statusString(current))
          return
        }
        guard HealthAuthBridge.canPresentAuthorization else {
          result("notDetermined")
          return
        }
        store.requestAuthorization(toShare: [type], read: nil) { completed, error in
          let status = completed && error == nil
            ? statusString(store.authorizationStatus(for: type)) : "failed"
          DispatchQueue.main.async { result(status) }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  /// The RMSSD quantity type, or nil where this OS has none (iOS < 27) or
  /// there is no health store (iPad, simulator without Health).
  static func rmssdType() -> HKQuantityType? {
    guard HKHealthStore.isHealthDataAvailable() else { return nil }
    guard #available(iOS 27.0, *) else { return nil }
    return HKObjectType.quantityType(forIdentifier: identifier)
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
