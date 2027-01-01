// Restoring an older backup must not move this install's sync_cursor
// bookkeeping backwards. The prune edge (`decoded_pruned_before`) is only ever
// raised; a restore that lowered it made the derive engine treat a restored
// day whose rows stop at the backup moment as complete, and re-derive it over
// its finalized full-day result.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/data/backup_extras.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';

int _midnight(DateTime d) =>
    DateTime(d.year, d.month, d.day).millisecondsSinceEpoch ~/ 1000;

String _label(DateTime d) => '${d.year.toString().padLeft(4, '0')}-'
    '${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

Future<String> _backup(String name, Map<String, String> cursors) async {
  final dir = await databaseFactory.getDatabasesPath();
  final path = p.join(dir, name);
  await databaseFactory.deleteDatabase(path);
  final src = await databaseFactory.openDatabase(path);
  await src.execute('CREATE TABLE sync_cursor (name TEXT PRIMARY KEY, '
      'value TEXT, updated_at INTEGER NOT NULL)');
  for (final e in cursors.entries) {
    await src.insert(
        'sync_cursor', {'name': e.key, 'value': e.value, 'updated_at': 1});
  }
  await src.close();
  return path;
}

const _healthCursors = [
  'health_apple_scope',
  'health_apple_rest_days',
  'health_apple_pending_minutes',
  'health_apple_hrv_window:hrv:1785369600000',
  'health_apple_hrv_page:rmssd:1983744',
  'health_apple_minutes:2026-07-30',
  'health_apple_digest:active_energy:2026-07-30',
  'health_apple_sleep_window:2026-07-30',
  'health_sleep_slots:2026-07-30',
  'health_step_slots:2026-07-30',
  'health_active_energy_slots:2026-07-30',
  'health_basal_energy_slots:2026-07-30',
  'health_export_through',
  'health_export_retry_state',
  'health_sleep_export_epoch',
];

// carried on purpose: a same-phone restore must not re-run the steps purge.
const _purgeCursors = [
  'health_steps_prefix_purged',
  'health_steps_purged_through',
  'health_steps_purge_pending',
];

