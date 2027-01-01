import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/health/health_export.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/relay_sleep_history.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/app_state_derive_harness.dart' show deriveDbSetUp, deriveDbTearDown;
import 'support/ed2a_recalc_fixture.dart' show edProfile, edRows;
import 'support/synthetic_day.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const db = 'relay_sleep_recovery_synthetic.db';
  setUp(() => deriveDbSetUp(db));
  tearDown(() => deriveDbTearDown(db));

  test(
    'retained night survives rejection, restart and undo without replaying Health writes',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      SharedPreferences.setMockInitialValues({kHealthSyncPref: true});
      const day = '2026-07-30';
      final truth = SyntheticDay(DateTime.parse(day));
      for (final (raws, samples) in truth.primaryBatches()) {
        await LocalDb.commitSyncBatch(raws, samples, deviceFamily: 'gen4');
      }
      // Settled, but still inside retention even after the edit forces a full pass.
      final edge = SyntheticDay.sec(DateTime(2026, 8, 2));
      await edRows(edge, edge + 1);
      expect(await DerivationEngine().runDays(edProfile, {day}), 1);
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel('openstrap/health_auth');
      final saves = <Map>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'writeStatus') {
          return [
            {'type': 'sleep', 'status': 'authorized'},
          ];
        }
        expect(call.method, 'saveVitals');
        saves.add(call.arguments as Map);
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      Future<Map> sync() async {
        await HealthExporter.shared.debugRunLocked(() async {});
        final exporter = HealthExporter(isApple: true);
        saves.clear();
        await exporter.exportAll();
        await exporter.exportAll(forceRetry: true);
        expect(saves, hasLength(1));
        expect(saves.single['day'], day);
        return saves.single;
      }

      LocalRepositoryImpl repo() => LocalRepositoryImpl(getProfileMap: () => null);
      final original = (await sync())['sleep'] as Map;
      final app = AppState.forTesting()..repo = repo();
      final night = await app.repo!.getSleepHistoryNight(day);
      expect(await sleepRecovery(app, day), SleepRecovery.automatic);
      await app.rejectSleep(day);
      final removed = await sync();
      expect(removed['sleepRejected'], isTrue);
      expect(removed['sleep'], isNull);
      app.dispose();
      await LocalDb.close();
      final restarted = AppState.forTesting()..repo = repo();
      addTearDown(restarted.dispose);
      Future<RelaySleepSession> readNight() async =>
          (await RelaySleepSession.readDay(restarted.repo!, day)).where((r) => !r.nap).single;
      final rejected = await readNight();
      expect(rejected.removed, isTrue);
      expect(await sleepRecovery(restarted, day), SleepRecovery.automatic);
      await restarted.clearSleepOverride(day, guard: (tx) async {
        expect(DerivationEngine.latched, isTrue);
      });
      expect(rejected.restoredBy(await readNight()), isTrue);
      final restored = await sync();
      expect(restored['sleep'], original);
      expect(restored['retire'], isNull);
      await LocalDb.close();
      expect(await repo().getSleepHistoryNight(day), night);
      expect(await LocalDb.getSleepOverride(day), isNull);

      final row = (await LocalDb.dayResult(day))!;
      final payload = jsonDecode(row['payload_json'] as String) as Map;
      payload['health_sleep_disputed'] = true;
      await LocalDb.rewriteDayPayload(day, row['algo_version'] as int, jsonEncode(payload));
      expect(rejected.restoredBy(await readNight()), isFalse);
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test('Undo keeps the rejection if a running pass expires the evening before recalculation', () async {
    const day = '2026-07-30';
    final midnight = SyntheticDay.sec(DateTime.parse(day));
    await edRows(midnight + 43200, midnight + 43201);
    await LocalDb.putSleepOverride(
      dayId: day,
      onsetTs: midnight - 3600,
      offsetTs: midnight + 21600,
      source: 'rejected',
    );
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    final waiting = Completer<void>();
    app.addListener(() {
      if (app.reanalyzing && !waiting.isCompleted) waiting.complete();
    });
    late Future<void> undo;
    await DerivationEngine.whileIdle(() async {
      undo = app.clearSleepOverride(day);
      await waiting.future.timeout(const Duration(seconds: 5));
      await LocalDb.pruneDecodedBeforeRecTs(midnight, cursorName: LocalDb.kDecodedPrunedBeforeCursor);
    });
    await expectLater(undo, throwsA(isA<SleepCorrectionUnavailable>()));
    expect(DerivationEngine.latched, isFalse);
    await LocalDb.close();
    expect((await LocalDb.getSleepOverride(day))?['source'], 'rejected');
  });
}
