import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/ble_engine.dart' show OxygenLink;
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/health/health_export.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/sync/paired_device.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sqflite/sqflite.dart';

import '../gen5_spo2_candidate_test.dart' show v18Inner;
import 'failing_preferences_store.dart';
import 'gen5_history_link.dart';

class RefuseOxygenStop extends FailingPreferencesStore {
  RefuseOxygenStop(super.delegate, {required this.refuseMaster})
    : super(key: 'health_oxygen_saturation_from_ms');
  final bool refuseMaster;
  @override
  Future<bool> setValue(String type, String name, Object value) async {
    if (name == 'flutter.$key' && value == 0) return false;
    if (refuseMaster && name == 'flutter.health_sync' && value == false) {
      return false;
    }
    return delegate.setValue(type, name, value);
  }
}

void refuseOxygenStop({bool refuseMaster = false}) {
  final original = SharedPreferencesStorePlatform.instance;
  SharedPreferencesStorePlatform.instance = RefuseOxygenStop(
    original,
    refuseMaster: refuseMaster,
  );
  addTearDown(() => SharedPreferencesStorePlatform.instance = original);
}

class _AppleApp extends AppState {
  _AppleApp(Gen5HistoryLink link, this.consentClock, {bool checkLegacyWrites = false})
    : super.forTesting(
        engine: link.engine,
        healthExporter: HealthExporter(isApple: true, checkLegacyWrites: checkLegacyWrites),
      );

  @override
  bool get healthIsApple => true;
  @override
  String get healthStoreName => 'Apple Health';

  final Clock? consentClock;
  @override
  Future<bool> setOxygenSharing(bool on) =>
      withClock(consentClock ?? clock, () => super.setOxygenSharing(on));
}

class OxygenFixture {
  OxygenFixture({
    String? date,
    this.seconds = 60,
    this.apple = false,
    this.consentClock,
  }) : day = date ?? todayLabel();
  final bool apple;
  final Clock? consentClock;
  static const remote = 'AA:BB:CC:DD:EE:01';
  var link = Gen5HistoryLink();
  late AppState app = apple
      ? _AppleApp(link, consentClock)
      : AppState.forTesting(engine: link.engine);
  late final Directory folder;
  int archiveRequests = 0;
  bool failNextDirectory = false;
  final String day;
  final int seconds;
  late final start = localDayStartSec(day)! - (seconds == 60 ? 30 : 3600);

