import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_analytics/onehz.dart' as ana;
import 'package:openstrap_edge/ble/ble_engine.dart'
    show sampleFromGen5Historical;
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/derive_prepare.dart' show substrateFromDecodedPage;
import 'package:openstrap_edge/compute/periodic_hrv.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/data/models.dart';
import 'package:openstrap_edge/health/health_export.dart';
import 'package:openstrap_edge/health/apple_sync_history.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/health/health_permission_status.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart' as proto;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/periodic_hrv_fixture.dart';

class _UnreadableConsent extends InMemorySharedPreferencesStore {
  _UnreadableConsent() : super.empty();

  @override
  Future<Map<String, Object>> getAll() async => throw PlatformException(
    code: 'private-code',
    message: 'private-identifier',
    details: 'private-value',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('openstrap/health_auth');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final t = DateTime.utc(2026, 8, 1, 2).millisecondsSinceEpoch;
  const block = 300000;
  final grants = <String, String>{};
  final calls = <Map>[];
  late SharedPreferences prefs;
  late int clock;
  late Future<String> Function(Map) respond;
  late HealthExporter exporter;
  void Function()? onStatus;

  HealthExporter writer() => HealthExporter(
    isApple: true,
    now: () => DateTime.fromMillisecondsSinceEpoch(clock),
    deleteTimeout: const Duration(milliseconds: 150),
  );

  const record = recordHrvBlock;

  Future<void> enable(HealthPermType type, [int? at]) async {
    await prefs.setInt(appleHrvPrefs[type]!, at ?? t);
    grants[type.key] = 'authorized';
  }

  // New windows are five minutes. Exercise the old clock and correction
  // rules only on the minute shapes that can still reach them after upgrade.
  Future<void> legacyMinute(int start, {List<String> types = const ['hrv', 'rmssd']}) async {
    for (final type in types) {
      final key = 'health_apple_hrv_window:$type:${start ~/ block * block}';
      if (await LocalDb.getCursor(key) == null) {
        await LocalDb.setCursor(key, 'pending:1:prior:$start');
      }
    }
  }

  Future<void> expectPair(int start, List<int> rr) async {
    expect(calls.map((c) => c['type']), unorderedEquals(['hrv', 'rmssd']));
    final mean = rr.reduce((a, b) => a + b) / rr.length;
    var spread = 0.0, diffs = 0.0;
    for (var i = 0; i < rr.length; i++) {
      spread += math.pow(rr[i] - mean, 2);
      if (i > 0) diffs += math.pow(rr[i] - rr[i - 1], 2);
    }
    for (final call in calls) {
      final sum = call['type'] == 'hrv' ? spread : diffs;
      expect(call['value'], closeTo(math.sqrt(sum / (rr.length - 1)), 1e-9));
      expect(call['startTime'], start);
      expect(call['endTime'], start + 60000);
      expect(
        await LocalDb.getCursor(
          'health_apple_hrv_window:${call['type']}:${start ~/ block * block}',
        ),
        startsWith('saved:'),
      );
    }
    await LocalDb.close();
    expect(await writer().exportAll(), 0);
    expect(calls, hasLength(2));
  }

  Future<void> commitFrames(List<Uint8List> frames) async {
    final raws = <RawRecord>[];
    final samples = <Sample>[];
    for (final inner in frames) {
      final sample = sampleFromGen5Historical(
        proto.parseGen5Historical(inner),
      )!;
      raws.add(
        RawRecord(
          counter: sample.counter,
          packetType: inner[0],
          hex: inner.map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
          capturedAt: clock,
          recTs: sample.tsEpoch,
        ),
      );
      samples.add(sample);
    }
    await LocalDb.commitSyncBatch(raws, samples, deviceFamily: 'gen5');
  }

  Future<void> gen5(
    int from, {
    required bool packed,
    int? omitFirstAt,
    int ticks = 16384,
    bool reversed = false,
    bool desk = false,
    void Function(List<Uint8List>)? edit,
  }) async {
    final frames = <Uint8List>[];
    for (var i = desk ? -14 : 0; i < 300; i++) {
      final sec = from ~/ 1000 + i;
      final inner = Uint8List(proto.kGen5V18InnerLen);
      final view = inner.buffer.asByteData();
      final wave = reversed
          ? const [840, 820, 780, 760]
          : const [760, 780, 820, 840];
      final packet = packed
          ? [wave[i % 4], if (i % 4 == 3) 800]
          : [
              const [960, 960, 1000, 1040, 1040, 1000][i % 6],
            ];
      final intervals = i == omitFirstAt ? packet.sublist(1) : packet;
      final moving = i >= 110 && i < 185;
      inner[0] = proto.PacketType.historicalData;
      inner[1] = 18;
      inner[2] = 0x80;
      view.setUint32(3, sec, Endian.little);
      view.setUint32(7, sec, Endian.little);
      // Desk cycles start 100 ms before the second. The tick anchors the
      // final beat of each packet, not the first beat in a pair.
      final endMs = packed
          ? const [660, 440, 260, 900][i % 4]
          : const [860, 820, 820, 860, 900, 900][i % 6];
      view.setUint16(
        11,
        desk ? (endMs * 32768 + 999) ~/ 1000 : ticks + i % 32,
        Endian.little,
      );
      inner[14] = packed ? 75 : 60;
      inner[15] = !desk && (i == 27 || i == 233) ? 0 : intervals.length;
      for (final (j, rr) in intervals.indexed) {
        view.setInt16(16 + 2 * j, rr, Endian.little);
      }
      view.setFloat32(37, !desk && moving && i.isEven ? 0.3 : 0, Endian.little);
      view.setFloat32(45, 1, Endian.little);
      view.setUint16(49, desk ? 0 : i ~/ 3, Endian.little);
      frames.add(inner);
    }
    edit?.call(frames);
    await commitFrames(frames);
  }

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'health_periodic_hrv_test.db';
  });
  Future<void> clearStore() async {
    await LocalDb.close();
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
    );
  }

  setUp(() async {
    await clearStore();
    SharedPreferences.setMockInitialValues({kHealthSyncPref: true});
    prefs = await SharedPreferences.getInstance();
    clock = t + block;
    exporter = writer();
    calls.clear();
    grants.clear();
    onStatus = null;
    respond = (_) async => 'written';
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'writeStatus') {
        onStatus?.call();
        return [
          for (final e in grants.entries) {'type': e.key, 'status': e.value},
        ];
      }
      expect(call.method, 'saveHrvWindow');
      final sample = call.arguments as Map;
      calls.add(sample);
      return respond(sample);
    });
  });
  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    await clearStore();
  });

  test('Entire Sleep averages local night samples before sharing and follows edits', () async {
    final day = dayLabelBefore(todayLabel(), 2)!;
    final midnight = localDayStartSec(day)! * 1000;
    final early = midnight - block;
    final late = midnight + 2 * block;
    final end = late + block;
    final repo = LocalRepositoryImpl(getProfileMap: () => null);
    clock = end + 3 * block;
    await record(early - block); // Outside the main night.
    await record(early, spread: 20);
    await record(midnight, motion: false);
    await record(midnight + block, spread: 70); // Awake.
    await record(late, spread: 50);
    await record(end); // Separate nap.
    Future<void> night(int start, String source) async {
      final window = {'onset_ms': start, 'offset_ms': end};
      await LocalDb.putDayResult(
        dayId: day, algoVersion: kAlgoVersion, source: 'band',
        windowJson: jsonEncode(window),
        payloadJson: jsonEncode({
          'date': day, 'device_family': 'gen5', 'sleep_source': source,
          'sleep': {
            'window': {'value': window},
            'accounting': {'value': {'tst_sec': (end - start) ~/ 1000}},
          },
          'series': {
            'hypnogram': [
              if (start == early) ...[
                {'stage': 'light', 'start': early ~/ 1000, 'end': midnight ~/ 1000},
                {'stage': 'wake', 'start': midnight ~/ 1000 + 300, 'end': late ~/ 1000},
              ],
              {'stage': 'deep', 'start': late ~/ 1000, 'end': end ~/ 1000},
            ],
          },
          'scalars': {'rmssd': 97, 'sdnn': 91, 'rmssd_whole': 90},
        }),
      );
    }
    await night(early, 'auto');
    final local = (await repo.getPastNight(day))!.hrvMs;
    expect(calls, isEmpty);
    expect(local, isNot(97));
    await enable(HealthPermType.rmssd, early);
    await exporter.exportAll();
    final samples = {
      for (final c in calls.where((c) => c['type'] == 'rmssd'))
        (c['startTime'] as int) ~/ block * block: c['value'] as double,
    };
    expect(samples[early], isNotNull);
    expect(samples[late], greaterThan(samples[early]!));
    expect(local, closeTo((samples[early]! + samples[late]!) / 2, 1e-9));
    // The unmasked session also contains awake and unstaged blocks.
    final beats = await primaryHrvIntervals(await LocalDb.instance,
        loSec: early ~/ 1000, hiSec: end ~/ 1000, parentLimitSec: end ~/ 1000);
    final stock = ana.sleepSessionRmssdDetail(
      [for (final row in beats) (row['rr_ms'] as num).toDouble()],
      [for (final row in beats) (row['beat_ts_ms'] as num).toDouble()],
      startSec: early ~/ 1000, endSec: end ~/ 1000,
    ).value!;
    expect(stock.windows, 4);
    expect(local, isNot(closeTo(stock.rmssd, .01)));
    await LocalDb.close();
    expect((await repo.getPastNight(day))!.hrvMs, local);
    await LocalDb.putSleepOverride(
      dayId: day, onsetTs: late ~/ 1000, offsetTs: end ~/ 1000, source: 'manual',
    );
    expect((await repo.getPastNight(day))?.hrvMs, isNull);
    await night(late, 'manual');
    expect((await repo.getPastNight(day))!.hrvMs, samples[late]);
    await (await LocalDb.instance).delete('decoded_rr', where: 'rec_ts >= ?', whereArgs: [late ~/ 1000]);
    expect((await repo.getPastNight(day))?.hrvMs, isNull);
  });

  test('Entire Sleep excludes blocks contradicted by nested wake or missing stages', () async {
    final day = dayLabelBefore(todayLabel(), 1)!;
    final start = localDayStartSec(day)!;
    await record(start * 1000, spread: 20);
    await record((start + 300) * 1000, spread: 50);
    final reader = EntireSleepRmssd();
    Future<double?> read(List<Map<String, Object>> segments) => reader.read(day, {
      'date': day, 'sleep_source': 'auto', 'device_family': 'gen5',
      'sleep': {'window': {'value': {
        'onset_ms': start * 1000, 'offset_ms': (start + 600) * 1000,
      }}},
      'series': {'hypnogram': segments},
    }, DateTime.now());
    final light = {'stage': 'light', 'start': start, 'end': start + 600};
    final clean = await read([light]);
    expect(clean, inInclusiveRange(28, 30));
    final late = await read([{'stage': 'light', 'start': start + 300, 'end': start + 600}]);
    expect(late, greaterThan(clean!));
    for (final stage in ['wake', 'unobserved']) {
      final gap = {'stage': stage, 'start': start + 130, 'end': start + 135};
      expect(await read([light, gap]), late, reason: stage);
      expect(await read([gap, light]), late, reason: stage);
    }
    expect(await read([light]), clean);
  });

  test(
    'packed beats belong to their end time, not the later parent second',
    () async {
      final db = await LocalDb.instance;
      final edge = (t + block) ~/ 1000;
      for (final (offset, endMs) in <(int, int?)>[
        (-300, t - 1),
        (-299, t),
        (0, t + block),
        (7, t + block - 200),
        (8, t + block - 100),
        (-1, null),
        (1, null),
      ]) {
        final sec = edge + offset;
        await db.insert('decoded_rr', {
          'rec_ts': sec,
          'ts_ms': sec * 1000,
          'device_family': 'gen4',
          'beat_index': 0,
          'rr_ts_ms': sec * 1000,
          'rr_ms': 800,
          'beat_ts_ms': endMs,
        });
      }
      Future<List<Object?>> ends(int limit) async => [
        for (final row in await primaryHrvIntervals(
          db,
          loSec: t ~/ 1000,
          hiSec: edge,
          parentLimitSec: limit,
        ))
          row['beat_ts_ms'],
      ];
      expect(await ends(edge), [null, t]);
      expect(await ends(edge + 10), [null, t, t + block - 200, t + block]);
    },
  );

  test(
    '2.1 HRV-only scope exports one selected type despite stale grants',
    () async {
      await prefs.setString(Prefs.appleCoreTypes, '');
      await enable(HealthPermType.hrv);
      grants['steps'] = grants['rmssd'] = grants['sleep'] =
          grants['heart_rate'] = 'authorized';
      await record(t);
      expect(await exporter.permissionStatuses(), {
        'hrv': HealthWriteAuth.authorized,
      });
      expect(await exporter.exportAll(), 1);
      expect(calls.single['type'], 'hrv');
      expect(await exporter.exportAll(), 0);
      expect(calls, hasLength(1));
    },
  );

  test('history separates acknowledged HRV from a refused slot across restart', () async {
    await enable(HealthPermType.hrv);
    await enable(HealthPermType.rmssd);
    await record(t);
    respond = (row) async => row['type'] == 'hrv' ? 'written' : 'failed';
    expect(await exporter.exportAll(), 1);
    final day = dayLabelOf(DateTime.fromMillisecondsSinceEpoch(t + 120000));
    await LocalDb.close();
    final first = await AppleSyncHistory.load(day);
    final confirmed = first.entries.singleWhere((e) => e.type == HealthPermType.hrv);
    expect(confirmed.status, AppleSyncStatus.sent);
    expect(await AppleSyncHistory.lastConfirmedAt(), confirmed.updatedAt);
    expect(first.entries.singleWhere((e) => e.type == HealthPermType.rmssd).status, AppleSyncStatus.failed);
    respond = (_) async => 'written';
    expect(await exporter.exportAll(), 1);
    final recovered = await AppleSyncHistory.load(day);
    expect(recovered.entries, hasLength(2));
    expect(recovered.entries.every((e) => e.status == AppleSyncStatus.sent), isTrue);
    expect(recovered.entries.singleWhere((e) => e.type == HealthPermType.hrv).updatedAt,
        confirmed.updatedAt);
    for (final entry in recovered.entries) {
      final sample = calls.firstWhere((s) => s['type'] == entry.type.key);
      expect(entry.value, sample['value']);
      expect(entry.unit, 'ms');
      expect(entry.start?.millisecondsSinceEpoch, sample['startTime']);
      expect(entry.end?.millisecondsSinceEpoch, sample['endTime']);
    }
    expect(calls, hasLength(3));
  });

  test('history drops sample details when the quantity writer denies access', () async {
    await enable(HealthPermType.hrv);
    await record(t);
    respond = (_) async => 'denied';
    expect(await exporter.exportAll(), 0);
    expect(calls, hasLength(1));
    await LocalDb.close();
    final db = await LocalDb.instance;
    final row = (await db.query('apple_sync_history')).single;
    expect(row['status'], AppleSyncStatus.denied.name);
    for (final field in ['value', 'start_ms', 'end_ms', 'attempt']) {
      expect(row[field], isNull, reason: field);
    }
    expect(await AppleSyncHistory.lastConfirmedAt(), isNull);
  });

  test('denial cleanup failure leaves no readable pending quantity', () async {
    await enable(HealthPermType.hrv);
    await record(t);
    final db = await LocalDb.instance;
    respond = (_) async {
      expect(await db.query('apple_sync_history',
          where: 'value IS NOT NULL OR start_ms IS NOT NULL OR end_ms IS NOT NULL'), isEmpty);
      await db.execute('''
        CREATE TRIGGER block_cleanup BEFORE DELETE ON apple_sync_history
        BEGIN SELECT RAISE(ABORT, 'cleanup unavailable'); END
      ''');
      await db.execute('''
        CREATE TRIGGER block_redaction BEFORE UPDATE ON apple_sync_history
        BEGIN SELECT RAISE(ABORT, 'redaction unavailable'); END
      ''');
      return 'denied';
    };
    expect(await exporter.exportAll(), 0);
    expect(calls, hasLength(1));
    final day = dayLabelOf(DateTime.fromMillisecondsSinceEpoch(t));
    await LocalDb.close();
    final history = await AppleSyncHistory.load(day);
    expect(history.entries, isEmpty);
    final reopened = await LocalDb.instance;
    expect(await reopened.query('apple_sync_history',
        where: 'value IS NOT NULL OR start_ms IS NOT NULL OR end_ms IS NOT NULL'), isEmpty);
  });

  test('history replays a durable HRV confirmation locally after interruption', () async {
    await enable(HealthPermType.hrv);
    await record(t);
    final db = await LocalDb.instance;
    await db.execute('''
      CREATE TRIGGER interrupt_hrv BEFORE UPDATE ON apple_sync_history
      WHEN NEW.confirmed = 1
      BEGIN SELECT RAISE(ABORT, 'interrupted'); END
    ''');
    respond = (_) async {
      clock += 1500;
      return 'written';
    };
    expect(await exporter.exportAll(), 1);
    await db.execute('DROP TRIGGER interrupt_hrv');
    await LocalDb.close();
    expect(await AppleSyncHistory.lastConfirmedAt(), DateTime.fromMillisecondsSinceEpoch(clock));
    expect(await exporter.exportAll(), 0);
    expect(calls, hasLength(1));
  });

  for (final forced in [false, true]) {
    test('history repairs blocked quantity detail without a new save forced=$forced', () async {
      await enable(HealthPermType.hrv);
      await record(t);
      final db = await LocalDb.instance;
      await db.execute('''
        CREATE TRIGGER hold_detail BEFORE UPDATE OF value ON apple_sync_history
        BEGIN SELECT RAISE(ABORT, 'detail unavailable'); END
      ''');
      await db.execute('''
        CREATE TRIGGER hold_detail_insert BEFORE INSERT ON apple_sync_history
        WHEN NEW.value IS NOT NULL
        BEGIN SELECT RAISE(ABORT, 'detail unavailable'); END
      ''');
      expect(await exporter.exportAll(forceRetry: forced), 1);
      await db.execute('DROP TRIGGER hold_detail');
      await db.execute('DROP TRIGGER hold_detail_insert');
      await LocalDb.close();
      await exporter.exportAll(forceRetry: forced);
      expect(calls, hasLength(1));
      expect(await AppleSyncHistory.lastConfirmedAt(), DateTime.fromMillisecondsSinceEpoch(clock));
      final day = dayLabelOf(DateTime.fromMillisecondsSinceEpoch(t));
      final entry = (await AppleSyncHistory.load(day)).entries.single;
      expect(entry.status, AppleSyncStatus.sent);
      expect(entry.value, calls.single['value']);
      expect(entry.start?.millisecondsSinceEpoch, calls.single['startTime']);
      expect(entry.end?.millisecondsSinceEpoch, calls.single['endTime']);
    });

    test('history cannot move a late backfill denial onto deleted today forced=$forced', () async {
      await enable(HealthPermType.hrv);
      await record(t);
      clock += const Duration(days: 1).inMilliseconds;
      final today = dayLabelOf(DateTime.fromMillisecondsSinceEpoch(clock));
      final previous = dayLabelOf(DateTime.fromMillisecondsSinceEpoch(t));
      expect(today, isNot(previous));
      respond = (_) async {
        await LocalDb.deleteDays({today});
        return 'denied';
      };
      await exporter.exportAll(forceRetry: forced);
      expect(calls, hasLength(1));
      await LocalDb.close();
      expect((await AppleSyncHistory.load(today)).summaries, isEmpty);
      expect((await AppleSyncHistory.load(previous)).summaries, isEmpty);
    });
  }

  for (final correction in [false, true]) {
    test('scoped projection ordinary recovery with overlapping correction=$correction', () async {
      final day = dayLabelOf(DateTime.fromMillisecondsSinceEpoch(clock));
      final db = await LocalDb.instance;
      final replies = <String, List<int>>{};
      const rhr = 'resting_hr';
      const resp = 'resp_rate';
      grants[rhr] = 'authorized';
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'writeStatus') {
          return [for (final e in grants.entries) {'type': e.key, 'status': e.value}];
        }
        final args = call.arguments as Map;
        if (call.method == 'saveVitals') {
          for (final row in args['samples'] as List) {
            (replies[row['type'] as String] ??= []).add(clock);
          }
          return true;
        }
        expect(call.method, 'saveHrvWindow');
        (replies[args['type'] as String] ??= []).add(clock);
        return 'written';
      });
      Future<void> measure(int bpm, {bool breathing = false}) => LocalDb.putDayResult(
        dayId: day, algoVersion: 41, finalized: false, windowJson: '{}',
        payloadJson: jsonEncode({'scalars': {'rhr': bpm, if (breathing) resp: 14}}),
      );
      await db.execute('''
        CREATE TRIGGER hold_one_vital BEFORE UPDATE ON apple_sync_history
        WHEN NEW.confirmed = 1 AND NEW.metric = 'resting_hr'
        BEGIN SELECT RAISE(ABORT, 'projection unavailable'); END
      ''');
      await measure(55);
      await exporter.exportAll();
      final first = clock;
      final digest = await LocalDb.getCursor('health_apple_digest:$rhr:$day');
      expect(digest, isNotEmpty);
      expect(await db.query('apple_sync_ack'), hasLength(1));
      clock += 10000;
      final second = clock;
      await enable(HealthPermType.hrv);
      grants[resp] = 'authorized';
      await record(t);
      await measure(correction ? 61 : 55, breathing: true);
      await exporter.exportAll();
      expect(replies, {rhr: [first], resp: [second], 'hrv': [second]});
      expect(await LocalDb.getCursor('health_apple_digest:$rhr:$day') == digest, isTrue);
      expect(await LocalDb.getCursor('health_apple_digest:$resp:$day'), isNotEmpty);
      expect(await LocalDb.getCursor('health_apple_hrv_window:hrv:$t'), startsWith('saved:'));
      expect(await db.query('apple_sync_ack'), hasLength(1));
      final visible = await db.query('apple_sync_history', columns: ['metric'],
          where: 'confirmed = 1');
      expect(visible.map((r) => r['metric']), unorderedEquals([resp, 'hrv']));
      if (correction) {
        final retry = await LocalDb.getCursor('health_export_retry_state');
        if (retry != null && retry.isNotEmpty) expect(jsonDecode(retry)[day], isNull);
        expect(await LocalDb.getCursor('health_export_through'), isNot(day));
      }
      await exporter.exportAll();
      expect(replies, {rhr: [first], resp: [second], 'hrv': [second]});
      await db.execute('DROP TRIGGER hold_one_vital');
      for (var i = 0; i < 2; i++) {
        await LocalDb.close();
        clock += 10000;
        await writer().exportAll();
        final after = await LocalDb.instance;
        expect(await after.query('apple_sync_ack'), isEmpty);
        final entries = (await AppleSyncHistory.load(day)).entries;
        expect(entries, hasLength(3));
        for (final entry in entries) {
          expect(entry.status, AppleSyncStatus.sent);
          expect(entry.updatedAt.millisecondsSinceEpoch, replies[entry.type.key]!.last);
        }
        expect(replies, {
          rhr: [first, if (correction) second + 10000],
          resp: [second],
          'hrv': [second],
        });
      }
    });
  }

  test('scoped projection holds one HRV correction but not its neighbor or other type', () async {
    await enable(HealthPermType.hrv);
    await record(t);
    final db = await LocalDb.instance;
    await db.execute('''
      CREATE TRIGGER hold_one_window BEFORE UPDATE ON apple_sync_history
      WHEN NEW.confirmed = 1 AND NEW.scope = 'hrv:$t'
      BEGIN SELECT RAISE(ABORT, 'projection unavailable'); END
    ''');
    await exporter.exportAll();
    final key = 'health_apple_hrv_window:hrv:$t';
    final page = 'health_apple_hrv_page:hrv:${t ~/ 900000}';
    final saved = await LocalDb.getCursor(key);
    final priorPage = await LocalDb.getCursor(page);
    expect(saved, startsWith('saved:'));
    expect(priorPage, isNotNull);
    await enable(HealthPermType.rmssd);
    await record(t, spread: 30);
    await record(t + block);
    clock += block;
    await exporter.exportAll();
    expect(calls, hasLength(4));
    expect(calls.where((s) => s['type'] == 'rmssd'), hasLength(2));
    expect(calls.where((s) => s['type'] == 'hrv' && s['startTime'] == t), hasLength(1));
    expect(await LocalDb.getCursor(key) == saved, isTrue);
    expect(await LocalDb.getCursor(page) == priorPage, isTrue);
    expect(await db.query('apple_sync_ack'), hasLength(1));
    await db.execute('DROP TRIGGER hold_one_window');
    await LocalDb.close();
    await exporter.exportAll();
    expect(calls, hasLength(5));
    expect(calls.last['type'], 'hrv');
    expect(calls.last['startTime'], t);
    await LocalDb.close();
    await exporter.exportAll();
    expect(calls, hasLength(5));
  });

  for (final damage in ['blank', 'other window', 'other metric']) {
    test('damaged recovery scope holds HRV until repaired: $damage', () async {
      await enable(HealthPermType.hrv);
      await record(t);
      final db = await LocalDb.instance;
      await db.execute('''
        CREATE TRIGGER hold_scope BEFORE UPDATE OF confirmed ON apple_sync_history
        WHEN NEW.metric = 'hrv' AND NEW.confirmed = 1
        BEGIN SELECT RAISE(ABORT, 'projection unavailable'); END
      ''');
      expect(await exporter.exportAll(), 1);
      final key = 'health_apple_hrv_window:hrv:$t';
      final page = 'health_apple_hrv_page:hrv:${t ~/ 900000}';
      final receipt = await LocalDb.getCursor(key);
      final stamp = await LocalDb.getCursor(page);
      expect(receipt, startsWith('saved:'));
      expect(stamp, isNotNull);
      final broken = switch (damage) {
        'blank' => '',
        'other window' => 'hrv:${t + block}',
        _ => 'rmssd:$t',
      };
      expect(await db.update('apple_sync_history', {'scope': broken},
          where: 'scope = ? AND attempt IS NOT NULL', whereArgs: ['hrv:$t']), 1);
      await record(t, spread: 30);
      for (final forced in [false, true]) {
        await LocalDb.close();
        await writer().exportAll(forceRetry: forced);
        expect(calls, hasLength(1));
        expect(await LocalDb.getCursor(key) == receipt, isTrue);
        expect(await LocalDb.getCursor(page) == stamp, isTrue);
        final reopened = await LocalDb.instance;
        expect(await reopened.query('apple_sync_ack'), hasLength(1));
        expect(await reopened.query('apple_sync_history', where: 'confirmed = 1'), isEmpty);
      }
      final held = await LocalDb.instance;
      await held.execute('DROP TRIGGER hold_scope');
      await expectLater(AppleSyncHistory.lastConfirmedAt(), throwsStateError);
      expect(await held.update('apple_sync_history', {'scope': 'hrv:$t'},
          where: 'scope = ? AND attempt IS NOT NULL', whereArgs: [broken]), 1);
      for (var i = 0; i < 2; i++) {
        await LocalDb.close();
        await writer().exportAll();
        expect(calls, hasLength(2));
        expect(calls.last['version'], greaterThan(calls.first['version']));
        final day = dayLabelOf(DateTime.fromMillisecondsSinceEpoch(t));
        final entry = (await AppleSyncHistory.load(day)).entries.single;
        expect(entry.status, AppleSyncStatus.sent);
        expect(entry.value, calls.last['value']);
        expect(entry.start?.millisecondsSinceEpoch, calls.first['startTime']);
        expect(await (await LocalDb.instance).query('apple_sync_ack'), isEmpty);
      }
    });
  }

  test('blocked HRV correction leaves the saved window intact on undo', () async {
    await enable(HealthPermType.hrv);
    await record(t);
    final db = await LocalDb.instance;
    await db.execute('''
      CREATE TRIGGER hold_window BEFORE UPDATE ON apple_sync_history
      WHEN NEW.confirmed = 1
      BEGIN SELECT RAISE(ABORT, 'projection unavailable'); END
    ''');
    expect(await exporter.exportAll(), 1);
    final key = 'health_apple_hrv_window:hrv:$t';
    final receipt = await LocalDb.getCursor(key);
    await record(t, spread: 50);
    await exporter.exportAll();
    expect(calls, hasLength(1));
    expect(await LocalDb.getCursor(key) == receipt, isTrue);
    await db.execute('DROP TRIGGER hold_window');
    await LocalDb.close();
    await record(t);
    await exporter.exportAll();
    expect(calls, hasLength(1));
    await record(t, spread: 30);
    await exporter.exportAll();
    expect(calls, hasLength(2));
    await exporter.exportAll();
    expect(calls, hasLength(2));
  });

  test('combined receipt keeps the off-center minute through refusal, correction and reopen', () async {
    await legacyMinute(t + 121000);
    await enable(HealthPermType.hrv);
    await enable(HealthPermType.rmssd);
    await record(t);
    final db = await LocalDb.instance;
    await db.rawUpdate('UPDATE decoded_onehz SET ax = NULL WHERE rec_ts = ?', [t ~/ 1000 + 106]);
    respond = (s) async => s['type'] == 'hrv' ? 'written' : 'failed';
    expect(await exporter.exportAll(), 1);
    final start = t + 121000;
    expect(calls, hasLength(2));
    expect(calls.every((s) => s['startTime'] == start), isTrue);
    final day = dayLabelOf(DateTime.fromMillisecondsSinceEpoch(start));
    final first = await AppleSyncHistory.load(day);
    expect(first.entries.singleWhere((e) => e.type == HealthPermType.hrv).status,
        AppleSyncStatus.sent);
    expect(first.entries.singleWhere((e) => e.type == HealthPermType.rmssd).status,
        AppleSyncStatus.failed);
    final key = 'health_apple_hrv_window:rmssd:$t';
    final pending = (await LocalDb.getCursor(key))!;
    expect(pending.startsWith('pending:') && pending.endsWith(':$start'), isTrue);
    await LocalDb.close();
    await record(t);
    respond = (_) async => 'written';
    expect(await writer().exportAll(), 1);
    expect(calls, hasLength(3));
    expect(calls.last, calls.firstWhere((s) => s['type'] == 'rmssd'));
    expect(await LocalDb.getCursor(key) == pending.replaceFirst('pending:', 'saved:'), isTrue);
    await record(t, spread: 30);
    expect(await writer().exportAll(), 1);
    expect(calls, hasLength(5));
    expect(calls.every((s) => s['startTime'] == start), isTrue);
    await LocalDb.close();
    expect(await writer().exportAll(forceRetry: true), 0);
    expect(calls, hasLength(5));
    final corrected = await AppleSyncHistory.load(day);
    expect(corrected.entries, hasLength(2));
    for (final entry in corrected.entries) {
      expect(entry.start?.millisecondsSinceEpoch, start);
      expect(entry.status, AppleSyncStatus.sent);
      expect(entry.value, calls.lastWhere((s) => s['type'] == entry.type.key)['value']);
    }
  });

  test('combined receipt upgrades legacy pending without replaying saved or faking history', () async {
    await legacyMinute(t + 120000);
    await enable(HealthPermType.hrv);
    await enable(HealthPermType.rmssd);
    await record(t);
    respond = (s) async => s['type'] == 'hrv' ? 'written' : 'failed';
    expect(await exporter.exportAll(), 1);
    final db = await LocalDb.instance;
    await db.delete('apple_sync_history');
    final keys = {for (final type in grants.keys) type: 'health_apple_hrv_window:$type:$t'};
    final legacy = <String, String>{};
    for (final e in keys.entries) {
      final cursor = (await LocalDb.getCursor(e.value))!;
      legacy[e.key] = cursor.split(':').take(3).join(':');
      await LocalDb.setCursor(e.value, legacy[e.key]!);
      await LocalDb.deleteCursor('health_apple_hrv_page:${e.key}:${t ~/ 900000}');
    }
    await LocalDb.close();
    respond = (_) async => 'written';
    expect(await writer().exportAll(), 1);
    expect(calls, hasLength(3));
    expect(calls.last, calls.firstWhere((s) => s['type'] == 'rmssd'));
    expect(await LocalDb.getCursor(keys['hrv']!) == legacy['hrv'], isTrue);
    final upgraded = '${legacy['rmssd']!.replaceFirst('pending:', 'saved:')}:${t + 120000}';
    expect(await LocalDb.getCursor(keys['rmssd']!) == upgraded, isTrue);
    await LocalDb.close();
    expect(await writer().exportAll(), 0);
    final history = await AppleSyncHistory.load(dayLabelOf(DateTime.fromMillisecondsSinceEpoch(t)));
    expect(history.entries.single.type, HealthPermType.rmssd);
    expect(history.entries.single.status, AppleSyncStatus.sent);
    expect(calls, hasLength(3));
  });

  test(
    'ordinary sync before wake, then daylight, without a day result or replay',
    () async {
      await enable(HealthPermType.hrv);
      await enable(HealthPermType.rmssd);
      await record(t);
      clock--;
      expect(await exporter.exportAll(), 0);
      clock++;
      expect(await exporter.exportAll(), 1);
      expect(calls.map((e) => e['type']), unorderedEquals(['hrv', 'rmssd']));
      for (final sample in calls) {
        expect(sample['startTime'], t);
        expect(sample['endTime'], t + block);
        expect(sample['consentFrom'], t);
        final rmssd = sample['type'] == 'rmssd';
        expect(sample[rmssd ? 'pairCount' : 'nnCount'], rmssd ? 298 : 299);
        expect(sample['value'], closeTo(math.sqrt((rmssd ? 198 : 200) * 1600 / 298), 1e-10));
      }
      final noon = t + 10 * Duration.millisecondsPerHour;
      await record(noon);
      clock = noon + block;
      expect(await exporter.exportAll(), 1);
      expect(calls, hasLength(4));
      expect(calls.last['startTime'], noon);
      await LocalDb.close();
      exporter = writer();
      await LocalDb.putSleepOverride(
        dayId: '2026-08-01',
        onsetTs: t ~/ 1000,
        offsetTs: t ~/ 1000 + 3600,
        source: 'manual',
      );
      await record(t);
      expect(await exporter.exportAll(reset: true), 0);
      clock = t + block;
      expect(await exporter.exportAll(forceRetry: true), 0);
      expect(calls, hasLength(4));
    },
  );

  test(
    'a late correction replaces only its original minute and survives undo',
    () async {
      await legacyMinute(t + 120000, types: ['hrv']);
      await enable(HealthPermType.hrv);
      await record(t);
      await record(t + block);
      clock += block;
      expect(await exporter.exportAll(), 1);
      expect(calls, hasLength(2));
      final first = calls.singleWhere((s) => s['startTime'] == t + 120000);
      await record(t, spread: 30);
      expect(await exporter.exportAll(), 1);
      expect(calls, hasLength(3));
      final correction = calls.last;
      expect(correction['startTime'], first['startTime']);
      expect(correction['value'], closeTo(math.sqrt(40 * 900 / 59), 1e-10));
      expect(correction['version'], greaterThan(first['version']));
      await record(t);
      expect(await exporter.exportAll(), 1);
      expect(calls, hasLength(4));
      expect(calls.last['value'], first['value']);
      expect(calls.last['version'], greaterThan(correction['version']));
      expect(await exporter.exportAll(), 0);
    },
  );

  Uint8List slots(Uint8List frame, List<int> values, {int? declared}) {
    final copy = Uint8List.fromList(frame)..[15] = declared ?? values.length;
    final view = ByteData.sublistView(copy);
    for (final (i, value) in values.indexed) {
      view.setInt16(16 + 2 * i, value, Endian.little);
    }
    return copy;
  }

  Future<void> storeDay(Map<String, dynamic> stock, {String source = 'band',
      int onset = 0, int offset = 0, int? at}) async {
    await LocalDb.putDayResult(
      dayId: dayLabelOf(DateTime.fromMillisecondsSinceEpoch(at ?? t)),
      algoVersion: kAlgoVersion,
      payloadJson: jsonEncode({'daytime_hrv': stock}),
      windowJson: jsonEncode(onset == 0 ? {} :
          {'onset_ms': onset * 1000, 'offset_ms': (offset - 1) * 1000}),
      source: source, deviceFamily: 'gen5', coverageDevices: '',
      series: const {'nap_min': 0},
    );
  }

  Future<Map<String, dynamic>> derive({int onset = 0, int offset = 0,
      int tonight = 0, String source = 'band'}) async {
    final db = await LocalDb.instance;
    final sub = substrateFromDecodedPage(
      await db.query('decoded_onehz', orderBy: 'rec_ts'),
      await db.query('decoded_rr', orderBy: 'rec_ts, beat_index'),
    );
    final stock = DerivationEngine.daytimeHrv(sub, onset, offset,
        tonightSleepOnsetSec: tonight);
    await storeDay(stock, onset: onset, offset: offset, source: source);
    return stock;
  }

  Future<void> sleepingV18(int from, int mean, {bool steps = false, bool ectopic = false}) async {
    await gen5(from, packed: false, edit: (frames) {
      var elapsed = 0, beat = 0;
      for (final (i, frame) in frames.indexed) {
        final packet = <int>[];
        while (true) {
          final rr = ectopic && beat == 150
              ? 1450
              : mean + const [-16, -16, 0, 16, 16, 0][beat % 6];
          if (elapsed + rr > i * 1000) break;
          elapsed += rr;
          packet.add(rr);
          beat++;
        }
        final copy = slots(frame, packet)..[14] = (60000 / mean).round();
        ByteData.sublistView(copy)
          ..setUint16(11, 8192 + (steps && i.isOdd ? 328 : 0), Endian.little)
          ..setFloat32(37, 0, Endian.little);
        frames[i] = copy;
      }
    });
  }

  test('overnight V18 five-minute parity across packed, empty, fast, stepped and corrected frames', () async {
    await enable(HealthPermType.hrv);
    await enable(HealthPermType.rmssd);
    const means = [940, 1080, 730, 940, 1000];
    clock = t + means.length * block;
    final expected = <double>[], deviations = <double>[];
    for (final (i, mean) in means.indexed) {
      final b = t + i * block;
      await sleepingV18(b, mean, steps: i == 3, ectopic: i == 4);
      final rows = await (await LocalDb.instance).query('decoded_rr',
          where: 'beat_ts_ms >= ? AND beat_ts_ms < ?', whereArgs: [b, b + block],
          orderBy: 'rec_ts, beat_index');
      final rr = [for (final r in rows) (r['rr_ms'] as int).toDouble()];
      final times = [for (final r in rows) (r['beat_ts_ms'] as int).toDouble()];
      final gaps = [for (var j = 1; j < times.length; j++) times[j] - times[j - 1]];
      if (i == 0) expect(gaps.any((v) => v > 0 && v < 100), isTrue);
      if (i == 1) expect(gaps, contains(2000));
      if (i == 2) expect(gaps, contains(1000));
      if (i == 3) expect(gaps, containsAll([990, 1010]));
      final clean = ana.correctRr(rr, rrTsMs: times);
      if (i == 4) expect(clean.correctedCount, 1);
      deviations.add(ana.stddev(clean.nn)!);
      expected.add(ana.sleepSessionRmssdDetail(rr, times,
          startSec: b ~/ 1000, endSec: (b + block) ~/ 1000).value!.rmssd);
    }
    await derive(onset: t ~/ 1000, offset: clock ~/ 1000);
    await exporter.exportAll();
    expect(calls, hasLength(2 * means.length));
    for (final (i, value) in expected.indexed) {
      final b = t + i * block;
      for (final type in ['hrv', 'rmssd']) {
        final c = calls.singleWhere((c) => c['startTime'] == b && c['type'] == type);
        expect(c['value'], closeTo(type == 'hrv' ? deviations[i] : value, 1e-9));
        expect(c['endTime'], b + block);
        expect(c['consentFrom'], t);
        expect(c['version'], isPositive);
        expect(c['firstIntervalStart'], inInclusiveRange(math.max(t, b - 2400), c['lastBeatEnd'] - 1));
        expect(c['lastBeatEnd'], inInclusiveRange(b, b + block - 1));
        expect(c[type == 'hrv' ? 'nnCount' : 'pairCount'], greaterThanOrEqualTo(type == 'hrv' ? 21 : 20));
        expect(c.containsKey(type == 'hrv' ? 'pairCount' : 'nnCount'), isFalse);
      }
    }
    final day = dayLabelOf(DateTime.fromMillisecondsSinceEpoch(clock));
    final mean = await EntireSleepRmssd().read(day, {
      'date': day, 'sleep_source': 'auto', 'device_family': 'gen5',
      'sleep': {'window': {'value': {'onset_ms': t, 'offset_ms': clock}}},
      'series': {'hypnogram': [
        {'stage': 'light', 'start': t ~/ 1000, 'end': clock ~/ 1000},
        {'stage': 'awake', 'start': t ~/ 1000 + 320, 'end': t ~/ 1000 + 325},
        {'stage': 'unobserved', 'start': t ~/ 1000 + 640, 'end': t ~/ 1000 + 650},
      ]},
    }, DateTime.fromMillisecondsSinceEpoch(clock));
    expect(mean, closeTo((expected[0] + expected[3] + expected[4]) / 3, 1e-9));
    await LocalDb.close();
    expect(await writer().exportAll(), 0);
    expect(calls, hasLength(10));
  });

  test('overnight V18 raw backfill revisits Build 32 stamps without replacing a saved minute', () async {
    await enable(HealthPermType.hrv);
    await enable(HealthPermType.rmssd);
    await record(t);
    await legacyMinute(t + 120000, types: ['hrv']);
    grants['rmssd'] = 'denied';
    expect(await exporter.exportAll(), 1);
    expect(calls.single['endTime'], t + 180000);
    final key = 'health_apple_hrv_window:hrv:$t';
    final saved = await LocalDb.getCursor(key);
    expect(saved, startsWith('saved:'));
    calls.clear();
    grants['rmssd'] = 'authorized';
    clock = t + 3 * block;
    for (var i = 1; i < 3; i++) {
      await sleepingV18(t + i * block, 940);
    }
    final page = t ~/ 900000, hi = clock ~/ 1000;
    final db = await LocalDb.instance;
    final rev = (await db.query('input_rev', where: 'bucket = ?', whereArgs: [page])).single['rev'];
    final old = '["adaptive8",[null,$rev,null],$hi,$hi,[]]:raw:$t';
    await LocalDb.setCursor('health_apple_hrv_page:rmssd:$page', old);
    await LocalDb.setCursor('health_apple_hrv_page:hrv:$page', 'sdnn5:$old');
    await LocalDb.close();
    await writer().exportAll();
    expect(calls.map((c) => (c['type'], c['startTime'])), unorderedEquals([
      ('rmssd', t),
      for (final b in [t + block, t + 2 * block]) ...[('hrv', b), ('rmssd', b)],
    ]));
    expect(await LocalDb.getCursor(key), saved);
    await LocalDb.close();
    expect(await writer().exportAll(), 0);
    expect(calls, hasLength(5));
  });

  test('overnight bins hold thin, overcounted, mixed-source and mixed-family data', () async {
    await enable(HealthPermType.hrv);
    await enable(HealthPermType.rmssd);
    clock = t + 4 * block;
    for (var i = 0; i < 4; i++) {
      await record(t + i * block, spread: 0);
    }
    final db = await LocalDb.instance;
    await db.delete('decoded_rr', where: 'beat_ts_ms > ? AND beat_ts_ms < ?',
        whereArgs: [t + 20000, t + block]);
    await db.rawUpdate('UPDATE decoded_rr SET rr_ms = 1200 WHERE beat_ts_ms BETWEEN ? AND ?',
        [t + block, t + 2 * block - 1]);
    await db.rawUpdate("UPDATE decoded_rr SET source = 'import' WHERE beat_ts_ms = ?",
        [t + 2 * block + 100000]);
    for (final table in ['decoded_rr', 'decoded_onehz']) {
      await db.rawUpdate("UPDATE $table SET device_family = 'gen4' WHERE rec_ts = ?",
          [t ~/ 1000 + 1000]);
    }
    await derive(onset: t ~/ 1000, offset: clock ~/ 1000);
    expect(await exporter.exportAll(), 0);
    expect(calls, isEmpty);
    await record(t, spread: 0);
    await db.delete('decoded_rr', where: 'beat_ts_ms > ? AND beat_ts_ms < ?',
        whereArgs: [t + 21000, t + block]);
    expect(await exporter.exportAll(), 1);
    expect(calls.map((s) => s['type']), unorderedEquals(['hrv', 'rmssd']));
    expect(calls.singleWhere((s) => s['type'] == 'rmssd')['pairCount'], 20);
    expect(calls.singleWhere((s) => s['type'] == 'hrv')['nnCount'], 21);
    expect(calls.every((s) => s['startTime'] == t && s['value'] == 0.0), isTrue);
  });

  for (final type in [HealthPermType.hrv, HealthPermType.rmssd]) {
    test('overnight ${type.key} pre-consent interval holds only that metric', () async {
      await enable(HealthPermType.hrv, type == HealthPermType.hrv ? t : t - 2400);
      await enable(HealthPermType.rmssd, type == HealthPermType.rmssd ? t : t - 2400);
      await gen5(t, packed: false, desk: true);
      await derive(onset: t ~/ 1000, offset: clock ~/ 1000);
      expect(await exporter.exportAll(), 1);
      expect(calls.single['type'], isNot(type.key));
      expect(calls.single['firstIntervalStart'], t - 100);
      expect(calls.single['consentFrom'], t - 2400);
      expect(await LocalDb.getCursor('health_apple_hrv_window:${type.key}:$t'), isNull);
    });
  }

  test('daytime SDNN alone: 21 measured beats qualify without a quiet minute', () async {
    await enable(HealthPermType.hrv);
    await record(t, motion: false, spread: 0);
    final db = await LocalDb.instance;
    await db.delete('decoded_rr', where: 'beat_ts_ms > ?', whereArgs: [t + 21000]);
    final late = (await db.query('decoded_rr', where: 'beat_ts_ms = ?',
        whereArgs: [t + 21000])).single;
    await db.delete('decoded_rr', where: 'beat_ts_ms = ?', whereArgs: [t + 21000]);
    await derive();
    expect(await exporter.exportAll(), 0);
    expect(calls, isEmpty);
    await db.insert('decoded_rr', late);
    expect(await exporter.exportAll(), 1);
    expect(calls.single, containsPair('type', 'hrv'));
    expect(calls.single['startTime'], t);
    expect(calls.single['endTime'], t + block);
    expect(calls.single['firstIntervalStart'], t);
    expect(calls.single['lastBeatEnd'], t + 21000);
    expect(calls.single['nnCount'], 21);
    expect(calls.single['value'], 0.0);
    await LocalDb.close();
    expect(await writer().exportAll(), 0);
    expect(calls, hasLength(1));
  });

  test('daytime SDNN refuses overcount even with a valid middle minute', () async {
    await enable(HealthPermType.hrv);
    await record(t);
    await derive();
    final db = await LocalDb.instance;
    await db.rawInsert('''
      INSERT INTO decoded_rr (device_id, device_family, ts_ms, rec_ts, beat_index,
          rr_ts_ms, rr_ms, beat_ts_ms)
      SELECT device_id, device_family, ts_ms, rec_ts, beat_index + 4,
          rr_ts_ms, rr_ms, beat_ts_ms FROM decoded_rr WHERE rec_ts BETWEEN ? AND ?
    ''', [t ~/ 1000 + 5, t ~/ 1000 + 55]);
    expect(await exporter.exportAll(), 0);
    expect(calls, isEmpty);
    expect(await LocalDb.getCursor('health_apple_hrv_window:hrv:$t'), isNull);
    await db.delete('decoded_rr', where: 'beat_index >= 4');
    expect(await writer().exportAll(), 1);
    expect(calls.single['nnCount'], 299);
  });

  test('daytime SDNN rechecks consent, wear and provenance without touching another band', () async {
    await enable(HealthPermType.hrv);
    await record(t, spread: 0);
    await record(t, id: 'other', spread: 300);
    await storeDay({});
    final db = await LocalDb.instance;
    await db.rawUpdate("UPDATE decoded_rr SET beat_ts_ms = ? WHERE device_id = '' AND rec_ts = ?",
        [t + 999, t ~/ 1000 + 1]);
    expect(await exporter.exportAll(), 0);
    await record(t, spread: 0);
    await db.rawUpdate("UPDATE decoded_onehz SET source = 'vendor' WHERE device_id = '' AND rec_ts = ?",
        [t ~/ 1000 + 100]);
    expect(await exporter.exportAll(), 0);
    await record(t, spread: 0);
    await db.insert('band_events', {'device_id': '', 'event_id': proto.EventId.chargingOn,
      'ts': t ~/ 1000 + 150, 'hex': 'mask', 'name': 'charge', 'captured_at': clock});
    expect(await exporter.exportAll(), 0);
    expect(calls, isEmpty);
    await db.delete('band_events', where: 'hex = ?', whereArgs: ['mask']);
    expect(await writer().exportAll(), 1);
    expect(calls.single['value'], 0.0);
    expect(await db.query('decoded_rr', where: 'device_id = ?', whereArgs: ['other']),
        hasLength(299));
  });

  for (final nextDay in [false, true]) {
    test('edit-only SDNN retains raw bins on first result next=$nextDay', () async {
      await enable(HealthPermType.hrv);
      await record(t);
      await record(t + block, motion: false);
      clock += block;
      final day = dayLabelOf(DateTime.fromMillisecondsSinceEpoch(t));
      final editDay = nextDay ? dayLabelBefore(day, -1)! : day;
      final midnight = localDayStartSec(editDay)!;
      await LocalDb.putSleepOverride(
        dayId: editDay, onsetTs: midnight - 7200, offsetTs: midnight - 1, source: 'manual',
      );
      expect(await exporter.exportAll(), 1);
      expect(calls, hasLength(2));
      expect(calls.first['startTime'], t);
      expect(calls.first['endTime'], t + block);
      final key = 'health_apple_hrv_window:hrv:$t';
      final pin = await LocalDb.getCursor(key);
      expect(pin, startsWith('saved:'));
      await LocalDb.close();
      expect(await writer().exportAll(), 0);
      // Same override, sleep masks and input revisions. Only day_result changes.
      await storeDay({});
      expect(await writer().exportAll(), 0);
      expect(calls.last['startTime'], t + block);
      expect(calls.last['endTime'], t + 2 * block);
      await LocalDb.deleteSleepOverride(editDay);
      await LocalDb.close();
      expect(await writer().exportAll(), 0);
      expect(await LocalDb.getCursor(key), pin);
      expect(calls, hasLength(2));
    });
  }

  test('edit-only SDNN rechecks first day result before a second reservation', () async {
    await enable(HealthPermType.hrv);
    await record(t);
    await record(t + block);
    clock += block;
    final next = dayLabelBefore(dayLabelOf(DateTime.fromMillisecondsSinceEpoch(t)), -1)!;
    final midnight = localDayStartSec(next)!;
    await LocalDb.putSleepOverride(
      dayId: next, onsetTs: midnight, offsetTs: midnight + 3600, source: 'manual',
    );
    respond = (_) async {
      if (calls.length == 1) await storeDay({});
      return 'written';
    };
    expect(await exporter.exportAll(), 1);
    expect(calls, hasLength(1));
    expect(calls.first['startTime'], t);
    expect(await LocalDb.getCursor('health_apple_hrv_window:hrv:${t + block}'), isNull);
    await LocalDb.close();
    expect(await writer().exportAll(), 1);
    expect(calls.last['startTime'], t + block);
    expect(calls.last['endTime'], t + 2 * block);
    expect(await writer().exportAll(), 0);
    expect(calls, hasLength(2));
  });

  test('daytime SDNN does not wait for an unrelated pending sleep edit', () async {
    await enable(HealthPermType.hrv);
    await record(t, motion: false);
    await derive(onset: t ~/ 1000 - 7200, offset: t ~/ 1000 - 3600);
    await LocalDb.putSleepOverride(
      dayId: dayLabelOf(DateTime.fromMillisecondsSinceEpoch(t)),
      onsetTs: t ~/ 1000 - 7200, offsetTs: t ~/ 1000 - 3000, source: 'manual',
    );
    expect(await exporter.exportAll(), 1);
    expect(calls.single['startTime'], t);
    expect(calls.single['endTime'], t + block);
  });

  test('daytime SDNN isolates a V18 survivor with a rejected trailing slot', () async {
    await enable(HealthPermType.hrv);
    clock = t + 2 * block;
    for (final start in [t, t + block]) {
      await gen5(start, packed: false, desk: true, edit: (frames) {
        frames.removeRange(0, 14);
        frames[0] = slots(frames[0], [860]);
        if (start == t) {
          frames.removeAt(150);
        } else {
          // The decoder retains 960, but its end depends on the rejected slot.
          frames[150] = slots(frames[150], [960, 199]);
        }
      });
    }
    final db = await LocalDb.instance;
    final suspect = t ~/ 1000 + 450;
    final evidence = (await db.query('decoded_onehz', where: 'rec_ts = ?',
        whereArgs: [suspect])).single;
    expect(jsonDecode(evidence['hrv_v18'] as String),
        [suspect, evidence['ts_subsec'], 960, null]);
    final rows = await db.query('decoded_rr', orderBy: 'rec_ts, beat_index');
    expect(rows.singleWhere((r) => r['rec_ts'] == suspect)['rr_ms'], 960);
    final control = rows.takeWhile((r) => (r['beat_ts_ms'] as int) < t + block).toList();
    final supported = rows.skip(control.length).where((r) => r['rec_ts'] != suspect);
    final rr = [for (final r in control) (r['rr_ms'] as int).toDouble()];
    final times = [for (final r in control) (r['beat_ts_ms'] as int).toDouble()];
    expect(rr, hasLength(299));
    expect(supported.map((r) => r['rr_ms']), rr);
    expect(supported.map((r) => (r['beat_ts_ms'] as int) - block), times);
    final cleaned = ana.correctRr(rr, rrTsMs: times);
    final expected = ana.stddev(cleaned.nn);
    await storeDay({});
    expect(await writer().exportAll(), 1);
    debugPrint('V18 supported=${rr.length} reference=$expected sent=$calls');
    expect(calls, hasLength(2));
    for (final (i, call) in calls.indexed) {
      final start = t + i * block;
      expect(call['type'], 'hrv');
      expect(call['startTime'], start);
      expect(call['endTime'], start + block);
      expect(call['nnCount'], cleaned.nn.length);
      expect(call['firstIntervalStart'], start);
      expect(call['lastBeatEnd'], start + 299900);
      expect(call['value'], expected);
    }
    await LocalDb.close();
    expect(await writer().exportAll(), 0);
    expect(calls, hasLength(2));
  });

  test('daytime SDNN includes only supported cleaned groups inside one raw block', () async {
    await enable(HealthPermType.hrv);
    await record(t, motion: false, spread: 0);
    await storeDay({});
    for (final base in [1079, 1080, 1079]) {
      final db = await LocalDb.instance;
      expect(await db.rawUpdate('''
        UPDATE decoded_rr SET beat_ts_ms = rec_ts * 1000 + 100,
          rr_ms = ? + CASE WHEN rec_ts <= ? THEN 0
            WHEN rec_ts % 2 = 0 THEN -40 ELSE 40 END
      ''', [base, t ~/ 1000 + 279]), 299);
      final before = calls.length;
      expect(await writer().exportAll(), 1);
      final call = calls.skip(before).single;
      // 279+20: the tail is too short. 278+21: the two SDs are 0 and 40.
      final both = base == 1080;
      expect(call['value'], both ? 20.0 : 0.0);
      expect(call['nnCount'], both ? 299 : 279);
      expect(call['firstIntervalStart'], t + 1100 - base);
      expect(call['lastBeatEnd'], t + (both ? 299100 : 279100));
      expect((call['startTime'], call['endTime']), (t, t + block));
      if (before > 0) expect(call['version'], greaterThan(calls[before - 1]['version']));
      await LocalDb.close();
      expect(await writer().exportAll(), 0);
      expect(calls, hasLength(before + 1));
    }
  });

  test('daytime SDNN uses stock record order across overlapping anchors', () async {
    await enable(HealthPermType.hrv);
    await record(t, motion: false);
    final db = await LocalDb.instance;
    // A later packet places an interval just before the previous anchor.
    expect(await db.rawUpdate('UPDATE decoded_rr SET beat_ts_ms = ?, rr_ms = ? '
        'WHERE rec_ts = ? AND beat_index = 0', [t + 118900, 1710, t ~/ 1000 + 120]), 1);
    final sub = substrateFromDecodedPage(
      await db.query('decoded_onehz', orderBy: 'rec_ts'),
      await db.query('decoded_rr', orderBy: 'rec_ts, beat_index'),
    );
    final clean = ana.correctRr(sub.rrMs, rrTsMs: sub.rrTsMs);
    expect(clean.correctedCount, isPositive);
    await derive();
    expect(await exporter.exportAll(), 1);
    expect(calls.single['value'], closeTo(ana.stddev(clean.nn)!, 1e-9));
    expect(calls.single['nnCount'], clean.nn.length);
  });

  test('daytime SDNN: high, corrected, gapped and dropped intervals versus stock', () async {
    await enable(HealthPermType.hrv);
    final db = await LocalDb.instance;
    await record(t, spread: 300);
    await record(t + block);
    await record(t + 2 * block);
    clock += 2 * block;
    expect(await db.rawUpdate('UPDATE decoded_rr SET rr_ms = 1710 '
        'WHERE rec_ts = ? AND beat_index = 0', [t ~/ 1000 + 420]), 1);
    await db.rawUpdate('UPDATE decoded_rr SET rr_ms = 2100 WHERE rec_ts BETWEEN ? AND ?',
        [t ~/ 1000 + 710, t ~/ 1000 + 714]);
    await db.delete('decoded_rr', where: 'rec_ts BETWEEN ? AND ?',
        whereArgs: [t ~/ 1000 + 720, t ~/ 1000 + 820]);
    await derive();
    expect(await exporter.exportAll(), 1);
    expect(calls, hasLength(3));
    for (final (i, call) in calls.indexed) {
      final b = t + i * block;
      final rows = await db.query('decoded_rr',
          where: 'beat_ts_ms >= ? AND beat_ts_ms < ?', whereArgs: [b, b + block],
          orderBy: 'rec_ts, beat_index');
      final clean = ana.correctRr(
        [for (final r in rows) (r['rr_ms'] as int).toDouble()],
        rrTsMs: [for (final r in rows) (r['beat_ts_ms'] as int).toDouble()],
      );
      if (i == 0) expect(call['value'], greaterThan(200));
      if (i == 1) expect(clean.correctedCount, isPositive);
      if (i == 2) expect(clean.droppedCount, isPositive);
      expect(call['startTime'], b);
      expect(call['nnCount'], clean.nn.length);
      expect(call['value'], closeTo(ana.stddev(clean.nn)!, 1e-9));
      debugPrint('SDNN $i raw=${rows.length} corrected=${clean.correctedCount} '
          'dropped=${clean.droppedCount} value=${call["value"]}');
    }
  });

  test('daytime SDNN: stale Build 19 page, minute pins, denied grant and lost ACK', () async {
    await legacyMinute(t + 120000, types: ['hrv']);
    await legacyMinute(t + block + 120000, types: ['hrv']);
    await enable(HealthPermType.hrv);
    await record(t);
    await record(t + block);
    await record(t + 2 * block, motion: false);
    clock += 2 * block;
    respond = (s) async => s['startTime'] == t + 120000 ? 'written' : 'pending';
    expect(await exporter.exportAll(), 1);
    expect(calls, hasLength(2));
    final pinned = calls.last;
    await derive();
    final page = t ~/ 900000;
    final cursor = 'health_apple_hrv_page:hrv:$page';
    final db = await LocalDb.instance;
    final rev = (await db.query('input_rev', where: 'bucket = ?', whereArgs: [page])).single['rev'];
    final hi = clock ~/ 1000;
    await LocalDb.setCursor(cursor, '["adaptive8",[null,$rev,null],$hi,$hi,[]]:$t');
    await LocalDb.close();
    grants['hrv'] = 'denied';
    expect(await writer().exportAll(), 0);
    expect(calls, hasLength(2));
    grants['hrv'] = 'authorized';
    respond = (s) async => s['nnCount'] == null ? 'written' : 'durationRestricted';
    expect(await writer().exportAll(), 1);
    expect(calls.where((c) => c['nnCount'] == null), [calls.first, pinned, pinned]);
    final bin = calls.singleWhere((c) => c['nnCount'] != null);
    expect(bin['startTime'], t + 2 * block);
    final key = 'health_apple_hrv_window:hrv:${t + 2 * block}';
    expect(await LocalDb.getCursor(key), startsWith('pending:'));
    await LocalDb.close();
    respond = (_) => Completer<String>().future;
    expect(await writer().exportAll(), 0);
    expect(calls.last, bin);
    await LocalDb.close();
    respond = (_) async => 'written';
    expect(await writer().exportAll(), 1);
    expect(calls.last, bin);
    expect(await LocalDb.getCursor(key), startsWith('saved:'));
    final history = await AppleSyncHistory.load(dayLabelOf(DateTime.fromMillisecondsSinceEpoch(t)));
    final saved = history.entries.where((e) => e.status == AppleSyncStatus.sent);
    expect(saved.where((e) => e.start!.millisecondsSinceEpoch == t + 2 * block), hasLength(1));
    expect(await writer().exportAll(), 0);
    expect(calls, hasLength(6));
  });

  for (final mode in ['control', 'during', 'before']) {
    test('Sentinel wake edit $mode', () async {
      await enable(HealthPermType.rmssd);
      await record(t);
      await record(t + block);
      clock = t + 2 * block;
      final onset = t ~/ 1000 - 7200;
      final wake = (t + block) ~/ 1000;
      final day = dayLabelOf(DateTime.fromMillisecondsSinceEpoch(t));
      final old = await derive(onset: onset, offset: wake + 300);
      expect(old['timeline'], isEmpty);
      Future<void> edit() => LocalDb.putSleepOverride(
        dayId: day, onsetTs: onset, offsetTs: wake - 1, source: 'manual');
      if (mode == 'before') await edit();
      respond = (_) async {
        if (mode == 'during' && calls.length == 1) await edit();
        return 'written';
      };
      final key = 'health_apple_hrv_window:rmssd:${t + block}';
      await exporter.exportAll();
      final prior = await LocalDb.getCursor(key);
      final before = calls.length;
      String windows() => calls.map((c) =>
        '${c["startTime"] - t}/${c["endTime"] - c["startTime"]}/${c["value"]}').join(',');
      debugPrint('WAKE $mode first=${windows()} secondPinned=${prior != null}');
      await LocalDb.close();
      if (mode == 'control') {
        expect(calls, hasLength(2));
        expect(await writer().exportAll(), 0);
        return;
      }
      final updated = await derive(onset: onset, offset: wake);
      final point = (updated['timeline'] as List).single;
      await writer().exportAll();
      debugPrint('WAKE $mode stock=$point after=${windows()}');
      expect(await writer().exportAll(), 0);
      expect(prior, isNull);
      expect(calls.skip(before).where((c) => c['startTime'] == t + block &&
          c['endTime'] == t + 2 * block && c['value'] == point['rmssd']), hasLength(1));
    });
  }

  test('stock quiet bins: wake edit preserves pending minute and independent SDNN', () async {
    await legacyMinute(t + 120000, types: ['rmssd']);
    await enable(HealthPermType.rmssd);
    await record(t);
    final onset = t ~/ 1000 - 7200;
    final wake = (t + block) ~/ 1000;
    await derive(onset: onset, offset: wake + 300);
    respond = (_) async => 'pending';
    expect(await exporter.exportAll(), 0);
    final pending = calls.single;
    expect(pending['startTime'], t + 120000);
    await LocalDb.close();
    await record(t + block);
    clock += block;
    await enable(HealthPermType.hrv);
    await LocalDb.putSleepOverride(
      dayId: dayLabelOf(DateTime.fromMillisecondsSinceEpoch(t)),
      onsetTs: onset,
      offsetTs: wake - 1,
      source: 'manual',
    );
    respond = (_) async => 'written';
    expect(await writer().exportAll(), 1);
    expect(calls.where((c) => c['type'] == 'rmssd'), [pending, pending]);
    expect(calls.where((c) => c['type'] == 'hrv').map((c) => c['startTime']),
        [t]);
    final key = 'health_apple_hrv_window:rmssd:${t + block}';
    expect(await LocalDb.getCursor(key), isNull);
    await LocalDb.close();
    final updated = await derive(onset: onset, offset: wake);
    final point = (updated['timeline'] as List).single;
    expect(await writer().exportAll(), 1);
    final recovery = calls.lastWhere((s) => s['type'] == 'rmssd');
    expect(recovery['startTime'], t + block);
    expect(recovery['endTime'], t + 2 * block);
    expect(recovery['value'], point['rmssd']);
    expect(recovery['pairCount'], point['n']);
    expect(calls.last['type'], 'hrv');
    expect(calls.last['startTime'], t + block);
    expect(calls.last['endTime'], t + 2 * block);
    expect(await LocalDb.getCursor(key), endsWith(':${t + block}:$block'));
    expect(await writer().exportAll(), 0);
    expect(calls, hasLength(5));
  });

  test('stock quiet bins: pair support versus actual periodic writes', () async {
    const arms = ['quiet', 'adjacent', 'intermittent', 'sparse', 'gap', 'duplicate'];
    const wave = [960, 960, 1000, 1040, 1040, 1000];
    final base = t + const Duration(hours: 12).inMilliseconds;
    clock = base + arms.length * block;
    await enable(HealthPermType.hrv, base);
    await enable(HealthPermType.rmssd, base);
    final truth = <(int, int)>[];
    final groups = <List<int>>[];
    var end = base;
    for (final (k, arm) in arms.indexed) {
      final seconds = <int>[];
      groups.add(seconds);
      await gen5(base + k * block, packed: false, desk: true, edit: (frames) {
        if (k != 0) frames.removeRange(0, 14);
        for (final (index, frame) in frames.indexed) {
          final i = k == 0 ? index - 14 : index;
          if (i < 0) {
            frames[index] = slots(frame, []);
            continue;
          }
          final rr = k == 0 && i == 0 ? 860 : wave[i % 6];
          end += rr;
          expect(end ~/ 1000, base ~/ 1000 + k * 300 + i);
          if ((arm == 'sparse' && (i < 120 || i >= 126)) ||
              (arm == 'gap' && i % 30 == 0)) {
            frames[index] = slots(frame, []);
            continue;
          }
          final moving = arm == 'intermittent' && i % 30 < 10;
          if (moving) {
            ByteData.sublistView(frame).setFloat32(37, i.isEven ? .25 : -.25, Endian.little);
          }
          final duplicate = arm == 'duplicate' && i % 3 == 2;
          if (duplicate) {
            seconds.add(truth.length);
            truth.add(truth.last);
          }
          if (!moving && (arm != 'intermittent' || i % 30 != 10) &&
              (arm != 'sparse' || i != 120) && (arm != 'gap' || i % 30 != 1) &&
              truth.isNotEmpty) {
            seconds.add(truth.length);
          }
          truth.add((end, rr));
          frames[index] = slots(frame, [if (duplicate) wave[(i - 1) % 6], rr]);
        }
      });
    }
    final db = await LocalDb.instance;
    final parents = await db.query('decoded_onehz', orderBy: 'rec_ts');
    final rows = await db.query('decoded_rr', orderBy: 'rec_ts, beat_index');
    expect(parents, hasLength(1814));
    expect(parents.every((p) => p['hrv_v18'] != null && p['hrv_v18'] != '!'), isTrue);
    final sub = substrateFromDecodedPage(parents, rows);
    expect(sub.rrTsMs, [for (final b in truth) b.$1]);
    expect(sub.rrMs, [for (final b in truth) b.$2]);
    final stock = DerivationEngine.daytimeHrv(sub, 0, 0);
    await storeDay(stock, at: base);
    final bins = (stock['timeline'] as List).cast<Map>();
    expect(bins, hasLength(arms.length));
    final samples = periodicHrv(
      beats: [
        for (var i = 0; i < sub.rrMs.length; i++)
          (endMs: sub.rrTsMs[i].toInt(), rrMs: sub.rrMs[i].toInt(),
           deviceId: '', source: null, family: 'gen5'),
      ],
      motion: [
        for (var i = 0; i < sub.length; i++)
          (sec: sub.tsSec[i], ax: sub.ax[i], ay: sub.ay[i], az: sub.az[i],
           worn: true, deviceId: '', source: null, family: 'gen5'),
      ],
      closedThroughMs: clock,
      sdnnFromMs: base,
      rmssdFromMs: base,
    );
    expect(await exporter.exportAll(), 1);
    debugPrint('BINS $bins periodic=$samples mock=${calls.length}');
    expect(samples, hasLength(2));
    expect(calls, hasLength(10));
    final receipts = <String, String?>{};
    for (final (k, arm) in arms.indexed) {
      final start = base + k * block;
      final pairs = groups[k];
      final first = truth[pairs.first - 1];
      final left = first.$1 - first.$2;
      final right = truth[pairs.last].$1;
      var squares = 0, breaks = 0;
      for (final (j, i) in pairs.indexed) {
        final d = truth[i].$2 - truth[i - 1].$2;
        squares += d * d;
        if (truth[i].$1 - truth[i - 1].$1 != truth[i].$2 ||
            (j > 0 && i != pairs[j - 1] + 1)) {
          breaks++;
        }
      }
      expect(bins[k], {'t': start ~/ 1000, 'n': pairs.length,
        'rmssd': (math.sqrt(squares / pairs.length) * 10).round() / 10.0});
      final inBlock = calls.where((c) => c['startTime'] >= start && c['startTime'] < start + block);
      final sdnnEligible = arm != 'sparse' && arm != 'duplicate';
      expect(inBlock, hasLength(sdnnEligible ? 2 : 1), reason: arm);
      for (final key in ['hrv', 'rmssd']) {
        final id = 'health_apple_hrv_window:$key:$start';
        receipts[id] = await LocalDb.getCursor(id);
        if (!sdnnEligible && key == 'hrv') {
          expect(receipts[id], isNull);
          continue;
        }
        final call = inBlock.singleWhere((c) => c['type'] == key);
        expect(receipts[id], startsWith('saved:'));
        if (key == 'hrv') {
          final raw = truth.where((e) => e.$1 >= start && e.$1 < start + block);
          final cleaned = ana.correctRr(
            [for (final e in raw) e.$2.toDouble()],
            rrTsMs: [for (final e in raw) e.$1.toDouble()],
          );
          expect((call['startTime'], call['endTime']), (start, start + block));
          expect(call['nnCount'], cleaned.nn.length);
          expect(call['value'], ana.stddev(cleaned.nn));
          expect(call.containsKey('pairCount'), isFalse);
        } else {
          expect((call['startTime'], call['endTime']), (start, start + block));
          expect(call['value'], bins[k]['rmssd']);
          expect(call['pairCount'], bins[k]['n']);
          expect(call['consentFrom'], base);
          expect((call['firstIntervalStart'], call['lastBeatEnd']), (left, right));
          expect(receipts[id], endsWith(':$start:$block'));
        }
      }
      debugPrint('SUPPORT $arm pairs=${pairs.length} ms=${bins[k]['rmssd']} '
          'envelope=${left-start}:${right-start} breaks=$breaks');
    }
    await LocalDb.close();
    expect(await writer().exportAll(), 0);
    expect(calls, hasLength(10));
    for (final e in receipts.entries) {
      expect(await LocalDb.getCursor(e.key), e.value);
    }
    debugPrint('REPLAY newCalls=0 changedReceipts=0');
  });

  test('stock quiet bins: cross-edge contribution cannot predate consent', () async {
    await enable(HealthPermType.rmssd, t + block);
    clock += block;
    await gen5(t, packed: false, desk: true);
    await gen5(t + block, packed: false, desk: true,
        edit: (frames) => frames.removeRange(0, 14));
    final stock = await derive();
    expect((stock['timeline'] as List).last['n'], 300);
    expect(await exporter.exportAll(), 0);
    expect(calls, isEmpty);
    expect(await LocalDb.getCursor('health_apple_hrv_window:rmssd:${t + block}'), isNull);
  });

  for (final wrist in [false, true]) {
    test('stock quiet bins: overlap uses raw ${wrist ? "wear" : "consent"} boundary', () async {
      await enable(HealthPermType.rmssd, wrist ? t - block : t);
      await record(t, spread: 0);
      final db = await LocalDb.instance;
      if (wrist) {
        for (final (id, at) in [(proto.EventId.wristOff, -10), (proto.EventId.wristOn, 0)]) {
          await db.insert('band_events', {
            'device_id': '', 'event_id': id, 'ts': t ~/ 1000 + at,
            'hex': 'w$id', 'name': 'w$id', 'captured_at': clock,
          });
        }
      }
      Future<void> place(int second, int end) async {
        expect(await db.update('decoded_rr', {'beat_ts_ms': t + end},
            where: 'rec_ts = ?', whereArgs: [t ~/ 1000 + second]), 1);
      }

      // Both placements normalize to +1001, but only one raw RR is in scope.
      await place(1, 1001);
      await place(2, 999);
      final stock = await derive();
      expect(await exporter.exportAll(), 0);
      expect(calls, isEmpty);
      expect(await LocalDb.getCursor('health_apple_hrv_window:rmssd:$t'), isNull);
      await place(2, 1000);
      expect(await derive(), stock);
      expect(await exporter.exportAll(), 1);
      final sample = calls.single;
      expect(sample['firstIntervalStart'], t);
      expect(sample['endTime'], t + block);
      expect(sample['pairCount'], (stock['timeline'] as List).single['n']);
      await LocalDb.close();
      expect(await writer().exportAll(), 0);
      expect(calls, hasLength(1));
    });
  }

  test('stock quiet bins: a changed interior beat invalidates a pending page', () async {
    await enable(HealthPermType.rmssd);
    await record(t);
    await record(t + block);
    clock += block;
    final stock = await derive();
    final db = await LocalDb.instance;
    final sub = substrateFromDecodedPage(
      await db.query('decoded_onehz', orderBy: 'rec_ts'),
      await db.query('decoded_rr', orderBy: 'rec_ts, beat_index'),
    );
    final i = sub.rrTsMs.indexWhere((end) => end > t + block + 100000);
    sub.rrTsMs[i] += 1;
    final changed = DerivationEngine.daytimeHrv(sub, 0, 0);
    expect(changed['timeline'], stock['timeline']);
    respond = (_) async {
      if (calls.length == 1) await storeDay(changed);
      return 'written';
    };
    expect(await exporter.exportAll(), 1);
    expect(calls.single['startTime'], t);
    await LocalDb.close();
    expect(await writer().exportAll(), 0);
    expect(await LocalDb.getCursor('health_apple_hrv_window:rmssd:${t + block}'), isNull);
    await storeDay(stock);
    expect(await writer().exportAll(), 1);
    expect(calls.map((c) => c['startTime']), [t, t + block]);
    expect(await writer().exportAll(), 0);
  });

  test('stock quiet bins: missing proof or empty-series vendor replacement holds RMSSD only', () async {
    await enable(HealthPermType.rmssd);
    await enable(HealthPermType.hrv);
    await record(t);
    final stock = await derive();
    await LocalDb.putDayResult(
      dayId: dayLabelOf(DateTime.fromMillisecondsSinceEpoch(t)),
      algoVersion: kAlgoVersion,
      payloadJson: jsonEncode({'daytime_hrv': stock}),
      windowJson: '{}',
      source: 'vendor',
    );
    final key = 'health_apple_hrv_window:rmssd:$t';
    expect(await exporter.exportAll(), 1);
    expect(calls.single['type'], 'hrv');
    expect(await LocalDb.getCursor(key), isNull);
    await storeDay({'timeline': stock['timeline']});
    expect(await writer().exportAll(), 0);
    expect(await LocalDb.getCursor(key), isNull);
    await storeDay(stock);
    expect(await writer().exportAll(), 1);
    expect(calls.map((c) => c['type']), ['hrv', 'rmssd']);
    expect(calls.last['endTime'], t + block);
  });

  test('stock quiet bins: scored sleep, tonight onset and stock refusal', () async {
    await enable(HealthPermType.rmssd);
    await record(t);
    final onset = t ~/ 1000 + 30, offset = onset + 90, tonight = offset + 60;
    final stock = await derive(onset: onset, offset: offset, tonight: tonight);
    final point = (stock['timeline'] as List).single;
    expect(await exporter.exportAll(), 0); // missing matching next-day onset
    await LocalDb.putDayResult(
      dayId: dayLabelOf(DateTime.fromMillisecondsSinceEpoch(t + 86400000)),
      algoVersion: kAlgoVersion, payloadJson: '{}',
      windowJson: jsonEncode({'value': {'onset_ms': tonight * 1000,
        'offset_ms': t + 86400000}}),
    );
    expect(await exporter.exportAll(), 1);
    expect(calls.single['value'], point['rmssd']);
    expect(calls.single['pairCount'], point['n']);
    expect(calls.single['lastBeatEnd'], lessThan(tonight * 1000));
    await (await LocalDb.instance).delete('decoded_rr', where: 'rec_ts > ?',
        whereArgs: [t ~/ 1000 + 4]);
    expect((await derive())['timeline'], isEmpty);
    expect(await exporter.exportAll(), 0);
    expect(calls, hasLength(1));
  });

  test('stock quiet bins: zero is a result, four pairs are not', () async {
    await enable(HealthPermType.rmssd);
    await record(t, spread: 0);
    final db = await LocalDb.instance;
    await db.delete('decoded_rr', where: 'rec_ts > ?', whereArgs: [t ~/ 1000 + 5]);
    expect((await derive())['timeline'], isEmpty);
    expect(await exporter.exportAll(), 0);
    expect(calls, isEmpty);
    await record(t, spread: 0);
    await db.delete('decoded_rr', where: 'rec_ts > ?', whereArgs: [t ~/ 1000 + 6]);
    final point = ((await derive())['timeline'] as List).single;
    expect(point['n'], 5);
    expect(point['rmssd'], 0.0);
    expect(await exporter.exportAll(), 1);
    expect(calls.single['value'], 0.0);
    expect(calls.single['pairCount'], 5);
  });

  test('stock quiet bins: pending edit and grant loss stop later bins', () async {
    await enable(HealthPermType.rmssd);
    await record(t);
    await record(t + block);
    clock += block;
    await derive();
    final tomorrow = dayLabelOf(DateTime.fromMillisecondsSinceEpoch(t + 86400000));
    respond = (_) async {
      await LocalDb.putSleepOverride(dayId: tomorrow, onsetTs: (t + block) ~/ 1000,
          offsetTs: (t + 86400000) ~/ 1000, source: 'manual');
      return 'written';
    };
    expect(await exporter.exportAll(), 1);
    expect(calls.single['startTime'], t);
    expect(await exporter.exportAll(), 0);
    await LocalDb.deleteSleepOverride(tomorrow);
    grants['rmssd'] = 'denied';
    expect(await exporter.exportAll(), 0);
    expect(calls, hasLength(1));
    grants['rmssd'] = 'authorized';
    respond = (_) async => 'written';
    expect(await exporter.exportAll(), 1);
    expect(calls, hasLength(2));
    expect(calls.last['startTime'], t + block);
  });

  test('stock quiet bins: restricted duration, lost ACK, independent SDNN and undo', () async {
    await enable(HealthPermType.rmssd);
    await record(t);
    await derive();
    final key = 'health_apple_hrv_window:rmssd:$t';
    respond = (_) async => 'durationRestricted';
    expect(await exporter.exportAll(), 0);
    final first = calls.single;
    expect(first['endTime'], t + block);
    final day = dayLabelOf(DateTime.fromMillisecondsSinceEpoch(t));
    expect((await AppleSyncHistory.load(day)).entries.single.status, AppleSyncStatus.failed);
    expect(await LocalDb.getCursor(key), startsWith('pending:'));
    await LocalDb.close();
    await enable(HealthPermType.hrv);
    respond = (s) async => s['type'] == 'rmssd' ? 'pending' : 'written';
    expect(await writer().exportAll(), 1);
    expect(calls[1], first);
    expect(calls.last['type'], 'hrv');
    expect(calls.last['startTime'], t);
    expect(calls.last['endTime'], t + block);
    await LocalDb.close();
    respond = (_) async => 'written';
    expect(await writer().exportAll(), 1);
    expect(calls.last, first);
    final saved = (await AppleSyncHistory.load(day)).entries.singleWhere(
        (e) => e.type == HealthPermType.rmssd);
    expect(saved.end!.difference(saved.start!).inSeconds, 300);
    await record(t, spread: 30);
    await derive();
    expect(await writer().exportAll(), 1);
    final correction = calls.lastWhere((s) => s['type'] == 'rmssd');
    expect(correction['version'], greaterThan(first['version']));
    expect(correction['value'], isNot(first['value']));
    await record(t);
    await derive();
    expect(await writer().exportAll(), 1);
    final undo = calls.lastWhere((s) => s['type'] == 'rmssd');
    expect(undo['value'], first['value']);
    expect(undo['version'], greaterThan(correction['version']));
    expect(await writer().exportAll(forceRetry: true), 0);
    expect(calls, hasLength(8));
  });

  for (final saved in [true, false]) {
    test('stock quiet bins: same-start legacy minute saved=$saved survives reopen', () async {
      await legacyMinute(t, types: ['rmssd']);
      await enable(HealthPermType.rmssd);
      await gen5(t, packed: false, desk: true);
      final db = await LocalDb.instance;
      await db.rawUpdate('UPDATE decoded_onehz SET ax = NULL WHERE rec_ts >= ?',
          [t ~/ 1000 + 60]);
      respond = (_) async => saved ? 'written' : 'pending';
      expect(await exporter.exportAll(), saved ? 1 : 0);
      final first = calls.single;
      expect((first['startTime'], first['endTime']), (t, t + 60000));
      final key = 'health_apple_hrv_window:rmssd:$t';
      final receipt = (await LocalDb.getCursor(key))!;
      expect((await derive())['timeline'], isNotEmpty);
      await LocalDb.close();
      respond = (_) async => 'written';
      expect(await writer().exportAll(), saved ? 0 : 1);
      expect(calls, hasLength(saved ? 1 : 2));
      expect(calls.last, first);
      expect(await LocalDb.getCursor(key), receipt.replaceFirst('pending:', 'saved:'));
    });
  }

  test('stock quiet bins: source, charging, late mask and consent gates', () async {
    await enable(HealthPermType.rmssd);
    await record(t);
    await record(t + block);
    clock += block;
    await derive(source: 'vendor');
    expect(await exporter.exportAll(), 0);
    await derive();
    final db = await LocalDb.instance;
    respond = (_) async {
      await db.insert('band_events', {'device_id': '', 'event_id': proto.EventId.chargingOn,
        'ts': (t + block) ~/ 1000, 'hex': 'late', 'name': 'late', 'captured_at': clock});
      return 'written';
    };
    expect(await exporter.exportAll(), 1);
    expect(calls.single['startTime'], t);
    expect(await exporter.exportAll(), 0);
    await db.delete('band_events', where: 'hex = ?', whereArgs: ['late']);
    await prefs.remove(appleHrvPrefs[HealthPermType.rmssd]!);
    expect(await exporter.exportAll(), 0);
    expect(calls, hasLength(1));
  });

  Future<void> onlyMinute(int start) async {
    await legacyMinute(start);
    await enable(HealthPermType.hrv);
    await enable(HealthPermType.rmssd);
    await (await LocalDb.instance).rawUpdate(
      'UPDATE decoded_onehz SET ax=CASE WHEN rec_ts BETWEEN ? AND ? THEN 0 END',
      [start ~/ 1000 - 14, start ~/ 1000 + 59],
    );
  }

  Future<void> expectHeld(int slot) async {
    final before = [
      for (final type in ['hrv', 'rmssd'])
        await LocalDb.getCursor('health_apple_hrv_window:$type:$slot'),
    ];
    expect(await writer().exportAll(), 0);
    expect(calls, isEmpty);
    expect([
      for (final type in ['hrv', 'rmssd'])
        await LocalDb.getCursor('health_apple_hrv_window:$type:$slot'),
    ], before);
  }

  test(
    'only SDNN qualifies when the differences fail the jitter check',
    () async {
      await enable(HealthPermType.hrv);
      await enable(HealthPermType.rmssd);
      // Keep one endpoint per parent second in both legacy snapshots so
      // the replacement cannot leave a second beat_index behind.
      await record(t, intervals: [1030, 970]);
      expect(await exporter.exportAll(), 1);
      expect(calls.single['type'], 'hrv');
      expect(calls.single['value'], closeTo(ana.stddev([
        for (var i = 0; i < 299; i++) i.isEven ? 1030.0 : 970.0,
      ])!, 1e-10));
      expect(calls.single['startTime'], t);
      expect(
        await LocalDb.getCursor('health_apple_hrv_window:rmssd:$t'),
        isNull,
      );
      await LocalDb.close();
      expect(await writer().exportAll(forceRetry: true), 0);
      expect(calls, hasLength(1));
      await record(t, intervals: [1040, 1040, 1000, 960, 960, 1000]);
      expect(await writer().exportAll(), 1);
      expect(
        calls.skip(1).map((c) => c['type']),
        unorderedEquals(['hrv', 'rmssd']),
      );
      expect(calls.map((c) => c['startTime']), everyElement(t));
      expect(await writer().exportAll(), 0);
      expect(calls, hasLength(3));
    },
  );

  Uint8List moved(Uint8List still, int axis) {
    final copy = Uint8List.fromList(still);
    ByteData.sublistView(copy).setFloat32(37 + axis * 4, 0.3, Endian.little);
    return copy;
  }

  for (final (second, axis) in [(106, 1), (150, 0), (179, 2)]) {
    for (final quietFirst in [false, true]) {
      test('V18 motion conflict +$second quietFirst=$quietFirst', () async {
        await legacyMinute(t + 120000);
        late Uint8List quiet, moving;
        await gen5(
          t,
          packed: false,
          desk: true,
          edit: (frames) {
            quiet = frames[second + 14];
            moving = moved(quiet, axis);
            if (!quietFirst) frames[second + 14] = moving;
          },
        );
        await enable(HealthPermType.hrv);
        await enable(HealthPermType.rmssd);
        await (await LocalDb.instance).rawUpdate(
          'UPDATE decoded_onehz SET ax=NULL WHERE rec_ts NOT BETWEEN ? AND ?',
          [t ~/ 1000 + 106, t ~/ 1000 + 179],
        );
        for (final frame in [quietFirst ? moving : quiet, quiet]) {
          await commitFrames([frame]);
          await LocalDb.close();
          await expectHeld(t);
          expect(await writer().exportAll(forceRetry: true), 0);
          expect(calls, isEmpty);
        }
      });
    }
  }

  for (final (second, expected) in [
    (105, 120),
    (106, 121),
    (150, 90),
    (180, 120),
  ]) {
    test('V18 motion conflict +$second allows clean +$expected', () async {
      await legacyMinute(t + expected * 1000);
      await enable(HealthPermType.hrv);
      await enable(HealthPermType.rmssd);
      await gen5(
        t,
        packed: false,
        desk: true,
        edit: (frames) {
          final index = second + 14;
          frames.insert(index, moved(frames[index], 0));
        },
      );
      await LocalDb.close();
      expect(await writer().exportAll(), 1);
      expect(calls.map((c) => c['type']), unorderedEquals(['hrv', 'rmssd']));
      expect(
        calls.map((c) => c['startTime']),
        everyElement(t + expected * 1000),
      );
      expect(await writer().exportAll(reset: true), 0);
      expect(calls, hasLength(2));
    });
  }

  test(
    'V18 motion dispute preserves saved and pending pins without retry',
    () async {
      await legacyMinute(t + 120000);
      await enable(HealthPermType.hrv);
      await enable(HealthPermType.rmssd);
      late Uint8List quiet;
      await gen5(
        t,
        packed: false,
        desk: true,
        edit: (frames) {
          quiet = frames[120];
        },
      );
      respond = (s) async => s['type'] == 'rmssd' ? 'failed' : 'written';
      expect(await exporter.exportAll(), 1);
      Future<String?> pin(String type) =>
          LocalDb.getCursor('health_apple_hrv_window:$type:$t');
      final saved = await pin('hrv'), pending = await pin('rmssd');
      expect(saved, startsWith('saved:'));
      expect(pending, startsWith('pending:'));
      expect(calls.map((c) => c['startTime']), everyElement(t + 120000));
      respond = (_) async => 'written';
      for (final frame in [moved(quiet, 0), quiet]) {
        await commitFrames([frame]);
        await LocalDb.close();
        expect(await writer().exportAll(forceRetry: true), 0);
        expect(await pin('hrv'), saved);
        expect(await pin('rmssd'), pending);
        expect(calls, hasLength(2));
      }
    },
  );

  for (final residual in [249, 250]) {
    test('packed cycles cannot exchange residuals of $residual ms', () async {
      final body = [
        for (var i = 0; i < 15; i++) ...[760, 780, 820, 840, 800],
      ];
      await gen5(
        t,
        packed: true,
        edit: (frames) {
          // Shorten six cycles and lengthen six others by the same total.
          // All anchors and the total measured duration stay unchanged.
          for (var i = 0; i < 6; i++) {
            final amount = residual ~/ 6 + (i < residual % 6 ? 1 : 0);
            for (final (cycle, change) in [(1 + i, -amount), (8 + i, amount)]) {
              final sec = 122 + 4 * cycle;
              frames[sec] = slots(frames[sec], [820 + change]);
              body[5 * cycle + 2] += change;
            }
          }
        },
      );
      await onlyMinute(t + 120000);
      if (residual == 249) {
        expect(await writer().exportAll(), 1);
        await expectPair(t + 120000, body.sublist(1));
      } else {
        await expectHeld(t);
      }
    });
  }

  List<int> mixedClock(
    Map<int, List<(int, int)>> packets,
    String position,
    bool intact,
    List<int> wave,
  ) {
    final whole = <int>[];
    void packet(int offset, List<int> rr) {
      final anchor = 120000 + offset;
      var end = anchor - rr.reduce((a, b) => a + b);
      final rows = <(int, int)>[];
      for (final interval in rr) {
        if (end >= 120000 && end + interval <= 180000) whole.add(interval);
        end += interval;
        rows.add((end, interval));
      }
      expect(packets.containsKey(anchor ~/ 1000), isFalse);
      packets[anchor ~/ 1000] = rows;
    }

    if (position.startsWith('trailing')) {
      final adjacent = position == 'trailing isolated step';
      final first = adjacent ? 700 : 850;
      final base = intact ? first : 550;
      packet(base - 3000, [1000]);
      packet(base - 2000, [400, 800]);
      packet(base - 1000, [1000]);
      packet(base, [1000]);
      var end = first;
      if (adjacent) {
        // One step happens to last one second just before the pair.
        // Its 150 ms hole still counts alongside the first 150 ms.
        for (final (i, rr) in wave.take(58).indexed) {
          final interval = rr + (i < 16 ? 4 : 3);
          end += interval;
          packet(end, [interval]);
        }
        expect(end, 58850);
        packet(end + 1000, [intact ? 1000 : 850]);
      } else {
        // The two early holes are unchanged across the compression threshold.
        for (final (i, rr) in wave.take(59).indexed) {
          end += rr;
          packet(end - (!intact && i == 0 ? 150 : 0), [rr]);
        }
      }
      packet(60850, [position == 'trailing 399' ? 399 : 400, 800]);
      packet(61850, [1000]);
      return whole;
    }

    final List<int> body;
    int end;
    if (position == 'leading') {
      for (final ms in [-2000, -1000, 0]) {
        packet(ms, [800]);
      }
      packet(1078, [840, 958]);
      end = 1078;
      body = [
        for (final r in wave.skip(1).take(5)) r - 2,
        for (var i = 0; i < 9; i++) ...[998, 1038, 1038, 998, 958, 958],
      ];
    } else {
      packet(-2500, [1000]);
      packet(-1500, [400, 800]);
      packet(-500, [1000]);
      packet(500, [1000]);
      // A complete measured cycle inside the minute, then ordinary beats.
      for (final (i, rr) in [880, 900, 920, 900, 880, 900, 920, 900].indexed) {
        packet(1500 + 1000 * i, [rr]);
      }
      packet(9500, [900, 900]);
      end = 9500;
      body = [...wave.take(48), 1000, 1000];
    }
    // Split a missing beat, then compress two distant singleton gaps.
    // The total duration balances even though the missing time is real.
    for (final (i, rr) in body.indexed) {
      end += rr;
      final index = position == 'leading' ? i + 1 : i;
      if (!intact) {
        if (index == 19 || index == 20) end += 150;
        if (index == 39 || index == 40) end -= 150;
      }
      packet(end, [rr]);
    }
    if (end < 60000) {
      end += 1000;
      packet(end, [1000]);
    }
    for (final ms in [1000, 2000, 3000]) {
      packet(end + ms, [800]);
    }
    packet(end + 4000, [840, 800]);
    return whole;
  }

  for (final (loss, declared) in [
    ('interior', false),
    ('interior', true),
    ('split left', false),
    ('split right', false),
    ('leading', false),
    ('trailing 399', false),
    ('trailing 400', false),
    ('trailing isolated step', false),
    ('packed inside', false),
  ]) {
    final mixed = loss != 'interior' && !loss.startsWith('split');
    for (final mode in [
      'alone',
      'alternative',
      'pinned',
      if (mixed) 'intact',
    ]) {
      test('V18 $loss loss declared=$declared $mode', () async {
        await enable(HealthPermType.hrv);
        await enable(HealthPermType.rmssd);
        final alternative = mode == 'alternative' || mode == 'pinned';
        final early = [
          for (var i = 0; i < 10; i++) ...[960, 960, 1000, 1040, 1040, 1000],
        ];
        final packets = <int, List<(int, int)>>{};
        void add(int start, List<int> rr, {int? missing}) {
          var end = start;
          for (final (i, interval) in rr.indexed) {
            end += interval;
            if (i == missing) continue;
            // Leave half the loss beside the crossing and half inside.
            final placed = switch (missing) {
              1 when i == 2 => end - 150,
              60 when i == 59 => end + 150,
              _ => end,
            };
            (packets[placed ~/ 1000] ??= []).add((placed, interval));
          }
          expect(end, start + (missing == null ? 60000 : 61300));
        }

        if (alternative) add(42000, early);
        List<int>? whole;
        if (mixed) {
          whole = mixedClock(packets, loss, mode == 'intact', early);
        } else if (loss == 'interior') {
          final centre = List.generate(60, (i) => i.isEven ? 970 : 1016)
            ..insert(30, 420);
          add(120000, centre);
          expect(packets[150], [(150210, 420)]);
          if (!declared) packets.remove(150);
        } else {
          final missing = loss == 'split left' ? 1 : 60;
          final centre = [1000, ...early.take(59), 1000]..insert(missing, 300);
          add(119350, centre, missing: missing);
        }
        await gen5(
          t,
          packed: false,
          desk: true,
          edit: (frames) {
            for (final (i, frame) in frames.indexed) {
              final sec = i - 14;
              final rows = packets[sec] ?? const <(int, int)>[];
              final copy = slots(frame, [for (final row in rows) row.$2]);
              final view = ByteData.sublistView(copy);
              if (rows.isNotEmpty) {
                final tick = (rows.last.$1 % 1000 * 32768 + 999) ~/ 1000;
                view.setUint16(11, tick, Endian.little);
              }
              if (sec == 72) view.setFloat32(37, 0.030, Endian.little);
              frames[i] = copy;
            }
          },
        );
        final db = await LocalDb.instance;
        final base = t ~/ 1000;
        if (loss != 'interior') {
          final rows = await db.rawQuery(
            'SELECT beat_ts_ms, rr_ms FROM decoded_rr WHERE beat_ts_ms >= ? '
            'ORDER BY beat_ts_ms',
            [t + 120000],
          );
          expect(
            rows.map((r) => (r['beat_ts_ms'], r['rr_ms'])),
            orderedEquals([
              for (final (ms, rr) in packets.values.expand((rows) => rows))
                if (ms >= 120000) (t + ms, rr),
            ]),
          );
        }
        if (declared) {
          expect(
            await db.delete(
              'decoded_rr',
              where: 'beat_ts_ms = ?',
              whereArgs: [t + 150210],
            ),
            1,
          );
        }
        await db.rawUpdate(
          'UPDATE decoded_onehz SET ax=NULL WHERE rec_ts NOT BETWEEN ? AND ? '
          'AND NOT (? AND rec_ts BETWEEN ? AND ?)',
          [base + 106, base + 179, alternative ? 1 : 0, base + 28, base + 101],
        );
        final saved = 'health_apple_hrv_window:hrv:$t';
        final pending = 'health_apple_hrv_window:rmssd:$t';
        final pin = '1:prior:${t + 120000}';
        if (mode == 'pinned') {
          await LocalDb.setCursor(saved, 'saved:$pin');
          await LocalDb.setCursor(pending, 'pending:$pin');
        } else {
          await legacyMinute(t + (mode == 'alternative' ? 42000 : 120000));
        }
        Future<void> rescan() async {
          for (final type in ['hrv', 'rmssd']) {
            await LocalDb.setCursor(
              'health_apple_hrv_page:$type:${t ~/ 900000}',
              'stale',
            );
          }
          await LocalDb.close();
          expect(await writer().exportAll(forceRetry: true), 0);
        }

        if (mode == 'alternative' || mode == 'intact') {
          expect(await exporter.exportAll(), 1);
          if (mode == 'intact') {
            await expectPair(t + 120000, whole!);
          } else {
            await expectPair(t + 42000, early);
          }
          await rescan();
          expect(calls, hasLength(2));
          return;
        }
        await LocalDb.close();
        expect(await writer().exportAll(), 0);
        for (final retry in [false, true]) {
          if (retry) await rescan();
          expect(calls, isEmpty);
          expect(
            await LocalDb.getCursor(saved),
            mode == 'pinned' ? 'saved:$pin' : 'pending:$pin',
          );
          expect(
            await LocalDb.getCursor(pending),
            'pending:$pin',
          );
        }
      });
    }
  }

  for (final (declared, values) in const [
    (1, [820, -1, 199, 800]),
    (2, [0, 820]),
    (2, [199, 820]),
    (2, [820, -1]),
  ]) {
    test(
      'V18 singleton $values declared=$declared ignores only padding',
      () async {
        await gen5(
          t,
          packed: true,
          desk: true,
          edit: (frames) {
            frames[164] = slots(
              frames[164],
              values,
              declared: declared,
            ).sublist(0, 109);
          },
        );
        await onlyMinute(t + 120000);
        final db = await LocalDb.instance;
        final retained = await db.query(
          'decoded_rr',
          where: 'rec_ts=?',
          whereArgs: [t ~/ 1000 + 150],
        );
        expect(retained.single['rr_ms'], 820);
        if (declared == 1) {
          expect(await exporter.exportAll(), 1);
          await expectPair(
            t + 120000,
            [
              for (var i = 0; i < 15; i++) ...[760, 780, 820, 840, 800],
            ]..removeAt(0),
          );
        } else {
          await expectHeld(t);
          await LocalDb.close();
          await expectHeld(t);
        }
      },
    );
  }

  test(
    'V18 equal endpoints with identical ordered values are an exact replay',
    () async {
      late Uint8List repeated;
      await gen5(
        t,
        packed: true,
        reversed: true,
        edit: (frames) {
          repeated = slots(frames[111], [770, 800]);
          frames[111] = repeated;
        },
      );
      await commitFrames([repeated]);
      await onlyMinute(t + 51000);
      expect(await writer().exportAll(), 1);
      expect(calls.map((c) => c['type']), unorderedEquals(['hrv', 'rmssd']));
      await LocalDb.close();
      await commitFrames([repeated]);
      await onlyMinute(t + 51000);
      expect(await writer().exportAll(), 0);
      expect(calls, hasLength(2));
    },
  );

  for (final declared in [0, 1, 5]) {
    test('V18 page cut: no surviving rows, declared=$declared', () async {
      final slot = t + 2 * block;
      clock = slot + block + 12000;
      await gen5(
        slot,
        packed: true,
        desk: true,
        edit: (frames) {
          final tail = slots(frames.last, [199], declared: declared);
          final sec = (slot + block) ~/ 1000 + 4;
          ByteData.sublistView(tail)
            ..setUint32(3, sec, Endian.little)
            ..setUint32(7, sec, Endian.little);
          frames.add(tail);
        },
      );
      await onlyMinute(slot + 240000);
      if (declared == 0) {
        expect(await exporter.exportAll(), 1);
        expect(calls, hasLength(2));
      } else {
        await expectHeld(slot);
      }
    });
  }

  for (final other in const [
    [800],
    [770, 800],
  ]) {
    for (final reverse in [false, true]) {
      test(
        'V18 disputed pair $other reverse=$reverse stays held across replay',
        () async {
          late Uint8List original, alternative;
          await gen5(
            t,
            packed: true,
            reversed: true,
            edit: (frames) {
              original = frames[111];
              alternative = slots(original, other);
              if (reverse) frames[111] = alternative;
            },
          );
          await commitFrames([reverse ? original : alternative]);
          await onlyMinute(t + 51000);
          await expectHeld(t);
          await LocalDb.close();
          await commitFrames([original]);
          await onlyMinute(t + 51000);
          await expectHeld(t);
        },
      );
    }
  }

  for (final split in [false, true]) {
    test(
      'V18 same-second neighbors split=$split cannot manufacture a pair',
      () async {
        late Uint8List first, last;
        await gen5(
          t,
          packed: true,
          reversed: true,
          ticks: 29492,
          edit: (frames) {
            first = slots(frames[79], split ? [760] : []);
            ByteData.sublistView(first)
              ..setUint32(3, 110, Endian.little)
              ..setUint16(11, 3277, Endian.little);
            last = slots(frames[79], split ? [800] : [760, 800]);
            ByteData.sublistView(last)
              ..setUint32(3, 111, Endian.little)
              ..setUint16(11, 29492, Endian.little);
            frames.replaceRange(79, 80, [first, last]);
          },
        );
        await onlyMinute(t + 51000);
        for (var pass = 0; pass < 2; pass++) {
          final db = await LocalDb.instance;
          final rows = await db.rawQuery(
            'SELECT beat_ts_ms, rr_ms FROM decoded_rr WHERE rec_ts=? ORDER BY beat_index',
            [t ~/ 1000 + 79],
          );
          expect(rows.map((r) => r['beat_ts_ms']), [t + 79100, t + 79900]);
          expect(rows.map((r) => r['rr_ms']), [760, 800]);
          if (split) {
            await expectHeld(t);
          } else {
            expect(await writer().exportAll(), pass == 0 ? 1 : 0);
            expect(calls, hasLength(2));
          }
          if (pass == 0) {
            await LocalDb.close();
            await commitFrames([first, last]);
            await onlyMinute(t + 51000);
          }
        }
      },
    );
  }

  for (final reserved in [false, true]) {
    test(
      'V18 disagreement holds the affected block, legacy minute=$reserved',
      () async {
        await enable(HealthPermType.hrv);
        await enable(HealthPermType.rmssd);
        late Uint8List original;
        await gen5(
          t,
          packed: true,
          desk: true,
          edit: (frames) {
            original = frames[165];
          },
        );
        final key = 'health_apple_hrv_window:hrv:$t';
        if (reserved) {
          await legacyMinute(t + 120000);
          expect(await exporter.exportAll(), 1);
          expect(calls.first['startTime'], t + 120000);
        }
        final pin = await LocalDb.getCursor(key);
        await commitFrames([
          slots(original, [850, 800]),
          original,
        ]);
        await LocalDb.close();
        expect(await writer().exportAll(), 0);
        expect(await LocalDb.getCursor(key), pin);
        expect(await writer().exportAll(reset: true), 0);
        expect(calls, hasLength(reserved ? 2 : 0));
      },
    );
  }

  test(
    'legacy rows retain independent timing but cannot certify a packed gap',
    () async {
      await gen5(t, packed: true, reversed: true);
      await onlyMinute(t + 51000);
      await (await LocalDb.instance).rawUpdate(
        'UPDATE decoded_onehz SET hrv_v18=NULL',
      );
      await expectHeld(t);
      await record(t + block);
      clock += block;
      expect(await writer().exportAll(), 1);
      expect(calls, hasLength(2));
      expect(
        calls.map((c) => c['startTime']),
        everyElement(t + block),
      );
    },
  );

  for (final packed in [false, true]) {
    for (final quiet in [false, true]) {
      test('Gen5 desk pulse every minute: packed=$packed quiet=$quiet', () async {
        final offset = quiet ? 90 : 120;
        await legacyMinute(t + offset * 1000);
        await enable(HealthPermType.hrv);
        await enable(HealthPermType.rmssd);
        await gen5(t, packed: packed, desk: true);
        final db = await LocalDb.instance;
        final base = t ~/ 1000;
        Future<void> held() async {
          expect(await exporter.exportAll(), 0);
          expect(calls, isEmpty);
          for (final type in ['hrv', 'rmssd']) {
            expect(
              await LocalDb.getCursor('health_apple_hrv_window:$type:$t'),
              'pending:1:prior:${t + offset * 1000}',
            );
          }
        }

        if (!quiet) {
          for (final peak in [.030, .3]) {
            await db.rawUpdate(
              'UPDATE decoded_onehz SET ax = CASE WHEN rec_ts % 2 = 0 THEN ? ELSE ? END '
              'WHERE rec_ts >= ?',
              [peak, -peak, base],
            );
            await held();
          }
        }
        expect(
          await db.rawUpdate(
            'UPDATE decoded_onehz SET ax = CASE WHEN (rec_ts - ?) % 60 = 30 THEN 0.030 ELSE 0 END',
            [base],
          ),
          314,
        );
        if (quiet) {
          await db.rawUpdate(
            'UPDATE decoded_onehz SET ax = 0 WHERE rec_ts = ?',
            [base + 90],
          );
        } else {
          // No other start can escape the alternating timestamp errors.
          await db.rawUpdate(
            'UPDATE decoded_rr SET beat_ts_ms = beat_ts_ms + 1 WHERE rec_ts % 2 = 0',
          );
          await held();
          await db.rawUpdate(
            'UPDATE decoded_rr SET beat_ts_ms = beat_ts_ms - 1 WHERE rec_ts % 2 = 0',
          );
        }
        expect(await exporter.exportAll(), 1);
        final wave = packed
            ? [760, 780, 820, 840, 800]
            : [960, 960, 1000, 1040, 1040, 1000];
        var end = -100;
        final rr = <int>[];
        for (var i = 0; end < (offset + 60) * 1000; i++) {
          final interval = wave[i % wave.length];
          final begin = end;
          end += interval;
          if (begin >= offset * 1000 && end <= (offset + 60) * 1000) {
            rr.add(interval);
          }
        }
        expect(rr, hasLength(packed ? 74 : 59));
        await expectPair(t + offset * 1000, rr);
      });
    }
  }

  test(
    'adaptive Gen5 sync recovers quiet runs despite brief movement and missing packets',
    () async {
      await legacyMinute(t + 50000);
      await legacyMinute(t + block + 49000);
      await enable(HealthPermType.hrv);
      await enable(HealthPermType.rmssd);
      clock = t + 2 * block;
      await gen5(t, packed: false);
      await gen5(t + block, packed: true);
      final db = await LocalDb.instance;
      final placed = await db.rawQuery(
        'SELECT beat_ts_ms FROM decoded_rr WHERE rec_ts = ? ORDER BY beat_index',
        [(t + block) ~/ 1000 + 3],
      );
      expect(placed.map((r) => r['beat_ts_ms']), [
        t + block + 2700,
        t + block + 3500,
      ]);
      await exporter.exportAll();
      for (final type in ['hrv', 'rmssd']) {
        final writes = calls.where((s) => s['type'] == type).toList();
        // The packed clock has an incomplete left edge at +50.
        expect(writes.map((s) => s['startTime']), [
          t + 50000,
          t + block + 49000,
        ]);
        for (final s in writes) {
          expect(s['endTime'], s['startTime'] + 60000);
        }
      }
      await LocalDb.close();
      exporter = writer();
      expect(await exporter.exportAll(), 0);
      expect(calls, hasLength(4));
    },
  );

  for (final (start, shift, missing) in [
    (48, 0, 106),
    (51, 0, 110),
    // Same packet phase, with the third minute ending on the page cut.
    (240, 189, 110),
  ]) {
    test('packed Gen5 dropout or intact minute at +$start seconds', () async {
      for (final b in [t, t + block, t + 2 * block]) {
        await legacyMinute(b + start * 1000);
      }
      await enable(HealthPermType.hrv);
      await enable(HealthPermType.rmssd);
      clock = t + 3 * block + 12000;
      final origin = t + shift * 1000;
      final clean = start == 240 ? t : t + 2 * block;
      await gen5(
        origin,
        packed: true,
        omitFirstAt: clean == t ? null : missing,
      );
      await gen5(origin + block, packed: true, omitFirstAt: missing + 1);
      await gen5(
        origin + 2 * block,
        packed: true,
        omitFirstAt: clean == t ? missing : null,
      );
      final db = await LocalDb.instance;
      await db.rawUpdate(
        'UPDATE decoded_onehz SET ax = CASE WHEN (rec_ts - ?) % 300 '
        'BETWEEN ? AND ? THEN 0 END',
        [t ~/ 1000, start - 14, start + 59],
      );
      expect(await exporter.exportAll(), 1);
      expect(calls.map((s) => s['type']), unorderedEquals(['hrv', 'rmssd']));
      expect(
        calls.map((s) => s['startTime']),
        everyElement(clean + start * 1000),
      );
      for (final type in ['hrv', 'rmssd']) {
        final key = 'health_apple_hrv_window:$type';
        for (final slot in [t, t + block, t + 2 * block]) {
          expect(
            await LocalDb.getCursor('$key:$slot'),
            slot == clean ? startsWith('saved:') : 'pending:1:prior:${slot + start * 1000}',
          );
        }
      }
      await LocalDb.close();
      expect(await writer().exportAll(), 0);
      expect(calls, hasLength(2));
    });
  }

  for (final (phase, reversed) in [
    (0, false),
    (1, false),
    (2, false),
    (3, false),
    (3, true),
  ]) {
    test(
      'packed phase $phase reversed=$reversed waits for page context and retries once',
      () async {
        await enable(HealthPermType.hrv);
        await enable(HealthPermType.rmssd);
        final end = t + 3 * block, start = end - 60000;
        await legacyMinute(start);
        clock = end + 1000;
        await gen5(
          start - (48 + phase) * 1000,
          packed: true,
          // At half a second, phase 2 has two overlapping left partials.
          ticks: phase == 2 ? 24576 : 16384,
          reversed: reversed,
        );
        final db = await LocalDb.instance;
        await db.rawUpdate(
          'UPDATE decoded_onehz SET ax = CASE WHEN rec_ts BETWEEN ? AND ? THEN 0 END',
          [start ~/ 1000 - 14, end ~/ 1000 - 1],
        );
        final whole = await db.query(
          'decoded_rr',
          where: 'beat_ts_ms - rr_ms >= ? AND beat_ts_ms <= ?',
          whereArgs: [start, end],
          orderBy: 'beat_ts_ms',
        );
        expect(whole, hasLength(74));
        Future<void> held() async {
          expect(await exporter.exportAll(), 0);
          expect(calls, isEmpty);
          for (final type in ['hrv', 'rmssd']) {
            expect(
              await LocalDb.getCursor(
                'health_apple_hrv_window:$type:${end - block}',
              ),
              'pending:1:prior:$start',
            );
          }
        }

        await held();
        if (reversed) {
          // The next pair is four seconds away. Its parent is not yet visible.
          clock = end + 4000;
          await held();
        }
        for (final (index, row) in [whole.last, whole.first].indexed) {
          final ms = row['beat_ts_ms'] as int;
          expect(
            await db.delete(
              'decoded_rr',
              where: 'beat_ts_ms = ?',
              whereArgs: [ms],
            ),
            1,
          );
          if (index == 0) {
            await held();
            clock = end + 12000;
          }
          await held();
          await db.insert('decoded_rr', row);
          await db.insert('decoded_rr', {
            ...row,
            'beat_index': 2,
            'beat_ts_ms': ms + 1,
          });
          await held();
          expect(
            await db.delete(
              'decoded_rr',
              where: 'beat_ts_ms = ?',
              whereArgs: [ms + 1],
            ),
            1,
          );
        }

        // A later page revision, not a clock change, completes the proof.
        final next = end ~/ 1000 + 1;
        final anchor = (await db.query(
          'decoded_onehz',
          columns: ['ts_subsec'],
          where: 'rec_ts = ?',
          whereArgs: [next],
        )).single;
        await db.rawUpdate(
          'UPDATE decoded_onehz SET ts_subsec = NULL WHERE rec_ts = ?',
          [next],
        );
        await held();
        await db.update(
          'decoded_onehz',
          anchor,
          where: 'rec_ts = ?',
          whereArgs: [next],
        );
        expect(await exporter.exportAll(), 1);
        final rr = [for (final row in whole) row['rr_ms'] as int];
        await expectPair(start, rr);
      },
    );
  }

  test(
    'last minute checks the following page for missing or replayed beats',
    () async {
      await enable(HealthPermType.hrv);
      final db = await LocalDb.instance;
      final end = t + 3 * block;
      await legacyMinute(end - 60000, types: ['hrv']);
      clock = end + 12000;
      await record(end - block);
      await db.rawUpdate(
        'UPDATE decoded_onehz SET ax = NULL WHERE rec_ts < ?',
        [end ~/ 1000 - 74],
      );
      await db.delete('decoded_rr');
      Future<void> beat(int ms, int rr, int index) async {
        final sec = ms ~/ 1000;
        await db.insert('decoded_rr', {
          'device_family': 'gen5',
          'ts_ms': sec * 1000,
          'rec_ts': sec,
          'beat_index': index,
          'rr_ts_ms': sec * 1000,
          'rr_ms': rr,
          'beat_ts_ms': ms,
        });
      }

      var ms = end - 60000;
      var parent = -1, index = 0;
      for (var i = 0; i < 59; i++) {
        final rr = const [920, 960, 1040, 1080, 1040, 960][i % 6];
        ms += rr;
        index = ms ~/ 1000 == parent ? index + 1 : 0;
        parent = ms ~/ 1000;
        await beat(ms, rr, index);
      }
      await beat(end + 920, 920, 2);
      expect(await exporter.exportAll(), 0);
      await beat(end, 960, 0);
      await beat(end + 1, 960, 1);
      expect(await exporter.exportAll(), 0);
      expect(calls, isEmpty);
      await db.delete(
        'decoded_rr',
        where: 'beat_ts_ms = ?',
        whereArgs: [end + 1],
      );
      expect(await exporter.exportAll(), 1);
      expect(calls.single['startTime'], end - 60000);
      expect(calls.single['endTime'], end);
    },
  );

  test(
    'a missing or replayed packed beat cannot use the Gen5 clock allowance',
    () async {
      await legacyMinute(t + 49000, types: ['hrv']);
      await enable(HealthPermType.hrv);
      await gen5(t, packed: true);
      final db = await LocalDb.instance;
      final base = t ~/ 1000;
      // Leave exactly the proven +49 minute and its warm-up.
      await db.rawUpdate(
        'UPDATE decoded_onehz SET ax = NULL WHERE rec_ts NOT BETWEEN ? AND ?',
        [base + 35, base + 108],
      );
      final beat = (await db.query(
        'decoded_rr',
        where: 'rec_ts = ? AND beat_index = 0',
        whereArgs: [base + 79],
      )).single;
      await db.delete(
        'decoded_rr',
        where: 'rec_ts = ? AND beat_index = 0',
        whereArgs: [base + 79],
      );
      expect(await exporter.exportAll(), 0);
      await db.insert('decoded_rr', beat);
      await db.insert('decoded_rr', {
        ...beat,
        'beat_index': 2,
        'beat_ts_ms': (beat['beat_ts_ms'] as int) + 1,
      });
      expect(await exporter.exportAll(), 0);
      expect(calls, isEmpty);
      await db.delete(
        'decoded_rr',
        where: 'rec_ts = ? AND beat_index = 2',
        whereArgs: [base + 79],
      );
      expect(await exporter.exportAll(), 1);
      expect(calls.single['startTime'], t + 49000);
    },
  );

  test(
    'legacy minutes keep their offsets despite missing lead-in or distant untimed beats',
    () async {
      for (final b in [t + 121000, t + block + 120000, t + 2 * block + 120000]) {
        await legacyMinute(b, types: ['rmssd']);
      }
      await enable(HealthPermType.rmssd);
      await record(t);
      await record(t + block);
      await record(t + 2 * block);
      clock = t + 3 * block;
      final db = await LocalDb.instance;
      await db.rawUpdate(
        'UPDATE decoded_onehz SET ax = NULL WHERE rec_ts = ?',
        [t ~/ 1000 + 106],
      );
      final untimed = await db.rawUpdate(
        'UPDATE decoded_rr SET beat_ts_ms = NULL WHERE beat_ts_ms = ?',
        [t + block + 12000],
      );
      expect(untimed, 1);
      expect(await exporter.exportAll(), 1);
      expect(calls.map((s) => s['startTime']), [
        t + 121000,
        t + block + 120000,
        t + 2 * block + 120000,
      ]);
      await record(t);
      await record(t + block);
      expect(await exporter.exportAll(), 0);
      expect(calls, hasLength(3));
      expect(calls.first['startTime'], t + 121000);
    },
  );

  test(
    'untimed parent across a page cut blocks only overlapping evidence',
    () async {
      await enable(HealthPermType.hrv);
      await enable(HealthPermType.rmssd);
      final end = t + 3 * block, slot = end - block;
      await legacyMinute(slot + 120000);
      clock = end + 12000;
      await record(slot);
      final db = await LocalDb.instance;
      final parent = end ~/ 1000 + 4;
      await db.insert('decoded_rr', {
        'device_family': 'gen5',
        'ts_ms': end,
        'rec_ts': end ~/ 1000,
        'beat_index': 0,
        'rr_ts_ms': end,
        'rr_ms': 1000,
        'beat_ts_ms': end,
      });
      await db.rawUpdate('UPDATE decoded_onehz SET ax=NULL WHERE rec_ts < ?', [
        end ~/ 1000 - 74,
      ]);
      await db.insert('decoded_rr', {
        'device_family': 'gen5',
        'ts_ms': parent * 1000,
        'rec_ts': parent,
        'beat_index': 0,
        'rr_ts_ms': parent * 1000,
        'rr_ms': 760,
        'beat_ts_ms': null,
      });
      expect(await exporter.exportAll(), 0);
      expect(calls, isEmpty);
      for (final type in ['hrv', 'rmssd']) {
        expect(
          await LocalDb.getCursor('health_apple_hrv_window:$type:$slot'),
          'pending:1:prior:${slot + 120000}',
        );
      }
      await record(slot);
      expect(await exporter.exportAll(), 1);
      expect(calls.map((c) => c['startTime']), [slot + 120000, slot + 120000]);
      final key = 'health_apple_hrv_window:hrv:$slot';
      final pin = await LocalDb.getCursor(key);
      await db.rawUpdate(
        'UPDATE decoded_rr SET beat_ts_ms=NULL WHERE beat_ts_ms=?',
        [slot + 150000],
      );
      await LocalDb.close();
      expect(await writer().exportAll(), 0);
      expect(calls, hasLength(2));
      expect(await LocalDb.getCursor(key), pin);
    },
  );

  test(
    'backfill retries a noncentral minute and gives the new grant its own bin',
    () async {
      await legacyMinute(t + 121000, types: ['hrv']);
      await enable(HealthPermType.hrv);
      await record(t);
      final db = await LocalDb.instance;
      await db.rawUpdate(
        'UPDATE decoded_onehz SET ax = NULL WHERE rec_ts = ?',
        [t ~/ 1000 + 106],
      );
      respond = (_) => Completer<String>().future;
      expect(await exporter.exportAll(), 0);
      final first = calls.single;
      expect(first['startTime'], t + 121000);
      await LocalDb.close();
      exporter = writer();
      await record(t);
      await enable(HealthPermType.rmssd);
      respond = (_) async => 'written';
      expect(await exporter.exportAll(), 1);
      expect(calls.last, first);
      expect(calls[1]['type'], 'rmssd');
      expect(calls[1]['startTime'], t);
      expect(calls[1]['endTime'], t + block);
      await (await LocalDb.instance).rawUpdate(
        'UPDATE decoded_onehz SET ax = NULL WHERE rec_ts = ?',
        [t ~/ 1000 + 180],
      );
      expect(await exporter.exportAll(reset: true), 0);
      await record(t, spread: 30);
      expect(await exporter.exportAll(), 1);
      expect(calls, hasLength(5));
      expect(calls.every((s) => s['startTime'] == (s['type'] == 'hrv' ? first['startTime'] : t)), isTrue);
      expect(await exporter.exportAll(), 0);
    },
  );

  test(
    'legacy skipped page is reconsidered without moving a legacy receipt',
    () async {
      await legacyMinute(t + 120000, types: ['hrv']);
      await enable(HealthPermType.hrv);
      await record(t);
      expect(await exporter.exportAll(), 1);
      final key = 'health_apple_hrv_window:hrv:$t';
      final receipt = (await LocalDb.getCursor(
        key,
      ))!.split(':').take(3).join(':');
      await LocalDb.setCursor(key, receipt);
      await record(t + block);
      clock += block;
      final db = await LocalDb.instance;
      await db.rawUpdate(
        'UPDATE decoded_onehz SET ax = NULL WHERE rec_ts IN (?, ?)',
        [t ~/ 1000 + 106, t ~/ 1000 + 406],
      );
      final page = t ~/ 900000;
      final rev = (await db.rawQuery(
        'SELECT rev FROM input_rev WHERE bucket = ?',
        [page],
      )).single['rev'];
      final hi = clock ~/ 1000;
      final cursor = 'health_apple_hrv_page:hrv:$page';
      await LocalDb.setCursor(cursor, '[[$rev,null],$hi,$hi,[]]:$t');
      await LocalDb.close();
      exporter = writer();
      expect(await exporter.exportAll(), 1);
      expect(calls.map((s) => s['startTime']), [
        t + 120000,
        t + block,
      ]);
      expect(await LocalDb.getCursor(key), receipt);
      expect(await exporter.exportAll(), 0);
      expect(calls, hasLength(2));
    },
  );

  List<String> captureCounts() {
    final messages = <String>[];
    final original = debugPrint;
    addTearDown(() => debugPrint = original);
    debugPrint = (message, {wrapWidth}) {
      if (message != null && message.startsWith('[health] sampled HRV:')) {
        messages.add(message);
      }
    };
    return messages;
  }

  for (final defect in ['untimed', 'duplicate']) {
    for (final second in [20, 150]) {
      test(
        '$defect at +$second with only the middle minute supported',
        () async {
          await legacyMinute(t + 120000);
          final messages = captureCounts();
          await enable(HealthPermType.hrv);
          await enable(HealthPermType.rmssd);
          await record(t);
          final db = await LocalDb.instance;
          await db.rawUpdate(
            'UPDATE decoded_onehz SET ax=NULL WHERE rec_ts NOT BETWEEN ? AND ?',
            [t ~/ 1000 + 106, t ~/ 1000 + 179],
          );
          final row = (await db.query(
            'decoded_rr',
            where: 'beat_ts_ms=?',
            whereArgs: [t + 150000],
          )).single;
          final ms = t + second * 1000;
          final target = {
            ...row,
            'rec_ts': ms ~/ 1000,
            'ts_ms': ms,
            'rr_ts_ms': ms,
            'beat_ts_ms': ms,
          };
          if (second == 20) {
            await db.delete(
              'decoded_rr',
              where: 'beat_ts_ms < ?',
              whereArgs: [t + 100000],
            );
            await db.insert('decoded_rr', target);
          }
          if (defect == 'untimed') {
            expect(
              await db.rawUpdate(
                'UPDATE decoded_rr SET beat_ts_ms=NULL WHERE beat_ts_ms=?',
                [ms],
              ),
              1,
            );
          } else {
            await db.insert('decoded_rr', {...target, 'beat_index': 3});
          }
          if (second == 150) {
            expect(await exporter.exportAll(), 0);
            expect(messages.last, contains('attempted: 0'));
            expect(messages.last, contains('reservedHeld: 1'));
            expect(calls, isEmpty);
            for (final type in ['hrv', 'rmssd']) {
              expect(
                await LocalDb.getCursor('health_apple_hrv_window:$type:$t'),
                'pending:1:prior:${t + 120000}',
              );
            }
            return;
          }
          expect(await exporter.exportAll(), 1);
          expect(messages.last, contains('acknowledged: 2'));
          await expectPair(t + 120000, [
            for (var i = 0; i < 10; i++) ...[960, 960, 1000, 1040, 1040, 1000],
          ]);
          expect(await writer().exportAll(reset: true), 0);
          expect(calls, hasLength(2));
        },
      );
    }
  }

  test('a duplicate at +270 cannot veto +30..90, but one at +60 can', () async {
    await legacyMinute(t + 30000);
    final messages = captureCounts();
    await enable(HealthPermType.hrv);
    await enable(HealthPermType.rmssd);
    await record(t);
    final db = await LocalDb.instance;
    await db.rawUpdate(
      'UPDATE decoded_onehz SET ax=NULL WHERE rec_ts NOT BETWEEN ? AND ?',
      [t ~/ 1000 + 16, t ~/ 1000 + 89],
    );
    for (final sec in [270, 60]) {
      final row = (await db.query(
        'decoded_rr',
        where: 'beat_ts_ms=?',
        whereArgs: [t + sec * 1000],
      )).single;
      await db.insert('decoded_rr', {...row, 'beat_index': 3});
    }
    expect(await exporter.exportAll(), 0);
    expect(calls, isEmpty);
    expect(messages.last, contains('reservedHeld: 1'));
    expect(messages.last, contains('attempted: 0'));
    for (final type in ['hrv', 'rmssd']) {
      expect(
        await LocalDb.getCursor('health_apple_hrv_window:$type:$t'),
        'pending:1:prior:${t + 30000}',
      );
    }
    expect(
      await db.delete(
        'decoded_rr',
        where: 'beat_index=3 AND beat_ts_ms=?',
        whereArgs: [t + 60000],
      ),
      1,
    );
    expect(await exporter.exportAll(), 1);
    expect(calls.map((c) => c['type']), unorderedEquals(['hrv', 'rmssd']));
    for (final call in calls) {
      expect(call['startTime'], t + 30000);
      expect(call['endTime'], t + 90000);
      final n = call['type'] == 'hrv' ? 40 : 39;
      expect(call['value'], closeTo(math.sqrt(n * 1600 / 59), 1e-9));
    }
  });

  for (final abort in [false, true]) {
    test(
      'single native success, lost receipt, abort=$abort keeps the same pin',
      () async {
        await legacyMinute(t + 121000, types: ['hrv']);
        final messages = captureCounts();
        await enable(HealthPermType.hrv);
        await record(t);
        final db = await LocalDb.instance;
        final key = 'health_apple_hrv_window:hrv:$t';
        await db.rawUpdate('UPDATE decoded_onehz SET ax=NULL WHERE rec_ts=?', [
          t ~/ 1000 + 106,
        ]);
        final failure = abort ? "ABORT, 'private-receipt-failure'" : 'IGNORE';
        await db.execute('''
        CREATE TEMP TRIGGER lose_ack BEFORE UPDATE OF value ON sync_cursor
        WHEN NEW.name = '$key' AND NEW.value LIKE 'saved:%'
        BEGIN SELECT RAISE($failure); END
      ''');
        expect(await exporter.exportAll(), 0);
        final first = calls.single;
        expect(first['startTime'], t + 121000);
        final pending = (await LocalDb.getCursor(key))!;
        expect(pending, startsWith('pending:'));
        expect(pending, endsWith(':${first['startTime']}'));
        expect(messages.last, contains('attempted: 1'));
        expect(messages.last, contains('nativeWritten: 1'));
        expect(messages.last, contains('acknowledged: 0'));
        expect(messages.last, contains('pendingSdnn: 1'));
        expect(messages.last.contains('dataError: 1'), abort);
        expect(messages.last, isNot(contains('private-receipt-failure')));
        await LocalDb.close();
        await record(t);
        expect(await writer().exportAll(), 1);
        expect(calls, [first, first]);
        expect(
          await LocalDb.getCursor(key),
          pending.replaceFirst('pending:', 'saved:'),
        );
        expect(messages.last, contains('acknowledged: 1'));
        expect(await writer().exportAll(reset: true), 0);
        expect(calls, hasLength(2));
      },
    );
  }

  test(
    'native success is not a durable receipt; only the pending type retries',
    () async {
      final messages = captureCounts();
      await enable(HealthPermType.rmssd);
      await enable(HealthPermType.hrv);
      await record(t);
      final db = await LocalDb.instance;
      final key = 'health_apple_hrv_window:hrv:$t';
      await db.execute('''
      CREATE TEMP TRIGGER miss_receipt BEFORE UPDATE OF value ON sync_cursor
      WHEN NEW.name = '$key' AND NEW.value LIKE 'saved:%'
      BEGIN SELECT RAISE(IGNORE); END
    ''');
      expect(await exporter.exportAll(), 1);
      expect(calls, hasLength(2));
      final first = calls.singleWhere((c) => c['type'] == 'hrv');
      expect(await LocalDb.getCursor(key), startsWith('pending:'));
      expect(
        await LocalDb.getCursor('health_apple_hrv_window:rmssd:$t'),
        startsWith('saved:'),
      );
      expect(messages.last, contains('attempted: 2'));
      expect(messages.last, contains('nativeWritten: 2'));
      expect(messages.last, contains('acknowledged: 1'));
      for (final name in ['Sdnn', 'Rmssd']) {
        expect(messages.last, contains('attempted$name: 1'));
        expect(messages.last, contains('nativeWritten$name: 1'));
      }
      expect(messages.last, contains('pendingSdnn: 1'));
      expect(messages.last, isNot(contains('acknowledgedSdnn: 1')));
      expect(messages.last, contains('acknowledgedRmssd: 1'));
      await LocalDb.close();
      exporter = writer();
      expect(await exporter.exportAll(), 1);
      expect(calls, hasLength(3));
      expect(calls.last, first);
      expect(await LocalDb.getCursor(key), startsWith('saved:'));
      expect(messages.last, contains('attemptedSdnn: 1'));
      expect(messages.last, contains('acknowledgedSdnn: 1'));
      expect(messages.last, isNot(contains('attemptedRmssd: 1')));
      await record(t);
      expect(await exporter.exportAll(), 0);
      expect(calls, hasLength(3));
      expect(messages.last, contains('attempted: 0'));
      expect(messages.last, contains('unchangedSdnn: 1'));
      expect(messages.last, contains('unchangedRmssd: 1'));
      for (final message in messages) {
        expect(
          message,
          matches(
            r'^\[health\] sampled HRV: \{[a-zA-Z]+: [0-3](, [a-zA-Z]+: [0-3])*\}$',
          ),
        );
      }
    },
  );

  test(
    'aggregate diagnostics separate consent, grant, quality and store outcomes',
    () async {
      final messages = captureCounts();
      await exporter.exportAll();
      expect(messages.last, contains('noConsent: 2'));
      await enable(HealthPermType.hrv);
      grants['hrv'] = 'denied';
      await exporter.exportAll();
      expect(messages.last, contains('noGrant: 1'));
      grants['hrv'] = 'authorized';
      await record(t, timed: false);
      await exporter.exportAll();
      expect(messages.last, contains('qualityHeld: 1'));
      expect(messages.last, contains('noTimedBeats: 1'));
      expect(messages.last, contains('attempted: 0'));
      await record(t);
      respond = (_) async => 'failed';
      await exporter.exportAll();
      expect(messages.last, contains('refused: 1'));
      expect(messages.last, contains('attempted: 1'));
      expect(messages.last, contains('acknowledged: 0'));
      respond = (_) async => 'written';
      await exporter.exportAll();
      expect(messages.last, contains('nativeWritten: 1'));
      expect(messages.last, contains('attempted: 1'));
      expect(messages.last, contains('acknowledged: 1'));
      expect(messages, hasLength(5));
      for (final message in messages) {
        expect(
          message,
          matches(
            r'^\[health\] sampled HRV: \{[a-zA-Z]+: \d+(, [a-zA-Z]+: \d+)*\}$',
          ),
        );
        expect(message, isNot(contains('$t')));
        expect(message, isNot(contains('${calls.first['value']}')));
      }
    },
  );

  test(
    'unreadable consent before a write logs only the failure type',
    () async {
      await enable(HealthPermType.hrv);
      await record(t);
      final store = SharedPreferencesStorePlatform.instance;
      final original = debugPrint;
      addTearDown(() {
        SharedPreferencesStorePlatform.instance = store;
        debugPrint = original;
      });
      final logs = <String?>[];
      debugPrint = (message, {wrapWidth}) => logs.add(message);
      var reads = 0;
      onStatus = () {
        if (++reads == 2) {
          SharedPreferencesStorePlatform.instance = _UnreadableConsent();
        }
      };
      expect(await exporter.exportAll(), 0);
      expect(reads, 2);
      expect(calls, isEmpty);
      expect(await LocalDb.getCursor('health_apple_hrv_window:hrv:$t'), isNull);
      expect(
        await LocalDb.getCursor('health_apple_hrv_page:hrv:${t ~/ 900000}'),
        isNull,
      );
      expect(logs.join(), isNot(contains('private-')));
      expect(logs, contains('[health] exportAll: PlatformException'));
      SharedPreferencesStorePlatform.instance = store;
      expect(await exporter.exportAll(), 1);
      expect(await exporter.exportAll(), 0);
      expect(calls, hasLength(1));
    },
  );

  test('stale write grant stops the next slot, then catches up once', () async {
    await enable(HealthPermType.hrv);
    await record(t);
    await record(t + block);
    clock += block;
    respond = (_) async {
      grants['hrv'] = 'denied';
      return 'written';
    };
    expect(await exporter.exportAll(), 1);
    expect(calls, hasLength(1));
    expect(
      await LocalDb.getCursor('health_apple_hrv_page:hrv:${t ~/ 900000}'),
      isNull,
    );
    expect(await exporter.exportAll(), 0);
    grants['hrv'] = 'authorized';
    respond = (_) async => 'written';
    expect(await exporter.exportAll(), 1);
    expect(await exporter.exportAll(), 0);
    expect(calls.map((s) => s['startTime']), [t, t + block]);
  });

  test(
    'page-start warmup needs real adjacent worn frames and rechecks preceding revisions',
    () async {
      await legacyMinute(t, types: ['hrv']);
      await enable(HealthPermType.hrv);
      await record(t);
      final db = await LocalDb.instance;
      await db.rawUpdate(
        'UPDATE decoded_onehz SET ax = NULL WHERE rec_ts >= ?',
        [t ~/ 1000 + 60],
      );
      expect(await exporter.exportAll(), 0);
      await record(t - block);
      await db.insert('band_events', {
        'event_id': proto.EventId.chargingOn,
        'ts': t ~/ 1000 - 1,
        'hex': 'charging',
        'name': 'charging',
        'captured_at': clock,
      });
      await db.insert('band_events', {
        'event_id': proto.EventId.chargingOff,
        'ts': t ~/ 1000,
        'hex': 'ready',
        'name': 'ready',
        'captured_at': clock,
      });
      expect(await exporter.exportAll(), 0);
      await db.delete('band_events');
      await db.rawUpdate(
        'UPDATE decoded_onehz SET ax = NULL WHERE rec_ts = ?',
        [t ~/ 1000 - 14],
      );
      expect(await exporter.exportAll(), 0);
      await record(t - block);
      expect(await exporter.exportAll(), 1);
      expect(calls.single['startTime'], t);
      expect(await exporter.exportAll(), 0);
    },
  );

  test(
    'identical fast beats export once per type at rest, never during sustained motion',
    () async {
      await legacyMinute(t + 120000);
      await enable(HealthPermType.hrv);
      await enable(HealthPermType.rmssd);
      await record(t, meanRrMs: 400, spread: 20);
      final db = await LocalDb.instance;
      await db.rawUpdate('UPDATE decoded_onehz SET ax = (rec_ts % 2) * 0.3');
      expect(await exporter.exportAll(), 0);
      expect(calls, isEmpty);
      await db.rawUpdate('UPDATE decoded_onehz SET ax = 0.01');
      expect(await exporter.exportAll(), 1);
      expect(calls.map((s) => s['type']), unorderedEquals(['hrv', 'rmssd']));
      expect(calls.every((s) => s['startTime'] == t + 120000), isTrue);
      expect(await exporter.exportAll(), 0);
      expect(calls, hasLength(2));
    },
  );

  test(
    'pulse-policy rescan recovers a skipped block without moving a saved minute',
    () async {
      await legacyMinute(t + 121000, types: ['hrv']);
      await enable(HealthPermType.hrv);
      await record(t);
      final db = await LocalDb.instance;
      await db.rawUpdate(
        'UPDATE decoded_onehz SET ax = NULL WHERE rec_ts = ?',
        [t ~/ 1000 + 106],
      );
      expect(await exporter.exportAll(), 1);
      expect(calls.single['startTime'], t + 121000);
      final key = 'health_apple_hrv_window:hrv:$t';
      final saved = await LocalDb.getCursor(key);
      await record(t);
      await record(t + block, meanRrMs: 400, spread: 20);
      clock += block;
      final page = t ~/ 900000;
      final rev = (await db.rawQuery(
        'SELECT rev FROM input_rev WHERE bucket = ?',
        [page],
      )).single['rev'];
      final hi = clock ~/ 1000;
      await LocalDb.setCursor(
        'health_apple_hrv_page:hrv:$page',
        '["adaptive1",[null,$rev,null],$hi,$hi,[]]:$t',
      );
      await LocalDb.close();
      exporter = writer();
      expect(await exporter.exportAll(), 1);
      expect(await LocalDb.getCursor(key), saved);
      expect(calls.last['startTime'], t + block);
      expect(await exporter.exportAll(), 0);
      expect(calls, hasLength(2));
    },
  );

  test(
    'intermittent high pulse does not veto quiet packed beats or relax clock checks',
    () async {
      await legacyMinute(t + 49000, types: ['hrv']);
      await enable(HealthPermType.hrv);
      await gen5(t, packed: true);
      final db = await LocalDb.instance;
      await db.rawUpdate(
        'UPDATE decoded_onehz SET hr = 150 WHERE rec_ts % 2 = 0',
      );
      final base = t ~/ 1000;
      await db.rawUpdate(
        'UPDATE decoded_onehz SET ts_subsec = NULL WHERE rec_ts BETWEEN ? AND ?',
        [base, base + 299],
      );
      expect(await exporter.exportAll(), 0);
      expect(calls, isEmpty);
      await db.rawUpdate(
        'UPDATE decoded_onehz SET ts_subsec = 16384 + (rec_ts - ?) % 32',
        [base],
      );
      expect(await exporter.exportAll(), 1);
      expect(calls.single['startTime'], t + 49000);
    },
  );

  test(
    'existing grants and overnight consent never expand, even on reset',
    () async {
      await prefs.setBool('health_share_rmssd', true);
      grants.addAll({'rmssd': 'authorized', 'hrv': 'authorized'});
      await record(t);
      expect(await exporter.exportAll(reset: true), 0);
      expect(await exporter.catchUpRmssd(), 0);
      await enable(HealthPermType.hrv, t + 1);
      await enable(HealthPermType.rmssd, t + block + 1);
      await record(t + block);
      clock += block;
      expect(await exporter.exportAll(), 1);
      expect(calls.single['type'], 'hrv');
      expect(calls.single['startTime'], greaterThanOrEqualTo(t + block));
      await record(t + 2 * block);
      clock += block;
      await prefs.setInt(appleHrvPrefs[HealthPermType.hrv]!, 0);
      expect(await exporter.catchUpRmssd(), 1);
      expect(calls.last['type'], 'rmssd');
      expect(calls.last['startTime'], greaterThanOrEqualTo(t + 2 * block));
      expect(await exporter.exportAll(), 0);
      expect(calls, hasLength(2));
    },
  );

  test(
    'lost ACK, denial and refusal retain the exact version and isolate retry',
    () async {
      await enable(HealthPermType.rmssd);
      await enable(HealthPermType.hrv);
      await record(t);
      for (final key in [
        'health_export_through',
        'health_apple_scope',
        'health_export_retry_state',
      ]) {
        await LocalDb.setCursor(key, 'untouched');
      }
      respond = (s) async =>
          s['type'] == 'rmssd' ? Completer<String>().future : 'written';
      expect(await exporter.exportAll(), 1);
      final uncertain = calls.singleWhere((s) => s['type'] == 'rmssd');
      await LocalDb.close();
      exporter = writer();
      grants['rmssd'] = 'denied';
      expect(await exporter.catchUpRmssd(), 0);
      expect(calls, hasLength(2));
      grants['rmssd'] = 'authorized';
      respond = (_) async => 'failed';
      expect(await exporter.catchUpRmssd(), 0);
      expect(calls.last, uncertain);
      respond = (_) async => 'written';
      expect(await exporter.catchUpRmssd(), 1);
      expect(calls.last, uncertain);
      expect(await exporter.exportAll(), 0);
      expect(calls, hasLength(4));
      for (final key in [
        'health_export_through',
        'health_apple_scope',
        'health_export_retry_state',
      ]) {
        expect(await LocalDb.getCursor(key), 'untouched');
      }
    },
  );

  test(
    'late block retries independently without replaying its neighbors',
    () async {
      await enable(HealthPermType.hrv);
      await enable(HealthPermType.rmssd);
      await record(t);
      await record(t + 2 * block);
      clock = t + 3 * block;
      expect(await exporter.exportAll(), 1);
      expect(calls, hasLength(4));
      calls.clear();
      await record(t + block);
      respond = (s) async => s['type'] == 'hrv' ? 'failed' : 'written';
      expect(await exporter.exportAll(), 1);
      expect(calls, hasLength(2));
      for (final sample in calls) {
        expect(
          sample['startTime'],
          inInclusiveRange(t + block, t + 2 * block - 60000),
        );
      }
      expect(await exporter.catchUpRmssd(), 0);
      respond = (_) async => 'written';
      expect(await exporter.exportAll(), 1);
      expect(calls, hasLength(3));
      expect(calls.last, calls.firstWhere((s) => s['type'] == 'hrv'));
      expect(await exporter.exportAll(), 0);
    },
  );

  for (final (type, event) in [
    (HealthPermType.hrv, proto.EventId.wristOff),
    (HealthPermType.rmssd, proto.EventId.chargingOn),
  ]) {
    test('late ${type.key} mask stops slot two until corrected', () async {
      await enable(type);
      await record(t);
      await record(t + block);
      clock = t + 2 * block;
      final db = await LocalDb.instance;
      final page = t ~/ 900000;
      final cursor = 'health_apple_hrv_page:${type.key}:$page';
      final window = 'health_apple_hrv_window:${type.key}';
      Future<int> revision() async =>
          (await db.rawQuery('SELECT rev FROM input_rev WHERE bucket = ?', [
                page,
              ])).single['rev']
              as int;
      final before = await revision();
      respond = (_) async {
        if (calls.length == 1) {
          await db.insert('band_events', {
            'device_id': LocalDb.kPrimaryDeviceId,
            'event_id': event,
            'ts': (t + block) ~/ 1000,
            'hex': 'late',
            'name': 'late',
            'captured_at': clock,
          });
        }
        return 'written';
      };
      expect(await exporter.exportAll(), 1);
      expect(await revision(), before);
      expect(calls, hasLength(1));
      expect(calls.single['startTime'], t);
      expect(await LocalDb.getCursor('$window:$t'), startsWith('saved:'));
      expect(await LocalDb.getCursor('$window:${t + block}'), isNull);
      expect(await LocalDb.getCursor(cursor), isNull);
      expect(await exporter.exportAll(), 0);
      expect(calls, hasLength(1));

      await db.delete('band_events', where: 'hex = ?', whereArgs: ['late']);
      await LocalDb.close();
      exporter = writer();
      expect(await exporter.exportAll(), 1);
      expect(await exporter.exportAll(), 0);
      expect(calls, hasLength(2));
      expect(calls.last['startTime'], t + block);
      expect(await LocalDb.getCursor(cursor), isNotNull);
    });
  }

  test(
    'late charging carry-in during final save prevents page completion',
    () async {
      await enable(HealthPermType.hrv);
      await record(t);
      final db = await LocalDb.instance;
      respond = (_) async {
        await db.insert('band_events', {
          'event_id': proto.EventId.chargingOn,
          'ts': t ~/ 1000 - 301,
          'hex': 'carry',
          'name': 'carry',
          'captured_at': clock,
        });
        return 'written';
      };
      expect(await exporter.exportAll(), 1);
      final cursor = 'health_apple_hrv_page:hrv:${t ~/ 900000}';
      expect(await LocalDb.getCursor(cursor), isNull);
      expect(await exporter.exportAll(), 0);
      expect(calls, hasLength(1));
      expect(await LocalDb.getCursor(cursor), isNotNull);
    },
  );

  test(
    'withdrawal during a save stops subsequent windows, not the other type',
    () async {
      await enable(HealthPermType.hrv);
      await enable(HealthPermType.rmssd);
      await record(t);
      await record(t + block);
      clock = t + 2 * block;
      respond = (s) async {
        if (s['type'] == 'rmssd') await prefs.setInt('health_rmssd_from_ms', 0);
        return 'written';
      };
      expect(await exporter.exportAll(), 1);
      expect(calls.where((s) => s['type'] == 'rmssd'), hasLength(1));
      expect(calls.where((s) => s['type'] == 'hrv'), hasLength(2));
      expect(await exporter.catchUpRmssd(), 0);
      expect(await exporter.exportAll(), 0);
      expect(calls, hasLength(3));
    },
  );

  test(
    'only timed, worn primary intervals can authorize writes without motion',
    () async {
      await enable(HealthPermType.hrv);
      await record(t, id: 'secondary');
      expect(await exporter.exportAll(), 0);
      await record(t, source: 'import');
      expect(await exporter.exportAll(), 0);
      await record(t, timed: false);
      expect(await exporter.exportAll(), 0);
      final db = await LocalDb.instance;
      await record(t, motion: false);
      await db.rawUpdate(
        "UPDATE decoded_rr SET device_family='gen4' WHERE device_id=''",
      );
      expect(await exporter.exportAll(), 0);
      await record(t, motion: false);
      await db.insert('band_events', {
        'event_id': proto.EventId.wristOff,
        'ts': t ~/ 1000 - 1,
        'hex': 'off',
        'name': 'off',
        'captured_at': t,
      });
      expect(await exporter.exportAll(), 0);
      expect(calls, isEmpty);
      await db.insert('band_events', {
        'event_id': proto.EventId.wristOn,
        'ts': t ~/ 1000,
        'hex': 'on',
        'name': 'on',
        'captured_at': t,
      });
      expect(await exporter.exportAll(), 1);
      await db.delete('decoded_rr');
      expect(await exporter.exportAll(), 0);
      await record(t);
      expect(await exporter.exportAll(), 0);
      expect(calls, hasLength(1));
    },
  );
}