void main() {
  final today = DateTime.now();
  final local = _midnight(today.subtract(const Duration(days: 5)));
  final older = _midnight(today.subtract(const Duration(days: 15)));
  final newer = _midnight(today.subtract(const Duration(days: 2)));

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_restore_sync_cursor_test.db';
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    await databaseFactory.deleteDatabase(p.join(dir, LocalDb.dbName));
  });

  tearDownAll(() async {
    await LocalDb.close();
    final dir = await databaseFactory.getDatabasesPath();
    for (final f in ['openstrap_restore_sync_cursor_test.db', 'old.db', 'new.db']) {
      try {
        File(p.join(dir, f)).deleteSync();
      } catch (_) {}
    }
  });

  test('an older backup leaves the prune edge and derive bookkeeping alone',
      () async {
    await LocalDb.setCursor(LocalDb.kDecodedPrunedBeforeCursor, '$local');
    await LocalDb.setCursor('baseline_sig', 'local-sig');
    final path = await _backup('old.db', {
      LocalDb.kDecodedPrunedBeforeCursor: '$older',
      LocalDb.kOvernightEraseCursor: '1',
      LocalDb.kOvernightHideCursor: '1',
      'baseline_sig': 'backup-sig',
      for (final k in [..._healthCursors, ..._purgeCursors]) k: 'x',
      'some_band_bookmark': '42',
    });
    final localOnly = ['apple_sync_history', 'apple_sync_ack', 'input_window_rev'];
    final live = await LocalDb.instance;
    await live.execute('CREATE TABLE input_window_rev (day TEXT PRIMARY KEY, lo INTEGER, hi INTEGER)');
    final foreign = await openDatabase(path, singleInstance: false);
    try {
      for (final table in localOnly) {
        final schema = await live.rawQuery(
            "SELECT sql FROM sqlite_master WHERE type='table' AND name=?", [table]);
        await foreign.execute(schema.single['sql'] as String);
      }
      await foreign.insert('apple_sync_history', {
        'scope': 'steps:2026-07-30', 'slot': 0, 'metric': 'steps', 'confirmed': 0,
        'day_id': '2026-07-30', 'updated_ms': 1, 'status': 'pending', 'attempt': 'foreign',
      });
      await foreign.insert('apple_sync_ack', {'attempt': 'foreign', 'updated_ms': 2});
      await foreign.insert('input_window_rev', {'day': '2026-07-30', 'lo': 1, 'hi': 2});
    } finally {
      await foreign.close();
    }

    await LocalDb.importFromDbFile(path);

    for (final table in localOnly) {
      expect(await (await LocalDb.instance).query(table), isEmpty, reason: table);
    }
    final after =
        await LocalDb.getCursorInt(LocalDb.kDecodedPrunedBeforeCursor);
    expect(after, local);
    expect(await LocalDb.getCursor('baseline_sig'), 'local-sig');
    expect(await LocalDb.getCursor(LocalDb.kOvernightEraseCursor), isNull);
    expect(await LocalDb.getCursor(LocalDb.kOvernightHideCursor), isNull);
    // A key this install never had still comes across.
    expect(await LocalDb.getCursor('some_band_bookmark'), '42');
    // What one phone wrote into its health store stays behind, or the new
    // phone would skip every day up to the old cursor.
    for (final k in _healthCursors) {
      expect(await LocalDb.getCursor(k), isNull, reason: k);
    }
    for (final k in _purgeCursors) {
      expect(await LocalDb.getCursor(k), 'x', reason: k);
    }
    // The restored day ten days back still reads as truncated, so the
    // engine will not re-derive it from the backup's partial substrate.
    final day10 = _label(today.subtract(const Duration(days: 10)));
    expect(DerivationEngine.windowTruncatedByPrune(day10, after), isTrue);
  });

  for (final rowByRow in [false, true]) {
    test('repeated legacy restore keeps refreshed charts and pins score-free '
        '(row by row: $rowByRow)', () async {
      LocalDb.debugRowByRowMerge = rowByRow;
      addTearDown(() => LocalDb.debugRowByRowMerge = false);
      final date = todayLabel();
      final wake = localDayStartSec(date)! + 10 * 3600;
      const added = '2024-12-25';
      final path = await _backup('old.db', {});
      final src = await databaseFactory.openDatabase(path);
      await src.execute('CREATE TABLE metric_series '
          '(date TEXT, key TEXT, value REAL, PRIMARY KEY (date, key))');
      await src.execute('CREATE TABLE metric_series_version '
          '(date TEXT PRIMARY KEY, algo_version INTEGER, source TEXT)');
      await src.insert('metric_series_version', {
        'date': date, 'algo_version': 161, 'source': 'band',
      });
      for (final key in ['readiness', 'strain', 'stress', 'trimp']) {
        await src.insert('metric_series', {'date': date, 'key': key, 'value': 83});
      }
      await src.insert('metric_series', {'date': date, 'key': 'rmssd', 'value': 20});
      await src.insert('metric_series', {'date': added, 'key': 'rhr', 'value': 52});
      await src.insert('metric_series_version', {
        'date': added, 'algo_version': 161, 'source': 'band',
      });
      await src.close();

      await LocalDb.putDayResult(
        dayId: date, algoVersion: kAlgoVersion, source: 'band',
        windowJson: jsonEncode({'offset_ms': wake * 1000}),
        payloadJson: jsonEncode({
          'date': date, 'data_edge_sec': wake + 7200,
          'scalars': {'rmssd': 31.68, 'nap_min': 20},
          'series': {'hypnogram': [{'stage': 'rem', 'start': wake - 60, 'end': wake}]},
        }),
        series: const {'rmssd': 31.68},
      );
      await LocalDb.setFrozenHeadline(date, 83, wakeSec: wake);
      const old = '2025-10-19';
      await LocalDb.putDayResult(dayId: old, algoVersion: 161, finalized: true,
          windowJson: '{}', payloadJson: '{"scalars":{"rmssd":37}}',
          series: const {'rmssd': 37, 'readiness': 72});
      final current = await LocalDb.dayResult(date);
      final previous = await LocalDb.dayResult(old);
      final repo = LocalRepositoryImpl(getProfileMap: () => null);
      for (var i = 0; i < 2; i++) {
        await LocalDb.importFromDbFile(path);
        await LocalDb.close();
        expect(await LocalDb.dayResult(date), current);
        expect(await LocalDb.dayResult(old), previous);
        expect(await LocalDb.metricValueOn(old, 'readiness'), 72);
        expect(await LocalDb.metricValueOn(added, 'rhr'), 52);
        expect(await LocalDb.headlinePinFor(date), isNull);
        expect(await LocalDb.metricValueOn(date, 'rmssd'), 31.68);
        for (final metric in ['recovery', 'strain', 'stress', 'trimp', 'hrv']) {
          final points = (await repo.getChart(metric))['points'] as List;
          final values = points.where((p) =>
              dayLabelOf(DateTime.fromMillisecondsSinceEpoch((p['t'] as int) * 1000)) == date);
          expect(values.map((p) => p['v']), metric == 'hrv' ? [31.68] : isEmpty, reason: metric);
        }
      }
      final fresh = await databaseFactory.openDatabase(path);
      await fresh.update('metric_series_version', {'algo_version': kAlgoVersion},
          where: 'date = ?', whereArgs: [date]);
      await fresh.update('metric_series', {'value': 42},
          where: 'date = ? AND key = ?', whereArgs: [date, 'rmssd']);
      await fresh.close();
      await LocalDb.importFromDbFile(path);
      expect(await LocalDb.metricValueOn(date, 'rmssd'), 42);
      expect(await LocalDb.metricValueOn(date, 'strain'), isNull);
    });
  }

  test('a backup with a higher prune edge raises it', () async {
    await LocalDb.setCursor(LocalDb.kDecodedPrunedBeforeCursor, '$local');
    final path =
        await _backup('new.db', {LocalDb.kDecodedPrunedBeforeCursor: '$newer'});

    await LocalDb.importFromDbFile(path);

    expect(await LocalDb.getCursorInt(LocalDb.kDecodedPrunedBeforeCursor),
        newer);
  });

  test('a successful restore clears the local export cursor', () async {
    await LocalDb.setCursor('health_export_through', '$local');
    final path = await _backup('old.db', {});
    await LocalDb.importFromDbFile(path);
    expect(await LocalDb.getCursor('health_export_through'), isNull);
  });

  test('a failed restore that committed nothing keeps the export cursor',
      () async {
    await LocalDb.setCursor('health_export_through', '$local');
    final dir = await databaseFactory.getDatabasesPath();
    final bad = p.join(dir, 'garbage.db');
    await File(bad).writeAsString('not a database');
    await expectLater(LocalDb.importFromDbFile(bad), throwsA(anything));
    expect(await LocalDb.getCursor('health_export_through'), '$local');
  });

  test('a restore leaves the old phone weight export state behind', () async {
    final path = await _backup('w.db', {});
    final src = await databaseFactory.openDatabase(path);
    await src.execute('CREATE TABLE backup_prefs '
        '(key TEXT PRIMARY KEY, type TEXT NOT NULL, value TEXT NOT NULL)');
    for (final k in const [
      'health_weight_exported:dev',
      'health_weight_trimmed:dev',
      'health_weight_attempts:dev',
      'health_weight_maybe_landed:dev',
    ]) {
      await src.insert('backup_prefs', {'key': k, 'type': 'string', 'value': '{}'});
    }
    await src.insert('backup_prefs',
        {'key': 'band.hr_broadcast.dev', 'type': 'bool', 'value': 'true'});
    await src.close();
    await LocalDb.importFromDbFile(path);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys().where((k) => k.startsWith('health_weight_')), isEmpty);
    expect(prefs.getBool('band.hr_broadcast.dev'), isTrue);
    // without the flag the same four keys are written
    await restoreBackupPrefs(path, {}, freshInstall: true);
    await prefs.reload();
    expect(prefs.getKeys().where((k) => k.startsWith('health_weight_')).length, 4);
  });

  test('a same-phone salvage keeps the health cursors', () async {
    expect(await LocalDb.getCursor('health_export_through'), isNull);
    final path = await _backup('new.db', {for (final k in _healthCursors) k: 'x'});
    // the salvage path merges without dropHealthCursors
    await LocalDb.debugMergeRowByRow(path);
    for (final k in _healthCursors) {
      expect(await LocalDb.getCursor(k), 'x', reason: k);
    }
  });

  test('same-phone salvage preserves an existing local export cursor', () async {
    await LocalDb.setCursor('health_export_through', '$local');
    final path = await _backup('new.db', {'health_export_through': '$newer'});

    await LocalDb.debugMergeRowByRow(path);

    expect(await LocalDb.getCursor('health_export_through'), '$local');
  });
}
