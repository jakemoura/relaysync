import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/recent_slice.dart';
import 'package:openstrap_edge/health/apple_sync_history.dart';
import 'package:openstrap_edge/health/health_export.dart';
import 'package:openstrap_edge/health/health_permission_status.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'backup/backup_support.dart' show BackupEnv;
import 'support/ed2a_recalc_fixture.dart';

void main() {
  edInit();
  const day = '2026-07-30';
  const channel = MethodChannel('openstrap/health_auth');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final now = DateTime(2026, 7, 30, 18);
  final exporter = HealthExporter(isApple: true, now: () => now);
  final calls = <String>[];
  final grants = <String, String>{};
  late Future<bool> Function() save;

  setUp(() async {
    await edFresh('apple_history_${DateTime.now().microsecondsSinceEpoch}.db');
    SharedPreferences.setMockInitialValues({kHealthSyncPref: true});
    grants
      ..clear()
      ..['resting_hr'] = 'authorized';
    calls.clear();
    save = () async => true;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'writeStatus') {
        return [for (final e in grants.entries) {'type': e.key, 'status': e.value}];
      }
      expect(call.method, 'saveVitals');
      return save();
    });
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    await edDrop();
  });

  Future<void> measured(int bpm) => LocalDb.putDayResult(
    dayId: day, algoVersion: 41, finalized: false, windowJson: '{}',
    payloadJson: jsonEncode({'scalars': {'rhr': bpm}}),
  );

  test('1.x overlap is excluded before receipts, including retry and a cold writer', () async {
    final start = localDayStartSec(day)! + 3600;
    final ms = start * 1000;
    for (final second in [start, start + 60]) {
      await edRows(second, second + 1, hr: 62);
    }
    await LocalDb.putDayResult(
      dayId: day, algoVersion: 41, finalized: false, windowJson: '{}',
      payloadJson: jsonEncode({
        'scalars': {'rhr': 55},
        'steps': {
          'source': 'strap_counter', 'value': 100, 'band_measured': 100,
          'spans': [
            {'start_ts': start, 'end_ts': start + 60, 'steps': 60},
            {'start_ts': start + 60, 'end_ts': start + 120, 'steps': 40},
          ],
        },
      }),
    );
    grants.addAll({'steps': 'authorized', 'heart_rate': 'authorized'});
    final writes = <Map>[];
    var probes = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'writeStatus') {
        return [for (final key in grants.keys) {'type': key, 'status': 'authorized'}];
      }
      if (call.method == 'legacyIntervals') {
        expect(call.arguments['types'], unorderedEquals(grants.keys));
        probes++;
        if (probes == 1) throw PlatformException(code: 'locked');
        if (probes == 2) return {'steps': []};
        return {
          'steps': [[ms + 30000, ms + 60000]],
          'heart_rate': [[ms, ms]],
          'resting_hr': <List<int>>[],
        };
      }
      expect(call.method, 'saveVitals');
      writes.addAll((call.arguments['samples'] as List).cast<Map>());
      return true;
    });
    HealthExporter writer() => HealthExporter(isApple: true, checkLegacyWrites: true, now: () => now);
    SharedPreferences.setMockInitialValues({'wbs.directHistoryConfirmed': true});
    await writer().exportAll();
    expect(probes, 0);
    expect(writes, isEmpty);
    await (await SharedPreferences.getInstance()).setBool(kHealthSyncPref, true);
    await writer().exportAll();
    await writer().exportAll(forceRetry: true);
    expect(probes, 2);
    expect(writes, isEmpty);
    expect((await AppleSyncHistory.load(day)).entries, isEmpty);
    await writer().exportAll(forceRetry: true);
    expect(writes.map((e) => e['type']), unorderedEquals(grants.keys));
    expect(writes.singleWhere((e) => e['type'] == 'steps')['value'], 40);
    expect(writes.singleWhere((e) => e['type'] == 'heart_rate')['time'], ms + 60000);
    await LocalDb.close();
    await writer().exportAll(forceRetry: true);
    expect(writes, hasLength(3));
    expect((await AppleSyncHistory.load(day)).entries, hasLength(3));
    expect(probes, 4);
  });

  test('last confirmation follows send time across measurement days', () async {
    final db = await LocalDb.instance;
    Future<void> receipt(String date, AppleSyncStatus status, int hour) async {
      await db.insert('apple_sync_history', {
        'scope': 'steps:$date:$hour',
        'slot': 0,
        'confirmed': status == AppleSyncStatus.sent ? 1 : 0,
        'metric': 'steps',
        'day_id': date,
        'updated_ms': DateTime(2026, 7, 30, hour).millisecondsSinceEpoch,
        'status': status.name,
      });
    }

    await receipt(day, AppleSyncStatus.pending, 21);
    await receipt(day, AppleSyncStatus.denied, 20);
    await receipt(day, AppleSyncStatus.failed, 19);
    expect(await AppleSyncHistory.lastConfirmedAt(), isNull);
    await receipt('2026-07-29', AppleSyncStatus.sent, 18);
    await receipt(day, AppleSyncStatus.sent, 17);
    await LocalDb.close();
    expect(await AppleSyncHistory.lastConfirmedAt(), now);
    final earlier = await AppleSyncHistory.load('2026-07-29');
    final entry = earlier.entries.single;
    expect(entry.updatedAt, now);
    expect(entry.start, isNull);
    expect(entry.end, isNull);
    expect(entry.value, isNull);
    expect(earlier.summaries.single.total, isNull);
    final revision = AppleSyncHistory.revision.value;
    await LocalDb.deleteDays({'2026-07-29'});
    expect(AppleSyncHistory.revision.value, greaterThan(revision));
    expect(await AppleSyncHistory.lastConfirmedAt(), DateTime(2026, 7, 30, 17));
    await LocalDb.wipeAll();
    expect(await AppleSyncHistory.lastConfirmedAt(), isNull);
    expect(calls, isEmpty);
  });

  test('last confirmation distinguishes unreadable history from no sends', () async {
    final db = await LocalDb.instance;
    await db.execute('ALTER TABLE apple_sync_history RENAME TO unavailable');
    await expectLater(AppleSyncHistory.lastConfirmedAt(), throwsA(isA<DatabaseException>()));
  });

  test('reopen preserves pending confirmations from the original journal schema', () async {
    final db = await LocalDb.instance;
    await db.execute('DROP TABLE apple_sync_ack');
    await db.execute('CREATE TABLE apple_sync_ack (attempt TEXT PRIMARY KEY, updated_ms INTEGER NOT NULL)');
    await db.insert('apple_sync_history', {
      'scope': 'resting_hr:$day', 'slot': 0, 'confirmed': 0,
      'metric': 'resting_hr', 'day_id': day, 'value': 55,
      'updated_ms': 1, 'status': 'pending', 'attempt': 'prior',
    });
    await db.insert('apple_sync_ack', {'attempt': 'prior', 'updated_ms': now.millisecondsSinceEpoch});
    await LocalDb.close();
    expect(await AppleSyncHistory.lastConfirmedAt(), now);
    expect((await AppleSyncHistory.load(day)).entries.single.value, 55);
    expect(calls, isEmpty);
  });

  test('only an acknowledged vital enters the confirmed history; reads do not export', () async {
    await measured(55);
    await LocalDb.setCursor('health_export_through', day);
    expect((await AppleSyncHistory.load(day)).entries, isEmpty);
    expect(calls, isEmpty);
    expect(await exporter.exportAll(), 1);
    final count = calls.length;
    await LocalDb.close();
    final history = await AppleSyncHistory.load(day);
    expect(history.entries.single.type, HealthPermType.restingHr);
    expect(history.entries.single.value, 55);
    expect(history.entries.single.start, DateTime(2026, 7, 30, 12));
    expect(history.entries.single.unit, 'bpm');
    expect(history.entries.single.status, AppleSyncStatus.sent);
    expect(await AppleSyncHistory.lastConfirmedAt(), history.entries.single.updatedAt);
    expect(history.summaries.single.sentCount, 1);
    expect(history.summaries.single.total, isNull);
    expect(calls.length, count);
    await exporter.exportAll(forceRetry: true);
    expect(calls.where((c) => c == 'saveVitals'), hasLength(1));
    expect((await AppleSyncHistory.load(day)).entries, hasLength(1));
  });

  test('pending and refused corrections preserve the last confirmation until retry', () async {
    await measured(55);
    expect(await exporter.exportAll(), 1);
    final original = await AppleSyncHistory.lastConfirmedAt();
    expect(original, isNotNull);
    await measured(61);
    final entered = Completer<void>();
    final reply = Completer<bool>();
    save = () {
      entered.complete();
      return reply.future;
    };
    final revision = AppleSyncHistory.revision.value;
    final writing = exporter.exportAll();
    await entered.future.timeout(const Duration(seconds: 5));
    try {
      final pending = await AppleSyncHistory.load(day);
      expect(pending.summaries.single.pendingCount, 1);
      expect(pending.summaries.single.sentCount, 1);
      expect(await AppleSyncHistory.lastConfirmedAt(), original);
      expect(pending.entries.singleWhere((e) => e.status == AppleSyncStatus.sent).value, 55);
    } finally {
      reply.complete(false);
    }
    expect(await writing, 0);
    await LocalDb.close();
    final refused = await AppleSyncHistory.load(day);
    expect(refused.summaries.single.failedCount, 1);
    expect(await AppleSyncHistory.lastConfirmedAt(), original);
    expect(refused.entries.singleWhere((e) => e.status == AppleSyncStatus.failed).value, 61);
    save = () async => true;
    expect(await exporter.exportAll(), 1);
    final corrected = await AppleSyncHistory.load(day);
    expect(corrected.entries.single.value, 61);
    expect(corrected.entries.single.status, AppleSyncStatus.sent);
    expect(AppleSyncHistory.revision.value, greaterThan(revision));
  });

  test('a late acknowledgment cannot restore a deleted day', () async {
    await measured(55);
    save = () async {
      await LocalDb.deleteDays({day});
      return true;
    };
    await exporter.exportAll();
    expect(calls.where((c) => c == 'saveVitals'), hasLength(1));
    await LocalDb.close();
    expect(await AppleSyncHistory.lastConfirmedAt(), isNull);
    expect((await AppleSyncHistory.load(day)).entries, isEmpty);
    expect(await LocalDb.getCursor('health_apple_digest:resting_hr:$day'), isNull);
  });

  test('a confirmed correction survives interrupted history finalization without resend', () async {
    await measured(55);
    expect(await exporter.exportAll(), 1);
    await measured(61);
    final db = await LocalDb.instance;
    await db.execute('''
      CREATE TRIGGER interrupt_completion BEFORE UPDATE ON apple_sync_history
      WHEN NEW.confirmed = 1
      BEGIN SELECT RAISE(ABORT, 'interrupted'); END
    ''');
    expect(await exporter.exportAll(), 1);
    await db.execute('DROP TRIGGER interrupt_completion');
    await LocalDb.close();
    final reopened = await AppleSyncHistory.load(day);
    expect(reopened.entries.single.value, 61);
    expect(reopened.entries.single.status, AppleSyncStatus.sent);
    await exporter.exportAll(forceRetry: true);
    expect(calls.where((c) => c == 'saveVitals'), hasLength(2));
  });

  test('journal rejection cannot roll back a successful send or log its arguments', () async {
    final db = await LocalDb.instance;
    final messages = <String>[];
    final original = debugPrint;
    debugPrint = (message, {wrapWidth}) => messages.add(message ?? '');
    addTearDown(() => debugPrint = original);
    await measured(55);
    save = () async {
      await db.execute('''
        CREATE TRIGGER reject_ack BEFORE INSERT ON apple_sync_ack
        BEGIN SELECT RAISE(ABORT, 'private-journal-marker'); END
      ''');
      return true;
    };
    final result = await exporter.exportAll();
    await db.execute('DROP TRIGGER reject_ack');
    await LocalDb.close();
    save = () async => true;
    await exporter.exportAll(forceRetry: true);
    expect(messages.any((m) => m.contains('private-journal-marker')), isFalse);
    expect(calls.where((c) => c == 'saveVitals'), hasLength(1));
    expect(result, 1);
    expect((await AppleSyncHistory.load(day)).entries.single.value, 55);
  });

  test('scoped projection holds delivery when the affected scope is unknown', () async {
    await measured(55);
    final db = await LocalDb.instance;
    await db.insert('apple_sync_ack', {'attempt': 'unattributed', 'updated_ms': 1});
    expect(await exporter.exportAll(), 0);
    expect(calls, ['writeStatus']);
    expect(await LocalDb.getCursor('health_apple_digest:resting_hr:$day'), isNull);
    expect(await LocalDb.getCursor('health_export_through'), isNull);
    await expectLater(AppleSyncHistory.load(day), throwsStateError);
    expect(await db.query('apple_sync_ack'), hasLength(1));
  });

  test('scoped projection protects only the affected part of a shared vital batch', () async {
    final db = await LocalDb.instance;
    grants['resp_rate'] = 'authorized';
    final batches = <List<String>>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'writeStatus') {
        return [for (final e in grants.entries) {'type': e.key, 'status': e.value}];
      }
      expect(call.method, 'saveVitals');
      final samples = (call.arguments as Map)['samples'] as List;
      batches.add([for (final sample in samples) sample['type'] as String]);
      return true;
    });
    await db.execute('''
      CREATE TRIGGER hold_rhr BEFORE UPDATE ON apple_sync_history
      WHEN NEW.metric = 'resting_hr' AND NEW.confirmed = 1
      BEGIN SELECT RAISE(ABORT, 'projection unavailable'); END
    ''');
    Future<void> readings(int bpm, int respiration) => LocalDb.putDayResult(
      dayId: day, algoVersion: 41, finalized: false, windowJson: '{}',
      payloadJson: jsonEncode({'scalars': {'rhr': bpm, 'resp_rate': respiration}}),
    );
    await readings(55, 14);
    await exporter.exportAll();
    await readings(61, 15);
    await exporter.exportAll();
    expect(batches, [
      ['resting_hr', 'resp_rate'],
      ['resp_rate'],
    ]);
    expect(await db.query('apple_sync_ack'), hasLength(1));
    await db.execute('DROP TRIGGER hold_rhr');
    await LocalDb.close();
    await exporter.exportAll();
    await exporter.exportAll();
    expect(batches, hasLength(3));
    expect(batches.last, ['resting_hr']);
    final history = await AppleSyncHistory.load(day);
    expect(history.entries.map((e) => e.value), unorderedEquals([61, 15]));
  });

  test('a second correction cannot outrun an interrupted confirmation', () async {
    await measured(55);
    expect(await exporter.exportAll(), 1);
    final db = await LocalDb.instance;
    await db.execute('''
      CREATE TRIGGER hold_projection BEFORE UPDATE ON apple_sync_history
      WHEN NEW.confirmed = 1
      BEGIN SELECT RAISE(ABORT, 'projection unavailable'); END
    ''');
    await measured(61);
    expect(await exporter.exportAll(), 1);
    await measured(67);
    await exporter.exportAll(forceRetry: true);
    await db.execute('DROP TRIGGER hold_projection');
    await LocalDb.close();
    await exporter.exportAll(forceRetry: true);
    await exporter.exportAll(forceRetry: true);
    final after = await AppleSyncHistory.load(day);
    expect(after.entries.single.value, 67);
    expect(after.entries.single.status, AppleSyncStatus.sent);
    expect(calls.where((c) => c == 'saveVitals'), hasLength(3));
  });

  for (final forced in [false, true]) {
    test('blocked correction undone after reopen does not resend forced=$forced', () async {
      await measured(55);
      expect(await exporter.exportAll(), 1);
      final db = await LocalDb.instance;
      await db.execute('''
        CREATE TRIGGER hold_projection BEFORE UPDATE ON apple_sync_history
        WHEN NEW.confirmed = 1
        BEGIN SELECT RAISE(ABORT, 'interrupted'); END
      ''');
      await measured(61);
      expect(await exporter.exportAll(forceRetry: forced), 1);
      await measured(67);
      await exporter.exportAll(forceRetry: forced);
      expect(calls.where((c) => c == 'saveVitals'), hasLength(2));
      await db.execute('DROP TRIGGER hold_projection');
      await LocalDb.close();
      await measured(61);
      await exporter.exportAll(forceRetry: forced);
      expect(calls.where((c) => c == 'saveVitals'), hasLength(2));
      expect((await AppleSyncHistory.load(day)).entries.single.value, 61);
    });

    test('unrelated day deletion preserves the in-flight confirmation forced=$forced', () async {
      const other = '2026-07-29';
      await LocalDb.putDayResult(dayId: other, algoVersion: 41, finalized: false,
          windowJson: '{}', payloadJson: '{}');
      await measured(55);
      save = () async {
        await LocalDb.deleteDays({other});
        return true;
      };
      await exporter.exportAll(forceRetry: forced);
      await LocalDb.close();
      save = () async => true;
      await exporter.exportAll(forceRetry: forced);
      expect(calls.where((c) => c == 'saveVitals'), hasLength(1));
      expect((await AppleSyncHistory.load(day)).entries.single.value, 55);
      expect((await AppleSyncHistory.load(other)).entries, isEmpty);
    });

    test('dual journal and projection failure recovers the correction forced=$forced', () async {
      await measured(55);
      expect(await exporter.exportAll(), 1);
      final db = await LocalDb.instance;
      await db.execute('''
        CREATE TRIGGER reject_ack BEFORE INSERT ON apple_sync_ack
        BEGIN SELECT RAISE(ABORT, 'journal unavailable'); END
      ''');
      await db.execute('''
        CREATE TRIGGER hold_projection BEFORE UPDATE ON apple_sync_history
        WHEN NEW.confirmed = 1
        BEGIN SELECT RAISE(ABORT, 'projection unavailable'); END
      ''');
      await measured(61);
      expect(await exporter.exportAll(forceRetry: forced), 1);
      await db.execute('DROP TRIGGER hold_projection');
      await db.execute('DROP TRIGGER reject_ack');
      await LocalDb.close();
      await exporter.exportAll(forceRetry: forced);
      final after = await AppleSyncHistory.load(day);
      expect(after.entries.single.value, 61);
      expect(after.entries.single.status, AppleSyncStatus.sent);
      expect(calls.where((c) => c == 'saveVitals'), hasLength(2));
    });
  }

  for (final wipe in [false, true]) {
    test('late permission response cannot restore history after wipe=$wipe', () async {
      await measured(55);
      final started = Completer<void>();
      final release = Completer<void>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'writeStatus');
        started.complete();
        await release.future;
        return [{'type': 'resting_hr', 'status': 'denied'}];
      });
      final exporting = exporter.exportAll();
      await started.future.timeout(const Duration(seconds: 5));
      try {
        if (wipe) {
          await LocalDb.wipeAll();
        } else {
          await LocalDb.deleteDays({day});
        }
      } finally {
        release.complete();
      }
      expect(await exporting, 0);
      await LocalDb.close();
      expect((await AppleSyncHistory.load(day)).summaries, isEmpty);
    });
  }

  test('confirmed send time is the reply clock, not measurement or later storage time', () async {
    var clock = now;
    final replyAt = now.add(const Duration(hours: 7));
    final writer = HealthExporter(isApple: true, now: () => clock);
    await measured(55);
    save = () async {
      clock = replyAt;
      return true;
    };
    await writer.exportAll();
    expect(await AppleSyncHistory.lastConfirmedAt(), replyAt);
    expect((await AppleSyncHistory.load(day)).entries.single.updatedAt, replyAt);
  });

  test('RMSSD-only catch-up never records denials for unrelated grants', () async {
    grants['resting_hr'] = 'denied';
    await exporter.catchUpRmssd();
    expect((await AppleSyncHistory.load(day)).summaries, isEmpty);
  });

  test('a prior-day backfill clears only the resolved denial today', () async {
    await measured(55);
    final tomorrow = DateTime(2026, 7, 31, 8);
    final writer = HealthExporter(isApple: true, now: () => tomorrow);
    grants['resting_hr'] = 'denied';
    grants['steps'] = 'denied';
    await writer.exportAll();
    expect((await AppleSyncHistory.load(dayLabelOf(tomorrow))).summaries, hasLength(2));
    grants['resting_hr'] = 'authorized';
    expect(await writer.exportAll(), 1);
    final current = await AppleSyncHistory.load(dayLabelOf(tomorrow));
    expect(current.summaries.single.type, HealthPermType.steps);
    expect(current.summaries.single.deniedCount, 1);
    expect((await AppleSyncHistory.load(day)).entries.single.value, 55);
  });

  test('unavailable history does not repeat a confirmed write', () async {
    await measured(55);
    final db = await LocalDb.instance;
    await db.execute('''
      CREATE TRIGGER fail_history BEFORE INSERT ON apple_sync_history
      BEGIN SELECT RAISE(ABORT, 'history unavailable'); END
    ''');
    expect(await exporter.exportAll(), 1);
    await db.execute('DROP TRIGGER fail_history');
    await LocalDb.close();
    await exporter.exportAll(forceRetry: true);
    expect(calls.where((c) => c == 'saveVitals'), hasLength(1));
    expect(await AppleSyncHistory.lastConfirmedAt(), isNull);
  });

  test('denied access does not create a sample or confirm a partial export', () async {
    await measured(55);
    grants['resting_hr'] = 'denied';
    expect(await exporter.exportAll(), 0);
    final denied = await AppleSyncHistory.load(day);
    expect(denied.entries, isEmpty);
    expect(denied.summaries.single.deniedCount, 1);
    expect(denied.summaries.single.total, isNull);
    expect(await AppleSyncHistory.lastConfirmedAt(), isNull);
    expect(calls, ['writeStatus']);
    grants['resting_hr'] = 'authorized';
    expect(await exporter.exportAll(), 1);
    final retry = await AppleSyncHistory.load(day);
    expect(retry.summaries.single.deniedCount, 0);
    expect(retry.entries.single.value, 55);
  });

  test('fall-back minutes keep unique instants and a correction leaves other minutes intact', () async {
    const fall = '2026-11-01';
    final start = localDayStartSec(fall)!;
    final end = localDayEndSec(fall)!;
    final times = [start + 5400, start + 9000, end - 60];
    grants..clear()..['heart_rate'] = 'authorized';
    for (final (i, sec) in times.indexed) {
      await edRows(sec, sec + 1, hr: 60 + i);
    }
    final writer = HealthExporter(isApple: true, now: () => DateTime(2026, 11, 2, 1));
    await writer.exportAll();
    await edRows(times.first, times.first + 1, hr: 71);
    await writer.exportAll(forceRetry: true);
    await LocalDb.close();
    final updated = await AppleSyncHistory.load(fall);
    expect(updated.entries.map((e) => e.value), [62, 61, 71]);
    expect(updated.entries.map((e) => e.start?.millisecondsSinceEpoch),
        times.reversed.map((s) => s * 1000));
    expect(updated.entries.every((e) => e.end!.difference(e.start!).inSeconds == 60), isTrue);
    expect((await AppleSyncHistory.load('2026-11-02')).entries, isEmpty);
    await expectLater(AppleSyncHistory.load('2026-02-30'), throwsArgumentError);
  });

  test('combined schema repairs Build 15 without backfilling or creating retired counters', () async {
    final second = localDayStartSec(day)! + 3600;
    await edRows(second, second + 1);
    final db = await LocalDb.instance;
    for (final table in ['apple_sync_ack', 'apple_sync_history']) {
      await db.execute('DROP TABLE $table');
    }
    await db.execute('ALTER TABLE decoded_onehz DROP COLUMN hrv_v18');
    await db.execute('ALTER TABLE decoded_onehz DROP COLUMN hrv_motion_conflict');
    await LocalDb.close();
    final reopened = await LocalDb.instance;
    final legacy = (await reopened.query('decoded_onehz',
        columns: ['hr', 'hrv_v18', 'hrv_motion_conflict'])).single;
    expect(legacy, {'hr': 170, 'hrv_v18': null, 'hrv_motion_conflict': null});
    expect(await AppleSyncHistory.lastConfirmedAt(), isNull);
    expect(await reopened.rawQuery("SELECT 1 FROM sqlite_master WHERE name = 'input_window_rev'"), isEmpty);
    Future<int> pageRevision() async => (await reopened.query('input_rev',
        where: 'bucket = ?', whereArgs: [second ~/ 900])).single['rev'] as int;
    final before = await pageRevision();
    await edRows(second + 6, second + 7);
    expect(await pageRevision(), greaterThan(before));
    final inserted = await pageRevision();
    await reopened.update('decoded_onehz', {'hrv_motion_conflict': 1},
        where: 'rec_ts = ?', whereArgs: [second]);
    expect(await pageRevision(), greaterThan(inserted));
    final updated = await pageRevision();
    await reopened.delete('decoded_onehz', where: 'rec_ts = ?', whereArgs: [second]);
    expect(await pageRevision(), greaterThan(updated));
  });

  test('history stays out of portable copies and is deleted with its local day', () async {
    final env = await BackupEnv.create(LocalDb.dbName);
    addTearDown(env.dispose);
    SharedPreferences.setMockInitialValues({kHealthSyncPref: true});
    await measured(55);
    expect(await exporter.exportAll(), 1);
    final live = await LocalDb.instance;
    await live.insert('apple_sync_history', {
      'scope': 'resting_hr:$day', 'slot': 0, 'confirmed': 0,
      'metric': 'resting_hr', 'day_id': day, 'value': 55,
      'updated_ms': 1, 'status': 'pending', 'attempt': 'interrupted',
    });
    await live.insert('apple_sync_ack', {'attempt': 'interrupted', 'updated_ms': 2});
    await live.execute('CREATE TABLE input_window_rev (day TEXT PRIMARY KEY, lo INTEGER, hi INTEGER)');
    await live.insert('input_window_rev', {'day': day, 'lo': 10, 'hi': 20});
    await LocalDb.setCursor(LocalDb.kOvernightEraseCursor, '1');
    Future<String> attached() async {
      LocalDb.debugForceAttachExport = true;
      try {
        return await LocalDb.exportCopy();
      } finally {
        LocalDb.debugForceAttachExport = false;
      }
    }
    for (final path in [
      await LocalDb.exportCopy(),
      await attached(),
      await LocalDb.exportCopy(includePrefs: false, includeSubstrateArchive: false),
      await LocalDb.exportDaysDb({day}),
      await exportRecentSlice(),
    ]) {
      final db = await openDatabase(path, readOnly: true, singleInstance: false);
      try {
        expect(await db.query('apple_sync_history'), isEmpty);
        expect(await db.query('apple_sync_ack'), isEmpty);
        // Copies built from a fresh schema omit the legacy table entirely.
        if ((await db.rawQuery("SELECT 1 FROM sqlite_master WHERE type='table' "
            "AND name='input_window_rev'")).isNotEmpty) {
          expect(await db.query('input_window_rev'), isEmpty);
        }
      } finally {
        await db.close();
      }
      LocalDb.debugFailExportStrip = true;
      try {
        await expectLater(LocalDb.exportCopy(includePrefs: false, into: env.docs), throwsStateError);
        expect(await env.docs.list().isEmpty, isTrue);
      } finally {
        LocalDb.debugFailExportStrip = false;
      }
      expect(await live.query('input_window_rev'), hasLength(1));
      expect(await LocalDb.getCursor(LocalDb.kOvernightEraseCursor), '1');
    }
    expect(await live.query('apple_sync_ack'), hasLength(1));
    expect((await AppleSyncHistory.load(day)).entries.single.value, 55);
    await LocalDb.deleteDays({day});
    expect((await AppleSyncHistory.load(day)).entries, isEmpty);
  });
}
