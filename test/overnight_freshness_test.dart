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
import 'package:openstrap_edge/health/health_sleep_session.dart';
import 'package:openstrap_edge/models/overnight_vitals.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/app_state_derive_harness.dart' show until;
import 'support/ed2a_recalc_fixture.dart';
import 'support/oxygen_night.dart';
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
    'End Sleep never borrows a disputed, imported or unscored window',
    () => withClock(morning, () async {
      await edRows(edge, edge + 1);
      final window = {
        'onset_ms': (edge - 3600) * 1000,
        'offset_ms': edge * 1000,
      };
      for (final change in [
        {'health_sleep_disputed': true},
        {'imported': true},
        {'date': dayLabelBefore(day, 1)},
        {'unscored': true},
        {'invalid': true},
      ]) {
        final night = {
          'date': day,
          'data_edge_sec': edge,
          'health_primary_edge_sec': edge,
          'sleep': {
            'window': {
              'value': {
                ...window,
                if (change['invalid'] == true) 'onset_ms': edge * 1000,
              },
            },
            if (change['unscored'] != true)
              'accounting': {
                'value': {'tst_sec': 3600},
              },
          },
          ...change,
        };
        await LocalDb.putDayResult(
          dayId: day,
          algoVersion: kAlgoVersion,
          payloadJson: jsonEncode(night),
          windowJson: jsonEncode(window),
        );
        await LocalDb.refreshComputeFreshness();
        final today = await repo.getToday();
        expect(today['sleep_window_in_progress'], isNull, reason: '$change');
        expect(today['sleep_window_provisional'], isNull);
      }
    }),
  );

  final exactWake = SyntheticDay.sec(DateTime.parse('${day}T07:29:00'));
  Future<AppState> detectedMorning(int wake, {SyntheticDay? record}) async {
    final truth = record ?? SyntheticDay(DateTime.parse(day), wakeShiftMin: 60);
    for (final (raw, samples) in truth.primaryBatches(batch: 900)) {
      if (samples.first.tsEpoch > wake) break;
      final count = samples.takeWhile((s) => s.tsEpoch <= wake).length;
      await LocalDb.commitSyncBatch(
        raw.take(count).toList(),
        samples.take(count).toList(),
        deviceFamily: 'gen5',
      );
    }
    final fixture = OxygenFixture(apple: true);
    await fixture.open();
    final app = fixture.app
      ..user = edProfile.toMap()
      ..repo = repo;
    final burst = localDayStartSec(day)! + 3600 - fixture.start;
    final frames = List.generate(6, (i) => fixture.frame(burst + i, 96));
    for (final frame in frames) {
      // A missing gravity vector would mark these seconds unobserved.
      ByteData.sublistView(frame).setFloat32(45, 1, Endian.little);
    }
    await fixture.link.sync(frames);
    final db = await LocalDb.instance;
    await db.update('decoded_onehz', {'skin_temp_c': 33.4});
    await complete(wake);
    expect(await DerivationEngine().runDays(edProfile, {day}), 1);
    return app;
  }

  Future<List<Map>> mockAppleSleep() async {
    await Prefs.reload();
    expect(await Prefs.setStringAcked(Prefs.appleCoreTypes, 'sleep'), isTrue);
    expect(await Prefs.setBoolAcked(kHealthSyncPref, true), isTrue);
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
    return saves;
  }

  Future<String> bankedNight() async {
    final row = await LocalDb.sleepSessionCandidate(day, kAlgoVersion);
    return row!['payload_json'] as String;
  }

  final firstEdge = edge - 900;
  final growing = SyntheticDay(DateTime.parse(day));
  final (raw, points) = growing.primaryBatches().firstWhere(
    (batch) => batch.$2.first.tsEpoch == firstEdge + 1,
  );
  final last = points.last.tsEpoch;
  for (final restart in [false, true]) {
    test(
      'growing primary morning refines a shorter night (restart: $restart)',
      () => withClock(morning, () async {
        final app = await detectedMorning(firstEdge, record: growing);
        final early = await bundle();
        final original = await bankedNight();
        expect(last - early['data_edge_sec'], 3600);
        expect(early['sleep_source'], 'auto');
        expect(early['health_sleep_proof'], isNotNull);
        final preliminary = await repo.getToday();
        expect(
          OvernightVitals.forDashboardDay(preliminary, day)!.endSleepWindow,
          isNotNull,
        );
        final saves = await mockAppleSleep();
        final exporter = HealthExporter(isApple: true, now: morning.now);
        await LocalDb.commitSyncBatch(raw, points, deviceFamily: 'gen5');
        if (restart) {
          // A misattributed tail second must not count as primary growth.
          final db = await LocalDb.instance;
          Future<void> attribute(String device) async {
            expect(
              await db.update(
                'decoded_onehz',
                {'device_id': device},
                where: 'rec_ts = ?',
                whereArgs: [last - 1],
              ),
              1,
            );
            await complete(last);
          }

          await attribute('secondary');
          await DerivationEngine().run(edProfile);
          final held = await bundle();
          expect(await bankedNight(), original);
          expect(held['health_sleep_disputed'], isTrue);
          expect(held['health_sleep_proof'], isNull);
          expect((await LocalDb.dayResult(day))!['finalized'], 0);
          expect(
            (await repo.getToday())['status']['recovery_state'],
            'night_in_progress',
          );
          await exporter.exportAll();
          expect(saves, isEmpty);
          await attribute(LocalDb.kPrimaryDeviceId);
          await LocalDb.close();
          expect(await LocalDb.computeJobs(state: 'queued'), isEmpty);
          expect((await bundle())['health_sleep_disputed'], isTrue);
          final startup = _MorningApp()
            ..user = edProfile.toMap()
            ..repo = repo;
          addTearDown(startup.dispose);
          final scheduler = startup.debugDeriveScheduler;
          await scheduler.init();
          expect(scheduler.pendingLight, isTrue);
          await until(
            () => !startup.derivePending && !startup.deriving,
            within: const Duration(seconds: 90),
            what: 'startup retry without another sync',
          );
        } else {
          await complete(last);
          expect(await DerivationEngine().run(edProfile), isPositive);
        }
        final fresh = await bundle();
        expect(fresh['health_sleep_disputed'], isNot(true));
        final bank = await bankedNight();
        final selected = jsonDecode(bank);
        expect(selected['sleep_json']['band_offset_trim_sec'], isNull);
        expect(
          selected['sleep_json']['tst_sec'],
          lessThan(early['sleep']['accounting']['value']['tst_sec']),
        );
        expect(
          last - selected['sleep_offset_sec'] + 1,
          greaterThanOrEqualTo(3600),
        );
        expect(
          fresh['health_sleep_proof'],
          LocalDb.healthSleepProof(
            await LocalDb.healthSleepInputs(await LocalDb.instance, day),
            fresh,
            candidate: bank,
          ),
        );
        final today = await repo.getToday();
        expect(today['status']['recovery_state'], 'final');
        expect(today['status']['overnight_state'], 'ready');
        for (final key in ['rmssd', 'sdnn']) {
          expect(today['hrv'][key], isPositive);
          expect(today['hrv'][key], fresh['scalars'][key]);
        }
        expect(today['skin_temp_c'], closeTo(33.4, .01));
        await app.oxygen.refresh();
        expect(app.oxygen.value.nights[day]?.value, 96);
        await exporter.exportAll();
        expect(
          saves.single,
          normalizeHealthSleepSession(fresh.cast<String, dynamic>())!.toMap(),
        );
        await LocalDb.commitSyncBatch(raw, points, deviceFamily: 'gen5');
        await complete(last);
        await DerivationEngine().run(edProfile);
        await exporter.exportAll(forceRetry: true);
        expect(saves, hasLength(1));
        await LocalDb.recoverComputeJobs();
        expect(await LocalDb.computeJobs(state: 'queued'), isEmpty);
      }),
      timeout: const Timeout(Duration(minutes: 4)),
    );
  }

  for (final fault in ['pruning', 'failed second half']) {
    test(
      'growing primary morning withholds Health after $fault',
      () => withClock(morning, () async {
        final app = await detectedMorning(firstEdge, record: growing);
        final bank = await bankedNight();
        await LocalDb.commitSyncBatch(raw, points, deviceFamily: 'gen5');
        if (fault == 'pruning') {
          // Remove real evening rows, but leave every second from onset on.
          final cut = SyntheticDay.sec(growing.start) + 3600;
          expect(
            await LocalDb.pruneDecodedBeforeRecTs(
              cut,
              cursorName: LocalDb.kDecodedPrunedBeforeCursor,
            ),
            isPositive,
          );
        } else {
          DerivationEngine.debugFailSecondHalfDays = {day};
          addTearDown(() => DerivationEngine.debugFailSecondHalfDays = {});
        }
        await complete(last);
        await DerivationEngine().run(edProfile);
        if (fault == 'pruning') {
          expect(await bankedNight(), bank);
        } else {
          expect((await LocalDb.dayResult(day))!['partial'], 1);
          expect((await bundle())['health_sleep_disputed'], isTrue);
          expect((await bundle())['health_sleep_proof'], isNull);
        }
        await app.oxygen.refresh();
        expect(app.oxygen.value.nights[day]?.value, isNull);
        final saves = await mockAppleSleep();
        await HealthExporter(isApple: true, now: morning.now).exportAll();
        expect(saves, isEmpty);
      }),
      timeout: const Timeout(Duration(minutes: 3)),
    );
  }

  test(
    'End Sleep refuses a corrected tail at the same edge before reanalysis',
    () => withClock(morning, () async {
      final wake = exactWake;
      final app = await detectedMorning(wake);
      final db = await LocalDb.instance;
      final detected = await bundle();
      expect((await repo.getToday())['sleep_window_in_progress'], isNotNull);
      final corrected = SyntheticDay(DateTime.parse(day));
      for (final (raw, samples) in corrected.primaryBatches(batch: 900)) {
        if (samples.first.tsEpoch > wake) break;
        if (samples.last.tsEpoch < wake - 1799) continue;
        final count = samples.takeWhile((s) => s.tsEpoch <= wake).length;
        await LocalDb.commitSyncBatch(
          raw.take(count).toList(),
          samples.take(count).toList(),
          deviceFamily: 'gen5',
        );
      }
      await complete(wake);
      expect(await LocalDb.healthPrimaryEdge(db), wake);
      expect(await LocalDb.sleepCaptureComplete(db, day, wake), isTrue);
      expect(await app.endPreliminarySleep(day), isFalse);
      expect(await LocalDb.getSleepOverride(day), isNull);
      expect(await LocalDb.confirmedSleepCandidate(db, day, wake), isNull);
      expect(
        (await bundle())['series']['hypnogram'],
        detected['series']['hypnogram'],
      );
      await app.oxygen.refresh();
      expect(app.oxygen.value.nights[day]?.value, isNull);
      expect(await DerivationEngine().runDays(edProfile, {day}), 1);
      expect((await bundle())['health_sleep_disputed'], isTrue);
      expect((await repo.getToday())['sleep_window_in_progress'], isNull);
      expect(await app.endPreliminarySleep(day), isFalse);
      expect(await LocalDb.getSleepOverride(day), isNull);
    }),
    timeout: const Timeout(Duration(minutes: 4)),
  );

  test(
    'End Sleep at the exact primary edge settles only a complete morning',
    () => withClock(morning, () async {
      final wake = exactWake;
      final app = await detectedMorning(wake);
      final db = await LocalDb.instance;
      final detected = await bundle();
      final window = detected['sleep']['window']['value'] as Map;
      final onset = (window['onset_ms'] as num) ~/ 1000;
      expect(detected['data_edge_sec'], wake);
      expect(window['offset_ms'], wake * 1000);
      final today = await repo.getToday();
      expect(today['status']['recovery_state'], 'night_in_progress');
      expect(today['sleep_window_provisional'], isNull);
      expect(today['skin_temp_c_provisional'], isNull);
      expect(today['sleep_window_in_progress'], window);
      final night = OvernightVitals.forDashboardDay(today, day)!;
      expect(night.sleepWindow, isNull);
      expect(night.endSleepWindow?.end.millisecondsSinceEpoch, wake * 1000);
      final previous = OvernightVitals.forDashboardDay({
        ...today,
        'end_sleep_proof': 'superseded',
      }, day)!;
      expect(await app.endPreliminarySleep(day, expected: previous), isFalse);
      expect(await LocalDb.getSleepOverride(day), isNull);
      await app.oxygen.refresh();
      expect(app.oxygen.value.nights[day]?.value, isNull);

      final guardApp = _MorningApp()..repo = repo;
      addTearDown(guardApp.dispose);
      Future<void> refused({String? date}) async {
        expect(await guardApp.endPreliminarySleep(date ?? day), isFalse);
        expect(await LocalDb.getSleepOverride(day), isNull);
        if (date != null) expect(await LocalDb.getSleepOverride(date), isNull);
      }

      await refused(date: dayLabelBefore(day, 1));
      guardApp.busy = true;
      await refused();
      guardApp.busy = false;
      guardApp.syncingNow = true;
      await refused();
      guardApp.syncingNow = false;
      await withClock(
        Clock.fixed(DateTime.fromMillisecondsSinceEpoch((wake - 1) * 1000)),
        () => refused(),
      );
      await LocalDb.upsertSyncLedgerEntry(status: 'requested');
      await refused();
      await LocalDb.upsertSyncLedgerEntry(
        status: 'complete',
        lastError: 'incomplete_history',
      );
      await refused();
      for (final gap in [1, 600]) {
        await complete(wake, gap: gap);
        await refused();
      }
      await complete(wake);
      await LocalDb.upsertSyncLedgerEntry(
        chunkId: 'batch',
        kind: 'historical_batch',
        status: 'commit_failed',
      );
      await refused();
      await LocalDb.upsertSyncLedgerEntry(
        chunkId: 'batch',
        kind: 'historical_batch',
        status: 'acked',
      );

      final saves = await mockAppleSleep();
      app.healthSyncEnabled = true;
      expect(await app.endPreliminarySleep(day, expected: night), isTrue);
      final edit = await LocalDb.getSleepOverride(day);
      expect(
        [edit?['source'], edit?['onset_ts'], edit?['offset_ts']],
        ['confirmed', onset, wake],
      );
      final settled = await repo.getToday();
      expect(settled['status']['recovery_state'], 'final');
      expect(settled['status']['overnight_state'], 'ready');
      expect(settled['sleep_window'], window);
      expect(
        (await bundle())['series']['hypnogram'],
        detected['series']['hypnogram'],
      );
      expect(settled['hrv']['sdnn'], isPositive);
      expect(settled['skin_temp_c'], closeTo(33.4, .01));
      expect(
        await LocalDb.matchesConfirmedMorning(
          db,
          day,
          (await bundle()).cast<String, dynamic>(),
          wake,
        ),
        isTrue,
      );
      expect(await LocalDb.sleepCaptureComplete(db, day, wake), isTrue);
      expect(app.oxygen.value.nights[day]?.retryUnix, isNull);
      expect(app.oxygen.value.nights[day]?.value, 96);
      await app.healthSyncNow();
      await app.healthSyncNow();
      expect(saves.single['startTime'], onset * 1000);
      expect(saves.single['endTime'], wake * 1000);
      expect(saves.single['stages'], isNotEmpty);
      await LocalDb.upsertSyncLedgerEntry(
        status: 'complete',
        lastError: 'incomplete_history',
      );
      await app.oxygen.refresh();
      expect(app.oxygen.value.nights[day]?.value, isNull);
      await complete(wake, gap: 1);
      await app.oxygen.refresh();
      expect(app.oxygen.value.nights[day]?.value, isNull);
      await complete(wake);
      await app.oxygen.refresh();
      expect(app.oxygen.value.nights[day]?.value, 96);
      expect(saves, hasLength(1));
    }),
    timeout: const Timeout(Duration(minutes: 4)),
  );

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
