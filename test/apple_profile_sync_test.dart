import 'dart:async';
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/health/health_import_state.dart';
import 'package:openstrap_edge/health/health_profile_import.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'backup/backup_support.dart';
import 'support/app_state_derive_harness.dart' show until;
import 'support/failing_preferences_store.dart';

const _enabled = 'apple_profile_sync_enabled';
const _last = 'apple_profile_sync_last_at_ms';
const _profile = 'local_profile_json';
const _initial = {
  'name': 'Synthetic',
  'weight_kg': 70,
  'height_cm': 171,
  'age': 30,
  'sex': 'm',
  'step_goal': 8100,
  'hr_zone_bounds': [100, 130],
  'track_cycle': true,
};
const _all = HealthProfileSnapshot(
  weightKg: 72.5,
  heightCm: 174,
  ageYears: 31,
  sex: 'f',
);

class _Reader extends HealthProfileImporter {
  _Reader() : super(isApple: true);
  int requests = 0;
  final reads = <DateTime?>[];
  bool allowed = true;
  bool locked = false;
  HealthProfileSnapshot next = _all;
  Completer<void>? held;

  @override
  Future<bool> requestPermission() async {
    requests++;
    return allowed;
  }

  @override
  Future<HealthProfileSnapshot> read({DateTime? now}) async {
    reads.add(now);
    await held?.future;
    if (locked) throw StateError('locked');
    return next;
  }
}

class _App extends AppState {
  _App(_Reader reader) : super.forTesting(healthProfileImporter: reader);
  bool apple = true;
  @override
  bool get healthIsApple => apple;
  int saves = 0;
  @override
  Future<Map<String, dynamic>> updateProfile(
    Map<String, dynamic> fields, {
    int? resetGeneration,
  }) {
    saves++;
    return super.updateProfile(fields, resetGeneration: resetGeneration);
  }
}

class _RefuseOff extends FailingPreferencesStore {
  _RefuseOff(super.delegate) : super(key: _enabled);

  @override
  Future<bool> setValue(String type, String name, Object value) {
    if (name == 'flutter.$key' && value == false) return Future.value(false);
    return delegate.setValue(type, name, value);
  }
}

class _RefuseClear extends FailingPreferencesStore {
  _RefuseClear(super.delegate) : super(key: _enabled);

  @override
  Future<bool> clear() async => false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late BackupEnv env;
  late _Reader reader;
  late _App app;
  final start = DateTime(2026, 8, 15, 18);
  final due = start.add(const Duration(hours: 6));
  setUpAll(
    () async => env = await BackupEnv.create('apple_profile_sync_test.db'),
  );
  tearDownAll(() => env.dispose());
  setUp(() async {
    await env.wipe();
    FlutterSecureStorage.setMockInitialValues({});
    await setPrefs({_profile: jsonEncode(_initial)});
    await Prefs.reload();
    reader = _Reader();
    app = _App(reader)..user = {..._initial};
    addTearDown(app.dispose);
  });

  void refuse(String key) {
    final store = SharedPreferencesStorePlatform.instance;
    SharedPreferencesStorePlatform.instance = FailingPreferencesStore(
      store,
      key: key,
      throws: false,
    );
    addTearDown(() => SharedPreferencesStorePlatform.instance = store);
  }

  test(
    'explicit read updates all four values once, preserving unrelated fields and no scale echo',
    () async {
      expect(app.appleProfileSyncEnabled, isFalse);
      expect(
        await app.refreshProfileFromAppleHealthIfDue(force: true),
        isFalse,
      );
      expect(reader.reads, isEmpty);
      final before = app.insightsRevision.value;
      final result = await withClock(
        Clock.fixed(start),
        app.importProfileFromAppleHealth,
      );
      expect(result.status, AppleProfileImportStatus.updated);
      expect(result.changed, {
        'weight_kg': 72.5,
        'height_cm': 174,
        'age': 31,
        'sex': 'f',
      });
      expect(result.foundFields, ['weight', 'height', 'age', 'sex']);
      expect(result.changedFields, result.foundFields);
      expect(app.user, {..._initial, ...result.changed});
      expect(app.insightsRevision.value, before + 1);
      expect(app.healthSyncEnabled, isFalse);
      expect(app.appleProfileSyncEnabled, isTrue);
      expect(reader.requests, 1);
      expect(reader.reads, [start]);
      final stored = await allPrefs();
      expect(jsonDecode(stored[_profile] as String), app.user);
      expect(stored[_enabled], isTrue);
      expect(stored[_last], start.millisecondsSinceEpoch);
      expect(await lastImportAt(HealthImport.profile), start);
      expect(await lastImportAt(HealthImport.workouts), isNull);
      expect(await (await LocalDb.instance).query('observation'), isEmpty);
      final again = await app.importProfileFromAppleHealth();
      expect(again.status, AppleProfileImportStatus.unchanged);
      expect(again.changed, isEmpty);
      expect(app.saves, 1);
      expect(app.insightsRevision.value, before + 1);
    },
  );

