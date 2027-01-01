import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/csv_export.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/manual_export.dart';
import 'package:openstrap_edge/import/own_export_import.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/sync/reset_gate.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/failing_preferences_store.dart';
import 'backup_support.dart';

const _profile = 'local_profile_json';

// Carry only persisted preferences into a fresh isolate, not the live guard.
Future<String> _coldExport(Map<String, Object> stored, String dir) =>
    Isolate.run(() async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      SharedPreferences.setMockInitialValues(stored);
      databaseFactory = databaseFactoryFfiNoIsolate;
      return exportSettingsCopy(into: Directory(dir));
    });

class _PendingSave extends FailingPreferencesStore {
  _PendingSave(super.delegate, this.writeFirst) : super(key: _profile);

  final bool writeFirst;
  bool refuseRollback = false;
  bool refuseMarker = false;
  final started = Completer<void>();
  final answer = Completer<bool>();

  @override
  Future<bool> setValue(String type, String name, Object value) async {
    if (refuseMarker && name == 'flutter.${Prefs.backupProfileUnconfirmed}') {
      return false;
    }
    if (name != 'flutter.$_profile') {
      return delegate.setValue(type, name, value);
    }
    if (started.isCompleted) {
      if (refuseRollback) return false;
      return delegate.setValue(type, name, value);
    }
    if (writeFirst) await delegate.setValue(type, name, value);
    started.complete();
    final accepted = await answer.future;
    if (accepted && !writeFirst) await delegate.setValue(type, name, value);
    return accepted;
  }

  @override
  Future<bool> remove(String key) => delegate.remove(key);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late BackupEnv env;
  late AppState app;

