import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_analytics/onehz.dart' as ana;
import 'package:openstrap_edge/ble/ble_engine.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/derive_prepare.dart' show substrateFromDecodedPage;
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/health/health_export.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/experimental_oxygen.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/sync/paired_device.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart' show Cmd;
import 'package:shared_preferences/shared_preferences.dart';

import 'gen5_spo2_candidate_test.dart' show v18Inner;
import 'support/gen5_history_link.dart';
import 'support/app_state_sync_harness.dart' show until;
import 'support/ed2a_recalc_fixture.dart'
    show edDrop, edFresh, edInit, edProfile;

final _start = DateTime(2026, 7, 30, 12).millisecondsSinceEpoch;
const _block = 300000;
const _offsets = [
  120,
  30,
  213,
  30,
  212,
  120,
  40,
  205,
  32,
  120,
  120,
  45,
  240,
  25,
  208,
  120,
  35,
  120,
  220,
  45,
  210,
  120,
  35,
  210,
];
// A gap or movement alone cannot exclude an otherwise supported SDNN.
const _unsupported = {3, 22};
const _late = {6, 19};
// Singles and multi-beat frames, including the two initially broken bursts.
const _mild = {0, 1, 2, 4, 5, 6, 17, 19};

enum _Motion { original, isolated, sustained }

// 60 intervals totalling 59,940 ms. Opposite ramps keep duration fixed
// while changing the seated rate, with an independent six-beat variation.
List<int> _intervals(int block) => [
  for (var i = 0; i < 60; i++)
    999 +
        (block % 3 - 1) * (2 * i - 59) * 3 +
        const [-1, -1, 0, 1, 1, 0][i % 6] * (22 + block),
];

List<Uint8List> _frames(_Motion motion, {required bool complete}) {
  final beats = <int, List<(int, int)>>{};
  for (final (block, offset) in _offsets.indexed) {
    var end = (block * 300 + offset) * 1000;
    for (final (i, rr) in _intervals(block).indexed) {
      end += rr;
      if (block == 3 ||
          (block == 22 && i > 15) ||
          (i == 29 && (block == 17 || (!complete && _late.contains(block))))) {
        continue;
      }
      (beats[end ~/ 1000] ??= []).add((end, rr));
    }
  }
  return List.generate(complete ? 7200 : 7160, (i) {
    final block = i ~/ 300, sec = i % 300;
    final offset = _offsets[block];
    final rows = beats[i] ?? const [];
    final typing = sec < offset - 14 || sec >= offset + 60 || block == 9;
    final x = switch (_mild.contains(block) ? motion : _Motion.original) {
      _Motion.original => typing && i.isEven ? (sec == 150 ? .4 : .17) : 0.0,
      _Motion.isolated => (sec - offset) % 30 == 15 ? .032 : 0.0,
      _Motion.sustained => i.isEven ? .032 : -.032,
    };
    final untimed = const {2, 11, 20}.contains(block) && sec == 150;
    final frame = v18Inner(stateByte: 0x28)
      ..[2] = 0x82
      ..[14] = rows.isEmpty ? 70 : (60000 / rows.last.$2).round()
      ..[15] = untimed ? 1 : rows.length;
    final view = ByteData.sublistView(frame)
      ..setUint32(3, 1000 + i, Endian.little)
      ..setUint32(7, _start ~/ 1000 + i, Endian.little)
      ..setUint16(
        11,
        untimed
            ? 32768
            : rows.isEmpty
            ? 0
            : (rows.last.$1 % 1000 * 32768 + 999) ~/ 1000,
        Endian.little,
      )
      ..setFloat32(37, x, Endian.little)
      ..setFloat32(45, 1, Endian.little);
    if (untimed) view.setUint16(16, 850, Endian.little);
    for (final (index, row) in rows.indexed) {
      view.setUint16(16 + 2 * index, row.$2, Endian.little);
    }
    return frame;
  });
}

