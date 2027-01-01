import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/ble_state.dart' show BleConnState;
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/relay_band.dart';
import 'package:openstrap_edge/sync/paired_device.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart';

import 'support/app_state_live_harness.dart' show LiveRig, hr28Inner;

class _App extends AppState {
  _App() : super.forTesting();
  @override
  DateTime? lastRecordAt;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final now = DateTime(2026, 12, 21, 12);
  late _App app;

  setUp(() {
    app = _App()
      ..paired = PairedDevice('strap-a', 'A')
      ..lastRecordAt = now.subtract(const Duration(minutes: 7));
    app.device
      ..address = 'STRAP-A'
      ..connection = 'connected'
      ..liveHr = 64
      ..liveHrAt = now.millisecondsSinceEpoch
      ..batteryPct = 0;
  });
  tearDown(() => app.dispose());

  test(
    'same strap reconnect requires a new pulse, not just a recent one',
    () async {
      final rig = LiveRig();
      final engine = rig.engine;
      addTearDown(rig.dispose);
      addTearDown(engine.debugDropLink);
      rig.feed(hr28Inner(hr: 83));
      final sample = DateTime.fromMillisecondsSinceEpoch(
        engine.state.liveHrAt!,
      );
      expect(relayBand(rig.app, sample).bpm, 83);
      await engine.debugDropLink();
      engine.debugInstallFakeLink(
        band: BandProfile.gen5,
        onWrite: (_) async => true,
      );
      engine.debugSetPhase(BleConnState.listening);
      final next = relayBand(rig.app, sample.add(const Duration(seconds: 3)));
      expect(next.connected, isTrue);
      expect(next.bpm, isNull);
      rig.feed(hr28Inner(hr: 69));
      expect(relayBand(rig.app, DateTime.now()).bpm, 69);
    },
  );

  test('live pulse expires even if the connected status did not change', () {
    final fresh = relayBand(app, now);
    expect(fresh.connected, isTrue);
    expect(fresh.bpm, 64);
    expect(fresh.batteryPct, 0);
    expect(fresh.lastSync, app.lastRecordAt);
    expect(relayBand(app, now.add(const Duration(seconds: 11))).bpm, isNull);
    expect(
      relayBand(app, now.subtract(const Duration(seconds: 1))).bpm,
      isNull,
    );
    app.device.wristOn = false;
    expect(relayBand(app, now).bpm, isNull);
    app.device
      ..wristOn = true
      ..liveHr = 0;
    expect(relayBand(app, now).bpm, isNull);
  });

  test(
    'disconnected keeps banked time, never a live pulse or fresh battery',
    () {
      app.device.connection = 'disconnected';
      final band = relayBand(app, now);
      expect(band.connected, isFalse);
      expect(band.bpm, isNull);
      expect(band.batteryStale, isTrue);
      expect(band.lastSync, app.lastRecordAt);
      app.lastRecordAt = now.add(const Duration(hours: 1));
      expect(relayBand(app, now).lastSync, isNull);
    },
  );

  test('a replacement link or forgotten pairing cannot lend a reading', () {
    app.device.address = 'strap-b';
    for (final paired in [app.paired, null]) {
      app.paired = paired;
      final band = relayBand(app, now);
      expect(band.connected, isFalse);
      expect(band.bpm, isNull);
      expect(band.batteryPct, isNull);
      expect(band.lastSync, isNull);
    }
  });
}
