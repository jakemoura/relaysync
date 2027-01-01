import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart'
    show kAlgoVersion;
import 'package:openstrap_edge/compute/inputs/canonical.dart' show seriesMethodFor;
import 'package:openstrap_edge/compute/onehz_pipeline.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/models/overnight_vitals.dart';
import 'package:openstrap_edge/state/relay_dashboard_day.dart';
import 'package:openstrap_edge/state/units_controller.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  final today = todayLabel();
  final prior = dayLabelBefore(today, 1)!;
  final wake = localDayStartSec(prior)! + 6 * 3600;
  final window = {
    'onset_ms': (wake - 7 * 3600) * 1000,
    'offset_ms': wake * 1000,
  };
  final sleep = {
    'window': {'value': window},
    'accounting': {
      'value': {'tst_sec': 7 * 3600},
    },
  };
  final repo = LocalRepositoryImpl(getProfileMap: () => const {});

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    LocalDb.dbName =
        'overnight_vitals_${DateTime.now().microsecondsSinceEpoch}.db';
    final path = p.join(
      await databaseFactory.getDatabasesPath(),
      LocalDb.dbName,
    );
    addTearDown(() async {
      await LocalDb.close();
      await databaseFactory.deleteDatabase(path);
    });
  });

  Future<void> save(
    String day,
    Map<String, dynamic> bundle, {
    double? oxygen,
  }) async {
    final skin = bundle['device_family'] == 'gen5'
        ? (bundle['scalars']?['skin_temp_adc'] as num?)?.toDouble()
        : null;
    await LocalDb.putDayResult(
      dayId: day,
      algoVersion: kAlgoVersion,
      payloadJson: jsonEncode({'date': day, ...bundle}),
      windowJson: jsonEncode(bundle['sleep']?['window']?['value'] ?? {}),
      series: {'spo2': ?oxygen, 'skin_temp_adc': ?skin},
      source: skin == null ? null : 'band',
      deviceFamily: skin == null ? null : 'gen5',
      coverageDevices: skin == null ? null : '',
      seriesMethod: skin == null ? null : seriesMethodFor('gen5'),
    );
    await LocalDb.refreshComputeFreshness();
  }

  Future<void> temperatures(int count, double celsius) async {
    final batch = (await LocalDb.instance).batch();
    for (var i = 0; i < count; i++) {
      batch.insert('decoded_onehz', {
        'device_id': '', 'device_family': 'gen5', 'rec_ts': wake - i,
        'ts_ms': (wake - i) * 1000, 'counter': i, 'skin_temp_c': celsius,
      });
    }
    await batch.commit(noResult: true);
  }

  test('settling preserves a JSON sleep window with integral doubles', () {
    final decoded = jsonDecode(jsonEncode({
      'sleep': {'duration_min': 420},
      'sleep_window': window.map((key, value) => MapEntry(key, value.toDouble())),
    })) as Map<String, dynamic>;
    expect(decoded['sleep_window']['onset_ms'], isA<double>());
    final night = OvernightVitals.fromSettled(prior, decoded, isPrior: false);
    expect(night.sleepWindow?.start.millisecondsSinceEpoch, window['onset_ms']);
    expect(night.sleepWindow?.end.millisecondsSinceEpoch, window['offset_ms']);
  });

  test('settled windows reject invalid or mislabeled milliseconds', () {
    for (final bad in <Object>[
      0, -1, double.nan, double.infinity, 8640000000000001, '123',
    ]) {
      for (final key in window.keys) {
        final night = OvernightVitals.fromSettled(prior, {
          'sleep': {'duration_min': 420},
          'sleep_window': {...window, key: bad},
        }, isPrior: false);
        expect(night.sleepWindow, isNull);
      }
    }
    for (final invalid in [
      for (final key in window.keys) {...window, key: window[key]! + 0.5},
      {...window, 'onset_ms': wake * 1000.0},
      {...window, 'offset_ms': localDayStartSec(today)! * 1000.0},
    ]) {
      expect(OvernightVitals.fromSettled(prior, {
        'sleep': {'duration_min': 420},
        'sleep_window': invalid,
      }, isPrior: false).sleepWindow, isNull);
    }
  });

  test(
    'one overnight supplies measured values without scores or a baseline',
    () async {
      await temperatures(60, 33.4);
      await save(prior, {
        'sleep': sleep,
        'device_family': 'gen5',
        'scalars': {
          'rhr': 52.4,
          'rmssd': 41.25,
          'resp_rate': 14.23,
          'skin_temp_adc': 3340,
        },
        'spo2': {'odi_per_hour': 96, 'value': 95},
      });
      await LocalDb.putMetricSeriesValue(today, 'spo2', 98);
      final payload = await repo.getToday();
      expect(payload['sleep_window'], window);
      final v = OvernightVitals.fromToday(payload);
      expect(v.wakeDay, prior);
      expect(v.isPrior, isTrue);
      expect(v.restingBpm, 52);
      expect(v.hrvMs, isNull, reason: 'Recovery alone is not an Entire Sleep reading');
      expect(v.respirationPerMinute, 14.2);
      expect(v.oxygenPercent, isNull);
      expect(v.skinTemperatureC, 33.4);
      final history = await repo.getPastNight(prior);
      expect(history?.sleepMinutes, 420);
      expect(history?.sleepWindow?.end.millisecondsSinceEpoch, wake * 1000);
      expect(history?.skinTemperatureC, 33.4);
      expect(history?.restingBpm, 52);
      expect(history?.hrvMs, isNull);
      expect(history?.respirationPerMinute, 14.2);
      expect(history?.oxygenPercent, isNull);
      expect(await repo.getPastNight(today), isNull);
      expect(await repo.getPastNight(dayLabelBefore(prior, 1)!), isNull);
      expect(
        UnitsController.seed(
          UnitSystem.imperial,
        ).tempValue(v.skinTemperatureC!),
        closeTo(92.12, 1e-9),
      );

      final now = OvernightVitals.fromToday({
        ...payload,
        'status': {
          'today_day': today,
          'overnight_day': today,
          'overnight_state': 'ready',
        },
        'sleep_rmssd': 0,
      });
      expect(now.wakeDay, today);
      expect(now.isPrior, isFalse);
      expect(now.hrvMs, 0);
    },
  );

  test(
    'only a supported percentage, never a cloud index or raw Gen4 count',
    () async {
      for (final (source, value, expected) in [
        ('whoop_export', 96.4, 96.4),
        ('cloud_v2', 88.0, null),
        ('whoop_export', 101.0, null),
      ]) {
        await save(prior, {
          'sleep': sleep,
          'source': source,
          'imported': true,
          'device_family': 'gen4',
          'scalars': {
            'spo2': value,
            'skin_temp_adc': 3300,
            'skin_temp_z': 1.2,
            'skin_temp_dev_c': 0.2,
          },
        }, oxygen: value);
        final v = OvernightVitals.fromToday(await repo.getToday());
        expect(v.oxygenPercent, expected);
        expect(v.skinTemperatureC, isNull);
      }
    },
  );

  test(
    'a missed night keeps verified oxygen history under its own date',
    () async {
      final older = dayLabelBefore(prior, 1)!;
      await save(dayLabelBefore(older, 1)!, {
        'sleep': sleep,
        'source': 'cloud_v2',
      }, oxygen: 88);
      await save(dayLabelBefore(older, 2)!, {
        'sleep': sleep,
        'flags': ['SLEEP_REJECTED'],
      }, oxygen: 95);
      await save(dayLabelBefore(older, 3)!, {'sleep': sleep}, oxygen: 101);
      await save(dayLabelBefore(older, 4)!, {}, oxygen: 94);
      await save(older, {'sleep': sleep, 'source': 'whoop_export'}, oxygen: 97);
      await save(prior, {
        'sleep': sleep,
        'spo2': {'odi_per_hour': 96},
      });
      final db = await LocalDb.instance;
      addTearDown(() => LocalDb.debugJson1 = null);
      for (final kind in ['estimated', 'unavailable', 'device']) {
        await db.insert('metric_method', {
          'date': older,
          'key': 'spo2',
          'method': 'spo2_avg',
          'family': 'device',
          'class': kind,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        for (final json1 in [true, false]) {
          LocalDb.debugJson1 = json1;
          final day = await RelayDashboardDay.load(repo, DateTime.now());
          expect(day.night, isNull);
          expect((await repo.getPastNight(prior))?.wakeDay, prior);
          expect(day.night?.oxygenPercent, isNull);
          expect(await repo.pastOxygenBefore(today), kind == 'device' ? {older: 97} : isEmpty);
        }
      }
    },
  );

  test('an older CSV cannot supply oxygen for a newer night', () async {
    Future<void> imported(int version, double value) => LocalDb.putDayResult(
      dayId: prior,
      algoVersion: version,
      payloadJson: jsonEncode({
        'date': prior, 'source': 'whoop_export', 'sleep': sleep,
        'scalars': {'spo2': value},
      }),
      windowJson: jsonEncode(window),
      source: 'whoop_export',
      series: {'spo2': value},
    );
    addTearDown(() => LocalDb.debugJson1 = null);
    await imported(kAlgoVersion, 96);
    expect((await repo.getPastNight(prior))?.oxygenPercent, 96);
    expect((await repo.pastOxygenBefore(today))[prior], 96);
    await imported(kAlgoVersion - 1, 89);
    for (final json1 in [true, false]) {
      LocalDb.debugJson1 = json1;
      expect((await repo.getPastNight(prior))?.oxygenPercent, isNull);
      expect(await repo.pastOxygenBefore(today), isEmpty);
    }
  });

  test('history requires 60 wrist samples, matching skin coverage and the measured mean', () async {
    final db = await LocalDb.instance;
    await temperatures(59, 33.8);
    Future<void> night(int raw, double fraction) => save(prior, {
      'sleep': sleep, 'device_family': 'gen5',
      'coverage': {'sleep_seconds': 600, 'rr_beats': 0},
      'scalars': {'skin_temp_adc': raw, 'skin_temp_coverage_frac': fraction},
    });
    Future<double?> reading() async => (await repo.getPastNight(prior))?.skinTemperatureC;
    await night(3380, 0.0983);
    expect(await reading(), isNull);
    await db.insert('decoded_onehz', {
      'device_id': '', 'device_family': 'gen5', 'rec_ts': wake - 59,
      'ts_ms': (wake - 59) * 1000, 'counter': 59, 'skin_temp_c': 33.8,
    });
    expect(await reading(), isNull, reason: 'coverage still describes only 59 samples');
    await night(3380, 0.1);
    expect(await reading(), 33.8);
    await night(3400, 0.1);
    expect(await reading(), isNull, reason: 'both saved copies disagree with the samples');
    await night(3380, 0.1);
    await db.rawUpdate("UPDATE metric_method SET method = 'device' WHERE key = 'skin_temp_adc'");
    expect(await reading(), isNull);
    await night(3380, 0.1);
    await db.rawUpdate('UPDATE metric_series_version SET algo_version = algo_version - 1');
    expect(await reading(), isNull);
  });

  test('a method label alone cannot attribute leftover oxygen to a night', () async {
    await save(prior, {
      'sleep': sleep,
      'scalars': {'rhr': 54},
    }, oxygen: 97);
    final db = await LocalDb.instance;
    for (final kind in ['estimated', 'unavailable', 'device']) {
      await db.insert('metric_method', {
        'date': prior,
        'key': 'spo2',
        'method': 'spo2_avg',
        'family': 'device',
        'class': kind,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      final v = OvernightVitals.fromToday(await repo.getToday());
      expect(v.oxygenPercent, isNull, reason: kind);
      expect(
        (await repo.getPastNight(prior))?.oxygenPercent,
        v.oxygenPercent,
        reason: kind,
      );
      expect(v.restingBpm, 54);
    }
  });

  test(
    'sparse Edge night keeps sleep but cannot borrow older measurements',
    () async {
      await save(dayLabelBefore(prior, 1)!, {
        'sleep': sleep,
        'scalars': {'rmssd': 44, 'rhr': 53, 'resp_rate': 16},
      }, oxygen: 99);
      final onset = wake - 600;
      final times = List.generate(600, (i) => onset + i);
      final hr = List.filled(600, 60);
      final bundle = deriveDayBundle(
        DayBundleInput(
          date: prior,
          dayTsSec: times,
          dayHr: hr,
          sleepTsSec: times,
          sleepHr: hr,
          sleepRrMs: const [990, 1000, 1010],
          sleepRrTsMs: [for (var i = 1; i <= 3; i++) (onset + i) * 1000.0],
          sleepSkinTemp: [for (var i = 0; i < 600; i++) i < 59 ? 3400 : 0],
          sleepJson: {
            'tst_sec': 600,
            'window': {'onset_ms': onset * 1000, 'offset_ms': wake * 1000},
          },
          hypnoStages: List.filled(600, 'light'),
          sleepOnsetSec: onset,
          sleepOffsetSec: wake,
          profile: const {},
          deviceFamily: 'gen5',
        ).toJson(),
      );
      await save(prior, bundle);
      final v = OvernightVitals.fromToday(await repo.getToday());
      expect(v.wakeDay, prior);
      expect(v.restingBpm, isNull);
      expect(v.hrvMs, isNull);
      expect(v.respirationPerMinute, isNull);
      expect(v.skinTemperatureC, isNull);
      expect(v.oxygenPercent, isNull);
    },
  );

  test(
    'no provisional, rejected or mislabeled night supplies settled readings',
    () {
      for (final status in [
        {'overnight_state': 'building', 'overnight_day': today},
        {'overnight_state': 'ready', 'overnight_day': prior},
        {'overnight_state': 'ready', 'overnight_day': today},
      ]) {
        final v = OvernightVitals.fromToday({
          'status': {'today_day': today, ...status},
          if (status['overnight_day'] == prior) 'sleep': {'duration_min': 420},
          'sleep_provisional': {'duration_min': 420},
          'hrv_provisional': {'rmssd': 77},
          'daily': {'resting_hr': 50, 'readiness': 99},
        });
        expect(v.wakeDay, isNull);
        expect(v.restingBpm, isNull);
        expect(v.hrvMs, isNull);
      }
    },
  );
}