  test(
    'partial snapshot ignores invalid values and preserves local fields',
    () async {
      reader.next = const HealthProfileSnapshot(
        weightKg: double.nan,
        heightCm: 176,
        ageYears: 2000,
        sex: 'other',
      );
      final result = await app.importProfileFromAppleHealth();
      expect(result.foundFields, ['height']);
      expect(result.changed, {'height_cm': 176});
      expect(app.user, {..._initial, 'height_cm': 176});
    },
  );

  test(
    'empty, denied and failed reads never enable or claim an import',
    () async {
      reader.allowed = false;
      expect(
        (await app.importProfileFromAppleHealth()).status,
        AppleProfileImportStatus.permissionDenied,
      );
      expect(reader.reads, isEmpty);
      reader.allowed = true;
      reader.next = const HealthProfileSnapshot(
        weightKg: -2,
        heightCm: 900,
        sex: 'notSet',
      );
      expect(
        (await app.importProfileFromAppleHealth()).status,
        AppleProfileImportStatus.empty,
      );
      reader.locked = true;
      expect(
        (await app.importProfileFromAppleHealth()).status,
        AppleProfileImportStatus.error,
      );
      expect(app.saves, 0);
      expect(app.appleProfileSyncEnabled, isFalse);
      expect((await allPrefs()).keys, [_profile]);
    },
  );

  for (final key in [_enabled, _last, _profile]) {
    test('a refused $key write after mutation never reports success', () async {
      refuse(key);
      final result = await app.importProfileFromAppleHealth();
      expect(result.status, AppleProfileImportStatus.saveFailed);
      expect(app.appleProfileSyncEnabled, isFalse);
      final stored = await allPrefs();
      expect(stored[_enabled], isNot(true));
      expect(stored[_last], isNull);
      expect(stored[HealthImport.profile.key], isNull);
      expect(result.changed.isEmpty, key == _profile);
      expect(app.user, {..._initial, ...result.changed});
    });
  }

  test(
    'periodic birthday and sex updates honor six hours and preserve missing fields',
    () async {
      expect(await app.setAppleProfileSyncEnabled(true), isTrue);
      reader.next = const HealthProfileSnapshot(ageYears: 30);
      expect(await app.refreshProfileFromAppleHealthIfDue(now: start), isTrue);
      expect(app.saves, 0);
      reader.next = const HealthProfileSnapshot(ageYears: 31, sex: 'f');
      expect(
        await app.refreshProfileFromAppleHealthIfDue(
          now: due.subtract(const Duration(milliseconds: 1)),
        ),
        isFalse,
      );
      expect(await app.refreshProfileFromAppleHealthIfDue(now: due), isTrue);
      expect(app.user, {..._initial, 'age': 31, 'sex': 'f'});
      reader.next = const HealthProfileSnapshot(weightKg: 74.1, heightCm: 170);
      expect(
        await app.refreshProfileFromAppleHealthIfDue(now: due, force: true),
        isTrue,
      );
      expect(app.user, {
        ..._initial,
        'age': 31,
        'sex': 'f',
        'weight_kg': 74.1,
        'height_cm': 170,
      });
      expect(reader.reads, [start, due, due]);
      expect(reader.requests, 0);
      expect(app.saves, 2);
    },
  );

  test(
    'locked Health and refused timestamps retry without losing consent',
    () async {
      await app.setAppleProfileSyncEnabled(true);
      await app.refreshProfileFromAppleHealthIfDue(now: start);
      reader.locked = true;
      expect(await app.refreshProfileFromAppleHealthIfDue(now: due), isFalse);
      expect((await allPrefs())[_last], start.millisecondsSinceEpoch);
      reader.locked = false;
      refuse(_last);
      expect(await app.refreshProfileFromAppleHealthIfDue(now: due), isFalse);
      expect((await allPrefs())[_last], start.millisecondsSinceEpoch);
      expect(app.appleProfileSyncEnabled, isTrue);
      expect(await app.refreshProfileFromAppleHealthIfDue(now: due), isTrue);
      expect(reader.reads, [start, due, due, due]);
      expect(reader.requests, 0);
    },
  );

