import '../ble/ble_state.dart';
import '../sync/sync_policy.dart' show StalenessTier, stalenessTierFor;
import 'app_state.dart';

typedef RelayBand = ({
  bool connected,
  int? bpm,
  int? batteryPct,
  bool batteryStale,
  DateTime? lastSync,
  BandStatus? fault,
});

bool relayActivityStale(RelayBand band, DateTime now) {
  final last = band.lastSync;
  return !band.connected ||
      (last != null && stalenessTierFor(now.difference(last).inSeconds) != StalenessTier.fresh);
}

RelayBand relayBand(AppState app, DateTime now) {
  final device = app.device;
  final paired = app.paired;
  final primary = paired?.matchesPrimary(device.address, device.serial) == true;
  final connected = primary && app.isConnected;
  // AppState.liveHr may intentionally select another sensor. This header
  // identifies the paired band and must not borrow that sensor's pulse.
  final age = now.millisecondsSinceEpoch - (device.liveHrAt ?? 0);
  final fresh =
      connected &&
      device.wristOn != false &&
      device.liveHrAt != null &&
      age >= 0 &&
      age <= AppState.liveHrMaxAge.inMilliseconds;
  final battery = primary ? device.batteryPct : null;
  final last = primary ? app.lastRecordAt : null;
  final status = app.engine.bandStatus;
  return (
    connected: connected,
    bpm: fresh && (device.liveHr ?? 0) > 0 ? device.liveHr : null,
    batteryPct: battery != null && battery >= 0 && battery <= 100
        ? battery.round()
        : null,
    batteryStale: !connected || app.engine.flashBatteryPct == null,
    lastSync: last != null && !last.isAfter(now) ? last : null,
    fault: primary && status.isFault ? status : null,
  );
}
