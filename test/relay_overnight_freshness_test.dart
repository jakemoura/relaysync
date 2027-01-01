import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/adapters/signals.dart' show InputSignal;
import 'package:openstrap_edge/ble/ble_state.dart' show DrainedEmptyPolicy;
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/inputs/canonical.dart'
    show seriesMethodFor;
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/data/models.dart';
import 'package:openstrap_edge/models/overnight_vitals.dart';

import 'support/ed2a_recalc_fixture.dart';
import 'support/periodic_hrv_fixture.dart';

void main() {
  edInit();
  final day = todayLabel();
  final morning = Clock.fixed(DateTime.parse('${day}T08:00:00'));
  final now = morning.now().millisecondsSinceEpoch ~/ 1000;
  void morningTest(String label, Future<void> Function() body) =>
      test(label, () => withClock(morning, body));
  final repo = LocalRepositoryImpl(getProfileMap: () => edProfile.toMap());

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await edFresh('relay_overnight_freshness.db');
  });
  tearDown(() async {
    await edDrop();
    debugDefaultTargetPlatformOverride = null;
  });

  Future<void> save(
    int wake,
    int edge, {
    int minutes = 360,
    bool partial = false,
    bool disputed = false,
  }) async {
    final window = {
      'onset_ms': (wake - minutes * 60) * 1000,
      'offset_ms': wake * 1000,
    };
    final night = {
      'date': day,
      'sleep_source': 'auto',
      'device_family': 'gen5',
      if (disputed) 'health_sleep_disputed': true,
      'data_edge_sec': edge,
      'health_primary_edge_sec': await LocalDb.healthPrimaryEdge(
        await LocalDb.instance,
      ),
      'sleep': {
        'window': {'value': window},
        'accounting': {
          'value': {'tst_sec': minutes * 60},
        },
      },
      'scalars': {
        'rhr': 52,
        'rmssd': 47,
        'resp_rate': 14.2,
        'skin_temp_adc': 3340,
      },
    };
    final inputs = await LocalDb.healthSleepInputs(await LocalDb.instance, day);
    night['health_sleep_proof'] = LocalDb.healthSleepProof(inputs, night);
    await LocalDb.putDayResult(
      dayId: day,
      algoVersion: kAlgoVersion,
      partial: partial,
      payloadJson: jsonEncode(night),
      windowJson: jsonEncode(window),
      source: 'band',
      deviceFamily: 'gen5',
      coverageDevices: '',
      series: {'skin_temp_adc': 3340},
      seriesMethod: seriesMethodFor('gen5'),
    );
  }

  Future<void> burst(int start) async {
    final seconds = List.generate(5, (i) => start + i);
    await LocalDb.commitSyncBatch(
      [
        for (final ts in seconds)
          RawRecord(
            counter: ts,
            packetType: 47,
            hex: 'abcd',
            capturedAt: ts * 1000,
            recTs: ts,
          ),
      ],
      [
        for (final ts in seconds)
          Sample(
            tsEpoch: ts,
            counter: ts,
            hr: 70,
            rrIntervalsMs: [850],
            ax: 0,
            ay: 0,
            az: 1,
            spo2RedRaw: 0,
            spo2IrRaw: 0,
            skinTempRaw: 0,
          ),
      ],
      deviceFamily: 'gen5',
    );
  }

  for (final (elapsed, recovery, overnight, window) in [
    (3600, 'final', 'ready', 'sleep_window'),
    (90, 'provisional', 'building', 'sleep_window_provisional'),
  ]) {
    morningTest('daytime bursts preserve $recovery before re-derive', () async {
      final edge = now - 10;
      final wake = edge - elapsed;
      await edRows(wake - 59, wake + 1, family: 'gen5');
      await (await LocalDb.instance).update('decoded_onehz', {'skin_temp_c': 33.4});
      await burst(edge - 4);
      await save(wake, edge);
      await LocalDb.noteDrainedEmpty(atSec: edge, frontierSec: edge);

      Future<void> checkNight(int advanced) async {
        await LocalDb.refreshComputeFreshness();
        final row = await LocalDb.computeFreshness('today');
        final stored = jsonDecode(row!['payload_json'] as String);
        expect(stored['recovery_state'], recovery, reason: 'edge + $advanced s');
        expect(stored['overnight_state'], overnight);
        final t = await repo.getToday();
        expect(t['status']['recovery_state'], recovery);
        expect(t['status']['overnight_state'], overnight);
        expect(t[window]['offset_ms'], wake * 1000);
        expect(t[elapsed == 3600 ? 'skin_temp_c' : 'skin_temp_c_provisional'], 33.4);
      }

      await checkNight(0);
      await burst(edge + 1);
      expect(await LocalDb.lastDecodedRecTs(), edge + 5);
      await checkNight(5);
      await LocalDb.upsertSyncLedgerEntry(status: 'requested');
      await burst(edge + 6);
      await LocalDb.close();
      expect((await repo.getToday())['status']['recovery_state'], recovery);
      await checkNight(10);

      await edRows(wake, wake + 1, hr: 52, family: 'gen5');
      expect((await repo.getToday())['status']['recovery_state'], 'night_in_progress');
    });
  }

  morningTest('only the derived edge can settle an undrained primary night', () async {
    final edge = now - 5;
    final wake = edge - 3599;
    await burst(edge - 4);
    await save(wake, edge);
    await burst(edge + 1);
    expect((await repo.getToday())['status']['recovery_state'], 'night_in_progress');
    await save(wake, now);
    expect((await repo.getToday())['status']['recovery_state'], 'final');
    await save(wake, now, partial: true);
    expect((await repo.getToday())['status']['recovery_state'], 'night_in_progress');
    await save(wake, now, disputed: true);
    expect((await repo.getToday())['status']['recovery_state'], 'night_in_progress');
  });

  morningTest('failed batches and manual edits invalidate a confirmed wake', () async {
    final edge = now - 5;
    final wake = edge - 90;
    await burst(edge - 4);
    await save(wake, edge);
    await LocalDb.noteDrainedEmpty(atSec: edge, frontierSec: edge);
    expect((await repo.getToday())['status']['recovery_state'], 'provisional');
    await LocalDb.upsertSyncLedgerEntry(status: 'requested');
    expect((await repo.getToday())['status']['recovery_state'], 'provisional');
    await burst(edge + 1);
    await LocalDb.upsertSyncLedgerEntry(
        chunkId: 'batch', kind: 'historical_batch', status: 'commit_failed');
    expect((await repo.getToday())['status']['recovery_state'], 'night_in_progress');
    await LocalDb.upsertSyncLedgerEntry(
        chunkId: 'batch', kind: 'historical_batch', status: 'acked');
    await LocalDb.upsertSyncLedgerEntry(status: 'complete');
    await save(wake, now);
    await LocalDb.noteDrainedEmpty(atSec: now, frontierSec: now);
    expect((await repo.getToday())['status']['recovery_state'], 'provisional');
    await LocalDb.putSleepOverride(
        dayId: day, onsetTs: wake - 20000, offsetTs: now, source: 'manual');
    expect((await repo.getToday())['status']['recovery_state'], 'night_in_progress');
  });

  morningTest('a failed tail or a mixed edge cannot reuse a settled wake', () async {
    final edge = now - 5;
    await burst(edge - 4);
    await save(edge - 3600, edge);
    expect((await repo.getToday())['status']['recovery_state'], 'final');
    await LocalDb.upsertSyncLedgerEntry(status: 'tail_commit_failed');
    expect((await repo.getToday())['status']['recovery_state'], 'night_in_progress');
    await LocalDb.upsertSyncLedgerEntry(status: 'complete');
    expect((await repo.getToday())['status']['recovery_state'], 'final');
    await burst(edge + 1);
    await edRows(now, now + 1, id: 'other');
    expect((await repo.getToday())['status']['recovery_state'], 'night_in_progress');
  });

  morningTest(
    'a complete primary drain supports the current window and measured wrist temperature immediately',
    () async {
      final wake = now - 90;
      await edRows(wake - 59, wake + 1, family: 'gen5');
      await (await LocalDb.instance).update('decoded_onehz', {
        'skin_temp_c': 33.4,
      });
      await edRows(now, now + 1, family: 'gen5');
      await save(wake, now);
      await LocalDb.noteDrainedEmpty(atSec: now, frontierSec: now);
      await LocalDb.refreshComputeFreshness();
      final t = await repo.getToday();
      expect(t['status']['recovery_state'], 'provisional');
      expect(t['status']['overnight_state'], 'building');
      expect(t['sleep_window_provisional']['offset_ms'], wake * 1000);
      expect(t['skin_temp_c_provisional'], 33.4);
      final night = OvernightVitals.updatingForDashboard(t)!;
      expect(night.sleepMinutes, 360);
      expect(night.restingBpm, 52);
      expect(night.hrvMs, isNull, reason: 'A recovery scalar is not an overnight sample');
      expect(night.respirationPerMinute, 14.2);
      expect(t['sleep_window'], isNull);
      expect(t['skin_temp_c'], isNull);
      expect(await LocalDb.headlinePinFor(day), isNull);
    },
  );

  morningTest('Entire Sleep is preliminary without a Health grant or a final drain', () async {
    await recordHrvBlock((now - 900) * 1000);
    await edRows(now, now + 1, family: 'gen5');
    await save(now, now);
    await LocalDb.refreshComputeFreshness();
    final payload = await repo.getToday();
    expect(payload['hrv_provisional']['rmssd'], 47, reason: 'Internal recovery is unchanged');
    final night = OvernightVitals.forDashboardDay(payload, day)!;
    expect(night.isUpdating, isTrue);
    expect(night.hrvMs, inInclusiveRange(32, 34));
  });

  morningTest(
    'return to sleep cannot inherit a settled cache across restart',
    () async {
      final wake = now - 4200;
      await edRows(wake, wake + 1);
      await edRows(now - 600, now - 599);
      await LocalDb.noteDrainedEmpty(atSec: now - 600, frontierSec: now - 600);
      await save(wake, now - 600);
      await LocalDb.refreshComputeFreshness();
      expect((await repo.getToday())['status']['recovery_state'], 'final');
      await LocalDb.setFrozenHeadline(day, 2, wakeSec: wake);

      await edRows(now, now + 1);
      await save(now, now, minutes: 430);
      // Process ended after day_result committed, before the pass's refresh.
      await LocalDb.close();
      final t = await repo.getToday();
      expect(t['status']['recovery_state'], 'night_in_progress');
      expect(t['sleep_window'], isNull);
      expect(t['sleep_window_provisional'], isNull);
      expect(t['sleep_provisional']['duration_min']['value'], 430);
      expect(await LocalDb.headlinePinFor(day), isNull);
    },
  );

  morningTest(
    'a later device edge cannot settle a cut-off primary night',
    () async {
      final wake = now - 3601;
      await edRows(wake, wake + 1);
      await edRows(now, now + 1, id: 'other');
      await LocalDb.noteDrainedEmpty(atSec: now, frontierSec: now);
      await save(wake, now);
      await LocalDb.refreshComputeFreshness();
      final t = await repo.getToday();
      expect(t['status']['recovery_state'], 'night_in_progress');
      expect(t['status']['overnight_state'], isNot('ready'));
      expect(t['sleep_window_provisional'], isNull);
    },
  );

  morningTest(
    'same-second correction needs a matching derivation and a new complete drain',
    () async {
      final wake = now - 60;
      await edRows(wake, wake + 1);
      await edRows(now, now + 1);
      await LocalDb.noteDrainedEmpty(atSec: now, frontierSec: now);
      await save(wake, now);
      await LocalDb.refreshComputeFreshness();
      expect((await repo.getToday())['sleep_window_provisional'], isNotNull);
      await edRows(wake, wake + 1, hr: 52);
      expect((await repo.getToday())['sleep_window_provisional'], isNull);
      await save(wake - 20, now, minutes: 355);
      await LocalDb.refreshComputeFreshness();
      expect((await repo.getToday())['sleep_window_provisional'], isNull);
      await LocalDb.noteDrainedEmpty(atSec: now, frontierSec: now);
      await LocalDb.refreshComputeFreshness();
      final corrected = await repo.getToday();
      expect(
        corrected['sleep_window_provisional']['offset_ms'],
        (wake - 20) * 1000,
      );
      expect(corrected['sleep_provisional']['duration_min']['value'], 355);
      await LocalDb.close();
      expect(await repo.getToday(), corrected);
    },
  );

  morningTest(
    'nearby, future and ambiguous frontiers do not confirm wake',
    () async {
      final wake = now - 60;
      await edRows(wake, wake + 1);
      await edRows(now, now + 1);
      await save(wake, now);
      for (final (at, edge) in [
        (now, now - 1),
        (now + 1, now),
        (now - 1, now),
      ]) {
        await LocalDb.noteDrainedEmpty(atSec: at, frontierSec: edge);
        expect((await repo.getToday())['sleep_window_provisional'], isNull);
      }
      await edRows(now, now + 1, id: 'other');
      await LocalDb.noteDrainedEmpty(atSec: now, frontierSec: now);
      await save(wake, now);
      expect((await repo.getToday())['sleep_window_provisional'], isNull);
    },
  );

  Future<void> complete(int frontier, int gap, int at) async {
    final newest = frontier + gap;
    await LocalDb.upsertSyncLedgerEntry(
      status: 'complete',
      metaPatch: {
        'strap_history_newest_ts': newest,
        'history_complete_at': at * 1000,
      },
    );
    if (DrainedEmptyPolicy.shouldStamp(
      tailDurable: true,
      hasClockRef: true,
      bufferedRecords: 0,
      frontierSec: frontier,
      newestSec: newest,
      gapSec: LocalDb.kDrainedEmptyGapSec,
    )) {
      await LocalDb.noteDrainedEmpty(
        atSec: at,
        frontierSec: frontier,
        newestSec: newest,
        completedAtMs: at * 1000,
      );
    }
    await LocalDb.close();
  }

  for (final gap in [0, 120, 600]) {
    morningTest('completed daytime burst with $gap seconds of backlog', () async {
      final edge = now - 900;
      await burst(edge - 4);
      await save(edge - 90, edge);
      await complete(edge, 0, edge);
      expect((await repo.getToday())['status']['recovery_state'], 'provisional');
      await LocalDb.upsertSyncLedgerEntry(status: 'requested');
      await burst(edge + 1);
      await complete(edge + 5, gap, now);
      final today = await repo.getToday();
      expect(today['status']['recovery_state'],
          gap == 0 ? 'provisional' : 'night_in_progress');
      expect(today['sleep_window_provisional'], gap == 0 ? isNotNull : isNull);
      final row = await LocalDb.computeFreshness('today');
      final stored = jsonDecode(row!['payload_json'] as String);
      expect(stored['complete_primary_drain'] == true, gap == 0);
    });
  }

  morningTest(
    'a later backlog invalidates even an unchanged local frontier',
    () async {
      final edge = now - 900;
      await burst(edge - 4);
      await save(edge - 90, edge);
      for (final gap in [120, 600]) {
        await complete(edge, 0, edge + gap - 1);
        expect((await repo.getToday())['sleep_window_provisional'], isNotNull);
        await complete(edge, gap, edge + gap + 1);
        expect((await repo.getToday())['sleep_window_provisional'], isNull);
        await LocalDb.refreshComputeFreshness();
        expect(
          (await repo.getToday())['status']['recovery_state'],
          'night_in_progress',
        );
      }
      await complete(edge, 0, now);
      expect((await repo.getToday())['sleep_window_provisional'], isNotNull);
    },
  );

  morningTest(
    'source and coverage changes invalidate cached wake proof on reopen',
    () async {
      await edRows(now, now + 1);
      await save(now - 90, now);
      await LocalDb.noteDrainedEmpty(atSec: now, frontierSec: now);
      expect((await repo.getToday())['sleep_window_provisional'], isNotNull);
      await LocalDb.setSignalPriority(InputSignal.hr1Hz, ['other', '']);
      await LocalDb.close();
      expect((await repo.getToday())['sleep_window_provisional'], isNull);
      await LocalDb.clearSignalPriority(InputSignal.hr1Hz);
      expect((await repo.getToday())['sleep_window_provisional'], isNotNull);
      await (await LocalDb.instance).insert('device_coverage', {
        'signal': InputSignal.hr1Hz.name,
        'device_id': '',
        'start_ts': now - 300,
        'end_ts': now,
      });
      await LocalDb.close();
      expect((await repo.getToday())['sleep_window_provisional'], isNull);
    },
  );

  test('rollover discards the prior provisional snapshot', () async {
    await LocalDb.putComputeFreshness(
      'today',
      jsonEncode({
        'today_day': dayLabelBefore(day, 1),
        'complete_primary_drain': true,
        'recovery_state': 'provisional',
        'overnight_state': 'building',
      }),
    );
    final t = await repo.getToday();
    expect(t['status']['today_day'], day);
    expect(OvernightVitals.updatingForDashboard(t), isNull);
    expect(t['sleep_window_provisional'], isNull);
  });
}