class _App extends AppState {
  _App(BleEngine engine, HealthExporter exporter)
    : super.forTesting(engine: engine, healthExporter: exporter);

  @override
  bool get healthIsApple => true;
}

class _Exporter extends HealthExporter {
  _Exporter()
    : super(
        isApple: true,
        now: () => DateTime.fromMillisecondsSinceEpoch(_start + 24 * _block),
      );
  final passes = <Future<int>>[];

  @override
  Future<int> exportAll({
    ExperimentalOxygen? oxygen,
    bool reset = false,
    bool forceRetry = false,
    Profile Function()? energyProfile,
    void Function(int)? onProgress,
  }) {
    expect(reset || forceRetry, isFalse);
    final pass = super.exportAll(
      oxygen: oxygen,
      energyProfile: energyProfile,
      onProgress: onProgress,
    );
    passes.add(pass);
    return pass;
  }
}

void main() {
  edInit();
  for (final motion in _Motion.values) {
    _deskTest(motion);
  }
}

void _deskTest(_Motion motion) {
  test(
    'two desk hours: ${motion.name} ordinary sync, restart, late evidence and replay',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      await edFresh('hrv_desk_${DateTime.now().microsecondsSinceEpoch}.db');
      addTearDown(edDrop);
      FlutterSecureStorage.setMockInitialValues({});
      final consent = _start - _block;
      SharedPreferences.setMockInitialValues({
        Prefs.setup21: 'done',
        'onboard.completed': true,
        kHealthSyncPref: true,
        Prefs.appleCoreTypes: '',
        'health_hrv_from_ms': consent,
        'health_rmssd_from_ms': consent,
      });
      await Prefs.reload();
      const id = 'AA:BB:CC:DD:EE:01';
      await LocalDb.upsertDevice(
        adapterId: 'gen5',
        remoteId: id,
        label: 'SYNTH5',
      );
      const channel = MethodChannel('openstrap/health_auth');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <Map>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'writeStatus') {
          return [
            for (final key in (call.arguments as Map)['types'] as List)
              {'type': key, 'status': 'authorized'},
          ];
        }
        expect(call.method, 'saveHrvWindow');
        calls.add(call.arguments as Map);
        return 'written';
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final seen = <(int, String), Map>{};
      final errors = {'hrv': 0.0, 'rmssd': 0.0};
      var page = 0;
      for (final type in errors.keys) {
        await LocalDb.setCursor(
          'health_apple_hrv_window:$type:$consent',
          'saved:$consent:prior',
        );
      }
      await LocalDb.close();

      Future<void> sync(String phase, List<Uint8List> frames) async {
        final link = Gen5HistoryLink()..page = page;
        await link.connect();
        final exporter = _Exporter();
        final app = _App(link.engine, exporter)
          ..paired = PairedDevice(id, 'SYNTH5', generation: 'gen5')
          ..user = edProfile.toMap()
          ..repo = LocalRepositoryImpl(getProfileMap: () => edProfile.toMap())
          ..initialized = true
          ..healthSyncEnabled = true
          ..healthOptional = appleOptionalChoices(
            await SharedPreferences.getInstance(),
          );
        try {
          final before = calls.length;
          link.engine.debugAgeBackfill(const Duration(minutes: 16));
          final pass = app.syncNow();
          await until(() => link.commands.contains(Cmd.sendHistoricalData));
          for (var i = 0; i < frames.length; i += 750) {
            link.burst(frames.sublist(i, math.min(i + 750, frames.length)));
            await link.settle();
          }
          await link.complete();
          await pass;
          await until(
            () => exporter.passes.isNotEmpty,
            within: const Duration(seconds: 45),
          );
          await exporter.passes.single;
          await until(() => !app.deriving && !app.derivePending);
          expect(link.acknowledgements, [
            for (final token in link.commits) (token, token),
          ]);
          expect(link.commits, hasLength((frames.length + 749) ~/ 750));
          page = link.page;
          final stored = await Prefs.readStored();
          for (final type in errors.keys) {
            expect(stored['health_${type}_from_ms'], consent);
            expect(
              await LocalDb.getCursor('health_apple_hrv_window:$type:$consent'),
              'saved:$consent:prior',
            );
          }
          final db = await LocalDb.instance;
          final packetSizes = await db.rawQuery(
            'SELECT (rec_ts - ?) / 300 AS slot, max(n) AS largest FROM '
            '(SELECT rec_ts, count(*) AS n FROM decoded_rr GROUP BY rec_ts) '
            'GROUP BY slot',
            [_start ~/ 1000],
          );
          for (final slot in _mild) {
            final row = packetSizes.singleWhere((row) => row['slot'] == slot);
            expect(row['largest'], const {1, 4, 19}.contains(slot) ? 1 : 2);
          }
          final sub = substrateFromDecodedPage(
            await db.query('decoded_onehz', orderBy: 'rec_ts'),
            await db.query('decoded_rr', orderBy: 'rec_ts, beat_index'),
          );
          final bins = DerivationEngine.daytimeHrv(sub, 0, 0)['timeline'] as List;
          final closed = phase == 'first' ? 23 : 24;
          final expected = <(int, String), double>{
            for (final point in bins)
              if (point['t'] * 1000 < _start + closed * _block)
                (((point['t'] as int) * 1000 - _start) ~/ _block, 'rmssd'):
                    point['rmssd'] as double,
          };
          for (var i = 0; i < closed; i++) {
            if (_unsupported.contains(i)) continue;
            final rr = <double>[], times = <double>[];
            var end = _start + i * _block + _offsets[i] * 1000;
            for (final (j, interval) in _intervals(i).indexed) {
              end += interval;
              if (j == 29 && (i == 17 || (phase == 'first' && _late.contains(i)))) continue;
              rr.add(interval.toDouble());
              times.add(end.toDouble());
            }
            final clean = ana.correctRr(rr, rrTsMs: times);
            expected[(i, 'hrv')] = ana.stddev(clean.nn)!;
          }
          final writes = <(int, String)>{};
          for (final call in calls.skip(before)) {
            final from = call['startTime'] as int;
            final index = (from - _start) ~/ _block;
            final type = call['type'] as String;
            final key = (index, type);
            expect(writes.add(key), isTrue);
            final prior = seen[key];
            if (prior != null) {
              expect(phase, 'late');
              expect(_late, contains(index));
              expect(call['version'], greaterThan(prior['version']));
            }
            seen[key] = call;
            expect(from, _start + index * _block);
            expect(call['endTime'], from + _block);
            expect(expected, contains(key));
            final error = ((call['value'] as double) - expected[key]!).abs();
            errors[type] = math.max(errors[type]!, error);
            expect(error, lessThan(1e-9), reason: '$phase $key');
          }
          expect(seen.keys, unorderedEquals(expected.keys));
          for (final key in expected.keys) {
            expect(seen[key]!['value'], closeTo(expected[key]!, 1e-9), reason: '$phase $key');
          }
          for (var i = 0; i < 24; i++) {
            for (final type in errors.keys) {
              final receipt = await LocalDb.getCursor(
                'health_apple_hrv_window:$type:${_start + i * _block}',
              );
              expect(receipt, expected.containsKey((i, type)) ? startsWith('saved:') : isNull);
            }
          }
          debugPrint(
            'desk ${motion.name} $phase SDNN=${seen.keys.where((k) => k.$2 == "hrv").length} '
            'total=${seen.length} new=${calls.length - before} maxErrors=$errors',
          );
          if (phase == 'replay') expect(calls.length, before);
        } finally {
          app.dispose();
          await link.engine.debugDropLink();
          await link.engine.settleShutdownBanks();
          await LocalDb.close();
        }
      }

      await sync('first', _frames(motion, complete: false));
      final full = _frames(motion, complete: true);
      await sync('late', full);
      await sync('replay', full);
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