  test(
    'startup restores opt-in independently of writes and coalesces with resume',
    () async {
      final previous = _App(_Reader());
      expect(await previous.setAppleProfileSyncEnabled(true), isTrue);
      previous.dispose();
      await Prefs.setIntAcked(_last, start.millisecondsSinceEpoch);
      await Prefs.reload();
      app.debugRefreshActivityReviews = (_) async => true;
      reader.held = Completer<void>();
      await withClock(Clock.fixed(due), app.debugInit);
      expect(app.initialized, isTrue, reason: app.initError);
      expect(app.healthSyncEnabled, isFalse);
      await until(() => reader.reads.isNotEmpty);
      final first = app.refreshProfileFromAppleHealthIfDue(now: due);
      final second = app.refreshProfileFromAppleHealthIfDue(now: due);
      reader.held!.complete();
      expect(await Future.wait([first, second]), [true, true]);
      expect(reader.requests, 0);
      expect(reader.reads, [due]);
      expect(app.saves, 1);
      expect(await app.refreshProfileFromAppleHealthIfDue(now: due), isFalse);
      // Drain the startup schema check before tearing down its scratch DB.
      await LocalDb.schemaHealth();
    },
  );

  for (final scenario in {
    'stop': false,
    'refused stop': true,
    'refused opt-in': false,
    'refused opt-in and rollback': true,
    'unconfirmed flag': true,
    'refused preferences clear during reset': true,
  }.entries) {
    test('cold launch blocks automatic reads after ${scenario.key}', () async {
      final store = SharedPreferencesStorePlatform.instance;
      try {
        if (scenario.key == 'unconfirmed flag') {
          expect(await Prefs.setBoolAcked(_enabled, true), isTrue);
        } else if (scenario.key == 'refused preferences clear during reset') {
          expect(await app.setAppleProfileSyncEnabled(true), isTrue);
          SharedPreferencesStorePlatform.instance = _RefuseClear(store);
          await app.resetAllData();
        } else if (scenario.key == 'refused stop' || scenario.key == 'stop') {
          final result = await withClock(
            Clock.fixed(start),
            app.importProfileFromAppleHealth,
          );
          expect(result.status, AppleProfileImportStatus.updated);
          if (scenario.key == 'refused stop') {
            SharedPreferencesStorePlatform.instance = _RefuseOff(store);
          }
          expect(
            await app.setAppleProfileSyncEnabled(false),
            scenario.key == 'stop',
          );
        } else {
          SharedPreferencesStorePlatform.instance = FailingPreferencesStore(
            scenario.key == 'refused opt-in' ? store : _RefuseOff(store),
            key: _enabled,
            throws: false,
          );
          final result = await withClock(
            Clock.fixed(start),
            app.importProfileFromAppleHealth,
          );
          expect(result.status, AppleProfileImportStatus.saveFailed);
        }
      } finally {
        SharedPreferencesStorePlatform.instance = store;
      }
      final before = await Prefs.readStored();
      expect(before[_enabled], scenario.value);
      await LocalDb.close();
      await Prefs.reload();
      final next = _Reader()..next = const HealthProfileSnapshot(weightKg: 74);
      final cold = _App(next)..debugRefreshActivityReviews = (_) async => true;
      addTearDown(cold.dispose);
      await withClock(Clock.fixed(due), cold.debugInit);
      expect(cold.initialized, isTrue, reason: cold.initError);
      await LocalDb.schemaHealth();
      expect(next.reads, isEmpty);
      expect(cold.appleProfileSyncEnabled, isFalse);
      expect(
        await cold.refreshProfileFromAppleHealthIfDue(force: true),
        isFalse,
      );
      expect(next.requests, 0);
      expect(cold.saves, 0);
      final after = await Prefs.readStored();
      expect(after[_profile], before[_profile]);
      expect(after[_last], before[_last]);
      expect(await cold.setAppleProfileSyncEnabled(false), isTrue);
      expect(
        await cold.refreshProfileFromAppleHealthIfDue(force: true),
        isFalse,
      );
      expect(next.reads, isEmpty);
      expect(
        (await cold.importProfileFromAppleHealth()).status,
        AppleProfileImportStatus.updated,
      );
      expect(next.requests, 1);
      expect(cold.appleProfileSyncEnabled, isTrue);
      expect(cold.user?['weight_kg'], 74);
    });
  }

  test('a refused confirmation cannot publish the opt-in', () async {
    final db = await LocalDb.instance;
    await db.execute('''
      CREATE TEMP TRIGGER refuse_confirmation BEFORE INSERT ON sync_cursor
      WHEN NEW.name = '${LocalDb.kProfileSyncConfirmed}'
      BEGIN SELECT RAISE(ABORT, 'confirmation refused'); END
    ''');
    final result = await app.importProfileFromAppleHealth();
    expect(result.status, AppleProfileImportStatus.saveFailed);
    expect(app.appleProfileSyncEnabled, isFalse);
    expect((await Prefs.readStored())[_enabled], isFalse);
    expect((await Prefs.readStored())[_last], isNull);
    expect(await app.refreshProfileFromAppleHealthIfDue(force: true), isFalse);
    expect(reader.reads, hasLength(1));
  });