  setUpAll(() async => env = await BackupEnv.create('profile_backup_$pid.db'));
  tearDownAll(() async => env.dispose());
  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await env.wipe();
    await setPrefs({
      'health_sync': true,
      'health_share_active_energy': true,
      'health_share_basal_energy': true,
      'clock_format': '24h',
    });
    await Prefs.reload();
    app = AppState.forTesting();
    addTearDown(app.dispose);
  });

  _PendingSave hold(bool writeFirst) {
    final original = SharedPreferencesStorePlatform.instance;
    final store = _PendingSave(original, writeFirst);
    SharedPreferencesStorePlatform.instance = store;
    addTearDown(() {
      if (!store.answer.isCompleted) store.answer.complete(false);
      SharedPreferencesStorePlatform.instance = original;
    });
    return store;
  }

  Future<AppState> restart() async {
    await setPrefs(await allPrefs());
    await Prefs.reload();
    final fresh = AppState.forTesting();
    fresh.debugRefreshActivityReviews = (_) async => true;
    addTearDown(() async {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      fresh.dispose();
    });
    await fresh.debugInit();
    expect(fresh.initialized, isTrue, reason: fresh.initError);
    return fresh;
  }

  Future<void> check(String path, num? weight) async {
    final rows = (await exportedPrefs(path))!;
    expect(rows['clock_format'], ('string', '24h'));
    expect(rows.containsKey(Prefs.backupProfileUnconfirmed), isFalse);
    expect(rows.keys.where((k) => k.startsWith('health_')), isEmpty);
    if (weight == null) {
      expect(rows.containsKey(_profile), isFalse);
    } else {
      expect(jsonDecode(rows[_profile]!.$2), {'weight_kg': weight});
    }
  }

  for (final writeFirst in [false, true]) {
    test(
      'refused edit stays out of all exports, write first: $writeFirst',
      () async {
        await env.seedData();
        await app.updateProfile({'weight_kg': 80, 'repro_state': 'cycling'});
        final store = hold(writeFirst);
        final refused = expectLater(
          app.updateProfile({'weight_kg': 71.5}),
          throwsStateError,
        );
        await store.started.future;
        final String settings;
        try {
          settings = await exportSettingsCopy(into: env.root);
          final prefs = await SharedPreferences.getInstance();
          expect(jsonDecode(prefs.getString(_profile)!)['weight_kg'], 80);
          await check(settings, 80);
          // An unrelated reader may have reloaded the optimistic platform value.
          await prefs.reload();
          await check(await LocalDb.exportCopy(), 80);
          final csv = await exportSettingsCsv();
          await check(await settingsCsvToBackupDb(csv!, env.root), 80);
        } finally {
          store.answer.complete(false);
          await refused;
        }
        await app.updateProfile({'weight_kg': 72});
        await check(await exportSettingsCopy(into: env.root), 72);
        await env.wipe();
        await LocalDb.importFromDbFile(settings);
        final restored = await allPrefs();
        expect(jsonDecode(restored[_profile] as String), {'weight_kg': 80});
        expect(restored.keys.where((k) => k.startsWith('health_')), isEmpty);
        await check(await exportSettingsCopy(into: env.root), 80);
      },
    );
  }

  test('refusing the first profile leaves no profile in the backup', () async {
    final store = hold(true);
    final refused = expectLater(
      app.updateProfile({'weight_kg': 71.5}),
      throwsStateError,
    );
    await store.started.future;
    try {
      await Prefs.reload();
      await check(await exportSettingsCopy(into: env.root), null);
    } finally {
      store.answer.complete(false);
      await refused;
    }
    await check(await exportSettingsCopy(into: env.root), null);
    await app.updateProfile({'weight_kg': 72});
    await check(await exportSettingsCopy(into: env.root), 72);
  });

  test(
    'accepted edit replaces the previous profile only after acknowledgement',
    () async {
      await app.updateProfile({'weight_kg': 80});
      final store = hold(true);
      final accepted = app.updateProfile({'weight_kg': 71.5});
      await store.started.future;
      try {
        await Prefs.reload();
        await check(await exportSettingsCopy(into: env.root), 80);
        await expectLater(
          _coldExport(await allPrefs(), env.root.path),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('Profile save unconfirmed'),
            ),
          ),
        );
      } finally {
        store.answer.complete(true);
        await accepted;
      }
      await check(await exportSettingsCopy(into: env.root), 71.5);
    },
  );

  test('a refused marker never authorizes a profile write on retry', () async {
    await app.updateProfile({'weight_kg': 80});
    final store = hold(true)..refuseMarker = true;
    store.answer.complete(true);
    for (final weight in [71.5, 72]) {
      await expectLater(
        app.updateProfile({'weight_kg': weight}),
        throwsStateError,
      );
    }
    expect(store.started.isCompleted, isFalse);
    await check(await _coldExport(await allPrefs(), env.root.path), 80);
    store.refuseMarker = false;
    await app.updateProfile({'weight_kg': 73});
    await check(await _coldExport(await allPrefs(), env.root.path), 73);
  });

  test('failed rollback stays guarded across reload and retry', () async {
    await app.updateProfile({'weight_kg': 80, 'repro_state': 'cycling'});
    final store = hold(true)..refuseRollback = true;
    final rejected = expectLater(
      app.updateProfile({'weight_kg': 71.5}),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          'profile rollback was refused',
        ),
      ),
    );
    await store.started.future;
    store.answer.complete(false);
    await rejected;
    await Prefs.reload();
    await check(await exportSettingsCopy(into: env.root), 80);
    await expectLater(
      _coldExport(await allPrefs(), env.root.path),
      throwsStateError,
    );
    await expectLater(app.updateProfile({'name': 'Fixture'}), throwsStateError);
    expect(
      (await allPrefs())[Prefs.backupProfileUnconfirmed],
      unorderedEquals(['weight_kg', 'name']),
    );
    await check(await exportSettingsCopy(into: env.root), 80);
    store.refuseRollback = false;
    await app.updateProfile({'weight_kg': 73});
    await check(await _coldExport(await allPrefs(), env.root.path), 73);
  });

  test(
    'fresh startup and unrelated edits never adopt a failed rollback',
    () async {
      const choices = {
        'health_sync': false,
        'health_share_active_energy': true,
        'health_share_basal_energy': false,
        'consent_telemetry': false,
        'consent_health_data': false,
        'update_checks_enabled': false,
      };
      await setPrefs(choices);
      await Prefs.reload();
      const prior = {'weight_kg': 80, 'age': 36, 'repro_state': 'cycling'};
      await app.updateProfile(prior);
      final store = hold(true)..refuseRollback = true;
      final refused = expectLater(
        app.updateProfile({'weight_kg': 71.5}),
        throwsStateError,
      );
      await store.started.future;
      store.answer.complete(false);
      await refused;
      expect(
        jsonDecode((await allPrefs())[_profile] as String)['weight_kg'],
        71.5,
      );

      final fresh = await restart();
      const known = {'age': 36, 'repro_state': 'cycling'};
      expect(fresh.user, known);
      expect(
        jsonDecode((await allPrefs())[_profile] as String)['weight_kg'],
        71.5,
      );
      await fresh.updateProfile({'name': 'Fixture'});
      expect(jsonDecode((await allPrefs())[_profile] as String), {
        ...known,
        'name': 'Fixture',
      });
      await expectLater(
        _coldExport(await allPrefs(), env.root.path),
        throwsStateError,
      );
      await fresh.updateProfile({'weight_kg': 73});
      final path = await _coldExport(await allPrefs(), env.root.path);
      final rows = (await exportedPrefs(path))!;
      expect(jsonDecode(rows[_profile]!.$2), {
        'age': 36,
        'name': 'Fixture',
        'weight_kg': 73,
      });
      expect(rows.containsKey(Prefs.backupProfileUnconfirmed), isFalse);
      final next = await restart();
      expect(next.user, {...prior, 'name': 'Fixture', 'weight_kg': 73});
      final stored = await allPrefs();
      expect(stored.containsKey(Prefs.backupProfileUnconfirmed), isFalse);
      for (final e in choices.entries) {
        expect(stored[e.key], e.value, reason: e.key);
      }
    },
  );

  test(
    'a full form keeps unchanged fields and a blank cannot confirm lost weight',
    () async {
      const known = {
        'age': 36,
        'name': 'Fixture',
        'sex': 'f',
        'height_cm': 175,
      };
      await app.updateProfile({
        ...known,
        'weight_kg': 80,
        'repro_state': 'cycling',
      });
      final store = hold(true)..refuseRollback = true;
      final refused = expectLater(
        app.updateProfile({...known, 'weight_kg': 71.5}),
        throwsStateError,
      );
      await store.started.future;
      final pending = await Prefs.readStored();
      store.answer.complete(false);
      await refused;
      expect(pending[Prefs.backupProfileUnconfirmed], ['weight_kg']);

      final fresh = await restart();
      expect(fresh.user, {...known, 'repro_state': 'cycling'});
      await fresh.updateProfile({
        ...known,
        'name': 'Updated',
        'weight_kg': null,
      });
      await fresh.updateProfile({'step_goal': 9000});
      final stored = await Prefs.readStored();
      expect(stored[Prefs.backupProfileUnconfirmed], ['weight_kg']);
      await expectLater(_coldExport(stored, env.root.path), throwsStateError);
      await fresh.updateProfile({'weight_kg': 72});
      final path = await _coldExport(await Prefs.readStored(), env.root.path);
      await env.wipe();
      await LocalDb.importFromDbFile(path);
      final restored = await allPrefs();
      expect(jsonDecode(restored[_profile] as String), {
        ...known,
        'name': 'Updated',
        'step_goal': 9000,
        'weight_kg': 72,
      });
      expect(restored.keys.where((k) => k.startsWith('health_')), isEmpty);
      expect(restored.containsKey(Prefs.backupProfileUnconfirmed), isFalse);
    },
  );

  test(
    'a late write after reset cannot seed the next profile on startup',
    () async {
      await app.updateProfile({'weight_kg': 80, 'age': 36});
      final store = hold(false);
      final refused = expectLater(
        app.updateProfile({'weight_kg': 71.5}),
        throwsStateError,
      );
      await store.started.future;
      final prefs = await SharedPreferences.getInstance();
      ResetGate.enter();
      try {
        await prefs.clear();
      } finally {
        ResetGate.leave();
      }
      store.answer.complete(true);
      await refused;
      await prefs.setBool('consent_telemetry', false);
      await prefs.setBool('update_checks_enabled', false);
      final fresh = await restart();
      expect(fresh.user, isNull);
      await fresh.updateProfile({'name': 'New'});
      expect(jsonDecode((await allPrefs())[_profile] as String), {
        'name': 'New',
      });
    },
  );

  for (final writeFirst in [false, true]) {
    test('reset invalidates a held save, write first: $writeFirst', () async {
      await app.updateProfile({'weight_kg': 76});
      final before = await exportSettingsCopy(
        into: await env.root.createTemp(),
      );
      await app.updateProfile({'weight_kg': 80});
      final store = hold(writeFirst);
      final rejected = expectLater(
        app.updateProfile({'weight_kg': 71.5}),
        throwsStateError,
      );
      await store.started.future;
      ResetGate.enter();
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove(_profile);
        await prefs.remove(Prefs.backupProfileUnconfirmed);
        store.refuseMarker = true;
      } finally {
        ResetGate.leave();
      }
      try {
        await check(await exportSettingsCopy(into: env.root), null);
      } finally {
        store.answer.complete(!writeFirst);
        await rejected;
      }
      await Prefs.reload();
      expect((await Prefs.readStored()).containsKey(_profile), isFalse,
          reason: 'a late save must not leave the reset profile on disk');
      await check(await exportSettingsCopy(into: env.root), null);
      await check(await _coldExport(await allPrefs(), env.root.path), null);
      await env.wipe();
      await LocalDb.importFromDbFile(before);
      await check(await exportSettingsCopy(into: env.root), 76);
    });
  }
}
