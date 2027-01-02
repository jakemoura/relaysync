import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/sync/paired_device.dart';
import 'support/app_state_sync_harness.dart';
import 'support/ed2a_recalc_fixture.dart' show edProfile;
import 'support/synthetic_day.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final day = todayLabel();
  final morningClock = Clock.fixed(DateTime.parse('${day}T08:00:00'));
  test(
    'automatic foreground sync: early wake then longer sleep and replay',
    () => withClock(morningClock, () async {
      const name = 'relay_overnight_sync.db';
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      await deriveDbSetUp(name);
      final engine = SyncFakeEngine()..link = true;
      final repo = LocalRepositoryImpl(getProfileMap: () => edProfile.toMap());
      final app = AppState.forTesting(engine: engine)
        ..paired = PairedDevice(kRemoteId, kSerial, generation: 'gen4')
        ..user = edProfile.toMap()
        ..repo = repo;
      engine.wire(app);
      addTearDown(() async {
        app.dispose();
        await deriveDbTearDown(name);
        debugDefaultTargetPlatformOverride = null;
      });
      final date = DateTime.parse(day);
      final morning = SyntheticDay(date);
      final extended = SyntheticDay(date, wakeShiftMin: 30);
      final first = SyntheticDay(date, wakeShiftMin: -40);
      final edge = SyntheticDay.sec(DateTime.parse('${day}T07:15:00')) - 1;
      final quarterHours = (edge + 1 - SyntheticDay.sec(morning.start)) ~/ 900;
      await LocalDb.setCursor('unrelated', 'intact');
      Future<Map> sync(
        SyntheticDay truth,
        int end, {
        int start = 0,
        bool interrupted = false,
      }) async {
        final revision = app.insightsRevision.value;
        engine.onRunSync = () async {
          app.debugDeriveScheduler.setOffloadActive(true);
          try {
            final batches = truth.primaryBatches(batch: 900).take(end);
            for (final (raw, points) in batches.skip(start)) {
              await LocalDb.commitSyncBatch(raw, points, deviceFamily: 'gen4');
            }
            final frontier = await LocalDb.healthPrimaryEdge(
              await LocalDb.instance,
            );
            if (!interrupted) {
              await LocalDb.noteDrainedEmpty(
                atSec: frontier!,
                frontierSec: frontier,
              );
            }
          } finally {
            app.debugDeriveScheduler.setOffloadActive(false);
          }
        };
        await app.foregroundCatchUp();
        await until(
          () => app.insightsRevision.value > revision && !app.deriving,
          within: const Duration(seconds: 60),
        );
        final row = (await LocalDb.dayResult(day))!;
        final b = jsonDecode(row['payload_json']) as Map;
        final t = await repo.getToday();
        final w = b['sleep']?['window']?['value'];
        expect(row['finalized'], 0);
        if (end == quarterHours - 1 || interrupted) {
          if (!interrupted) {
            expect(w['offset_ms'], b['data_edge_sec'] * 1000);
          } else {
            expect(b['health_sleep_disputed'], true);
            expect(b['health_sleep_proof'], isNull);
          }
          expect(t['status']['recovery_state'], 'night_in_progress');
          expect(t['sleep_window_provisional'], isNull);
        } else {
          expect(b['health_sleep_proof'], isNotNull);
          expect(b['health_sleep_disputed'], isNot(true));
          expect(t['status']['recovery_state'], 'provisional');
          expect(t['sleep_window_provisional'], w);
        }
        expect(t['hrv_provisional']['rmssd'], b['scalars']['rmssd']);
        expect(
          t['daily']['resting_hr_provisional']['value'],
          b['scalars']['rhr'].round(),
        );
        expect(await LocalDb.headlinePinFor(day), isNull);
        expect(await LocalDb.getCursor('unrelated'), 'intact');
        return t;
      }

      final short = await sync(first, quarterHours - 3);
      final cutoff = await sync(morning, quarterHours - 1);
      expect(
        cutoff['sleep_provisional']['duration_min']['value'],
        greaterThan(short['sleep_provisional']['duration_min']['value']),
      );
      await sync(
        morning,
        quarterHours,
        start: quarterHours - 1,
        interrupted: true,
      );
      await LocalDb.close();
      // The interrupted pass kept the bank. Once the drain completes, all
      // original seconds are still present and the shorter result is real.
      final refined = await sync(
        morning,
        quarterHours,
        start: quarterHours - 1,
      );
      expect(
        refined['sleep_provisional']['duration_min']['value'],
        lessThan(cutoff['sleep_provisional']['duration_min']['value']),
      );
      expect(refined['end_sleep_proof'], isNotEmpty);
      final continuation = await sync(
        extended,
        quarterHours + 2,
        start: quarterHours - 1,
      );
      expect(continuation['sleep_window_provisional'], isNotNull);
      final longer = await sync(
        extended,
        quarterHours + 2,
        start: quarterHours - 2,
      );
      expect(
        longer['sleep_provisional']['duration_min']['value'],
        greaterThan(cutoff['sleep_provisional']['duration_min']['value']),
      );
      expect(
        longer['sleep_window_provisional']['offset_ms'],
        greaterThan(short['sleep_window_provisional']['offset_ms']),
      );
      expect(
        longer['sleep_provisional']['duration_min']['value'],
        greaterThan(short['sleep_provisional']['duration_min']['value']),
      );
      expect(
        await LocalDb.healthPrimaryEdge(await LocalDb.instance),
        edge + 1800,
      );
      final repeated = await sync(
        extended,
        quarterHours + 2,
        start: quarterHours + 1,
      );
      await LocalDb.close();
      final reopened = await repo.getToday();
      for (final key in [
        'sleep_window_provisional',
        'sleep_provisional',
        'hrv_provisional',
      ]) {
        expect(repeated[key], longer[key]);
        expect(reopened[key], repeated[key]);
      }
    }),
    timeout: const Timeout(Duration(minutes: 4)),
  );
}
