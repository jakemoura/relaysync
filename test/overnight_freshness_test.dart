import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/health/health_export.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/ed2a_recalc_fixture.dart';
import 'support/synthetic_day.dart';

class _MorningApp extends AppState {
  _MorningApp()
    : super.forTesting(healthExporter: HealthExporter(isApple: true));

  @override
  bool get healthIsApple => true;

  @override
  bool syncingNow = false;
}

void main() {
  edInit();
  final day = todayLabel();
  final morning = Clock.fixed(DateTime.parse('${day}T08:00:00'));
  final edge = SyntheticDay.sec(DateTime.parse('${day}T07:15:00')) - 1;
  final repo = LocalRepositoryImpl(getProfileMap: () => edProfile.toMap());

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await edFresh('end_sleep_synthetic.db');
  });
  tearDown(() async {
    await edDrop();
    debugDefaultTargetPlatformOverride = null;
  });

  Future<void> complete(int primary, {int gap = 0}) async {
    await LocalDb.upsertSyncLedgerEntry(
      status: 'complete',
      metaPatch: {
        'strap_history_newest_ts': primary + gap,
        'history_complete_at': primary * 1000,
      },
    );
    if (gap <= LocalDb.kDrainedEmptyGapSec) {
      await LocalDb.noteDrainedEmpty(
        atSec: primary,
        frontierSec: primary,
        newestSec: primary + gap,
        completedAtMs: primary * 1000,
      );
    }
  }

  Future<Map> bundle() async =>
      jsonDecode((await LocalDb.dayResult(day))!['payload_json'] as String)
          as Map;

  test(
    'End Sleep locks the detected night, exports once and permits edits and undo',
    () => withClock(morning, () async {
      final truth = SyntheticDay(
        DateTime.parse(day),
        seed: 3501,
        wakeShiftMin: 6,
      );
      final batches = truth.primaryBatches(batch: 900).iterator;
      final count = (edge + 1 - SyntheticDay.sec(truth.start)) ~/ 900;
      for (var i = 0; i < count; i++) {
        expect(batches.moveNext(), isTrue);
        final (raw, samples) = batches.current;
        await LocalDb.commitSyncBatch(raw, samples, deviceFamily: 'gen4');
      }
      await complete(edge);
      expect(await DerivationEngine().runDays(edProfile, {day}), 1);
      final app = _MorningApp()..user = edProfile.toMap();
      addTearDown(app.dispose);
      expect(await app.endPreliminarySleep(day), isFalse);
      app.repo = repo;
      final first = await repo.getToday();
      expect(first['status']['recovery_state'], 'provisional');
      final detected = await bundle();
      final history = await repo.getSleepHistoryNight(day);
      final window = first['sleep_window_provisional'] as Map;
      final onset = (window['onset_ms'] as num) ~/ 1000;
      final wake = (window['offset_ms'] as num) ~/ 1000;
      void checkWindow(Map actual) {
        expect(actual['onset_ms'], window['onset_ms']);
        expect(actual['offset_ms'], window['offset_ms']);
      }

      expect(edge - wake, inInclusiveRange(1, 3599));
      expect(await app.endPreliminarySleep(dayLabelBefore(day, 1)!), isFalse);
      app.busy = true;
      expect(await app.endPreliminarySleep(day), isFalse);
      app.busy = false;
      app.syncingNow = true;
      expect(await app.endPreliminarySleep(day), isFalse);
      app.syncingNow = false;
      await LocalDb.upsertSyncLedgerEntry(status: 'requested');
      expect(await app.endPreliminarySleep(day), isFalse);
      for (final gap in [120, 600]) {
        await complete(edge, gap: gap);
        expect(await app.endPreliminarySleep(day), isFalse);
      }
      await complete(edge);
      await LocalDb.upsertSyncLedgerEntry(
        chunkId: 'batch',
        kind: 'historical_batch',
        status: 'commit_failed',
      );
      expect(await app.endPreliminarySleep(day), isFalse);
      expect(await LocalDb.getSleepOverride(day), isNull);
      await LocalDb.upsertSyncLedgerEntry(
        chunkId: 'batch',
        kind: 'historical_batch',
        status: 'acked',
      );

      SharedPreferences.setMockInitialValues({
        kHealthSyncPref: true,
        Prefs.appleCoreTypes: 'sleep',
      });
      await Prefs.reload();
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel('openstrap/health_auth');
      final saves = <Map>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'writeStatus') {
          return [
            {'type': 'sleep', 'status': 'authorized'},
          ];
        }
        expect(call.method, 'saveVitals');
        saves.add((call.arguments as Map)['sleep'] as Map);
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      app.healthSyncEnabled = true;
      expect(await app.endPreliminarySleep(day), isTrue);
      final edit = await LocalDb.getSleepOverride(day);
      expect(
        [edit?['source'], edit?['onset_ts'], edit?['offset_ts']],
        ['confirmed', onset, wake],
      );
      final locked = await bundle();
      expect(locked['sleep_source'], 'confirmed');
      checkWindow(locked['sleep']['window']['value'] as Map);
      expect(locked['series']['hypnogram'], isNotEmpty);
      expect(locked['scalars']['sdnn'], isPositive);
      Future<void> checkLock() async {
        final today = await repo.getToday();
        expect(today['status']['recovery_state'], 'final');
        expect(today['status']['overnight_state'], 'ready');
        checkWindow(today['sleep_window'] as Map);
        expect(today['hrv']['sdnn'], locked['scalars']['sdnn']);
        expect(today['hrv']['rmssd'], locked['scalars']['rmssd']);
        final current = await bundle();
        expect(current['series']['hypnogram'], detected['series']['hypnogram']);
        expect(current['sleep']['accounting'], detected['sleep']['accounting']);
        final confirmed = await repo.getSleepHistoryNight(day);
        for (final key in [
          'hypnogram',
          'duration_min',
          'rem_min',
          'light_min',
          'deep_min',
          'awake_min',
        ]) {
          expect(confirmed[key], history[key], reason: key);
        }
        for (final key in ['sdnn', 'rmssd', 'rhr', 'resp_rate']) {
          expect(
            current['scalars'][key],
            detected['scalars'][key],
            reason: key,
          );
        }
      }

      await checkLock();
      expect(await app.endPreliminarySleep(day), isFalse);
      expect(await LocalDb.getSleepOverride(day), edit);
      await HealthExporter.shared.debugRunLocked(() async {});
      await app.healthSyncNow();
      expect(saves.single['startTime'], onset * 1000);
      expect(saves.single['endTime'], wake * 1000);
      expect(saves.single['stages'], isNotEmpty);
      expect(batches.moveNext(), isTrue);
      final (raw, samples) = batches.current;
      await LocalDb.commitSyncBatch(
        raw.take(5).toList(),
        samples.take(5).toList(),
        deviceFamily: 'gen4',
      );
      await complete(edge + 5);
      await checkLock();
      Future<bool> matchesLock() async => LocalDb.matchesConfirmedMorning(
        await LocalDb.instance,
        day,
        locked.cast<String, dynamic>(),
        wake,
      );
      expect(await matchesLock(), isTrue);
      await LocalDb.close();
      await checkLock();
      expect(await matchesLock(), isTrue);
      expect(await DerivationEngine().runDays(edProfile, {day}), 1);
      await checkLock();
      await app.healthSyncNow();
      expect(saves, hasLength(1));
      app.healthSyncEnabled = false;
      expect(
        await app.setSleepOverride(
          day,
          DateTime.fromMillisecondsSinceEpoch(onset * 1000),
          DateTime.fromMillisecondsSinceEpoch((wake - 300) * 1000),
        ),
        isTrue,
      );
      expect((await bundle())['sleep_source'], 'manual');
      expect(await matchesLock(), isFalse);
      expect(
        (await bundle())['sleep']['window']['value']['offset_ms'],
        (wake - 300) * 1000,
      );
      await app.clearSleepOverride(day);
      expect(await LocalDb.getSleepOverride(day), isNull);
      expect((await bundle())['sleep_source'], 'auto');
      expect(
        (await repo.getToday())['status']['recovery_state'],
        'provisional',
      );
    }),
    timeout: const Timeout(Duration(minutes: 4)),
  );

  test(
    'a first early confirmation cannot certify unread history or a failed capture',
    () => withClock(morning, () async {
      final wake = edge - 90;
      final onset = wake - 20000;
      await edRows(edge, edge + 1);
      final app = _MorningApp()..repo = repo;
      addTearDown(app.dispose);
      expect(await app.endPreliminarySleep(day), isFalse);
      expect(await LocalDb.getSleepOverride(day), isNull);
      await LocalDb.putSleepOverride(
        dayId: day,
        onsetTs: onset,
        offsetTs: wake,
        source: 'confirmed',
      );
      final window = {'onset_ms': onset * 1000, 'offset_ms': wake * 1000};
      final night = <String, dynamic>{
        'date': day,
        'sleep_source': 'confirmed',
        'data_edge_sec': edge,
        'health_primary_edge_sec': edge,
        'sleep': {
          'window': {'value': window},
          'accounting': {
            'value': {'tst_sec': wake - onset},
          },
        },
      };
      night['health_sleep_proof'] = LocalDb.healthSleepProof(
        await LocalDb.healthSleepInputs(await LocalDb.instance, day),
        night,
      );
      await LocalDb.putDayResult(
        dayId: day,
        algoVersion: kAlgoVersion,
        payloadJson: jsonEncode(night),
        windowJson: jsonEncode(window),
      );
      Future<void> check(String expected) async {
        await LocalDb.refreshComputeFreshness();
        expect((await repo.getToday())['status']['recovery_state'], expected);
      }

      await LocalDb.upsertSyncLedgerEntry(status: 'requested');
      await check('night_in_progress');
      for (final gap in [600, 120]) {
        await complete(edge, gap: gap);
        await check('night_in_progress');
      }
      await complete(edge);
      await check('final');
      await edRows(edge + 1, edge + 6);
      await LocalDb.close();
      await check('final');
      await edRows(wake, wake + 1);
      await check('night_in_progress');
    }),
  );
}