  test(
    'resume rechecks confirmation even if the app still holds true',
    () async {
      expect(await app.setAppleProfileSyncEnabled(true), isTrue);
      await LocalDb.deleteCursor(LocalDb.kProfileSyncConfirmed);
      expect(
        await app.refreshProfileFromAppleHealthIfDue(force: true),
        isFalse,
      );
      expect(reader.reads, isEmpty);
      expect(reader.requests, 0);
      expect(app.saves, 0);
    },
  );

  test('disposal does not discard a queued withdrawal', () async {
    final previous = _App(reader);
    expect(await previous.setAppleProfileSyncEnabled(true), isTrue);
    final stopping = previous.setAppleProfileSyncEnabled(false);
    previous.dispose();
    await stopping;
    expect((await Prefs.readStored())[_enabled], isFalse);
    expect(await LocalDb.getCursor(LocalDb.kProfileSyncConfirmed), isNull);
  });

  test(
    'withdrawal interrupts a held read and leaves the local profile alone',
    () async {
      await app.setAppleProfileSyncEnabled(true);
      reader.held = Completer<void>();
      final read = app.refreshProfileFromAppleHealthIfDue(now: start);
      await until(() => reader.reads.isNotEmpty);
      expect(await app.setAppleProfileSyncEnabled(false), isTrue);
      reader.held!.complete();
      expect(await read, isFalse);
      expect(
        await app.refreshProfileFromAppleHealthIfDue(force: true),
        isFalse,
      );
      expect((await allPrefs())[_enabled], isFalse);
      expect(app.user, _initial);
      expect(app.saves, 0);
      expect(reader.reads, [start]);
      expect(reader.requests, 0);
    },
  );

  test(
    'failed withdrawal reports failure but blocks more reads until retry',
    () async {
      await app.setAppleProfileSyncEnabled(true);
      final store = SharedPreferencesStorePlatform.instance;
      addTearDown(() => SharedPreferencesStorePlatform.instance = store);
      SharedPreferencesStorePlatform.instance = _RefuseOff(store);
      expect(await app.setAppleProfileSyncEnabled(false), isFalse);
      expect((await allPrefs())[_enabled], isTrue);
      expect(app.appleProfileSyncEnabled, isTrue);
      expect(
        await app.refreshProfileFromAppleHealthIfDue(force: true),
        isFalse,
      );
      expect(reader.reads, isEmpty);
      SharedPreferencesStorePlatform.instance = store;
      expect(await app.setAppleProfileSyncEnabled(false), isTrue);
      expect(app.appleProfileSyncEnabled, isFalse);
    },
  );

  test('disposal drops a late response without saving or enabling', () async {
    final pendingApp = _App(reader);
    reader.held = Completer<void>();
    final read = pendingApp.importProfileFromAppleHealth();
    await until(() => reader.reads.isNotEmpty);
    pendingApp.dispose();
    reader.held!.complete();
    expect((await read).status, AppleProfileImportStatus.error);
    expect(pendingApp.saves, 0);
    expect((await allPrefs()).keys, [_profile]);
  });

  test(
    'reset clears both keys and a late explicit response cannot restore them',
    () async {
      await app.importProfileFromAppleHealth();
      reader.held = Completer<void>();
      final read = app.importProfileFromAppleHealth();
      await until(() => reader.reads.length == 2);
      await app.resetAllData();
      reader.held!.complete();
      expect((await read).status, AppleProfileImportStatus.error);
      expect(app.appleProfileSyncEnabled, isFalse);
      expect(app.user, isNull);
      expect(await LocalDb.getCursor(LocalDb.kProfileSyncConfirmed), isNull);
      final stored = await allPrefs();
      for (final key in [_enabled, _last, _profile, HealthImport.profile.key]) {
        expect(stored, isNot(contains(key)));
      }
      expect(
        await app.refreshProfileFromAppleHealthIfDue(force: true),
        isFalse,
      );
    },
  );

  test('non-Apple hosts never request, read or store consent', () async {
    app.apple = false;
    expect(
      (await app.importProfileFromAppleHealth()).status,
      AppleProfileImportStatus.unsupported,
    );
    expect(await app.setAppleProfileSyncEnabled(true), isFalse);
    expect(await app.refreshProfileFromAppleHealthIfDue(force: true), isFalse);
    expect(reader.reads, isEmpty);
    expect(reader.requests, 0);
  });

  test(
    'each actual body change refreshes insights, not names or identical values',
    () async {
      var revision = app.insightsRevision.value;
      for (final change in [
        {'weight_kg': 75},
        {'height_cm': 175},
        {'age': 31},
        {'sex': 'f'},
      ]) {
        await app.updateProfile(change);
        expect(app.insightsRevision.value, ++revision);
        await app.updateProfile(change);
        expect(app.insightsRevision.value, revision);
      }
      await app.updateProfile({'name': 'Renamed'});
      expect(app.insightsRevision.value, revision);
    },
  );
}
