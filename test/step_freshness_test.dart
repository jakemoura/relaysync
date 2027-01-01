import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/data/models.dart';
import 'package:openstrap_edge/health/health_export.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/experimental_oxygen.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/relay_activity.dart';
import 'package:openstrap_edge/sync/paired_device.dart';
import 'package:openstrap_edge/sync/reset_gate.dart';
import 'package:openstrap_edge/sync/sync_policy.dart' show BackgroundSyncInterval;
import 'package:openstrap_edge/ui2/screens/day_steps.dart' show DayStepsData;
import 'package:shared_preferences/shared_preferences.dart';

import 'support/app_state_sync_harness.dart';
import 'support/ed2a_recalc_fixture.dart' show edProfile;

class _AppleApp extends AppState {
  _AppleApp(SyncFakeEngine engine, HealthExporter exporter)
      : super.forTesting(engine: engine, healthExporter: exporter);

  @override
  bool get healthIsApple => true;
}

class _ObservedExporter extends HealthExporter {
  _ObservedExporter() : super(isApple: true, now: () => DateTime(2026, 10, 7, 12));

  Future<int>? lastExport;

  @override
  Future<int> exportAll({
    ExperimentalOxygen? oxygen,
    bool reset = false,
    bool forceRetry = false,
    Profile Function()? energyProfile,
    void Function(int days)? onProgress,
  }) => lastExport = super.exportAll(
    oxygen: oxygen,
    reset: reset,
    forceRetry: forceRetry,
    energyProfile: energyProfile,
    onProgress: onProgress,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const dbName = 'relay_steps_freshness.db';
  const day = '2026-10-07';
  final start = localDayStartSec(day)! + 9 * 3600;
  const channel = MethodChannel('openstrap/health_auth');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final saves = <Map>[];
  final repo = LocalRepositoryImpl(getProfileMap: () => edProfile.toMap());
  late AppState app;
  late SyncFakeEngine engine;
  late _ObservedExporter exporter;
  const unrelated = 'health_apple_digest:sleep:2026-10-06';

  Future<void> commit(int offset, int count) async {
    final t = start + offset;
    await LocalDb.commitSyncBatch([
      RawRecord(counter: offset, hex: 'synthetic$offset', packetType: 0x2f,
          capturedAt: t * 1000, recTs: t),
    ], [
      Sample(tsEpoch: t, counter: offset, hr: 70, rrIntervalsMs: const [],
          ax: 0, ay: 0, az: 1, spo2RedRaw: 0, spo2IrRaw: 0,
          skinTempRaw: 0, stepCount: count),
    ], deviceFamily: 'gen5');
  }

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await deriveDbSetUp(dbName);
    SharedPreferences.setMockInitialValues({
      kHealthSyncPref: true, 'health_share_active_energy': true,
    });
    await Prefs.reload();
    saves.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'writeStatus') {
        return [
          for (final key in ['steps', 'active_energy'])
            {'type': key, 'status': 'authorized'},
        ];
      }
      expect(call.method, 'saveVitals');
      saves.add(call.arguments as Map);
      return true;
    });
    engine = SyncFakeEngine()..link = true;
    exporter = _ObservedExporter();
    app = _AppleApp(engine, exporter)
      ..paired = PairedDevice(kRemoteId, kSerial, generation: 'gen5')
      ..user = edProfile.toMap()
      ..repo = repo
      ..healthSyncEnabled = true;
    engine.wire(app);
    await LocalDb.setCursor(unrelated, 'preserved');
    await commit(0, 1000);
    await commit(60, 1075);
    expect(await DerivationEngine().runDays(edProfile, {day}), 1);
    expect((await repo.getDaySteps(day))['day_total'], 75);
  });

  tearDown(() async {
    app.dispose();
    await exporter.lastExport;
    messenger.setMockMethodCallHandler(channel, null);
    await deriveDbTearDown(dbName);
    debugDefaultTargetPlatformOverride = null;
  });

  Future<void> check(int total) async {
    final activity = await RelayActivity.load(repo, day);
    expect(activity.steps, total);
    final history = await repo.getDaySteps(day);
    expect(history['day_source'], 'strap_counter');
    final spans = (history['spans'] as List).cast<Map>();
    expect(spans.fold<int>(0, (sum, s) => sum + (s['steps'] as int)), total);
    final detail = await DayStepsData.history(repo, day, bandLabel: 'Gen5');
    expect(detail.dayTotal, activity.steps);
    expect(detail.spans.fold<int>(0, (sum, span) => sum + span.steps), total);
    expect(await LocalDb.metricValueOn(day, 'steps'), total);
    final wake = (await LocalDb.wakeDayFeatures(day, kAlgoVersion))!;
    expect(jsonDecode(wake['payload_json'] as String)['steps'], total);
    final kcal = activity.energyAt(DateTime(2026, 10, 7, 12), app.user).activeKcal;
    expect(kcal, closeTo(total * 75 * 0.00034, 1e-8));
    await until(() => exporter.lastExport != null, what: 'authorized export');
    expect(await exporter.lastExport, 1);
    for (final key in ['steps', 'active_energy']) {
      expect(await LocalDb.getCursor('health_apple_digest:$key:$day'), isNotEmpty);
    }
    expect(await LocalDb.getCursor(unrelated), 'preserved');
    final samples = (saves.single['samples'] as List).cast<Map>();
    expect(samples.singleWhere((s) => s['type'] == 'steps')['value'], total);
    expect(samples.singleWhere((s) => s['type'] == 'active_energy')['value'], kcal);
    await until(() => !app.deriving, what: 'scheduler retired the pass');
  }

  test('short returns publish committed steps before the next foreground pull', () async {
    final scheduler = app.debugDeriveScheduler;
    engine.foregroundSyncAllowed = false;
    await app.pauseForBackground();
    for (var i = 1; i <= 2; i++) {
      scheduler.setOffloadActive(true);
      await commit(60 + 60 * i, 1075 + 80 * i);
      scheduler.markStoredData();
      await until(() => scheduler.pendingLight);
      await app.openSession();
      await app.pauseForBackground();
      scheduler.setOffloadActive(false);
    }
    expect((await LocalDb.latestSample())!.stepCount, 1235);
    expect((await repo.getDaySteps(day))['day_total'], 75);
    expect(saves, isEmpty);
    final revision = app.insightsRevision.value;
    engine.foregroundSyncAllowed = true;
    final gate = engine.syncGate = Completer<void>();
    try {
      await app.openSession();
      await until(() => engine.count('runSync') == 1);
      await check(235);
      expect(app.insightsRevision.value, greaterThan(revision));
    } finally {
      engine.syncScript.add(SyncReport(0, 0, true));
      gate.complete();
      await settleMs();
    }
  });

  test('a fresh automatic pull publishes before another visit is needed', () async {
    engine.onRunSync = () async {
      app.debugDeriveScheduler.setOffloadActive(true);
      await commit(120, 1155);
      app.debugDeriveScheduler.setOffloadActive(false);
    };
    await app.foregroundCatchUp();
    await check(155);
  });

  test('changing the interval during capture preserves the pending day', () async {
    final scheduler = app.debugDeriveScheduler;
    scheduler.setOffloadActive(true);
    await commit(120, 1155);
    await scheduler.publishStoredData();
    expect(await app.setBackgroundSyncInterval(BackgroundSyncInterval.one), isTrue);
    await app.pauseForBackground();
    scheduler.setOffloadActive(false);
    await Prefs.reload();
    expect(app.backgroundSyncInterval, BackgroundSyncInterval.one);
    expect((await DayStepsData.history(repo, day, bandLabel: 'Gen5')).dayTotal, 75);
    expect(saves, isEmpty);
    engine.foregroundSyncAllowed = false;
    await app.openSession();
    await check(155);
    expect(await LocalDb.computeJobs(), isEmpty);
  });

  test('capture can end before the stored job reaches the queue snapshot', () async {
    final scheduler = app.debugDeriveScheduler;
    scheduler.setOffloadActive(true);
    await commit(120, 1155);
    scheduler.markStoredData();
    scheduler.setOffloadActive(false);
    await until(() => exporter.lastExport != null, within: const Duration(seconds: 3));
    await check(155);
    expect(await LocalDb.computeJobs(), isEmpty);
  });

  test('a short resume updates today without consuming a queued full sweep', () async {
    await app.pauseForBackground();
    await commit(120, 1155);
    app.debugDeriveScheduler.requestHeavy();
    await until(() => app.debugDeriveScheduler.pendingHeavy);
    engine.foregroundSyncAllowed = false;
    await app.openSession();
    await app.pauseForBackground();
    await check(155);
    final job = (await LocalDb.computeJobs()).single;
    expect(job['type'], 'derive_heavy');
    expect(job['state'], 'queued');
    expect(job['attempts'], 0);
  });

  test('a reset during a sync cannot enqueue work on the new store', () async {
    engine.onRunSync = () async {
      ResetGate.enter();
      ResetGate.leave();
    };
    await app.syncNow();
    expect(await LocalDb.computeJobs(), isEmpty);
    expect(saves, isEmpty);
  });

  test('a pause finishing after resume cannot hold the next sync', () async {
    engine.foregroundSyncAllowed = false;
    final pause = app.pauseForBackground();
    await app.openSession();
    await pause;
    expect(engine.only('setBackground').last, 'setBackground:false');
    await commit(120, 1155);
    await app.syncNow();
    await check(155);
  });

  test('a transfer starting at claim notification defers without an attempt', () async {
    final scheduler = app.debugDeriveScheduler;
    void interrupt() {
      if (scheduler.running && !scheduler.offloadActive) {
        app.removeListener(interrupt);
        scheduler.setOffloadActive(true);
      }
    }
    app.addListener(interrupt);
    await commit(120, 1155);
    await app.syncNow();
    expect(scheduler.offloadActive, isTrue);
    expect(saves, isEmpty);
    expect((await repo.getDaySteps(day))['day_total'], 75);
    final deferred = (await LocalDb.computeJobs()).single;
    expect(deferred['state'], 'queued');
    expect(deferred['attempts'], 0);
    scheduler.setOffloadActive(false);
    await until(() => exporter.lastExport != null);
    await check(155);
    expect(await LocalDb.computeJobs(), isEmpty,
        reason: 'the deferred manual job must finish once on release');
  });

  test('a manual request while paused never opens the background gate', () async {
    await app.pauseForBackground();
    await commit(120, 1155);
    app.debugDeriveScheduler.markStoredData();
    await until(() => app.derivePending);
    await app.syncNow();
    expect(engine.count('requestForegroundSync'), 0);
    expect((await repo.getDaySteps(day))['day_total'], 75);
    expect(saves, isEmpty);
    engine.foregroundSyncAllowed = false;
    await app.openSession();
    await check(155);
  });

  test('pausing mid-pass leaves the heavy rescan for foreground recovery', () async {
    var rescans = 0;
    app.debugDeriveRun = (_, {heavy = false, onDayDone}) async {
      await app.pauseForBackground();
      return 1;
    };
    app.debugRescanRecent = (_) async => ++rescans;
    await app.syncNow();
    expect(rescans, 0);
    final deferred = (await LocalDb.computeJobs()).single;
    expect(deferred['state'], 'queued');
    expect(deferred['attempts'], 0);
    expect(saves, isEmpty);
    app.debugDeriveRun = null;
    engine.foregroundSyncAllowed = false;
    await app.openSession();
    await check(75);
    await app.syncNow();
    expect(rescans, 1);
    expect(await LocalDb.computeJobs(), isEmpty);
  });

  test('manual sync publishes the new batch once without waiting for settle', () async {
    engine.onRunSync = () async {
      app.debugDeriveScheduler.setOffloadActive(true);
      await commit(120, 1195);
      app.debugDeriveScheduler.setOffloadActive(false);
    };
    await Future.wait([app.syncNow(), app.syncNow()]);
    expect(engine.count('runSync'), 1);
    expect((await LocalDb.latestSample())!.stepCount, 1195);
    await check(195);
    final receipt = await LocalDb.getCursor('health_apple_digest:steps:$day');
    await LocalDb.close();
    expect((await repo.getDaySteps(day))['day_total'], 195);
    expect((await LocalDb.latestSample())!.stepCount, 1195);
    exporter.lastExport = null;
    await app.syncNow();
    expect(await exporter.lastExport, 0);
    expect(await LocalDb.getCursor('health_apple_digest:steps:$day'), receipt);
    expect(await LocalDb.getCursor(unrelated), 'preserved');
    expect(saves, hasLength(1));
  });
}