  Future<void> open({
    Uint8List? identity,
    String? serial = 'SYNTH5',
    String pairedId = remote,
  }) async {
    folder = await Directory.systemTemp.createTemp('local-oxygen-');
    const channel = MethodChannel('openstrap/storage');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'oxygenMeasurementsDirectory');
      archiveRequests++;
      if (failNextDirectory) {
        failNextDirectory = false;
        throw PlatformException(code: 'private_storage_unavailable');
      }
      return folder.path;
    });
    addTearDown(() async {
      app.dispose();
      await link.engine.debugDropLink();
      await link.engine.settleShutdownBanks();
      messenger.setMockMethodCallHandler(channel, null);
      await folder.delete(recursive: true);
    });
    await PairedDevice.save(pairedId, serial, generation: 'gen5');
    app.paired = await PairedDevice.load();
    await link.connect(identity: identity);
    app.device.connection = 'connected';
    await app.oxygen.refresh();
  }

  Future<void> restartApple({bool checkLegacyWrites = false}) async {
    app.dispose();
    await link.engine.debugDropLink();
    await link.engine.settleShutdownBanks();
    await LocalDb.close();
    await Prefs.reload();
    link = Gen5HistoryLink();
    app = _AppleApp(link, consentClock, checkLegacyWrites: checkLegacyWrites)
      ..paired = await PairedDevice.load()
      ..healthSyncEnabled = (await Prefs.readStored())['health_sync'] == true;
    await app.oxygen.restoreForSync();
  }

  Future<void> reopenV3(List<Object?> burst, {required int consent}) async {
    final h = link.engine.oxygenSource(remote)!.identity!;
    final owner = sha256.convert(
      utf8.encode(
        jsonEncode([await LocalDb.storeIdentity(), remote, 'SYNTH5']),
      ),
    );
    final old = sha256.convert(
      utf8.encode(
        jsonEncode([
          h.cpuHex,
          h.opticalDiscriminator,
          h.firmwareVersion,
          h.signalProcessorVersion,
          h.commitHex,
        ]),
      ),
    );
    final grant = '$owner:$old';
    final db = await openDatabase('${folder.path}/local-readings.db');
    try {
      await db.execute('ALTER TABLE permission DROP COLUMN hardware');
      await db.execute('ALTER TABLE permission DROP COLUMN serial_hash');
      await db.setVersion(3);
      await db.update('permission', {
        'scope': grant,
        'health_from': consent,
        'background_from': consent,
      });
      expect(
        await db.update('receipt', {
          'bursts': jsonEncode([burst]),
        }),
        1,
      );
    } finally {
      await db.close();
    }
    await Prefs.setStringUncached('local_oxygen_v1', grant);
    await Prefs.setIntAcked('health_oxygen_saturation_from_ms', consent);
    await LocalDb.close();
    await app.oxygen.refresh();
    expect(app.oxygen.sharing, isTrue);
  }

  Uint8List frame(int i, int raw, {int? record}) {
    final row = v18Inner(spo2Candidate: raw, stateByte: 0x28)
      ..[2] = 0x82
      ..[14] = 65
      ..[15] = 1;
    ByteData.sublistView(row)
      ..setUint32(3, 100 + (record ?? i), Endian.little)
      ..setUint32(7, start + i, Endian.little)
      ..setUint16(11, 16384, Endian.little)
      ..setUint16(16, 900, Endian.little)
      ..setFloat32(33, 0.25, Endian.little)
      ..setFloat32(105, -2.0, Endian.little);
    return row;
  }

  List<Uint8List> get rows => [
    for (var i = 0; i < seconds; i++)
      frame(
        i,
        i < 5
            ? 90
            : i == 12
            ? 255
            : i >= 10 && i < 21
            ? 99
            : 0,
      ),
  ];

  Future<void> saveNight({
    int shift = 0,
    int extend = 0,
    bool imported = false,
    String? wakeDay,
  }) async {
    final day = wakeDay ?? this.day;
    final start =
        this.start + localDayStartSec(day)! - localDayStartSec(this.day)!;
    final from = start + shift;
    final wake = start + seconds - 1 + extend;
    await LocalDb.putSleepOverride(
      dayId: day,
      onsetTs: from,
      offsetTs: wake,
      source: 'manual',
    );
    final window = {'onset_ms': from * 1000, 'offset_ms': wake * 1000};
    final b = <String, dynamic>{
      'date': day,
      'device_family': 'gen5',
      'sleep_source': 'manual',
      'data_edge_sec': wake,
      'health_primary_edge_sec': wake,
      'sleep': {
        'window': {'value': window},
        'accounting': {
          'value': {'tst_sec': wake + 1 - from},
        },
      },
      'series': {
        'hypnogram': [
          {'start': from, 'end': wake + 1, 'stage': 'light'},
        ],
      },
    };
    b['health_sleep_proof'] = LocalDb.healthSleepProof(
      await LocalDb.healthSleepInputs(await LocalDb.instance, day),
      b,
    );
    await LocalDb.putDayResult(
      dayId: day,
      algoVersion: kAlgoVersion,
      finalized: true,
      source: imported ? 'whoop_export' : 'band',
      deviceFamily: 'gen5',
      coverageDevices: '',
      windowJson: jsonEncode(window),
      payloadJson: jsonEncode(b),
      series: const {'rhr': 65},
    );
    await app.oxygen.refresh();
  }
}
