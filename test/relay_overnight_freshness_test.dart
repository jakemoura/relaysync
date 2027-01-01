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

  Future<void> save(int wake, int edge, {int minutes = 360}) async {
    final window = {
      'onset_ms': (wake - minutes * 60) * 1000,
      'offset_ms': wake * 1000,
    };
    final night = {
      'date': day,
      'sleep_source': 'auto',
      'device_family': 'gen5',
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
      payloadJson: jsonEncode(night),
      windowJson: jsonEncode(window),
      source: 'band',
      deviceFamily: 'gen5',
      coverageDevices: '',
      series: {'skin_temp_adc': 3340},
      seriesMethod: seriesMethodFor('gen5'),
    );
  }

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

  morningTest(
    'a later backlog invalidates even an unchanged local frontier',
    () async {
      final edge = now - 900;
      await edRows(edge, edge + 1);
      await save(edge - 90, edge);
      Future<void> complete(int gap, int elapsed) async {
        final newest = edge + gap;
        final at = edge + elapsed;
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
          frontierSec: edge,
          newestSec: newest,
          gapSec: LocalDb.kDrainedEmptyGapSec,
        )) {
          await LocalDb.noteDrainedEmpty(atSec: at, frontierSec: edge);
        }
        await LocalDb.close();
      }

      for (final gap in [120, 600]) {
        await complete(0, gap - 1);
        expect((await repo.getToday())['sleep_window_provisional'], isNotNull);
        await complete(gap, gap + 1);
        expect((await repo.getToday())['sleep_window_provisional'], isNull);
        await LocalDb.refreshComputeFreshness();
        expect(
          (await repo.getToday())['status']['recovery_state'],
          'night_in_progress',
        );
      }
      await complete(0, 900);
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
