import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/ble_engine.dart'
    show decodeGen5HistoricalSample;
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/onehz_pipeline.dart';
import 'package:openstrap_edge/compute/substrate.dart' show beatTimesMs;
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/models.dart' show Sample;
import 'package:openstrap_edge/health/health_export.dart'
    show healthHrvExportValue;
import 'package:openstrap_edge/health/health_primary_measurements.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart'
    show kGen5V18InnerLen;

import 'support/ed2a_recalc_fixture.dart';
import 'support/synthetic_day.dart';

void main() {
  edInit();
  final start = DateTime(2026, 11, 1, 0, 45);
  final end = start.add(const Duration(hours: 2));
  final day = dayLabelOf(end);
  final onset = start.millisecondsSinceEpoch ~/ 1000;
  final offset = end.millisecondsSinceEpoch ~/ 1000;
  final window = {
    'onset_ms': start.millisecondsSinceEpoch.toDouble(),
    'offset_ms': end.millisecondsSinceEpoch,
  };
  late Map<String, dynamic> night;
  const primary = {'device_id': '', 'source': null, 'device_family': 'gen5'};
  const celsius = {...primary, 'skin_temp_c': 33.42, 'skin_temp_cand': null};
  final beats = {...primary, 'n': offset - onset};
  late String proof;

  setUpAll(() {
    final times = [for (var t = onset; t < offset; t++) t];
    final hr = List.filled(times.length, 60);
    final rr = [
      for (var i = 0; i < times.length; i++)
        1000 + 23 * math.sin(i * math.pi / 6),
    ];
    var clock = start.millisecondsSinceEpoch.toDouble();
    night = deriveDayBundle(
      DayBundleInput(
        date: day,
        dayTsSec: times,
        dayHr: hr,
        sleepTsSec: times,
        sleepHr: hr,
        sleepRrMs: rr,
        sleepRrTsMs: [for (final interval in rr) clock += interval],
        sleepSkinTemp: List.filled(times.length, 3342),
        sleepJson: {
          'window': window,
          'tst_sec': times.length,
          'in_bed_sec': times.length,
          'confidence': 0.9,
        },
        hypnoStages: List.filled(times.length, 'light'),
        sleepOnsetSec: onset,
        sleepOffsetSec: offset,
        profile: const {},
        deviceFamily: 'gen5',
      ).toJson(),
    )..['sleep_source'] = 'auto';
    proof = LocalDb.healthSleepProof('fixture-v1', night);
    night['health_sleep_proof'] = proof;
  });

  PrimaryNightEvidence inputs({
    int? from,
    String? revision,
    int version = kAlgoVersion,
    String? source = 'band',
    List<Map<String, Object?>>? rr,
    List<Map<String, Object?>>? temps,
  }) => PrimaryNightEvidence(
    startMs: from ?? start.millisecondsSinceEpoch,
    endMs: end.millisecondsSinceEpoch,
    resultVersion: kAlgoVersion,
    seriesVersion: version,
    seriesSource: source,
    verifiedSleepProof: revision ?? proof,
    rrContributors: rr ?? [beats],
    temperatureContributors: temps ?? List.filled(offset - onset, celsius),
  );

  PrimaryMeasurements read(
    Map<String, dynamic> b, {
    String? date,
    DateTime? now,
    bool imported = false,
    bool partial = false,
    bool verified = true,
    PrimaryNightEvidence? evidence,
  }) => primaryMeasurements(
    b,
    wakeDay: date ?? day,
    now: now ?? end,
    imported: imported,
    partial: partial,
    primaryNightVerified: verified,
    evidence: evidence ?? inputs(),
  );

  test(
    'Edge session RMSSD and Gen5 centi-C retain precision and actual interval',
    () {
      final mapped = read(night);
      expect(mapped.start, start);
      expect(mapped.end, end);
      expect(mapped.end!.difference(mapped.start!), const Duration(hours: 2));
      expect(mapped.rmssdMs, isNotNull);
      expect(mapped.rmssdMs, night['scalars']['rmssd']);
      expect(mapped.rmssdMs, isNot(night['scalars']['sdnn']));
      expect(mapped.skinTemperatureC, closeTo(33.42, 1e-9));
      expect(mapped.oxygenPercent, isNull);
      final gen4 = read(
        {...night, 'device_family': 'gen4'},
        evidence: inputs(
          rr: [
            {...beats, 'device_family': 'gen4'},
          ],
          temps: [],
        ),
      );
      expect(gen4.skinTemperatureC, isNull);
      expect(gen4.rmssdMs, mapped.rmssdMs);
    },
  );

  test(
    'invalid or substitute HRV does not erase independently measured temperature',
    () {
      for (final scalar in [
        null,
        0,
        -1,
        double.nan,
        double.infinity,
        '41',
        72,
      ]) {
        final result = read({
          ...night,
          'scalars': {
            ...night['scalars'],
            'rmssd': scalar,
            'rmssd_whole': 48,
            'sdnn_window': 49,
          },
        });
        expect(result.rmssdMs, isNull);
        expect(result.skinTemperatureC, 33.42);
      }
      for (final change in [
        {'value': '—'},
        {'windows': 0},
        {'confidence': 0},
        {
          'inputs_used': ['device_hrv'],
        },
      ]) {
        final result = read({
          ...night,
          'clinical': {
            'rmssd_sleep_session': {
              ...night['clinical']['rmssd_sleep_session'],
              ...change,
            },
          },
        });
        expect(result.rmssdMs, isNull);
      }
      expect(read({...night, 'clinical': {}}).rmssdMs, isNull);
      expect(
        read({
          ...night,
          'coverage': {'rr_beats': 0},
        }).rmssdMs,
        isNull,
      );
    },
  );

  test('temperature cannot come from deviations, raw counts or a sentinel', () {
    for (final raw in [
      null,
      -5000,
      0,
      33.42,
      30000,
      double.nan,
      double.infinity,
    ]) {
      final result = read({
        ...night,
        'scalars': {
          ...night['scalars'],
          'skin_temp_adc': raw,
          'skin_temp_z': 1.2,
          'skin_temp_dev_c': 0.7,
        },
      });
      expect(result.skinTemperatureC, isNull);
      expect(result.rmssdMs, isNotNull);
    }
    expect(
      read({
        ...night,
        'scalars': {'skin_temp_adc': 3342, 'skin_temp_coverage_frac': 0},
      }).skinTemperatureC,
      isNull,
    );
  });

  test('ineligible, foreign or unconfirmed nights yield no samples', () {
    for (final result in [
      read(night, imported: true),
      read(night, partial: true),
      read(night, verified: false),
      read(night, now: end.subtract(const Duration(milliseconds: 1))),
      read({...night, 'date': '2026-10-31'}, date: '2026-10-31'),
      for (final change in [
        {'device_family': 'oura'},
        {'device_id': 'secondary'},
        {'source': 'whoop_export'},
        {'imported': true},
        {'synthetic': true},
        {'import_snapshot': true},
        {'health_sleep_proof': null},
        {'health_sleep_disputed': true},
        {'sleep_source': 'vendor_staged'},
        {'sleep_source': 'rejected'},
        {'skipped': true},
        {'sleep': null},
      ])
        read({...night, ...change}),
    ]) {
      expect(result.rmssdMs, isNull);
      expect(result.skinTemperatureC, isNull);
      expect(result.oxygenPercent, isNull);
    }
  });

  test(
    'proof must bind the night, source and revision, not the calendar day',
    () {
      for (final evidence in [
        inputs(from: start.millisecondsSinceEpoch + 1),
        inputs(version: kAlgoVersion - 1),
        inputs(source: null),
        inputs(source: 'whoop_export'),
        inputs(revision: LocalDb.healthSleepProof('fixture-v2', night)),
      ]) {
        final mapped = read(night, evidence: evidence);
        expect(mapped.primaryRrVerified, isFalse);
        expect(mapped.rmssdMs, isNull);
        expect(mapped.skinTemperatureC, isNull);
      }
      final missing = primaryMeasurements(
        night,
        wakeDay: day,
        now: end,
        imported: false,
        partial: false,
        primaryNightVerified: true,
        evidence: null,
      );
      expect(missing.primaryRrVerified, isFalse);
      expect(missing.skinTemperatureC, isNull);
      final unrelated = read({
        ...night,
        'coverage_devices': ',ring',
        'device_family': null,
      });
      expect(unrelated.primaryRrVerified, isTrue);
      expect(unrelated.skinTemperatureC, 33.42);
    },
  );

  test('mixed units fail even if raw Gen4 counts look like Gen5 degrees', () {
    expect(
      read(
        night,
        evidence: inputs(temps: List.filled(60, celsius)),
      ).skinTemperatureC,
      isNull,
      reason: 'same mean but incomplete coverage',
    );
    for (final bad in [
      {...celsius, 'device_family': 'gen4', 'skin_temp_cand': 3342},
      {...celsius, 'device_family': null},
      {...celsius, 'source': 'ring'},
      {...celsius, 'device_id': 'other'},
      {...celsius, 'skin_temp_c': 33.45},
    ]) {
      final result = read(
        night,
        evidence: inputs(
          temps: [...List.filled(offset - onset - 1, celsius), bad],
        ),
      );
      expect(result.skinTemperatureC, isNull);
      expect(result.rmssdMs, isNotNull);
    }
  });

  test(
    'SDNN can stand alone, but neither HRV measure may use foreign beats',
    () {
      final onlySdnn = {
        ...night,
        'clinical': <String, dynamic>{},
        'scalars': {...night['scalars'], 'rmssd': null},
      };
      final valid = read(onlySdnn);
      expect(valid.primaryRrVerified, isTrue);
      expect(
        healthHrvExportValue(onlySdnn, apple: true),
        night['scalars']['sdnn_window'],
      );
      expect(valid.rmssdMs, isNull);
      for (final rr in [
        <Map<String, Object?>>[],
        [
          {...beats, 'device_id': 'other'},
        ],
        [
          {...beats, 'source': 'secondary'},
        ],
        [
          {...beats, 'device_family': null},
        ],
        [
          {...beats, 'n': 1},
        ],
        [
          {...beats, 'n': offset - onset - 1},
          {...primary, 'device_family': 'gen4', 'n': 1},
        ],
      ]) {
        final result = read(night, evidence: inputs(rr: rr));
        expect(result.primaryRrVerified, isFalse);
        expect(result.rmssdMs, isNull);
        expect(result.skinTemperatureC, 33.42);
      }
    },
  );

  test(
    'normal Edge derive verifies primary signals across midnight',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      await edFresh(
        'primary_source_${DateTime.now().microsecondsSinceEpoch}.db',
      );
      addTearDown(edDrop);
      const date = '2026-07-30';
      final fixture = SyntheticDay(DateTime.parse(date));
      for (final (raw, points) in fixture.primaryBatches().take(14)) {
        await LocalDb.commitSyncBatch(raw, [
          for (final p in points)
            Sample(
              tsEpoch: p.tsEpoch,
              counter: p.counter,
              hr: p.hr,
              rrIntervalsMs: p.rrIntervalsMs,
              ax: p.ax,
              ay: p.ay,
              az: p.az,
              skinTempC: 33.45,
            ),
        ], deviceFamily: 'gen5');
      }
      expect(await DerivationEngine().runDays(edProfile, {date}), 1);
      final db = await LocalDb.instance;
      final row = (await LocalDb.dayResult(date))!;
      final b =
          jsonDecode(row['payload_json'] as String) as Map<String, dynamic>;
      final version = row['algo_version'] as int;
      final stamp = (await db.query(
        'metric_series_version',
        where: 'date=?',
        whereArgs: [date],
      )).single;
      final selected = (await LocalDb.sleepSessionCandidate(date, version))!;
      final candidateJson = selected['payload_json'] as String;
      final candidate = jsonDecode(candidateJson) as Map;
      final bounds = [
        candidate['sleep_onset_sec'] as int,
        candidate['sleep_offset_sec'] as int,
      ];
      expect(bounds.first, lessThan(localDayStartSec(date)!));
      final win = b['sleep']['window']['value'];
      final evidence = PrimaryNightEvidence(
        startMs: (win['onset_ms'] as num).toInt(),
        endMs: (win['offset_ms'] as num).toInt(),
        resultVersion: version,
        seriesVersion: stamp['algo_version'] as int?,
        seriesSource: stamp['source'] as String?,
        verifiedSleepProof: LocalDb.healthSleepProof(
          await LocalDb.healthSleepInputs(db, date),
          b,
          candidate: candidateJson,
        ),
        rrContributors: await db.rawQuery(
          'SELECT device_id,source,device_family,COUNT(*) AS n '
          'FROM decoded_rr WHERE rec_ts>=? AND rec_ts<? AND rr_ms BETWEEN 250 AND 2400 '
          'GROUP BY device_id,source,device_family',
          bounds,
        ),
        temperatureContributors: await db.rawQuery(
          'SELECT device_id,source,device_family,skin_temp_c,skin_temp_cand '
          'FROM decoded_onehz WHERE rec_ts>=? AND rec_ts<? AND (skin_temp_c IS NOT NULL OR skin_temp_cand IS NOT NULL)',
          bounds,
        ),
      );
      final result = primaryMeasurements(
        b,
        wakeDay: date,
        now: fixture.end,
        imported: false,
        partial: row['partial'] == 1,
        primaryNightVerified: true,
        evidence: evidence,
      );
      expect(result.primaryRrVerified, isTrue);
      expect(result.rmssdMs, isNotNull);
      expect(result.rmssdMs, b['scalars']['rmssd']);
      expect(healthHrvExportValue(b, apple: true), isNotNull);
      expect(result.rmssdMs, isNot(healthHrvExportValue(b, apple: true)));
      expect(result.skinTemperatureC, 33.45);
      expect(result.oxygenPercent, isNull);
      expect(result.heartbeatSeriesSupported, isFalse);

      // A correction inside the night does not move its end or change the
      // number of beats. The old input proof must still become unusable.
      await db.rawUpdate(
        'UPDATE decoded_rr SET rr_ms = rr_ms + 1 WHERE rowid = '
        '(SELECT rowid FROM decoded_rr WHERE rec_ts>=? AND rec_ts<? LIMIT 1)',
        bounds,
      );
      final stale = primaryMeasurements(
        b,
        wakeDay: date,
        now: fixture.end,
        imported: false,
        partial: false,
        primaryNightVerified: true,
        evidence: PrimaryNightEvidence(
          startMs: evidence.startMs,
          endMs: evidence.endMs,
          resultVersion: version,
          seriesVersion: evidence.seriesVersion,
          seriesSource: evidence.seriesSource,
          rrContributors: evidence.rrContributors,
          temperatureContributors: evidence.temperatureContributors,
          verifiedSleepProof: LocalDb.healthSleepProof(
            await LocalDb.healthSleepInputs(db, date),
            b,
            candidate: candidateJson,
          ),
        ),
      );
      expect(stale.primaryRrVerified, isFalse);
      expect(stale.rmssdMs, isNull);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'raw Gen5 oxygen and modeled heartbeat positions are not measured inputs',
    () {
      final frame = Uint8List(kGen5V18InnerLen)
        ..[0] = 0x2f
        ..[1] = 18
        ..[74] = 97;
      final bytes = ByteData.sublistView(frame)
        ..setUint32(7, onset, Endian.little)
        ..setUint16(11, 16384, Endian.little);
      List<int> decode(List<int> slots) {
        frame[15] = slots.length;
        for (var i = 0; i < slots.length; i++) {
          bytes.setInt16(16 + i * 2, slots[i], Endian.little);
        }
        final sample = decodeGen5HistoricalSample(frame)!;
        expect(sample.spo2CandidateRaw, 97);
        return sample.rrIntervalsMs;
      }

      final intact = decode([800, 810]);
      final rejected = decode([800, 0, 810]);
      expect(intact, [800, 810]);
      expect(rejected, intact);
      expect(
        beatTimesMs(onset, 16384, rejected),
        beatTimesMs(onset, 16384, intact),
      );
      final result = read({
        ...night,
        'spo2_percent': 97,
        'spo2': {'value': 97, 'odi_per_hour': 95},
        'scalars': {'spo2': 97},
      });
      expect(result.oxygenPercent, isNull);
      expect(result.rmssdMs, isNull);
    },
  );
}
