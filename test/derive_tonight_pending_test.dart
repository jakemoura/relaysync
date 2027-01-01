// A day old enough to finalize, whose next day has not stored its window yet
// in the same pass, is held: not finalized and not recorded as unchanged, so
// the next pass reads tonight's window and locks the day then. The hold is
// forced through the test seam rather than by racing two workers.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/ed2a_recalc_fixture.dart' show edRows;
import 'support/synthetic_day.dart';

const _profile = Profile(ageYears: 32, weightKg: 72, heightCm: 176, sex: 'm');

// Three days of data: the day before the first is old enough to finalize on
// the first pass.
final _days = [
  for (var i = 0; i < 3; i++) SyntheticDay(DateTime(2026, 7, 13 + i)),
];
const _held = '2026-07-12';

Future<void> _seed(String name, {int? dayCount}) async {
  SharedPreferences.setMockInitialValues({});
  await LocalDb.close();
  LocalDb.dbName = name;
  await databaseFactory.deleteDatabase(
    p.join(await databaseFactory.getDatabasesPath(), name),
  );
  var committed = 0;
  for (final d in _days.take(dayCount ?? _days.length)) {
    for (final (raws, samples) in d.primaryBatches()) {
      final keep = [
        for (var j = 0; j < raws.length; j++)
          if (raws[j].recTs! > committed) j,
      ];
      if (keep.isEmpty) continue;
      await LocalDb.commitSyncBatch(
        [for (final j in keep) raws[j]],
        [for (final j in keep) samples[j]],
        deviceFamily: 'gen4',
      );
      committed = raws[keep.last].recTs!;
    }
  }
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  tearDown(() async {
    DerivationEngine.debugHoldTonight = {};
    DerivationEngine.debugSecondHalfHook = null;
    await LocalDb.close();
  });

  test('a later day counts the edited night only after Undo', () async {
    await _seed('derive_sleep_edit_baselines.db', dayCount: 1);
    const night = '2026-07-13';
    const later = '2026-07-17';
    final noon = SyntheticDay.sec(DateTime(2026, 7, 17, 12));
    await edRows(noon, noon + 1, hr: 72);
    final engine = DerivationEngine();
    await engine.run(_profile, force: true);
    const keys = ['resting_hr', 'hrv', 'resp'];
    Future<Map> baselines(String date) async {
      final row = (await LocalDb.dayResult(date))!;
      return jsonDecode(row['payload_json'] as String)['baselines'] as Map;
    }

    final original = await baselines(night);
    for (final key in keys) {
      expect(original[key]['value'], isNotNull, reason: key);
    }
    // Tomorrow has input but no window yet. The early edit must not finalize
    // the night before tomorrow's worker has had a chance to run.
    final tomorrow = SyntheticDay.sec(DateTime(2026, 7, 14, 12));
    await edRows(tomorrow, tomorrow + 1, hr: 72);
    for (final undo in [false, true]) {
      final planned = <int>[];
      final finished = <String>[];
      await engine.run(
        _profile,
        force: true,
        editedDays: {night},
        beforeDerive: () => undo
            ? LocalDb.deleteSleepOverride(night)
            : LocalDb.putSleepOverride(
                dayId: night,
                onsetTs: SyntheticDay.sec(_days.first.sleepOnset),
                offsetTs: SyntheticDay.sec(_days.first.sleepOffset),
                source: 'rejected',
              ),
        onDaysPlanned: planned.add,
        onDayDone: (day, index, total) => finished.add(day),
      );
      expect(engine.lastRunError, isNull);
      expect(planned, [finished.length]);
      expect(finished.toSet(), hasLength(finished.length));
      expect(finished, containsAll([night, later]));
      await LocalDb.close();
      if (!undo) {
        expect(finished, contains('2026-07-14'));
        expect(await LocalDb.finalizedDayIds(kAlgoVersion), isNot(contains(night)));
      }
      final next = await baselines(later);
      for (final key in keys) {
        expect(next[key]['n_valid'], undo ? 1 : 0, reason: '$key undo=$undo');
        expect(next[key]['baseline'], undo ? original[key]['value'] : null,
            reason: '$key undo=$undo');
      }
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test(
    'a held day is neither finalized nor fingerprinted, then settles',
    () async {
      await _seed('derive_tonight_pending.db');

      // Two held passes: the second derives from unchanged inputs, which is
      // where a fingerprint would be recorded and the day skipped for good.
      DerivationEngine.debugHoldTonight = {_held};
      for (var i = 0; i < 2; i++) {
        await DerivationEngine().run(_profile, heavy: true);
        expect(await LocalDb.dayResult(_held), isNotNull);
        expect(
          await LocalDb.finalizedDayIds(kAlgoVersion),
          isNot(contains(_held)),
          reason: 'held pass $i',
        );
        expect(
          await LocalDb.deriveFingerprint(_held),
          isNull,
          reason: 'held pass $i',
        );
      }

      DerivationEngine.debugHoldTonight = {};
      await DerivationEngine().run(_profile, heavy: true);
      expect(await LocalDb.finalizedDayIds(kAlgoVersion), contains(_held));
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'a failed second half does not carry a finalized row past the hold',
    () async {
      await _seed('derive_tonight_pending_recovery.db');
      // A cold first pass may legitimately hold the day (the next day's
      // window can land after it in the same pass), so a second pass is what
      // guarantees the finalized row this test starts from.
      await DerivationEngine().run(_profile, heavy: true);
      await DerivationEngine().run(_profile, heavy: true);
      expect(await LocalDb.finalizedDayIds(kAlgoVersion), contains(_held));

      // Re-derived (forced) while held, with its second half failing: the
      // recovery path carries the complete finalized row forward, and must not
      // carry the lock with it.
      DerivationEngine.debugHoldTonight = {_held};
      DerivationEngine.debugSecondHalfHook = (day) async {
        if (day == _held) throw StateError('second half down');
      };
      await DerivationEngine().runDays(_profile, {_held}, force: true);
      expect(
        await LocalDb.finalizedDayIds(kAlgoVersion),
        isNot(contains(_held)),
      );
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
  test(
    'a tonight hold releases the timezone hold, a failed second half keeps it',
    () async {
      await _seed('derive_tonight_pending_tz.db');
      final db = await LocalDb.instance;
      Future<Object?> guard() async =>
          (await LocalDb.baseline('tz_travel_guard'))?['payload_json'];
      Future<void> clear() => db.delete('baselines',
          where: 'key = ?', whereArgs: ['tz_travel_guard']);

      await clear();
      DerivationEngine.debugHoldTonight = {_held};
      await DerivationEngine().run(_profile, force: true);
      expect(await guard(), isNotNull);

      await clear();
      DerivationEngine.debugHoldTonight = {};
      DerivationEngine.debugFailSecondHalfDays = {_held};
      try {
        await DerivationEngine().run(_profile, force: true);
      } finally {
        DerivationEngine.debugFailSecondHalfDays = {};
      }
      expect(await guard(), isNull);
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
