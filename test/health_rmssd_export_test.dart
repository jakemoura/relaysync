// Apple Health on the native RMSSD channel and the shared vitals bridge.

import 'dart:async';
import 'dart:convert';
import 'dart:ui' show AppLifecycleState;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:health/health.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:openstrap_edge/ble/ble_state.dart' show DrainedEmptyPolicy;
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/inputs/canonical.dart' show seriesMethodFor;
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/compute/relay_energy.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/health/health_export.dart';
import 'package:openstrap_edge/health/apple_sync_history.dart';
import 'package:openstrap_edge/health/health_permission_status.dart';
import 'package:openstrap_edge/health/health_rmssd_export.dart';
import 'package:openstrap_edge/health/health_sleep_session.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/derive_coordinator.dart';
import 'package:openstrap_edge/state/relay_dashboard_day.dart';
import 'package:openstrap_edge/sync/reset_gate.dart';

import 'support/ed2a_recalc_fixture.dart' show edProfile, edRows;
import 'support/failing_preferences_store.dart';
import 'support/synthetic_day.dart';

class _AppleApp extends AppState {
  _AppleApp(HealthExporter exporter) : super.forTesting(healthExporter: exporter);

  @override
  bool get healthIsApple => true;
}

class _HeldProfileWrite extends FailingPreferencesStore {
  _HeldProfileWrite(super.delegate, this.writeFirst)
      : super(key: 'local_profile_json', throws: false);

  final bool writeFirst;
  final started = Completer<void>();
  final release = Completer<void>();

  @override
  Future<bool> setValue(String type, String key, Object value) async {
    if (key != 'flutter.local_profile_json' || started.isCompleted) {
      return delegate.setValue(type, key, value);
    }
    if (writeFirst) await delegate.setValue(type, key, value);
    started.complete();
    await release.future;
    return false;
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const plugin = MethodChannel('flutter_health');
  const appleSleep = MethodChannel('openstrap/healthkit_sleep');
  const rmssd = MethodChannel('openstrap/healthkit_rmssd');
  const auth = MethodChannel('openstrap/health_auth');

  final unexpected = <String>[];
  final saves = <Map>[];
  final requests = <Map>[];
  final grants = <String, String>{};
  var completed = true;
  var saved = true;
  var switchOff = false;
  late HealthExporter exporter;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    LocalDb.dbName = 'openstrap_health_rmssd_test.db';
  });

  setUp(() async {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    SharedPreferences.setMockInitialValues({kHealthSyncPref: true});
    exporter = HealthExporter(isApple: true);
    unexpected.clear();
    requests.clear();
    saves.clear();
    grants
      ..clear()
      ..['resting_hr'] = 'authorized';
    saved = completed = true;
    switchOff = false;
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
    );
    await LocalDb.putDayResult(
      dayId: '2026-08-01',
      algoVersion: 41,
      payloadJson:
          '{"scalars":{"rhr":52.0,"rmssd":48.5,"sdnn_window":61.0,'
          '"resp_rate":14,"calories":250,"calories_total":1800},'
          '"steps":{"source":"phone","steps":1200}}',
      windowJson: '{}',
      finalized: true,
    );
    await LocalDb.putDayResult(
      dayId: '2026-08-02',
      algoVersion: 41,
      payloadJson: '{"scalars":{"rhr":53.0}}',
      windowJson: '{}',
      finalized: true,
    );
    for (final channel in [plugin, appleSleep, rmssd]) {
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (channel == plugin && call.method == 'requestAuthorization') {
          requests.add(call.arguments as Map);
          return completed;
        }
        unexpected.add('${channel.name}.${call.method}');
        return false;
      });
    }
    messenger.setMockMethodCallHandler(auth, (call) async {
      if (call.method == 'writeStatus') {
        return [
          for (final e in grants.entries) {'type': e.key, 'status': e.value},
        ];
      }
      if (call.method != 'saveVitals') {
        unexpected.add(call.method);
        return false;
      }
      saves.add(call.arguments as Map);
      if (switchOff) {
        await (await SharedPreferences.getInstance()).setBool(
          kHealthSyncPref,
          false,
        );
      }
      return saved;
    });
  });

  tearDown(() async {
    for (final c in [plugin, appleSleep, rmssd, auth]) {
      messenger.setMockMethodCallHandler(c, null);
    }
    await LocalDb.close();
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
    );
    expect(unexpected, isEmpty);
  });

  List<Map> samples() => [
    for (final save in saves) ...(save['samples'] as List).cast<Map>(),
  ];

  const date = '2026-07-30';
  final midnight = DateTime(2026, 7, 30).millisecondsSinceEpoch ~/ 1000;
  Future<void> measuredDay({
    bool finalized = true,
    bool partial = false,
    bool imported = false,
    bool shorter = false,
    bool overlap = false,
    bool conflict = false,
    String source = 'strap_counter',
    int? edge,
    String sleepSource = 'auto',
    int? rhr,
    int wakeDelta = 0,
    int spanShift = 0,
  }) async {
    await LocalDb.putDayResult(
      dayId: date,
      algoVersion: 41,
      windowJson: '{}',
      finalized: finalized,
      partial: partial,
      payloadJson: jsonEncode({
        'imported': imported,
        'data_edge_sec': ?edge,
        'sleep_source': sleepSource,
        if (rhr != null) 'scalars': {'rhr': rhr, 'sdnn_window': 43, 'resp_rate': 13},
        'sleep': {
          'window': {
            'value': {
              'onset_ms': (midnight - 900) * 1000.0,
              'offset_ms': (midnight + 18000 + wakeDelta) * 1000,
            },
          },
        },
        'series': {
          'hypnogram': [
            {'start': midnight - 900, 'end': midnight + 300, 'stage': 'light'},
            {
              'start': midnight + (conflict ? 299 : 300),
              'end': midnight + 600,
              'stage': 'unobserved',
            },
            if (!shorter)
              {
                'start': midnight + 600,
                'end': midnight + 18001 + wakeDelta,
                'stage': 'rem',
              },
          ],
        },
        'steps': {
          'source': source,
          'by_source': {
            'strap_counter': shorter ? 12 : 41,
            if (conflict) 'phone': 900,
          },
          'band_measured': shorter ? 12 : 41,
          'value': shorter ? 12 : 41,
          'spans': [
            {
              'start_ts': midnight + 20000 + spanShift,
              'end_ts': midnight + 20100 + spanShift,
              'steps': 12,
            },
            if (!shorter)
              {
                'start_ts': midnight + (overlap ? 20050 : 22000),
                'end_ts': midnight + 22100,
                'steps': 29,
              },
          ],
        },
      }),
    );
  }

  group('Apple intervals', () {
    setUp(() {
      grants
        ..clear()
        ..addAll({'sleep': 'authorized', 'steps': 'authorized'});
    });

    test('1.x night and energy overlap do not block unrelated steps or create a receipt', () async {
      await measuredDay();
      grants['active_energy'] = 'authorized';
      await (await SharedPreferences.getInstance()).setBool('health_share_active_energy', true);
      messenger.setMockMethodCallHandler(auth, (call) async {
        if (call.method == 'writeStatus') {
          return [for (final key in grants.keys) {'type': key, 'status': 'authorized'}];
        }
        if (call.method == 'legacyIntervals') {
          return {
            'sleep': [[(midnight - 800) * 1000, (midnight - 100) * 1000]],
            'active_energy': [[(midnight + 20050) * 1000, (midnight + 20100) * 1000]],
            'steps': <List<int>>[],
          };
        }
        expect(call.method, 'saveVitals');
        saves.add(call.arguments as Map);
        return true;
      });
      final writer = HealthExporter(isApple: true, checkLegacyWrites: true);
      await writer.exportAll(energyProfile: () => const Profile(weightKg: 75));
      expect(saves.single.containsKey('sleep'), isFalse);
      expect(samples().where((s) => s['type'] == 'steps').map((s) => s['value']), [12, 29]);
      expect(samples().singleWhere((s) => s['type'] == 'active_energy')['time'], (midnight + 22000) * 1000);
      expect((await AppleSyncHistory.load(date)).entries, hasLength(3));
      expect(await LocalDb.getCursor('health_apple_sleep_window:$date'), isNull);
    });

    test(
      'cross-midnight sleep and counter spans survive refusal and reopen',
      () async {
        await measuredDay();
        saved = false;
        expect(await exporter.exportAll(), 0);
        final first = saves.single;
        final sleep = first['sleep'] as Map;
        expect(sleep['startTime'], (midnight - 900) * 1000);
        final stages = sleep['stages'] as List;
        expect(stages.map((s) => s['stage']), ['light', 'rem']);
        expect(stages.first['endTime'], (midnight + 300) * 1000);
        expect(stages.last['startTime'], (midnight + 600) * 1000);
        expect(stages.last['endTime'], (midnight + 18000) * 1000);
        expect(samples().map((s) => s['value']), [12, 29]);
        expect(samples().first['time'], (midnight + 20000) * 1000);
        expect(samples().last['end'], (midnight + 22100) * 1000);
        await LocalDb.close();
        saved = true;
        expect(await exporter.exportAll(forceRetry: true), 1);
        expect(saves.last, first);
        expect(await exporter.exportAll(forceRetry: true), 0);
        expect(saves, hasLength(2));
        await measuredDay(shorter: true);
        expect(await exporter.exportAll(reset: true), 1);
        expect(saves.last['retire'], {
          'sleep': {'from': 2, 'to': 3},
          'steps': {'from': 1, 'to': 2},
        });
        final history = await AppleSyncHistory.load(date);
        expect(history.summaries.singleWhere((s) => s.type == HealthPermType.steps).total, 12);
        expect(history.summaries.singleWhere((s) => s.type == HealthPermType.sleep).total, 20);
        expect(history.entries, hasLength(2));
      },
    );

    test('incomplete tail removal cannot prove a co-batched vital failed', () async {
      exporter = HealthExporter(isApple: true, now: () => DateTime(2026, 7, 31, 10));
      grants['resting_hr'] = 'authorized';
      await measuredDay(rhr: 55);
      expect(await exporter.exportAll(), 1);
      await measuredDay(shorter: true, rhr: 61);
      saved = false;
      expect(await exporter.exportAll(reset: true), 0);
      expect(saves.last['retire'], isNotEmpty);
      final history = await AppleSyncHistory.load(date);
      final rhr = history.entries.where((e) => e.type == HealthPermType.restingHr);
      expect(rhr.singleWhere((e) => e.status == AppleSyncStatus.sent).value, 55);
      expect(rhr.singleWhere((e) => e.status == AppleSyncStatus.pending).value, 61);
      expect(rhr.where((e) => e.status == AppleSyncStatus.failed), isEmpty);
    });

    test(
      'per-type grants and a rejected night never block valid counter data',
      () async {
        await measuredDay();
        grants['steps'] = 'denied';
        expect(await exporter.exportAll(), 1);
        expect(saves.single['sleep'], isNotNull);
        expect(samples(), isEmpty);
        await LocalDb.putSleepOverride(
          dayId: date,
          onsetTs: midnight - 900,
          offsetTs: midnight + 18000,
          source: 'rejected',
        );
        grants['steps'] = 'authorized';
        expect(await exporter.exportAll(), 1);
        expect(saves.last.containsKey('sleep'), isFalse);
        expect(samples().map((s) => s['value']), [12, 29]);
      },
    );

    test(
      'only a confirmed local rejection retires sleep; refusal retries and undo restores',
      () async {
        grants.remove('steps');
        await measuredDay();
        expect(await exporter.exportAll(), 1);
        final original = saves.single['sleep'];
        saves.clear();

        Future<void> absent({
          String source = 'rejected',
          bool partial = false,
          bool imported = false,
        }) => LocalDb.putDayResult(
          dayId: date,
          algoVersion: 41,
          windowJson: '{}',
          finalized: true,
          partial: partial,
          payloadJson: jsonEncode({'sleep_source': source, 'imported': imported}),
        );
        await absent();
        expect(await exporter.exportAll(), 0);
        await LocalDb.putSleepOverride(
          dayId: date, onsetTs: midnight, offsetTs: midnight + 1, source: 'rejected',
        );
        expect(await exporter.exportAll(), 0);
        await LocalDb.putSleepOverride(
          dayId: date, onsetTs: midnight - 900, offsetTs: midnight + 18000,
          source: 'rejected',
        );
        await absent(source: 'none');
        expect(await exporter.exportAll(), 0);
        await absent(partial: true);
        expect(await exporter.exportAll(), 0);
        await absent(imported: true);
        expect(await exporter.exportAll(), 0);
        await absent();
        grants['sleep'] = 'denied';
        expect(await exporter.exportAll(), 0);
        expect(saves, isEmpty);

        grants['sleep'] = 'authorized';
        saved = false;
        expect(await exporter.exportAll(), 0);
        expect(saves.single, {
          'day': date,
          'samples': [],
          'sleepRejected': true,
          'retire': {'sleep': {'from': 0, 'to': 3}},
        });
        expect(await LocalDb.getCursor('health_sleep_slots:$date'), '3');
        final refused = await AppleSyncHistory.load(date);
        expect(refused.summaries.single.sentCount, 1);
        expect(refused.summaries.single.failedCount, 1);
        expect(refused.summaries.single.total, 310); // 20 light + 290 REM
        await LocalDb.close();
        saved = true;
        exporter = HealthExporter(isApple: true);
        expect(await exporter.exportAll(), 1);
        expect(saves.last, saves.first);
        expect(await LocalDb.getCursor('health_sleep_slots:$date'), '0');
        expect((await AppleSyncHistory.load(date)).entries, isEmpty);
        expect(await exporter.exportAll(forceRetry: true), 0);
        expect(saves, hasLength(2));
        await LocalDb.deleteSleepOverride(date);
        await measuredDay();
        expect(await exporter.exportAll(), 1);
        expect(saves.last['sleep'], original);
        expect((await AppleSyncHistory.load(date)).summaries.single.total, 310);
        expect(saves.last.containsKey('retire'), isFalse);
        expect(await exporter.exportAll(forceRetry: true), 0);
        expect(saves, hasLength(3));
      },
    );

    test('RHR cannot complete a rejected night while sleep removal is pending', () async {
      grants
        ..remove('steps')
        ..['resting_hr'] = 'authorized';
      await measuredDay();
      await exporter.exportAll();
      final original = saves.singleWhere((s) => s['day'] == date)['sleep'];
      final other = await LocalDb.dayResult('2026-08-01');
      saves.clear();
      await LocalDb.putDayResult(
        dayId: date,
        algoVersion: 41,
        windowJson: '{}',
        finalized: true,
        payloadJson: jsonEncode({
          'sleep_source': 'rejected',
          'has_sleep': false,
          'scalars': {'rhr': 54},
        }),
      );
      Future<void> reject(int onset) => LocalDb.putSleepOverride(
        dayId: date, onsetTs: onset, offsetTs: midnight + 18000, source: 'rejected',
      );
      await reject(midnight + 900);
      await exporter.exportAll();
      expect(saves.single['retire'], isNull, reason: 'same wake date, different window');
      expect(samples().single['value'], 54);
      expect(await LocalDb.getCursor('health_sleep_slots:$date'), '3');

      await reject(midnight - 900);
      await LocalDb.close();
      exporter = HealthExporter(isApple: true);
      saves.clear();
      saved = false;
      expect(await exporter.exportAll(), 0);
      expect(saves.single['sleepRejected'], isTrue);
      expect(saves.single['retire'], {'sleep': {'from': 0, 'to': 3}});
      expect(samples(), isEmpty, reason: 'RHR 54 was already acknowledged');
      expect(await LocalDb.getCursor('health_sleep_slots:$date'), '3');
      await LocalDb.close();
      saved = true;
      exporter = HealthExporter(isApple: true);
      expect(await exporter.exportAll(), 1);
      expect(saves.last, saves.first);
      expect(await LocalDb.getCursor('health_sleep_slots:$date'), '0');
      expect(await exporter.exportAll(forceRetry: true), 0);
      expect(saves, hasLength(2));
      await LocalDb.deleteSleepOverride(date);
      await measuredDay();
      expect(await exporter.exportAll(), 1);
      expect(saves.last['sleep'], original);
      expect(saves.last.containsKey('retire'), isFalse);
      expect(await exporter.exportAll(forceRetry: true), 0);
      expect(saves, hasLength(3));
      expect(await LocalDb.dayResult('2026-08-01'), other);
    });

    test('a rederived rejection removes only that night and undo restores it', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      grants
        ..remove('steps')
        ..['resting_hr'] = 'authorized';
      final truth = SyntheticDay(DateTime.parse(date));
      for (final (raws, points) in truth.primaryBatches()) {
        await LocalDb.commitSyncBatch(raws, points, deviceFamily: 'gen4');
      }
      final edge = SyntheticDay.sec(DateTime(2026, 8, 4));
      await edRows(edge, edge + 1);
      final engine = DerivationEngine();
      const profile = Profile(ageYears: 32, weightKg: 72, heightCm: 176, sex: 'm');
      Future<Map> syncNight() async {
        expect(await engine.runDays(profile, {date}), 1);
        expect((await LocalDb.dayResult(date))!['finalized'], 1);
        saves.clear();
        await exporter.exportAll();
        return saves.singleWhere((save) => save['day'] == date);
      }

      final original = (await syncNight())['sleep'] as Map;
      final count = 1 + (original['stages'] as List).length;
      final other = await LocalDb.dayResult('2026-08-01');
      await LocalDb.putSleepOverride(
        dayId: date,
        onsetTs: (original['startTime'] as int) ~/ 1000,
        offsetTs: (original['endTime'] as int) ~/ 1000,
        source: 'rejected',
      );
      final rejected = await syncNight();
      expect(saves, hasLength(1));
      expect(rejected['sleepRejected'], isTrue);
      expect(rejected['retire'], {'sleep': {'from': 0, 'to': count}});
      expect(rejected['sleep'], isNull);
      expect(await LocalDb.dayResult('2026-08-01'), other);
      await LocalDb.deleteSleepOverride(date);
      final restored = await syncNight();
      expect(restored['sleep'], original);
      expect(restored.containsKey('retire'), isFalse);
    }, timeout: const Timeout(Duration(minutes: 3)));

    Future<Map<String, dynamic>> legacyNight(DerivationEngine engine, {bool acknowledge = false}) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      grants.remove('steps');
      for (final (raw, points) in SyntheticDay(DateTime.parse(date)).primaryBatches().take(14)) {
        await LocalDb.commitSyncBatch(raw, points, deviceFamily: 'gen4');
      }
      final edge = SyntheticDay.sec(DateTime(2026, 8, 3));
      await edRows(edge, edge + 1);
      expect(await engine.runDays(edProfile, {date}, force: true), 1);
      final row = (await LocalDb.dayResult(date))!;
      expect(row['finalized'], 1);
      if (acknowledge) await exporter.exportAll();
      final bundle = jsonDecode(row['payload_json'] as String) as Map<String, dynamic>;
      expect(bundle.remove('health_sleep_proof'), isNotNull);
      bundle.remove('health_primary_edge_sec');
      await LocalDb.rewriteDayPayload(date, kAlgoVersion, jsonEncode(bundle));
      await LocalDb.setCursor('baseline_sig', await debugBaselineSignature());
      return bundle;
    }

    Future<Map<String, dynamic>> priorVersionNight() async {
      // Seed a closed night with its original candidate but no current version.
      final prior = await legacyNight(DerivationEngine());
      prior.remove('health_night_proofs');
      prior['scalars'].remove('sdnn_quiet');
      await LocalDb.rewriteDayPayload(date, kAlgoVersion, jsonEncode(prior));
      final db = await LocalDb.instance;
      for (final table in ['day_result', 'sleep_session_candidates', 'metric_series_version']) {
        expect(await db.update(table, {'algo_version': kAlgoVersion - 1},
            where: '${table == 'metric_series_version' ? 'date' : 'day_id'} = ?',
            whereArgs: [date]), 1);
      }
      return prior;
    }

    test('offline prior-version night waits for consent and recovers once without a drain', () async {
      final prior = await priorVersionNight();
      final expected = normalizeHealthSleepSession(prior)!.toMap();
      final db = await LocalDb.instance;
      final app = _AppleApp(exporter)..healthSyncEnabled = true;
      addTearDown(app.dispose);
      final neighbor = await LocalDb.dayResult('2026-08-01');
      grants['sleep'] = 'denied';
      await app.resumeAppleHealth();
      grants['sleep'] = 'authorized';
      app.debugDeriveScheduler.setOffloadActive(true);
      await app.resumeAppleHealth();
      app.debugDeriveScheduler.setOffloadActive(false);
      expect((await LocalDb.dayResult(date))!['algo_version'], kAlgoVersion - 1);
      expect(await LocalDb.getCursor(LocalDb.kSleepUpgradeAttempts), isNull);
      expect(saves, isEmpty);
      grants['hrv'] = 'authorized';
      await app.resumeAppleHealth();
      final row = (await LocalDb.dayResult(date))!;
      expect(row['algo_version'], kAlgoVersion);
      final current = jsonDecode(row['payload_json'] as String);
      expect(current['scalars']['sdnn_quiet'], isPositive);
      expect(saves.single['sleep'], expected);
      expect(samples(), isEmpty, reason: 'nightly HRV stays internal');
      expect(await LocalDb.getCursor('health_apple_digest:sleep:$date'), isNotEmpty);
      expect(await LocalDb.getCursor('health_apple_digest:hrv:$date'), isNull);
      final old = await db.query('day_result', where: 'day_id = ? AND algo_version = ?',
          whereArgs: [date, kAlgoVersion - 1]);
      expect(jsonDecode(old.single['payload_json'] as String), prior);
      await LocalDb.close();
      await app.resumeAppleHealth();
      await app.resumeAppleHealth();
      expect(saves, hasLength(1));
      expect(await LocalDb.dayResult('2026-08-01'), neighbor);
      expect(await LocalDb.computeJobs(), isEmpty);
      expect(requests, isEmpty);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('offline upgrade preserves a synced night and refuses mismatched staging at the retry limit', () async {
      await priorVersionNight();
      final app = _AppleApp(exporter)..healthSyncEnabled = true;
      addTearDown(app.dispose);
      const receipt = 'health_apple_digest:sleep:$date';
      await LocalDb.setCursor(receipt, 'acknowledged');
      await app.resumeAppleHealth();
      expect(await LocalDb.getCursor(receipt), 'acknowledged');
      expect(await LocalDb.getCursor(LocalDb.kSleepUpgradeAttempts), isNull);
      expect(await LocalDb.sleepSessionCandidate(date, kAlgoVersion), isNull);

      await LocalDb.deleteCursor(receipt);
      final old = (await LocalDb.sleepSessionCandidate(date, kAlgoVersion - 1))!;
      final candidate = jsonDecode(old['payload_json'] as String);
      final stages = candidate['hypno_stages'] as List;
      stages[100] = stages[100] == 'rem' ? 'light' : 'rem';
      await LocalDb.putSleepSessionCandidate(dayId: date, algoVersion: kAlgoVersion - 1,
          payloadJson: jsonEncode(candidate));
      for (final count in [1, 2, 3, 3]) {
        await LocalDb.close();
        await app.resumeAppleHealth();
        final attempts = jsonDecode((await LocalDb.getCursor(LocalDb.kSleepUpgradeAttempts))!) as Map;
        expect(attempts.values.single, count);
        expect(await LocalDb.sleepSessionCandidate(date, kAlgoVersion), isNull);
        expect((await LocalDb.dayResult(date))!['algo_version'], kAlgoVersion - 1);
      }
      expect(saves, isEmpty);
      expect(await LocalDb.getCursor(receipt), isNull);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('Apple sleep upgrade waits for consent and travel, then verifies once', () async {
      final engine = DerivationEngine();
      final prior = await legacyNight(engine);
      final expected = normalizeHealthSleepSession(prior)!.toMap();
      final candidate = await LocalDb.sleepSessionCandidate(date, kAlgoVersion);
      final baseline = await LocalDb.getCursor('baseline_sig');
      final walks = engine.debugStagingComputations;
      Future<void> scan() async {
        expect(await engine.rescanRecent(edProfile,
            canShareAppleSleep: exporter.canShareAppleSleep), 0);
        expect(await LocalDb.getCursor('baseline_sig'), baseline);
      }
      grants['sleep'] = 'denied';
      await scan();
      grants['sleep'] = 'authorized';
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(kHealthSyncPref, false);
      await scan();
      await prefs.setBool(kHealthSyncPref, true);
      final zone = DateTime.now().timeZoneOffset.inMinutes;
      await LocalDb.putBaseline('tz_travel_guard', jsonEncode({'offset_min': zone + 240}));
      await scan();
      await LocalDb.putBaseline('tz_travel_guard', jsonEncode({'offset_min': zone}));
      await LocalDb.putSleepOverride(dayId: date, onsetTs: midnight,
          offsetTs: midnight + 6 * 3600, source: 'confirmed');
      await scan();
      await LocalDb.deleteSleepOverride(date);
      await LocalDb.setCursor(LocalDb.kDecodedPrunedBeforeCursor, '$midnight');
      await scan();
      await LocalDb.deleteCursor(LocalDb.kDecodedPrunedBeforeCursor);
      expect(engine.debugStagingComputations, walks);
      await exporter.exportAll();
      expect(saves, isEmpty);
      await scan();
      expect(engine.debugStagingComputations, walks + 1);
      expect(await LocalDb.sleepSessionCandidate(date, kAlgoVersion), candidate);
      final verified = jsonDecode((await LocalDb.dayResult(date))!['payload_json'] as String) as Map;
      expect(verified.remove('health_sleep_proof'), isNotNull);
      verified.remove('health_primary_edge_sec');
      expect(verified, prior);
      await exporter.exportAll();
      expect(saves.single['sleep'], expected);
      final receipt = await LocalDb.getCursor('health_apple_digest:sleep:$date');
      expect(receipt, isNotNull);
      await LocalDb.close();
      await scan();
      expect(engine.debugStagingComputations, walks + 1);
      expect(await exporter.exportAll(), 0);
      expect(saves, hasLength(1));
      expect(await LocalDb.getCursor('health_apple_digest:sleep:$date'), receipt);
    }, timeout: const Timeout(Duration(minutes: 3)));

    for (final timeout in [true, false]) {
      final fault = timeout ? 'final permission timeout' : 'refused save with identical replay';
      for (final count in [2, 3]) {
        test('Apple sleep upgrade recovers after $fault x$count', () async {
          final prior = await legacyNight(DerivationEngine());
          final expected = normalizeHealthSleepSession(prior)!.toMap();
          final selected = await LocalDb.sleepSessionCandidate(date, kAlgoVersion);
          final (raw, points) = SyntheticDay(DateTime.parse(date)).primaryBatches().elementAt(13);
          Future<List<Map>> snapshot() async => [
            for (final table in ['decoded_onehz', 'decoded_rr'])
              ...await (await LocalDb.instance).rawQuery(
                  "SELECT * FROM $table WHERE device_id = '' AND rec_ts = ?", [raw.last.recTs]),
          ];
          final original = await snapshot();
          expect(original, isNotEmpty);
          var recovering = false;
          var checks = 0;
          var failures = 0;
          messenger.setMockMethodCallHandler(auth, (call) async {
            final args = call.arguments as Map;
            if (call.method == 'writeStatus') {
              final types = args['types'] as List;
              if (timeout && !recovering && types.length == 1 &&
                  types.single == 'sleep' && ++checks == 2) {
                failures++;
                await Future<void>.delayed(const Duration(milliseconds: 250));
              }
              return [
                for (final type in ['heart_rate', 'sleep']) {'type': type, 'status': 'authorized'},
              ];
            }
            if (call.method != 'saveVitals') {
              unexpected.add(call.method);
              return false;
            }
            saves.add(args);
            if (args['sleep'] != null && !timeout && !recovering) {
              failures++;
              return false;
            }
            return true;
          });

          Future<String?> resume() async {
            checks = 0;
            final app = _AppleApp(HealthExporter(isApple: true,
                deleteTimeout: const Duration(milliseconds: 100)))..healthSyncEnabled = true;
            try {
              await app.resumeAppleHealth();
              final result = jsonDecode((await LocalDb.dayResult(date))!['payload_json'] as String) as Map;
              expect(await LocalDb.sleepSessionCandidate(date, kAlgoVersion), selected);
              final proof = result['health_sleep_proof'];
              if (timeout && !recovering) {
                expect(proof, isNull);
                expect(await LocalDb.getCursor('health_sleep_slots:$date'), isNull);
              } else {
                expect(proof, LocalDb.healthSleepProof(
                    await LocalDb.healthSleepInputs(await LocalDb.instance, date),
                    result, candidate: selected!['payload_json'] as String));
              }
              result.remove('health_sleep_proof');
              result.remove('health_primary_edge_sec');
              expect(result, prior);
              return await LocalDb.getCursor('health_apple_digest:sleep:$date');
            } finally {
              app.dispose();
              await LocalDb.close();
            }
          }

          for (var i = 1; i <= count; i++) {
            expect(await resume(), isNull);
            expect(failures, i);
            if (!timeout) {
              final old = await LocalDb.healthSleepInputs(await LocalDb.instance, date);
              await LocalDb.commitSyncBatch([raw.last], [points.last], deviceFamily: 'gen4');
              expect(await snapshot(), original);
              expect(await LocalDb.healthSleepInputs(await LocalDb.instance, date), isNot(old));
              await LocalDb.close();
            }
          }
          recovering = true;
          final before = saves.length;
          final receipt = await resume();
          expect(receipt, isNotNull);
          expect(saves, hasLength(before + 1));
          expect(saves.last['sleep'], expected);
          expect(saves.last['samples'], isEmpty);
          expect(await resume(), receipt);
          expect(saves, hasLength(before + 1));
          expect(saves.where((s) => s['sleep'] != null).map((s) => s['sleep']),
              everyElement(expected));
          final hr = samples().where((s) => s['type'] == 'heart_rate' &&
              s['time'] >= midnight * 1000 && s['time'] < (midnight + 8 * 3600) * 1000);
          expect(hr.map((s) => s['time']),
              [for (var i = 0; i < 480; i++) (midnight + i * 60) * 1000]);
        }, timeout: const Timeout(Duration(minutes: 3)));
      }
    }

    Future<void> correctLastMinute() async {
      expect(await (await LocalDb.instance).rawUpdate(
          "UPDATE decoded_onehz SET hr = hr + 1 WHERE device_id = '' AND rec_ts = ?",
          [midnight + 8 * 3600 - 1]), 1);
    }

    for (final late in [false, true]) {
      test('Apple sleep upgrade: HR correction ${late ? "after" : "before"} verification', () async {
        final engine = DerivationEngine();
        final prior = await legacyNight(engine);
        final selected = await LocalDb.sleepSessionCandidate(date, kAlgoVersion);
        final walks = engine.debugStagingComputations;
        Future<void> scan() async {
          await engine.rescanRecent(edProfile, canShareAppleSleep: exporter.canShareAppleSleep);
        }
        if (late) await scan();
        await correctLastMinute();
        await exporter.exportAll();
        expect(saves, isEmpty);
        await LocalDb.close();
        await scan();
        await scan();
        expect(engine.debugStagingComputations, walks + (late ? 2 : 1));
        expect(await LocalDb.sleepSessionCandidate(date, kAlgoVersion), selected);
        final row = await LocalDb.dayResult(date);
        final bundle = jsonDecode(row!['payload_json'] as String) as Map;
        expect(bundle.remove('health_sleep_proof'), isNotNull);
        bundle.remove('health_primary_edge_sec');
        expect(bundle, prior);
        await exporter.exportAll();
        expect(saves.single['sleep'], normalizeHealthSleepSession(prior)!.toMap());
        final receipt = await LocalDb.getCursor('health_apple_digest:sleep:$date');
        expect(receipt, isNotNull);
        await correctLastMinute();
        await LocalDb.close();
        await scan();
        await exporter.exportAll(forceRetry: true);
        expect(engine.debugStagingComputations, walks + (late ? 2 : 1));
        expect(await LocalDb.dayResult(date), row);
        expect(await LocalDb.getCursor('health_apple_digest:sleep:$date'), receipt);
        expect(saves, hasLength(1));
      }, timeout: const Timeout(Duration(minutes: 3)));
    }

    test('Apple sleep upgrade holds a changed selection within the original retry limit', () async {
      final engine = DerivationEngine();
      await legacyNight(engine);
      final walks = engine.debugStagingComputations;
      Future<void> scan() async {
        await engine.rescanRecent(edProfile, canShareAppleSleep: exporter.canShareAppleSleep);
      }
      await scan();
      final verifiedWalks = engine.debugStagingComputations;
      expect(verifiedWalks, walks + 1);
      final row = await LocalDb.dayResult(date);
      final selected = (await LocalDb.sleepSessionCandidate(date, kAlgoVersion))!;
      final candidate = jsonDecode(selected['payload_json'] as String);
      final stages = candidate['hypno_stages'] as List;
      stages[100] = stages[100] == 'rem' ? 'light' : 'rem';
      await LocalDb.putSleepSessionCandidate(dayId: date, algoVersion: kAlgoVersion,
          payloadJson: jsonEncode(candidate));
      for (var i = 0; i < 4; i++) {
        await LocalDb.close();
        await scan();
        await exporter.exportAll(forceRetry: true);
        expect(saves, isEmpty);
        expect(await LocalDb.dayResult(date), row);
      }
      expect(engine.debugStagingComputations, verifiedWalks + 3);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('Apple sleep upgrade keeps the crash guard when the proof transaction aborts', () async {
      final engine = DerivationEngine();
      final prior = await legacyNight(engine);
      final walks = engine.debugStagingComputations;
      for (var i = 1; i <= 3; i++) {
        final db = await LocalDb.instance;
        // Interrupt the commit between writing the proof and releasing its reservation.
        await db.execute('''
          CREATE TEMP TRIGGER interrupt_match BEFORE INSERT ON sync_cursor
          WHEN NEW.name = '${LocalDb.kSleepUpgradeAttempts}' AND EXISTS (
            SELECT 1 FROM day_result WHERE day_id = '$date'
            AND instr(payload_json, '"health_sleep_proof"') > 0
          )
          BEGIN SELECT RAISE(ABORT, 'interrupted match'); END
        ''');
        await engine.rescanRecent(edProfile, canShareAppleSleep: exporter.canShareAppleSleep);
        expect(engine.debugStagingComputations, walks + i);
        await LocalDb.close();
        expect((await LocalDb.dayResult(date))!['payload_json'], jsonEncode(prior));
      }
      await engine.rescanRecent(edProfile, canShareAppleSleep: exporter.canShareAppleSleep);
      expect(engine.debugStagingComputations, walks + 3);
      await exporter.exportAll();
      expect(saves, isEmpty);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('Apple sleep upgrade on offline resume yields to jobs and exports only once', () async {
      final prior = await legacyNight(DerivationEngine());
      final app = _AppleApp(exporter)..healthSyncEnabled = true;
      addTearDown(app.dispose);
      grants['heart_rate'] = 'authorized';
      await LocalDb.setCursor('baseline_sig', 'not a request to rescan');
      Future<void> held() async {
        await app.resumeAppleHealth();
        expect(saves.any((s) => s['sleep'] != null), isFalse);
        expect(await LocalDb.getCursor('health_sleep_upgrade_attempts'), isNull);
      }
      await LocalDb.enqueueDeriveJob(type: 'derive_light', reason: 'pending');
      await held();
      final firstWrites = saves.length;
      expect(samples().where((s) => s['type'] == 'heart_rate' &&
          s['time'] >= midnight * 1000 && s['time'] < (midnight + 8 * 3600) * 1000),
          hasLength(480));
      final job = (await LocalDb.takeNextComputeJob())!;
      await held();
      await LocalDb.completeComputeJob(job['id'] as String);
      app.debugDeriveScheduler.setOffloadActive(true);
      await held();
      app.debugDeriveScheduler.setOffloadActive(false);
      app.debugDeriveScheduler.setWorkoutActive(true);
      await held();
      app.debugDeriveScheduler.setWorkoutActive(false);
      await DerivationEngine.whileIdle(held);
      ResetGate.enter();
      try {
        await held();
      } finally {
        ResetGate.leave();
      }
      expect(saves, hasLength(firstWrites));
      await Future.wait([app.resumeAppleHealth(), app.resumeAppleHealth()]);
      expect(saves, hasLength(firstWrites + 1));
      expect(saves.last['sleep'], normalizeHealthSleepSession(prior)!.toMap());
      expect(saves.last['samples'], isEmpty);
      await LocalDb.close();
      expect(await app.resumeAppleHealth(), 0);
      expect(saves, hasLength(firstWrites + 1));
      expect(await LocalDb.getCursor('baseline_sig'), 'not a request to rescan');
      expect(await LocalDb.computeJobs(), isEmpty);
      expect(requests, isEmpty);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('Apple sleep upgrade can resume after repeated mid-pass permission holds', () async {
      final engine = DerivationEngine();
      final prior = await legacyNight(engine);
      for (var i = 0; i < 3; i++) {
        final before = engine.debugStagingComputations;
        await engine.rescanRecent(edProfile,
            canShareAppleSleep: () async => engine.debugStagingComputations == before);
        expect(engine.debugStagingComputations, before + 1);
        expect((await LocalDb.dayResult(date))!['payload_json'], jsonEncode(prior));
        await LocalDb.close();
      }
      final app = _AppleApp(exporter)..healthSyncEnabled = true;
      addTearDown(app.dispose);
      await app.resumeAppleHealth();
      expect(saves, hasLength(1), reason: 'a stable grant should allow the held night');
      expect(saves.single['sleep'], normalizeHealthSleepSession(prior)!.toMap());
      expect(await app.resumeAppleHealth(), 0);
      expect(saves, hasLength(1));
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('Apple sleep upgrade rechecks consent and inputs, preserving an acknowledged night', () async {
      final engine = DerivationEngine();
      final prior = await legacyNight(engine, acknowledge: true);
      expect(saves.single['sleep'], normalizeHealthSleepSession(prior)!.toMap());
      final db = await LocalDb.instance;
      Future<List<Map>> receipts() => db.rawQuery(
          "SELECT * FROM sync_cursor WHERE name LIKE 'health_%sleep%:$date' "
          "OR name = 'health_export_retry_state' ORDER BY name");
      final acknowledged = await receipts();
      expect(acknowledged, isNotEmpty);
      final walks = engine.debugStagingComputations;
      Future<void> scan(Future<bool> Function() permitted) async {
        await engine.rescanRecent(edProfile, canShareAppleSleep: permitted);
      }
      Future<Map> stored() async =>
          jsonDecode((await LocalDb.dayResult(date))!['payload_json'] as String) as Map;
      await scan(() async => engine.debugStagingComputations == walks);
      expect(engine.debugStagingComputations, walks + 1);
      expect(await stored(), prior);
      await scan(() async {
        if (engine.debugStagingComputations == walks + 2) {
          final noon = midnight + 12 * 3600;
          await edRows(noon, noon + 1);
        }
        return true;
      });
      expect(engine.debugStagingComputations, walks + 2);
      expect(await stored(), prior);
      await scan(exporter.canShareAppleSleep);
      expect((await stored())['health_sleep_proof'], isNotNull);
      expect(await exporter.exportAll(), 0);
      expect(saves, hasLength(1));
      expect(await receipts(), acknowledged);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('Apple sleep upgrade never certifies changed stages or retries forever', () async {
      final engine = DerivationEngine();
      final prior = await legacyNight(engine);
      final walks = engine.debugStagingComputations;
      final stage = prior['series']['hypnogram'][0];
      stage['stage'] = stage['stage'] == 'deep' ? 'light' : 'deep';
      var changed = false;
      Future<bool> allowed() async {
        if (!changed && engine.debugStagingComputations > walks) {
          changed = true;
          await LocalDb.rewriteDayPayload(date, kAlgoVersion, jsonEncode(prior));
        }
        return true;
      }
      for (var i = 0; i < 5; i++) {
        await engine.rescanRecent(edProfile, canShareAppleSleep: allowed);
        expect((await LocalDb.dayResult(date))!['payload_json'], jsonEncode(prior));
        await LocalDb.close();
      }
      expect(changed, isTrue);
      expect(engine.debugStagingComputations - walks, inInclusiveRange(2, 4));
      grants['heart_rate'] = 'authorized';
      await exporter.exportAll();
      expect(saves.any((s) => s['sleep'] != null), isFalse);
      expect(samples().where((s) => s['type'] == 'heart_rate' &&
          s['time'] >= midnight * 1000 && s['time'] < (midnight + 8 * 3600) * 1000),
          hasLength(480));
      expect(await LocalDb.getCursor('health_sleep_slots:$date'), isNull);
    }, timeout: const Timeout(Duration(minutes: 3)));

    for (final scenario in ['manual undo', 'failed carry', 'pruned before dispatch']) {
      test('finalized Apple sleep: $scenario', () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        addTearDown(() {
          DerivationEngine.debugFailSecondHalfDays = {};
          debugDefaultTargetPlatformOverride = null;
        });
        grants.remove('steps');
        var engine = DerivationEngine();
        Future<String> selected() async =>
            (await LocalDb.sleepSessionCandidate(date, kAlgoVersion))!['payload_json'] as String;
        Future<Map<String, dynamic>> derive({bool finalized = true, bool worker = true}) async {
          final walks = engine.debugStagingComputations;
          expect(await engine.runDays(edProfile, {date}, force: true), 1);
          expect(engine.debugStagingComputations - walks, worker ? 1 : 0);
          final row = (await LocalDb.dayResult(date))!;
          expect(row['finalized'], finalized ? 1 : 0);
          expect(row['partial'], 0);
          return jsonDecode(row['payload_json'] as String) as Map<String, dynamic>;
        }
        Future<List<String?>> receipts() async => [
          for (final key in ['health_sleep_slots', 'health_apple_sleep_window', 'health_apple_digest:sleep'])
            await LocalDb.getCursor('$key:$date'),
        ];
        Future<void> sync() async {
          saves.clear();
          await HealthExporter(isApple: true, now: () => DateTime(2026, 8, 5))
              .exportAll(forceRetry: true);
        }
        Future<void> held(List<String?> prior) async {
          await sync();
          expect(saves.any((s) => s['sleep'] != null || s['sleepRejected'] != null ||
              s['retire']?['sleep'] != null), isFalse);
          expect(await receipts(), prior);
          expect(await LocalDb.getCursor('health_export_through') ?? '', '');
          final retry = await LocalDb.getCursor('health_export_retry_state') ?? '';
          if (retry.isNotEmpty) expect(jsonDecode(retry) as Map, isNot(contains(date)));
        }
        final undo = scenario == 'manual undo';
        final pruned = scenario == 'pruned before dispatch';
        final other = await LocalDb.dayResult('2026-08-01');
        final batches = SyntheticDay(DateTime.parse(date)).primaryBatches().take(14).toList();
        for (final (raw, samples) in batches.take(13)) {
          await LocalDb.commitSyncBatch(raw, samples, deviceFamily: 'gen4');
        }
        if (undo) await derive(finalized: false);
        final previous = undo ? await selected() : null;
        await LocalDb.commitSyncBatch(batches.last.$1, batches.last.$2, deviceFamily: 'gen4');
        final edge = SyntheticDay.sec(DateTime(2026, 8, 4));
        await edRows(edge, edge + 1);
        final initial = await derive();
        final bank = await selected();
        final empty = await receipts();
        expect(empty, everyElement(isNull));
        if (undo) {
          expect(bank, previous);
          expect(initial['health_sleep_disputed'], true);
          await held(empty);
        } else {
          expect(initial['health_sleep_disputed'], isNot(true));
          expect((await derive(worker: false))['sleep'], initial['sleep']);
        }
        if (undo || pruned) {
          await LocalDb.putSleepOverride(dayId: date, onsetTs: midnight - 1800,
              offsetTs: midnight + 6 * 3600, source: 'manual');
          final manual = await derive();
          expect(manual['sleep_source'], 'manual');
          expect(await selected(), bank);
          await sync();
          expect(saves.single['sleep'], normalizeHealthSleepSession(manual)!.toMap());
          final prior = await receipts();
          expect(prior, everyElement(isNotNull));
          await LocalDb.deleteSleepOverride(date);
          await LocalDb.close();
          engine = DerivationEngine();
          final restored = await derive();
          expect(await selected(), bank);
          if (pruned) {
            expect(restored['health_sleep_disputed'], isNot(true));
            expect(await LocalDb.pruneDecodedBeforeRecTs(midnight,
                cursorName: LocalDb.kDecodedPrunedBeforeCursor), greaterThan(0));
          } else {
            expect(restored['health_sleep_disputed'], true);
          }
          await held(prior);
          expect(saves, isEmpty);
          grants['heart_rate'] = 'authorized';
          await held(prior);
          final minutes = (saves.singleWhere((s) => s['day'] == date)['samples'] as List)
              .where((s) => s['type'] == 'heart_rate').map((s) => s['time']);
          expect(minutes, [for (var i = 0; i < 480; i++) (midnight + i * 60) * 1000]);
          await LocalDb.close();
          await held(prior);
          expect(saves, isEmpty);
          expect(await LocalDb.dayResult('2026-08-01'), other);
          if (pruned) return;
          grants.remove('heart_rate');
          // Correct attribution of the extra hour, keeping every reading
          // and the original selection in this store.
          await (await LocalDb.instance).transaction((txn) async {
            for (final table in ['decoded_onehz', 'decoded_rr']) {
              expect(await txn.update(table, {'device_id': 'secondary'},
                  where: "device_id = '' AND rec_ts >= ? AND rec_ts < ?",
                  whereArgs: [midnight + 7 * 3600, midnight + 8 * 3600]), greaterThan(0));
            }
          });
        } else {
          DerivationEngine.debugFailSecondHalfDays = {date};
          try {
            expect((await derive(worker: false))['health_sleep_disputed'], true);
            expect(engine.lastRunFailedDays, 1);
          } finally {
            DerivationEngine.debugFailSecondHalfDays = {};
          }
          await held(empty);
          await LocalDb.close();
          engine = DerivationEngine();
        }
        final fresh = await derive();
        expect(engine.lastRunFailedDays, 0);
        expect(fresh['health_sleep_disputed'], isNot(true));
        expect(await selected(), bank);
        final candidate = jsonDecode(bank);
        expect(fresh['sleep']['window']['value']['offset_ms'], candidate['sleep_json']['window']['offset_ms']);
        expect([
          for (final run in fresh['series']['hypnogram'])
            ...List.filled((run['end'] - run['start']) as int, run['stage']),
        ], candidate['hypno_stages']);
        await sync();
        expect(saves.single['sleep'], normalizeHealthSleepSession(fresh)!.toMap());
        final acknowledged = await receipts();
        expect(acknowledged, everyElement(isNotNull));
        await sync();
        expect(saves, isEmpty);
        await LocalDb.close();
        await sync();
        expect(saves, isEmpty);
        expect(await receipts(), acknowledged);
        expect(await LocalDb.dayResult('2026-08-01'), other);
      }, timeout: const Timeout(Duration(minutes: 3)));
    }

    test(
      'conflicting intervals cannot suppress unrelated pulse exports',
      () async {
        grants['resting_hr'] = 'authorized';
        await measuredDay(conflict: true);
        expect(await exporter.exportAll(), 2);
        expect(samples().map((s) => s['value']), [52, 53]);
        expect(saves.any((s) => s.containsKey('sleep')), isFalse);
        expect(await LocalDb.getCursor('health_export_through') ?? '', '');
      },
    );

    test('first completed primary sync delivers the night and corrects a return to sleep', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('health_share_wrist_temperature', true);
      grants
        ..remove('steps')
        ..['wrist_temperature'] = 'authorized'
        ..['resting_hr'] = 'authorized'
        ..['resp_rate'] = 'authorized';
      const watch = ('watch', 'relaysync.sleep.$date.0');
      final store = <(String, String), Object>{watch: 'overlapping night'};
      final quantities = <Map>[];
      messenger.setMockMethodCallHandler(auth, (call) async {
        if (call.method == 'writeStatus') {
          return [for (final e in grants.entries) {'type': e.key, 'status': e.value}];
        }
        final args = call.arguments as Map;
        expect(args['day'], date);
        if (call.method == 'saveMeasurement') {
          expect(args['type'], 'wrist_temperature');
          quantities.add(args);
          store[('app', 'relaysync.wrist_temperature.$date')] = args;
          return 'written';
        }
        expect(call.method, 'saveVitals');
        saves.add(args);
        for (final row in args['samples'] as List) {
          store[('app', 'relaysync.${row['type']}.$date')] = row;
        }
        if (args['sleep'] case final Map night) {
          store[('app', 'relaysync.sleep.$date.0')] = night['endTime'];
          for (final (i, stage) in (night['stages'] as List).indexed) {
            store[('app', 'relaysync.sleep.$date.${i + 1}')] = stage;
          }
        }
        if (args['retire']?['sleep'] case final Map tail) {
          for (var i = tail['from'] as int; i < tail['to']; i++) {
            store.remove(('app', 'relaysync.sleep.$date.$i'));
          }
        }
        return true;
      });

      var clock = DateTime(2026, 7, 30, 7);
      final engine = DerivationEngine();
      late Completer<int> delivery;
      final coordinator = DeriveCoordinator(
        derive: () => engine,
        profile: () => edProfile,
        repo: () => null,
        background: () => false,
        disposed: () => false,
        log: debugPrint,
        notify: () {},
        refreshPhoneStepsToday: () async {},
        maybeNotifyRecoveryReady: () async {},
        runHealthExport: () {
          delivery.complete(exporter.exportAll());
          return delivery.future;
        },
        healthSyncEnabled: () => true,
        telemetryConsent: () => false,
        healthShareConsent: () => false,
        maybeReclaimDiskSpace: () async {},
      );
      addTearDown(coordinator.dispose);
      Future<Map> sync({bool edit = false}) async {
        final edge = SyntheticDay.sec(clock) - 1;
        expect(await LocalDb.getRecordFrontier(), edge);
        if (!edit) {
          await LocalDb.upsertSyncLedgerEntry(status: 'complete');
          await LocalDb.noteDrainedEmpty(atSec: edge + 1, frontierSec: edge);
        }
        exporter = HealthExporter(isApple: true, now: () => clock);
        delivery = Completer<int>();
        await coordinator.afterDrain();
        await delivery.future.timeout(const Duration(seconds: 15));
        final row = (await LocalDb.dayResult(date))!;
        expect(row['partial'], 0);
        expect(row['finalized'], 0);
        final data = jsonDecode(row['payload_json'] as String) as Map<String, dynamic>;
        final session = normalizeHealthSleepSession(data)!;
        final night = session.toMap();
        if (!edit) {
          expect(night['endTime'], greaterThan((edge - kWakeConfirmMarginSec) * 1000));
        }
        expect(saves.single['sleep'], night);
        expect(quantities.single, {
          'day': date, 'type': 'wrist_temperature', 'value': 33.0,
          'startTime': night['startTime'], 'endTime': night['endTime'],
        });
        final history = await AppleSyncHistory.load(date);
        final temperature = history.entries.singleWhere((e) => e.type == HealthPermType.wristTemperature);
        expect(temperature.value, 33);
        expect(temperature.status, AppleSyncStatus.sent);
        expect(temperature.end?.millisecondsSinceEpoch, night['endTime']);
        final count = (night['stages'] as List).length + 1;
        expect(store.keys.where((k) => k.$1 == 'app' && k.$2.startsWith('relaysync.sleep.')),
            hasLength(count));
        for (final (i, stage) in (night['stages'] as List).indexed) {
          expect(store[('app', 'relaysync.sleep.$date.${i + 1}')], stage);
        }
        expect(store[watch], 'overlapping night');
        expect(await LocalDb.getCursor('health_sleep_slots:$date'), '$count');
        expect(await LocalDb.getCursor('health_apple_sleep_window:$date'),
            '${SyntheticDay.sec(session.start)}:${SyntheticDay.sec(session.end)}');
        for (final (type, key) in [('resting_hr', 'rhr'), ('resp_rate', 'resp_rate')]) {
          final value = data['scalars'][key];
          if (value == null) continue;
          expect((store[('app', 'relaysync.$type.$date')] as Map)['value'], value);
          expect(await LocalDb.getCursor('health_apple_digest:$type:$date'), isNotEmpty);
        }
        expect(samples().map((s) => s['type']), everyElement(anyOf('resting_hr', 'resp_rate')));
        for (final type in ['sleep', 'wrist_temperature']) {
          expect(await LocalDb.getCursor('health_apple_digest:$type:$date'), isNotEmpty);
        }
        await LocalDb.close();
        saves.clear();
        quantities.clear();
        expect(await exporter.exportAll(), 0);
        expect(saves, isEmpty);
        expect(quantities, isEmpty);
        return night;
      }

      final truth = SyntheticDay(DateTime.parse(date));
      for (final (raw, points) in truth.primaryBatches().take(13)) {
        await LocalDb.commitSyncBatch(raw, points, deviceFamily: 'gen5');
      }
      await (await LocalDb.instance).rawUpdate('UPDATE decoded_onehz SET skin_temp_c = 33');
      await edRows(midnight, midnight + 60, id: 'watch');
      await LocalDb.setCursor('health_export_through', date);
      final first = await sync();
      final longer = SyntheticDay(DateTime.parse(date), wakeShiftMin: 20);
      clock = clock.add(const Duration(minutes: 20));
      for (final (raw, points) in longer.primaryBatches(batch: 1200).skip(38).take(2)) {
        await LocalDb.commitSyncBatch(raw, points, deviceFamily: 'gen5');
      }
      await (await LocalDb.instance).rawUpdate(
          "UPDATE decoded_onehz SET skin_temp_c = 33 WHERE device_id = '' AND skin_temp_c IS NULL");
      final extended = await sync();
      expect(extended['endTime'], greaterThan(first['endTime']));
      expect(extended['stages'], isNot(first['stages']));
      await LocalDb.putSleepOverride(dayId: date, source: 'manual',
          onsetTs: (extended['startTime'] as int) ~/ 1000, offsetTs: midnight + 5 * 3600);
      final shorter = await sync(edit: true);
      expect(shorter['endTime'], (midnight + 5 * 3600) * 1000);
      expect((shorter['stages'] as List).length, lessThan((extended['stages'] as List).length));
      await LocalDb.deleteSleepOverride(date);
      expect(await sync(edit: true), extended);
    }, timeout: const Timeout(Duration(minutes: 3)));

    Future<List<Map>> enableWristTemperature() async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('health_share_wrist_temperature', true);
      grants['wrist_temperature'] = 'authorized';
      final temperatures = <Map>[];
      messenger.setMockMethodCallHandler(auth, (call) async {
        if (call.method == 'writeStatus') {
          return [for (final e in grants.entries) {'type': e.key, 'status': e.value}];
        }
        if (call.method == 'saveMeasurement') {
          temperatures.add(call.arguments as Map);
          return 'written';
        }
        expect(call.method, 'saveVitals');
        saves.add(call.arguments as Map);
        return saved;
      });
      return temperatures;
    }

    test('deletion during wrist reply stops cached vitals for that day', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      await enableWristTemperature();
      grants['resting_hr'] = 'authorized';
      final truth = SyntheticDay(DateTime.parse(date));
      for (final (raw, points) in truth.primaryBatches().take(14)) {
        await LocalDb.commitSyncBatch(raw, points, deviceFamily: 'gen5');
      }
      await (await LocalDb.instance).rawUpdate('UPDATE decoded_onehz SET skin_temp_c = 33');
      expect(await DerivationEngine().runDays(edProfile, {date}, force: true), 1);
      final methods = <String>[];
      messenger.setMockMethodCallHandler(auth, (call) async {
        if (call.method == 'writeStatus') {
          return [for (final e in grants.entries) {'type': e.key, 'status': e.value}];
        }
        methods.add(call.method);
        if (call.method == 'saveMeasurement') {
          await LocalDb.deleteDays({date});
          return 'written';
        }
        return true;
      });
      await HealthExporter(isApple: true, now: () => truth.start.add(const Duration(hours: 14)))
          .exportAll();
      expect(methods, ['saveMeasurement']);
      await LocalDb.close();
      expect((await AppleSyncHistory.load(date)).entries, isEmpty);
      expect(await LocalDb.getCursor('health_apple_digest:wrist_temperature:$date'), isNull);
    });

    test('history restores wrist confirmation after interrupted completion without resend', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      grants.clear();
      final temperatures = await enableWristTemperature();
      final truth = SyntheticDay(DateTime.parse(date));
      for (final (raw, points) in truth.primaryBatches().take(14)) {
        await LocalDb.commitSyncBatch(raw, points, deviceFamily: 'gen5');
      }
      final db = await LocalDb.instance;
      await db.rawUpdate('UPDATE decoded_onehz SET skin_temp_c = 33');
      expect(await DerivationEngine().runDays(edProfile, {date}, force: true), 1);
      await db.execute('''
        CREATE TRIGGER interrupt_temperature BEFORE UPDATE ON apple_sync_history
        WHEN NEW.confirmed = 1
        BEGIN SELECT RAISE(ABORT, 'interrupted'); END
      ''');
      final clock = truth.start.add(const Duration(hours: 14));
      exporter = HealthExporter(isApple: true, now: () => clock);
      expect(await exporter.exportAll(), 1);
      await db.execute('DROP TRIGGER interrupt_temperature');
      await LocalDb.close();
      final sent = (await AppleSyncHistory.load(date)).entries.single;
      expect(sent.status, AppleSyncStatus.sent);
      expect(sent.value, 33);
      expect(sent.updatedAt, clock);
      await exporter.exportAll(forceRetry: true);
      expect(temperatures, hasLength(1));
    });

    test('reported backlog at the wake margin cannot certify a cut-off night', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      grants.remove('steps');
      final temperatures = await enableWristTemperature();
      final truth = SyntheticDay(DateTime.parse(date), wakeShiftMin: 20);
      for (final (raw, points) in truth.primaryBatches().take(13)) {
        await LocalDb.commitSyncBatch(raw, points, deviceFamily: 'gen5');
      }
      await (await LocalDb.instance).rawUpdate('UPDATE decoded_onehz SET skin_temp_c = 33');
      final edge = SyntheticDay.sec(DateTime(2026, 7, 30, 7)) - 1;
      expect(await LocalDb.getRecordFrontier(), edge);
      expect(await DerivationEngine().runDays(edProfile, {date}), 1);
      final bundle = jsonDecode((await LocalDb.dayResult(date))!['payload_json'] as String);
      expect(bundle['sleep']['window']['value']['offset_ms'], edge * 1000);
      final at = edge + kWakeConfirmMarginSec;
      exporter = HealthExporter(isApple: true, now: () => DateTime.fromMillisecondsSinceEpoch((at + 10) * 1000));
      for (final (delay, gap) in [(-1, 120), (0, 120), (1, 120), (2, 0)]) {
        final stamp = at + delay;
        final newest = edge + gap;
        expect(DrainedEmptyPolicy.shouldStamp(tailDurable: true, hasClockRef: true,
            bufferedRecords: 0, frontierSec: edge, newestSec: newest,
            gapSec: LocalDb.kDrainedEmptyGapSec), isTrue);
        await LocalDb.upsertSyncLedgerEntry(status: 'complete', metaPatch: {
          'strap_history_newest_ts': newest, 'history_complete_at': stamp * 1000,
        });
        await LocalDb.noteDrainedEmpty(atSec: stamp, frontierSec: edge,
            newestSec: newest, completedAtMs: stamp * 1000);
        await LocalDb.close();
        final result = await exporter.exportAll();
        final receipts = [
          for (final key in ['health_apple_digest:sleep', 'health_apple_digest:wrist_temperature',
              'health_sleep_slots', 'health_apple_sleep_window'])
            await LocalDb.getCursor('$key:$date'),
        ];
        if (gap == 0) {
          expect(result, 1);
          expect(receipts, everyElement(isNotEmpty));
          expect(saves.single['sleep'], isNotNull);
          expect(temperatures, hasLength(1));
          await LocalDb.close();
          expect(await exporter.exportAll(), 0);
          expect(saves, hasLength(1));
          expect(temperatures, hasLength(1));
        } else {
          expect(result, 0, reason: 'unreceived history at ${stamp - edge}s after wake');
          expect(saves, isEmpty);
          expect(temperatures, isEmpty);
          expect(receipts, everyElement(isNull));
        }
      }
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('a reported backlog survives a later burst summary without a range', () async {
      final wake = midnight + 18000;
      final at = wake + kWakeConfirmMarginSec;
      await LocalDb.noteDrainedEmpty(atSec: at, frontierSec: wake, newestSec: wake + 1);
      await LocalDb.upsertSyncLedgerEntry(status: 'complete',
          metaPatch: {'strap_history_newest_ts': null});
      await LocalDb.close();
      expect(await LocalDb.drainedEmptyAtFor(wake), at);
      expect(await LocalDb.drainedEmptyAtFor(wake, requirePrimaryCommitBefore: at), isNull);
    });

    for (final gap in [300, 301]) {
      test('early night waits for reported backlog +$gap across restart', () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        grants.remove('steps');
        final temperatures = await enableWristTemperature();
        final truth = SyntheticDay(DateTime.parse(date), wakeShiftMin: 20);
        final first = DateTime(2026, 7, 30, 7);
        final clock = first.add(const Duration(minutes: 6));
        final edge = SyntheticDay.sec(first) - 1;
        final newest = edge + gap;
        final engine = DerivationEngine();
        for (final (raw, points) in truth.primaryBatches().take(13)) {
          await LocalDb.commitSyncBatch(raw, points, deviceFamily: 'gen5');
        }
        await (await LocalDb.instance).rawUpdate('UPDATE decoded_onehz SET skin_temp_c = 33');
        await LocalDb.upsertSyncLedgerEntry(status: 'complete');
        await LocalDb.noteDrainedEmpty(atSec: edge + 1, frontierSec: edge, newestSec: edge);
        expect(await engine.runDays(edProfile, {date}), 1);
        expect(await LocalDb.drainedEmptyAtFor(edge, requirePrimaryCommitBefore: edge + 1800),
            edge + 1);
        final range = {'strap_history_newest_ts': newest};
        await LocalDb.upsertSyncLedgerEntry(status: 'range_seen', metaPatch: range);
        await LocalDb.upsertSyncLedgerEntry(status: 'complete', metaPatch: range);
        if (DrainedEmptyPolicy.shouldStamp(
          tailDurable: true, hasClockRef: true, bufferedRecords: 0,
          frontierSec: edge, newestSec: newest, gapSec: LocalDb.kDrainedEmptyGapSec,
        )) {
          await LocalDb.noteDrainedEmpty(
              atSec: SyntheticDay.sec(clock), frontierSec: edge, newestSec: newest);
        }
        await LocalDb.close();
        expect(await LocalDb.drainedEmptyAtFor(edge), gap == 300 ? SyntheticDay.sec(clock) : edge + 1);
        exporter = HealthExporter(isApple: true, now: () => clock);
        Future<void> held() async {
          expect(await exporter.exportAll(), 0);
          expect(saves, isEmpty);
          expect(temperatures, isEmpty);
          for (final type in ['sleep', 'wrist_temperature']) {
            expect(await LocalDb.getCursor('health_apple_digest:$type:$date'), isNull);
          }
          expect(await LocalDb.getCursor('health_sleep_slots:$date'), isNull);
          expect(await LocalDb.getCursor('health_apple_sleep_window:$date'), isNull);
        }
        await held();
        final (raw, points) = truth.primaryBatches().elementAt(13);
        await LocalDb.commitSyncBatch(raw.take(gap).toList(), points.take(gap).toList(),
            deviceFamily: 'gen5');
        expect(await LocalDb.getRecordFrontier(), newest);
        final completedAtMs = clock.millisecondsSinceEpoch;
        await LocalDb.upsertSyncLedgerEntry(status: 'complete',
            metaPatch: {...range, 'history_complete_at': completedAtMs});
        await LocalDb.noteDrainedEmpty(
            atSec: SyntheticDay.sec(clock), frontierSec: newest, newestSec: newest,
            completedAtMs: completedAtMs);
        await held();
        expect(await engine.runDays(edProfile, {date}), 1);
        // A subsequent completion without a qualifying stamp, e.g. no clock.
        await LocalDb.upsertSyncLedgerEntry(status: 'complete',
            metaPatch: {'history_complete_at': completedAtMs + 1});
        await held();
        await LocalDb.noteDrainedEmpty(
            atSec: SyntheticDay.sec(clock), frontierSec: newest, newestSec: newest,
            completedAtMs: completedAtMs + 1);
        expect(await exporter.exportAll(), 1);
        expect(saves.single['sleep'], isNotNull);
        expect(temperatures.single['value'], 33.0);
        await LocalDb.close();
        expect(await exporter.exportAll(), 0);
        expect(saves, hasLength(1));
        expect(temperatures, hasLength(1));
        for (final type in ['sleep', 'wrist_temperature']) {
          expect(await LocalDb.getCursor('health_apple_digest:$type:$date'), isNotEmpty);
        }
      }, timeout: const Timeout(Duration(minutes: 3)));
    }

    test('early night requires this completed primary commit and retries independently', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final truth = SyntheticDay(DateTime.parse(date));
      final clock = DateTime(2026, 7, 30, 7);
      final edge = SyntheticDay.sec(clock) - 1;
      final engine = DerivationEngine();
      for (final (raw, points) in truth.primaryBatches().take(13)) {
        await LocalDb.commitSyncBatch(raw, points, deviceFamily: 'gen5');
      }
      await (await LocalDb.instance).rawUpdate('UPDATE decoded_onehz SET skin_temp_c = 33');
      await edRows(edge, edge + 2, id: 'other');
      expect(await engine.runDays(edProfile, {date}), 1);
      exporter = HealthExporter(isApple: true, now: () => clock);
      grants.remove('steps');
      Future<void> held() async {
        expect(await exporter.exportAll(), 0);
        expect(saves, isEmpty);
        expect(await LocalDb.getCursor('health_apple_digest:sleep:$date'), isNull);
        expect(await LocalDb.getCursor('health_sleep_slots:$date'), isNull);
      }
      Future<void> complete() => LocalDb.noteDrainedEmpty(atSec: edge + 1, frontierSec: edge);
      await held();
      for (final frontier in [edge - 1, edge + 1]) {
        await LocalDb.noteDrainedEmpty(atSec: edge + 1, frontierSec: frontier);
        expect(await LocalDb.drainedEmptyAtFor(edge), edge + 1);
        await held();
      }
      await LocalDb.noteDrainedEmpty(atSec: edge + 2, frontierSec: edge);
      await held();
      await LocalDb.noteDrainedEmpty(atSec: edge - 1, frontierSec: edge);
      await held();
      await LocalDb.noteDrainedEmpty(atSec: edge + 1, frontierSec: edge, newestSec: edge + 1);
      await held();
      await complete();
      await LocalDb.upsertSyncLedgerEntry(status: 'partial');
      await LocalDb.close();
      await held();
      await LocalDb.upsertSyncLedgerEntry(status: 'complete');
      await LocalDb.upsertSyncLedgerEntry(chunkId: 'batch:test',
          kind: 'historical_batch', status: 'commit_failed');
      await held();
      await LocalDb.upsertSyncLedgerEntry(chunkId: 'batch:test',
          kind: 'historical_batch', status: 'acked');
      // The next transfer replaces the same second without advancing the edge.
      final (raw, points) = truth.primaryBatches().first;
      await LocalDb.commitSyncBatch(raw.take(1).toList(), points.take(1).toList(), deviceFamily: 'gen5');
      expect(await LocalDb.getRecordFrontier(), edge);
      expect(await engine.runDays(edProfile, {date}, force: true), 1);
      await held();
      await complete();
      grants['sleep'] = 'denied';
      final temperatures = await enableWristTemperature();
      expect(await exporter.exportAll(), 1);
      expect(temperatures.single['value'], 33.0);
      expect(saves, isEmpty);
      final receipt = await LocalDb.getCursor('health_apple_digest:wrist_temperature:$date');
      expect(receipt, isNotEmpty);
      grants['sleep'] = 'authorized';
      saved = false;
      expect(await exporter.exportAll(), 0);
      expect(saves.single['sleep'], isNotNull);
      expect(await LocalDb.getCursor('health_apple_digest:sleep:$date'), isNull);
      await LocalDb.close();
      saved = true;
      exporter = HealthExporter(isApple: true, now: () => clock);
      final meta = (await LocalDb.recentDayResultsMeta(10)).singleWhere((r) => r['day_id'] == date);
      await LocalDb.setCursor('health_export_through', date);
      await LocalDb.setCursor('health_export_retry_state', jsonEncode({
        date: {
          'result': '${meta['algo_version']}:${meta['computed_at']}:${meta['result_id']}',
          'attempts': 5, 'last_ms': DateTime.now().millisecondsSinceEpoch,
        },
      }));
      expect(await exporter.exportAll(), 1);
      expect(saves.last, saves.first);
      expect(await LocalDb.getCursor('health_apple_digest:sleep:$date'), isNotEmpty);
      expect(await LocalDb.getCursor('health_apple_digest:wrist_temperature:$date'), receipt);
      expect(await exporter.exportAll(), 0);
      expect(temperatures, hasLength(1));
      expect(saves, hasLength(2));
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('intraday derived band sleep waits through a cutoff but not a whole day', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      grants.remove('steps');
      final truth = SyntheticDay(DateTime.parse(date));
      final engine = DerivationEngine();
      const profile = Profile(ageYears: 32, weightKg: 72, heightCm: 176, sex: 'm');
      var batches = 0;
      for (final (raws, points) in truth.primaryBatches().take(14)) {
        await LocalDb.commitSyncBatch(raws, points, deviceFamily: 'gen4');
        batches++;
        if (batches != 12 && batches != 14) continue;
        final clock = truth.start.add(Duration(hours: batches));
        exporter = HealthExporter(isApple: true, now: () => clock);
        expect(await engine.runDays(profile, {date}, force: true), 1);
        expect((await LocalDb.dayResult(date))!['finalized'], 0);
        if (clock.isBefore(truth.sleepOffset)) {
          expect(await exporter.exportAll(), 0);
          expect(saves, isEmpty);
        } else {
          expect(await exporter.exportAll(), 1);
          final night = saves.single['sleep'] as Map;
          expect(night['endTime'], lessThanOrEqualTo(
              clock.millisecondsSinceEpoch - kWakeConfirmMarginSec * 1000));
          expect(night['stages'], isNotEmpty);
          expect(await exporter.exportAll(), 0);
        }
      }
      expect(saves, hasLength(1));
    }, timeout: const Timeout(Duration(minutes: 3)));

    for (final scenario in ['forced-first', 'gap', 'retained', 'replacement']) {
      test('intraday sleep inputs: $scenario', () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        grants
          ..remove('steps')
          ..['heart_rate'] = 'authorized';
        const profile = Profile(ageYears: 31, heightCm: 171, weightKg: 76, sex: 'f');
        final engine = DerivationEngine();
        final seven = midnight + 7 * 3600;
        final batches = SyntheticDay(DateTime.parse(date)).primaryBatches().take(14).toList();
        Future<void> load(int n) async {
          final (raw, points) = batches[n - 1];
          await LocalDb.commitSyncBatch(raw, points, deviceFamily: 'gen4');
        }
        Future<void> derive() async {
          expect(await engine.runDays(profile, {date}, force: true), 1);
          expect((await LocalDb.dayResult(date))!['finalized'], 0);
        }
        Future<Map> result() async =>
            jsonDecode((await LocalDb.dayResult(date))!['payload_json'] as String) as Map;
        Future<String> selected() async =>
            (await LocalDb.sleepSessionCandidate(date, kAlgoVersion))!['payload_json'] as String;
        Future<(int?, int?)> edges() async =>
            (await LocalDb.healthPrimaryEdge(await LocalDb.instance), await LocalDb.lastDecodedRecTs());
        Future<void> sync({bool force = false, bool resume = false}) async {
          saves.clear();
          await LocalDb.close();
          exporter = HealthExporter(isApple: true, now: () => DateTime(2026, 7, 30, 10));
          if (resume) {
            final app = _AppleApp(exporter)..healthSyncEnabled = true;
            await app.resumeAppleHealth();
            app.dispose();
          } else {
            await exporter.exportAll(forceRetry: force);
          }
        }
        Future<List<String?>> receipts() async => [
          for (final key in ['health_sleep_slots', 'health_apple_sleep_window', 'health_apple_digest:sleep'])
            await LocalDb.getCursor('$key:$date'),
        ];
        final gap = scenario == 'gap';
        final replacement = scenario == 'replacement';
        for (var n = 1; n <= 12; n++) {
          await load(n);
        }
        final other = gap || replacement ? seven + 3600 : seven;
        await edRows(other, other + 1, id: 'other-gen4');
        if (gap || replacement) await load(14);
        if (replacement) {
          await load(13);
          await measuredDay(finalized: false, edge: seven + 3599);
          await sync();
          expect(saves.singleWhere((s) => s['sleep'] != null)['sleep']['endTime'],
              (midnight + 18000) * 1000);
        }
        await derive();
        final before = await edges();
        if (replacement) {
          final db = await LocalDb.instance;
          expect(await db.rawUpdate("UPDATE decoded_onehz SET hr = 85 "
              "WHERE device_id = '' AND rec_ts = ?", [seven - 600]), 1);
        } else {
          await load(13);
        }
        if (gap || replacement) expect(await edges(), before);
        if (scenario == 'retained') {
          await derive();
          final banked = await selected();
          await load(14);
          await derive();
          expect(await selected(), banked);
          final walks = engine.debugStagingComputations;
          await derive();
          expect(engine.debugStagingComputations, walks, reason: 'cached worker result');
          expect(await selected(), banked);
        } else if (scenario == 'forced-first') {
          await LocalDb.noteDrainedEmpty(atSec: seven + 1800, frontierSec: seven - 1);
        }
        final prior = await receipts();
        if (!replacement) expect(prior, everyElement(isNull));
        await sync(force: !replacement, resume: replacement);
        expect(saves.any((s) => s['sleep'] != null || s['sleepRejected'] != null ||
            s['retire']?['sleep'] != null), isFalse);
        expect(await receipts(), prior);
        final retry = jsonDecode(await LocalDb.getCursor('health_export_retry_state') ?? '{}') as Map;
        expect(retry, isNot(contains(date)));
        final hr = samples().where((s) => s['type'] == 'heart_rate').map((s) => s['time']);
        expect(hr.toSet(), hasLength(hr.length));
        if (!replacement) {
          expect(hr, containsAll([for (var t = seven - 3600; t < seven; t += 60) t * 1000]));
        }
        await sync(resume: true);
        expect(saves, isEmpty);
        if (replacement) {
          // A live editor change supersedes even a newly computed auto night.
          await derive();
          await LocalDb.putSleepOverride(dayId: date, onsetTs: midnight - 900,
              offsetTs: seven, source: 'confirmed');
          await sync(force: true);
          expect(saves, isEmpty);
          expect(await receipts(), prior);
          return;
        }
        if (scenario == 'forced-first') await load(14);
        if (scenario == 'retained') {
          // Extend the same synthetic night, without removing the banked candidate.
          final longer = SyntheticDay(DateTime.parse(date), wakeShiftMin: 60);
          for (final (raw, points) in longer.primaryBatches().skip(12).take(4)) {
            await LocalDb.commitSyncBatch(raw, points, deviceFamily: 'gen4');
          }
        }
        await derive();
        final walks = engine.debugStagingComputations;
        await derive();
        expect(engine.debugStagingComputations, walks);
        final fresh = await result();
        final raw = await selected();
        final candidate = jsonDecode(raw);
        final window = fresh['sleep']['window']['value'];
        expect(window['offset_ms'], candidate['sleep_json']['window']['offset_ms']);
        expect(window['offset_ms'], greaterThan((seven - 3601) * 1000));
        expect(window['offset_ms'], lessThanOrEqualTo(((await edges()).$1! - kWakeConfirmMarginSec) * 1000));
        expect([
          for (final run in fresh['series']['hypnogram'])
            ...List.filled((run['end'] - run['start']) as int, run['stage']),
        ], candidate['hypno_stages']);
        if (gap) {
          // The result and both edges are unchanged, but a later selection
          // disagrees about the stages within the very same window.
          final labels = candidate['hypno_stages'] as List;
          labels[0] = labels[0] == 'rem' ? 'light' : 'rem';
          await LocalDb.putSleepSessionCandidate(dayId: date, algoVersion: kAlgoVersion,
              payloadJson: jsonEncode(candidate));
          await sync();
          expect(saves, isEmpty);
          expect(await receipts(), prior);
          await derive();
          expect(await selected(), raw);
        }
        await sync();
        expect(saves.where((s) => s['sleep'] != null).single['sleep']['endTime'], window['offset_ms']);
        final acknowledged = await receipts();
        expect(acknowledged, everyElement(isNotNull));
        await sync(force: true);
        expect(saves, isEmpty);
        expect(await receipts(), acknowledged);
      }, timeout: const Timeout(Duration(minutes: 3)));
    }

    test('intraday same-window stage rewrite waits without holding steps', () async {
      final edge = midnight + 22000;
      await measuredDay(finalized: false, edge: edge);
      final row = (await LocalDb.dayResult(date))!;
      final bundle = jsonDecode(row['payload_json'] as String);
      bundle['series']['hypnogram'][0]['stage'] = 'deep';
      await LocalDb.rewriteDayPayload(date, 41, jsonEncode(bundle));
      expect(await exporter.exportAll(), 1);
      expect(samples().map((s) => s['value']), [12, 29]);
      expect(saves.single['sleep'], isNull);
      expect(await LocalDb.getCursor('health_sleep_slots:$date'), isNull);
      await measuredDay(finalized: false, edge: edge);
      expect(await exporter.exportAll(), 1);
      expect(saves.last['sleep']['stages'].first['stage'], 'light');
      expect(await exporter.exportAll(forceRetry: true), 0);
    });

    for (final late in [false, true]) {
      test('intraday wake ordering: ${late ? "late primary" : "primary first"}', () async {
        grants.remove('steps');
        final wake = midnight + 18000;
        if (!late) await edRows(wake, wake + 1);
        await measuredDay(finalized: false, edge: wake);
        if (late) await edRows(wake, wake + 1);
        await LocalDb.noteDrainedEmpty(atSec: wake + kWakeConfirmMarginSec, frontierSec: wake);
        if (late) expect(await exporter.exportAll(forceRetry: true), 0);
        await edRows(wake + 600, wake + 601, id: 'secondary', family: 'gen5');
        if (late) {
          expect(await exporter.exportAll(forceRetry: true), 0);
          expect(saves, isEmpty);
          expect(await LocalDb.getCursor('health_sleep_slots:$date'), isNull);
          await measuredDay(finalized: false, edge: wake);
        }
        await LocalDb.close();
        expect(await exporter.exportAll(), 1);
        expect(saves.single['sleep']['endTime'], wake * 1000);
        expect(await exporter.exportAll(forceRetry: true), 0);
      });
    }

    test('intraday spans precede wake confirmation and never finalize the day', () async {
      final wake = midnight + 18000;
      await measuredDay(finalized: false, edge: wake);
      expect(await exporter.exportAll(), 1);
      expect(samples().map((s) => s['value']), [12, 29]);
      expect(saves.single['sleep'], isNull);
      expect(await LocalDb.getCursor('health_export_through') ?? '', '');
      saves.clear();
      await measuredDay(finalized: false, edge: wake + kWakeConfirmMarginSec - 1);
      await exporter.exportAll();
      expect(saves, isEmpty);
      await measuredDay(finalized: false, edge: wake + kWakeConfirmMarginSec);
      expect(await exporter.exportAll(), 1);
      expect(saves.single['sleep']['endTime'], wake * 1000);
      expect(samples(), isEmpty);
      expect(await LocalDb.getCursor('health_export_through') ?? '', '');
      expect(await exporter.exportAll(forceRetry: true), 0);
      expect(saves, hasLength(1));
    });

    test('intraday primary minutes before the first derive retry across midnight', () async {
      grants
        ..clear()
        ..['heart_rate'] = 'authorized';
      var clock = DateTime(2026, 7, 30, 23, 59);
      exporter = HealthExporter(isApple: true, now: () => clock);
      final ts = midnight + 23 * 3600 + 58 * 60;
      await edRows(ts, ts + 1, hr: 75);
      await edRows(ts, ts + 1, hr: 115, id: 'other');
      saved = false;
      expect(await exporter.exportAll(), 0);
      expect(samples().single, {'type': 'heart_rate', 'time': ts * 1000, 'value': 75});
      expect(await LocalDb.dayResult(date), isNull);
      await LocalDb.close();
      clock = DateTime(2026, 7, 31, 0, 1);
      exporter = HealthExporter(isApple: true, now: () => clock);
      saved = true;
      expect(await exporter.exportAll(), 1);
      expect(saves.last, saves.first);
      expect(await exporter.exportAll(), 0);
      expect(await LocalDb.getCursor('health_export_through') ?? '', '');
      await measuredDay(finalized: false);
      expect(await exporter.exportAll(), 0);
      expect(saves, hasLength(2));
    });

    test('intraday first resume discovers both sides of midnight but no future seconds', () async {
      grants
        ..clear()
        ..['heart_rate'] = 'authorized';
      final tomorrow = DateTime(2026, 7, 31);
      final start = tomorrow.millisecondsSinceEpoch ~/ 1000;
      var clock = tomorrow.add(const Duration(seconds: 5));
      exporter = HealthExporter(isApple: true, now: () => clock);
      await edRows(start - 60, start - 59, hr: 71);
      await edRows(start, start + 1, hr: 68);
      await edRows(start + 20, start + 21, hr: 74);
      await edRows(start + 60, start + 61, hr: 87);
      final app = _AppleApp(exporter)..healthSyncEnabled = true;
      addTearDown(app.dispose);
      expect(await app.resumeAppleHealth(), 2);
      expect(samples().map((s) => s['value']), [71, 68]);
      expect(await LocalDb.getCursor('health_export_through') ?? '', '');
      saves.clear();
      clock = tomorrow.add(const Duration(minutes: 2));
      expect(await app.resumeAppleHealth(), 1);
      expect(samples().map((s) => s['value']), [71, 87]);
      expect(samples().first['time'], start * 1000);
      expect(await app.resumeAppleHealth(), 0);
    });

    test('intraday vitals without sleep do not use a future noon or move on each sync', () async {
      grants
        ..clear()
        ..['resting_hr'] = 'authorized';
      var clock = DateTime(2026, 7, 30, 9, 30);
      exporter = HealthExporter(isApple: true, now: () => clock);
      await LocalDb.putDayResult(dayId: date, algoVersion: 41, windowJson: '{}',
          payloadJson: '{"scalars":{"rhr":54}}');
      expect(await exporter.exportAll(), 1);
      expect(samples().single['time'], clock.millisecondsSinceEpoch);
      clock = clock.add(const Duration(minutes: 10));
      expect(await exporter.exportAll(), 0);
      clock = clock.add(const Duration(hours: 3));
      expect(await exporter.exportAll(), 0);
      expect(saves, hasLength(1));
    });

    test('intraday primary minute HR advances without a new result or a forced pass', () async {
      grants
        ..clear()
        ..addAll({'heart_rate': 'authorized', 'resting_hr': 'authorized',
          'hrv': 'authorized', 'resp_rate': 'authorized'});
      await measuredDay(finalized: false, edge: midnight + 22000, rhr: 51);
      Future<void> pulse(int second, int hr, {String device = ''}) async {
        final ts = midnight + second;
        await (await LocalDb.instance).insert('decoded_onehz', {
          'rec_ts': ts, 'ts_ms': ts * 1000, 'hr': hr, 'counter': ts, 'device_id': device,
        });
      }
      await pulse(60, 65);
      await exporter.exportAll();
      final first = saves.singleWhere((s) => s['day'] == date);
      expect((first['samples'] as List).map((s) => s['value']), [51, 13, 65],
          reason: 'the supplied SDNN has no primary contributor stamp');
      saves.clear();
      await pulse(120, 180, device: 'secondary');
      await pulse(120, 70);
      expect(await exporter.exportAll(), 1);
      expect(samples().single, {'type': 'heart_rate', 'time': (midnight + 120) * 1000, 'value': 70});
      saves.clear();
      await pulse(121, 74);
      await exporter.exportAll();
      expect(samples().single['time'], (midnight + 120) * 1000);
      expect(samples().single['value'], 72);
      saves.clear();
      saved = false;
      await pulse(122, 90);
      expect(await exporter.exportAll(), 0);
      expect(samples().single['value'], 78);
      saves.clear();
      await LocalDb.close();
      saved = true;
      exporter = HealthExporter(isApple: true);
      await (await LocalDb.instance).delete('decoded_onehz',
          where: 'rec_ts = ?', whereArgs: [midnight + 122]);
      expect(await exporter.exportAll(), 1);
      expect(samples().single['value'], 72, reason: 'undo an uncertain write');
      saves.clear();
      await measuredDay(finalized: false, edge: midnight + 22100, rhr: 50);
      await exporter.exportAll();
      expect(samples().single['value'], 50);
      expect(await exporter.exportAll(forceRetry: true), 0);
      expect(saves, hasLength(1));
      await measuredDay(rhr: 50);
      expect(await exporter.exportAll(), 0, reason: 'finalizing is not a new measurement');
      expect(await LocalDb.getCursor('health_export_through'), '2026-08-02');
      saves.clear();
      await pulse(62, 69);
      expect(await exporter.exportAll(), 1);
      expect(samples().single, {'type': 'heart_rate', 'time': (midnight + 60) * 1000, 'value': 67});
      await LocalDb.pruneDecodedBeforeRecTs(midnight + 100);
      expect(await LocalDb.getCursor('health_apple_minutes:$date'), isNotNull);
      await LocalDb.pruneDecodedBeforeRecTs(localDayEndSec(date)!);
      expect(await LocalDb.getCursor('health_apple_minutes:$date'), isNull);
    });

    test('intraday corrections keep owned tails until acknowledged and restore on undo', () async {
      final edge = midnight + 24000;
      // Apply the channel payload using HealthAuthBridge's (source, type,
      // day, index) slots. Other writers may even use an identical ID.
      final unrelated = <(String, String), Object>{
        ('watch', 'relaysync.steps.$date.1'): 900,
        ('watch', 'relaysync.sleep.$date.2'): 'deep',
        ('app', 'relaysync.steps.2026-07-29.1'): 25,
        ('app', 'unrelated'): 19,
      };
      final store = {...unrelated};
      void applySave(Map save) {
        final day = save['day'];
        final steps = save['samples'] as List;
        for (final (index, row) in steps.indexed) {
          expect(row['type'], 'steps');
          store[('app', 'relaysync.steps.$day.$index')] = row['value'];
        }
        final night = save['sleep'] as Map;
        store[('app', 'relaysync.sleep.$day.0')] = night['endTime'];
        for (final (index, stage) in (night['stages'] as List).indexed) {
          store[('app', 'relaysync.sleep.$day.${index + 1}')] = stage['stage'];
        }
        for (final e in (save['retire'] as Map? ?? {}).entries) {
          for (var i = e.value['from'] as int; i < e.value['to']; i++) {
            store.remove(('app', 'relaysync.${e.key}.$day.$i'));
          }
        }
      }
      await measuredDay(finalized: false, edge: edge);
      expect(await exporter.exportAll(), 1);
      final full = saves.single;
      applySave(full);
      final original = {...store};
      expect(original, {
        ...unrelated,
        ('app', 'relaysync.steps.$date.0'): 12,
        ('app', 'relaysync.steps.$date.1'): 29,
        ('app', 'relaysync.sleep.$date.0'): (midnight + 18000) * 1000,
        ('app', 'relaysync.sleep.$date.1'): 'light',
        ('app', 'relaysync.sleep.$date.2'): 'rem',
      });
      saves.clear();
      await measuredDay(finalized: false, edge: edge, partial: true, shorter: true);
      expect(await exporter.exportAll(), 0);
      await measuredDay(finalized: false, edge: edge, conflict: true);
      expect(await exporter.exportAll(), 0);
      await measuredDay(finalized: false, edge: edge, overlap: true);
      expect(await exporter.exportAll(), 0);
      await measuredDay(finalized: false, edge: edge, imported: true, shorter: true);
      expect(await exporter.exportAll(), 0);
      expect(saves, isEmpty);
      await measuredDay(finalized: false, edge: edge, shorter: true,
          wakeDelta: -900, spanShift: 50);
      saved = false;
      expect(await exporter.exportAll(), 0);
      expect(saves.single['retire'], {
        'sleep': {'from': 2, 'to': 3},
        'steps': {'from': 1, 'to': 2},
      });
      expect(await LocalDb.getCursor('health_step_slots:$date'), '2');
      expect(await LocalDb.getCursor('health_sleep_slots:$date'), '3');
      await LocalDb.close();
      saved = true;
      exporter = HealthExporter(isApple: true);
      expect(await exporter.exportAll(), 1);
      expect(saves.last, saves.first);
      expect(samples().first['time'], (midnight + 20050) * 1000);
      expect(samples().first['end'], (midnight + 20150) * 1000);
      applySave(saves.first); // Refused acknowledgement may still have landed.
      applySave(saves.last);
      expect(store, {
        ...unrelated,
        ('app', 'relaysync.steps.$date.0'): 12,
        ('app', 'relaysync.sleep.$date.0'): (midnight + 17100) * 1000,
        ('app', 'relaysync.sleep.$date.1'): 'light',
      });
      expect(await exporter.exportAll(), 0);
      expect(saves, hasLength(2));
      await measuredDay(finalized: false, edge: edge);
      expect(await exporter.exportAll(), 1);
      expect(saves.last, full);
      applySave(saves.last);
      expect(store, original);
      expect(await LocalDb.getCursor('health_export_through') ?? '', '');
    });

    test('intraday resume catches up after an overlapping save without prompting', () async {
      final app = _AppleApp(exporter);
      addTearDown(app.dispose);
      await measuredDay(finalized: false);
      expect(await app.resumeAppleHealth(), 0);
      expect(saves, isEmpty);
      app.healthSyncEnabled = true;
      final started = Completer<void>();
      final release = Completer<void>();
      messenger.setMockMethodCallHandler(auth, (call) async {
        if (call.method == 'writeStatus') {
          return [{'type': 'steps', 'status': 'authorized'}];
        }
        expect(call.method, 'saveVitals');
        saves.add(call.arguments as Map);
        if (saves.length == 1) {
          started.complete();
          await release.future;
        }
        return true;
      });
      final initial = app.healthSyncNow();
      await started.future;
      await measuredDay(finalized: false, shorter: true);
      final first = app.resumeAppleHealth();
      final second = app.resumeAppleHealth();
      release.complete();
      expect(await initial, 1);
      expect(await first, 1);
      expect(await second, 1);
      expect(saves, hasLength(2));
      expect(saves.last['retire'], {'steps': {'from': 1, 'to': 2}});
      expect(await app.resumeAppleHealth(), 0);
      expect(requests, isEmpty);
    });

    test('intraday cleared edits and pending rejection cannot complete a day on steps', () async {
      final wake = midnight + 18000;
      Future<void> edit(String source) => LocalDb.putSleepOverride(
        dayId: date, onsetTs: midnight - 900, offsetTs: wake, source: source,
      );
      await edit('manual');
      await measuredDay(finalized: false, edge: wake + 3600, sleepSource: 'manual');
      await LocalDb.deleteSleepOverride(date);
      expect(await exporter.exportAll(), 1);
      expect(saves.single['sleep'], isNull);
      expect(await LocalDb.getCursor('health_sleep_slots:$date'), isNull);
      await measuredDay();
      expect(await exporter.exportAll(), 1);
      expect(saves.last['sleep'], isNotNull);
      expect(await LocalDb.getCursor('health_export_through'), date);
      await edit('rejected');
      expect(await exporter.exportAll(), 0);
      expect(await LocalDb.getCursor('health_export_through'), '');
      await measuredDay(spanShift: 20);
      expect(await exporter.exportAll(), 1);
      expect(saves.last['sleep'], isNull);
      expect(saves.last['retire'], isNull);
      expect(await LocalDb.getCursor('health_sleep_slots:$date'), '3');
      expect(await LocalDb.getCursor('health_export_through'), '');
      final receipts = jsonDecode((await LocalDb.getCursor('health_export_retry_state'))!) as Map;
      expect(receipts, isNot(contains(date)));
    });

    test('intraday sleep waits if only a secondary reading is retained', () async {
      grants.remove('steps');
      final threshold = midnight + 18000 + kWakeConfirmMarginSec;
      await edRows(threshold, threshold + 1, id: 'secondary');
      await measuredDay(finalized: false, edge: await LocalDb.lastDecodedRecTs());
      expect(await exporter.exportAll(), 0);
      expect(saves, isEmpty);
    });

    test('intraday secondary edge cannot confirm a primary wake', () async {
      grants.remove('steps');
      final wake = midnight + 18000;
      final threshold = wake + kWakeConfirmMarginSec;
      await edRows(wake, wake + 1);
      await edRows(threshold, threshold + 1, id: 'secondary');
      await measuredDay(finalized: false, edge: await LocalDb.lastDecodedRecTs());
      expect(await exporter.exportAll(), 0);
      expect(saves, isEmpty);
      await edRows(threshold, threshold + 1, source: 'adapter');
      expect(await exporter.exportAll(), 0);
      expect(saves, isEmpty);
      await edRows(threshold, threshold + 1);
      await measuredDay(finalized: false, edge: await LocalDb.lastDecodedRecTs());
      expect(await exporter.exportAll(), 1);
      expect(saves.single['sleep']['endTime'], wake * 1000);
    });

    test('intraday backfill before first export cannot confirm an old wake', () async {
      grants.remove('steps');
      final wake = midnight + 18000;
      final threshold = wake + kWakeConfirmMarginSec;
      await edRows(wake, wake + 1);
      await edRows(threshold, threshold + 1, id: 'secondary');
      await measuredDay(finalized: false, edge: await LocalDb.lastDecodedRecTs());
      await edRows(threshold, threshold + 1);
      await LocalDb.close();
      exporter = HealthExporter(isApple: true);
      expect(await exporter.exportAll(), 0);
      await LocalDb.noteDrainedEmpty(atSec: threshold + 1, frontierSec: threshold);
      expect(await exporter.exportAll(forceRetry: true), 0);
      expect(saves, isEmpty);
      expect(await LocalDb.getCursor('health_sleep_slots:$date'), isNull);
      final row = (await LocalDb.dayResult(date))!;
      final legacy = jsonDecode(row['payload_json'] as String) as Map;
      legacy.remove('health_primary_edge_sec');
      await LocalDb.rewriteDayPayload(date, 41, jsonEncode(legacy));
      expect(await exporter.exportAll(), 0, reason: 'ambiguous legacy cutoff');
      expect(saves, isEmpty);
      await measuredDay(finalized: false, edge: await LocalDb.lastDecodedRecTs());
      expect(await exporter.exportAll(), 1);
      expect(saves.single['sleep']['endTime'], wake * 1000);
      expect(await exporter.exportAll(), 0);
    });

    test('intraday secondary edge cannot stand in for a primary drain', () async {
      grants.remove('steps');
      final wake = midnight + 18000;
      final secondary = wake + 600;
      await edRows(wake, wake + 1);
      await edRows(secondary, secondary + 1, id: 'secondary');
      await measuredDay(finalized: false, edge: await LocalDb.lastDecodedRecTs());
      await LocalDb.noteDrainedEmpty(
        atSec: wake + kWakeConfirmMarginSec,
        frontierSec: secondary,
      );
      expect(await exporter.exportAll(), 0);
      expect(saves, isEmpty);
    });

    test('intraday secondary edge cannot veto a matched primary drain', () async {
      grants.remove('steps');
      final wake = midnight + 18000;
      final secondary = wake + 600;
      await edRows(wake, wake + 1);
      await edRows(secondary, secondary + 1, id: 'secondary');
      await measuredDay(finalized: false, edge: await LocalDb.lastDecodedRecTs());
      final at = wake + kWakeConfirmMarginSec;
      await LocalDb.noteDrainedEmpty(atSec: at, frontierSec: wake);
      expect(await exporter.exportAll(), 1);
      expect(saves.single['sleep']['endTime'], wake * 1000);
      expect(await exporter.exportAll(), 0);
      expect(saves, hasLength(1));
    });

    test('intraday sleep accepts only matching drained or explicit wake evidence', () async {
      grants.remove('steps');
      final wake = midnight + 18000;
      await measuredDay(finalized: false, edge: wake);
      await LocalDb.noteDrainedEmpty(atSec: wake + 3600, frontierSec: wake - 3600);
      expect(await exporter.exportAll(), 0);
      await LocalDb.noteDrainedEmpty(atSec: wake + kWakeConfirmMarginSec - 1, frontierSec: wake);
      expect(await exporter.exportAll(), 0);
      await LocalDb.noteDrainedEmpty(atSec: wake + kWakeConfirmMarginSec, frontierSec: wake);
      await edRows(wake + 1, wake + 2);
      expect(await exporter.exportAll(), 0, reason: 'the derived window is stale');
      await measuredDay(finalized: false, edge: wake + 2);
      await edRows(wake + 600, wake + 601, id: 'secondary', family: 'gen5');
      expect(await exporter.exportAll(), 1);
      final original = saves.single['sleep'];
      saves.clear();
      await LocalDb.putSleepOverride(dayId: date, onsetTs: midnight - 900,
          offsetTs: wake, source: 'rejected');
      await LocalDb.putDayResult(dayId: date, algoVersion: 41, windowJson: '{}',
          payloadJson: '{"sleep_source":"rejected"}');
      expect(await exporter.exportAll(), 1);
      expect(saves.single['retire'], {'sleep': {'from': 0, 'to': 3}});
      saves.clear();
      await LocalDb.putSleepOverride(dayId: date, onsetTs: midnight - 900,
          offsetTs: wake, source: 'confirmed');
      await measuredDay(finalized: false, sleepSource: 'confirmed');
      expect(await exporter.exportAll(), 1);
      expect(saves.single['sleep'], original);
    });

    test(
      'no partial, imported, mixed or overlapping steps',
      () async {
        await measuredDay(partial: true);
        expect(await exporter.exportAll(reset: true), 0);
        await measuredDay(imported: true);
        expect(await exporter.exportAll(reset: true), 0);
        expect(saves, isEmpty);
        grants['sleep'] = 'denied';
        await measuredDay(source: 'mixed');
        expect(await exporter.exportAll(reset: true), 0);
        await measuredDay(overlap: true);
        expect(await exporter.exportAll(reset: true), 0);
        expect(saves, isEmpty);
      },
    );
  });

  group('Apple energy', () {
    const active = 'health_share_active_energy';
    const resting = 'health_share_basal_energy';
    var clock = DateTime(2026, 8, 3, 2, 30);
    late Profile committed;
    Future<int> exportEnergy({bool forceRetry = false}) =>
        exporter.exportAll(energyProfile: () => committed, forceRetry: forceRetry);

    Future<void> profile(int weight) async {
      final fields = {'age': 30, 'height_cm': 175, 'weight_kg': weight, 'sex': 'm'};
      final prefs = await SharedPreferences.getInstance();
      expect(await prefs.setString('local_profile_json', jsonEncode(fields)), isTrue);
      committed = Profile.fromMap(fields);
    }

    setUp(() async {
      clock = DateTime(2026, 8, 3, 2, 30);
      exporter = HealthExporter(isApple: true, now: () => clock);
      await profile(80);
      grants
        ..clear()
        ..addAll({'active_energy': 'authorized', 'basal_energy': 'authorized'});
    });

    Future<void> verifyRefusedProfile(bool writeFirst) async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(active, true);
      await prefs.setBool(resting, true);
      await measuredDay();
      final original = prefs.getString('local_profile_json')!;
      final app = AppState.forTesting(healthExporter: exporter)
        ..user = jsonDecode(original) as Map<String, dynamic>
        ..healthSyncEnabled = true;
      addTearDown(app.dispose);
      final repo = LocalRepositoryImpl(getProfileMap: () => app.user);
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final day = await RelayDashboardDay.load(repo, DateTime(2026, 7, 30, 12));
      RelayEnergyDay shown() => day.activity.energyAt(clock, app.user);
      final before = shown();
      expect(before.activeKcal, isNotNull);
      expect(before.restingKcal, isNotNull);
      expect(await app.healthSyncNow(), greaterThan(0));
      saves.clear();

      final previous = SharedPreferencesStorePlatform.instance;
      final store = _HeldProfileWrite(previous, writeFirst);
      SharedPreferencesStorePlatform.instance = store;
      addTearDown(() => SharedPreferencesStorePlatform.instance = previous);
      final failed = expectLater(app.updateProfile({'weight_kg': 71.5}), throwsStateError);
      await store.started.future;
      final pending = shown();
      final cachedBeforeSync = prefs.getString('local_profile_json');
      await app.healthSyncNow();
      await exporter.exportAll(forceRetry: true);
      final cachedAfterSync = prefs.getString('local_profile_json');
      final queued = app.updateProfile({'name': 'Fixture'});
      store.release.complete();
      await failed;
      final merged = await queued;
      expect(cachedBeforeSync, original);
      expect(cachedAfterSync, original);
      expect(merged, {...jsonDecode(original) as Map<String, dynamic>, 'name': 'Fixture'});
      expect(jsonDecode(prefs.getString('local_profile_json')!), merged);
      expect(pending.activeKcal, before.activeKcal);
      expect(pending.restingKcal, before.restingKcal);
      expect(shown().activeKcal, before.activeKcal);
      await prefs.reload();
      expect(jsonDecode(prefs.getString('local_profile_json')!), merged);
      await app.healthSyncNow();
      expect(saves, isEmpty);

      await app.updateProfile({'weight_kg': 71.5});
      expect(jsonDecode(prefs.getString('local_profile_json')!)['weight_kg'], 71.5);
      await app.healthSyncNow();
      final rows = (saves.singleWhere((s) => s['day'] == date)['samples'] as List).cast<Map>();
      double total(String type) => rows.where((s) => s['type'] == type)
          .fold<double>(0, (sum, s) => sum + (s['value'] as num));
      expect(shown().activeKcal, isNot(before.activeKcal));
      expect(total('active_energy'), closeTo(shown().activeKcal!, 1e-9));
      expect(total('basal_energy'), closeTo(shown().restingKcal!, 1e-9));
    }

    for (final writeFirst in [false, true]) {
      test('pending and refused edits never change dashboard or opted-in energy '
          '(write first: $writeFirst)', () => verifyRefusedProfile(writeFirst));
    }

    for (final (writeFirst, shareResting) in [(true, false), (false, true), (true, true)]) {
      test('recalculation during a profile edit cannot change standalone energy '
          '(write first: $writeFirst, resting: $shareResting)', () async {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool(active, true);
        await prefs.setBool(resting, shareResting);
        await measuredDay();
        const other = '2026-07-26';
        final start = localDayStartSec(other)!;
        await edRows(start, start + 1200, family: 'gen5');
        final app = AppState.forTesting(healthExporter: exporter)
          ..user = jsonDecode(prefs.getString('local_profile_json')!) as Map<String, dynamic>
          ..healthSyncEnabled = true;
        addTearDown(app.dispose);
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);

        void checkCommittedDay() {
          final expected = relayEnergyForDay(
            dayId: date, now: clock, profile: Profile.fromMap(app.user), strapSteps: 41,
          );
          final rows = (saves.singleWhere((s) => s['day'] == date)['samples'] as List).cast<Map>();
          double total(String type) => rows.where((s) => s['type'] == type)
              .fold<double>(0, (sum, s) => sum + (s['value'] as num));
          expect(total('active_energy'), closeTo(expected.activeKcal!, 1e-9));
          expect(total('basal_energy'), closeTo(shareResting ? expected.restingKcal! : 0, 1e-9));
          saves.clear();
        }

        await app.healthSyncNow();
        checkCommittedDay();
        final previous = SharedPreferencesStorePlatform.instance;
        final store = _HeldProfileWrite(previous, writeFirst);
        SharedPreferencesStorePlatform.instance = store;
        addTearDown(() => SharedPreferencesStorePlatform.instance = previous);
        final failed = expectLater(app.updateProfile({'weight_kg': 71.5}), throwsStateError);
        await store.started.future;
        try {
          expect(await DerivationEngine().runDays(Profile.fromMap(app.user), {other}), 1);
          expect(app.user!['weight_kg'], 80);
          await app.healthSyncNow();
          expect(saves.where((s) => s['day'] == date), isEmpty);
          saves.clear();
          await exporter.exportAll(forceRetry: true);
          expect(saves, isEmpty, reason: 'A preferences reload can expose an unconfirmed edit');
        } finally {
          store.release.complete();
          await failed;
        }
        expect(app.user!['weight_kg'], 80);
        await exporter.exportAll(forceRetry: true);
        await app.healthSyncNow();
        expect(saves, isEmpty);
        await app.updateProfile({'weight_kg': 71.5});
        expect(app.user!['weight_kg'], 71.5);
        await app.healthSyncNow();
        checkCommittedDay();
        await exporter.exportAll(forceRetry: true);
        await app.healthSyncNow();
        expect(saves, isEmpty);
      });
    }

    test('without a committed source only energy waits, even with a cached profile', () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(active, true);
      await prefs.setBool(resting, true);
      grants['steps'] = 'authorized';
      await measuredDay();
      expect(await exporter.exportAll(), 1);
      expect(samples().map((s) => s['type']), ['steps', 'steps']);
      expect(samples().map((s) => s['value']), [12, 29]);
      saves.clear();
      await exporter.exportAll(forceRetry: true);
      expect(saves, isEmpty);
      await exportEnergy();
      expect(samples().map((s) => s['type']).toSet(), {'active_energy', 'basal_energy'});
      saves.clear();
      await exporter.exportAll(forceRetry: true);
      await exportEnergy(forceRetry: true);
      expect(saves, isEmpty);
    });

    test('a verified midnight wrap reaches the dashboard and active export once', () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(active, true);
      final user = jsonDecode(prefs.getString('local_profile_json')!) as Map<String, dynamic>;
      final repo = LocalRepositoryImpl(getProfileMap: () => user);
      clock = DateTime(2026, 7, 30, 2, 30);
      await edRows(midnight - 1, midnight + 1200, family: 'gen5');
      final db = await LocalDb.instance;
      Future<void> reading(int offset, int count) async {
        await db.update('decoded_onehz', {'step_count': count},
            where: 'rec_ts = ?', whereArgs: [midnight + offset]);
      }
      await reading(-1, 65534);
      await reading(0, 2);
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final engine = DerivationEngine();
      for (final (last, expected) in [(302, 304), (4, 6)]) {
        await reading(60, last);
        expect(await engine.runDays(Profile.fromMap(user), {date}), 1);
        final day = await RelayDashboardDay.load(repo, clock);
        expect(day.activity.steps, expected);
        final estimate = day.activity.energyAt(clock, user);
        saves.clear();
        expect(await exportEnergy(), 1);
        final row = samples().single;
        expect(row['type'], 'active_energy');
        expect(row['time'], midnight * 1000);
        expect(row['end'], (midnight + 60) * 1000);
        expect(row['value'], estimate.activeKcal);
        expect(await exportEnergy(forceRetry: true), 0);
        expect(saves, hasLength(1));
      }
    });

    test('dashboard and Apple agree without a night and across late, incomplete and zero counts', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(active, true);
      await prefs.setBool(resting, true);
      final today = todayLabel();
      final start = localDayStartSec(today)!;
      clock = DateTime.fromMillisecondsSinceEpoch((start + 9000) * 1000);
      final user = jsonDecode(prefs.getString('local_profile_json')!) as Map<String, dynamic>;
      final repo = LocalRepositoryImpl(getProfileMap: () => user);
      Future<RelayEnergyDay> dashboard() async {
        final day = await RelayDashboardDay.load(repo, clock);
        return day.activity.energyAt(clock, user);
      }

      Future<void> counter(int total, List<int> spans) => LocalDb.putDayResult(
        dayId: today,
        algoVersion: kAlgoVersion,
        windowJson: '{}',
        payloadJson: jsonEncode({
          'date': today,
          'steps': {
            'source': 'strap_counter', 'value': total, 'band_measured': total,
            'by_source': {'strap_counter': total},
            'counter_coverage': {'samples': 3, 'dropped_boundaries': 0},
            'spans': [
              for (final (i, count) in spans.indexed)
                {'start_ts': start + i * 600, 'end_ts': start + (i + 1) * 600, 'steps': count},
            ],
          },
        }),
      );

      Future<List<Map>> sync() async {
        saves.clear();
        await exportEnergy();
        return saves.where((s) => s['day'] == today).toList();
      }

      double totalFor(Map save, String type) {
        final rows = (save['samples'] as List).cast<Map>();
        expect(rows.every((row) => row['type'] == type), isTrue);
        return rows.fold<double>(0, (sum, row) => sum + (row['value'] as num));
      }

      final empty = await dashboard();
      expect(empty.activeKcal, isNull);
      expect(totalFor((await sync()).single, 'basal_energy'), closeTo(empty.restingKcal!, 1e-9));
      await counter(20, [10, 10]);
      expect(totalFor((await sync()).single, 'active_energy'),
          closeTo((await dashboard()).activeKcal!, 1e-9));
      await counter(21, [10]);
      final incomplete = await dashboard();
      expect(incomplete.activeKcal, closeTo(21 * 80 * .00034, 1e-9));
      expect(await sync(), isEmpty, reason: 'do not clear the previous two intervals');
      await LocalDb.close();
      exporter = HealthExporter(isApple: true, now: () => clock);
      await counter(21, [10, 11]);
      expect(totalFor((await sync()).single, 'active_energy'),
          closeTo(incomplete.activeKcal!, 1e-9));
      expect(await sync(), isEmpty);
      await counter(0, []);
      final zero = await dashboard();
      expect(zero.activeKcal, 0);
      expect(zero.restingKcal, empty.restingKcal);
      final correction = (await sync()).single;
      expect(correction['samples'], isEmpty);
      expect(correction['retire'], {'active_energy': {'from': 0, 'to': 2}});
      expect(await sync(), isEmpty);
    });

    test('upgrade, partial grants, revocation and local switches are independent', () async {
      await measuredDay();
      final prefs = await SharedPreferences.getInstance();
      expect(await exporter.request(), HealthLinkState.needsPermission);
      expect(requests.single['types'], isNot(contains('ACTIVE_ENERGY_BURNED')));
      expect(requests.single['types'], isNot(contains('BASAL_ENERGY_BURNED')));
      expect(await exportEnergy(), 0);
      await prefs.setBool(active, true);
      grants['active_energy'] = 'denied';
      expect(await exporter.request(), HealthLinkState.needsPermission);
      expect(requests.last['types'], contains('ACTIVE_ENERGY_BURNED'));
      expect(requests.last['types'], isNot(contains('BASAL_ENERGY_BURNED')));
      expect(await exportEnergy(), 0);
      expect(saves, isEmpty);
      await prefs.setBool(resting, true);
      expect(await exporter.request(), HealthLinkState.ready);
      expect(requests.last['types'], contains('BASAL_ENERGY_BURNED'));
      await exportEnergy();
      expect(samples(), isNotEmpty);
      expect(samples().every((s) => s['type'] == 'basal_energy'), isTrue);
      saves.clear();
      grants['basal_energy'] = 'denied';
      await profile(90);
      await exportEnergy();
      grants['active_energy'] = 'authorized';
      await prefs.setBool(active, false);
      await exportEnergy();
      expect(saves, isEmpty);
    });

    test('corrections, undo, uncertain saves and confirmed zero target only owned slots', () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(active, true);
      grants['steps'] = 'authorized';
      await measuredDay();
      saved = false;
      expect(await exportEnergy(), 0);
      final first = saves.single;
      await LocalDb.close();
      saved = true;
      exporter = HealthExporter(isApple: true, now: () => clock);
      expect(await exportEnergy(), 1);
      expect(saves.last, first);
      expect(await exportEnergy(forceRetry: true), 0);
      expect(saves, hasLength(2));
      final rows = (first['samples'] as List).where((s) => s['type'] == 'active_energy');
      expect(rows.map((s) => s['value']), [12 * 80 * .00034, 29 * 80 * .00034]);
      expect(rows.first['time'], (midnight + 20000) * 1000);
      expect(rows.last['end'], (midnight + 22100) * 1000);
      saves.clear();
      await measuredDay(shorter: true);
      saved = false;
      expect(await exportEnergy(), 0);
      expect(saves.single['retire'], {
        'active_energy': {'from': 1, 'to': 2},
        'steps': {'from': 1, 'to': 2},
      });
      saved = true;
      await measuredDay();
      expect(await exportEnergy(), 1);
      expect(saves.last, first);
      await profile(70);
      expect(await exportEnergy(), 1);
      expect((saves.last['samples'] as List).last['value'], 29 * 70 * .00034);
      saves.clear();
      Future<void> flat(int dropped) => LocalDb.putDayResult(
        dayId: date, algoVersion: 41, windowJson: '{}', finalized: true,
        payloadJson: jsonEncode({
          'steps': {
            'source': 'strap_counter', 'band_measured': 0, 'value': 0, 'spans': [],
            'counter_coverage': {'samples': 2, 'dropped_boundaries': dropped},
          },
        }),
      );
      await flat(1);
      expect(await exportEnergy(), 0);
      await measuredDay(partial: true);
      await exportEnergy();
      await measuredDay(conflict: true);
      await exportEnergy();
      await measuredDay(imported: true);
      await exportEnergy();
      expect(saves, isEmpty);
      await flat(0);
      saved = false;
      expect(await exportEnergy(), 0);
      final uncertain = await AppleSyncHistory.load(date);
      expect(uncertain.summaries, hasLength(2));
      for (final summary in uncertain.summaries) {
        expect(summary.pendingCount, 1);
        expect(summary.failedCount, 0);
        expect(summary.sentCount, 2);
      }
      saved = true;
      saves.clear();
      expect(await exportEnergy(), 1);
      expect(samples(), isEmpty);
      expect(saves.single['retire'], {
        'active_energy': {'from': 0, 'to': 2},
        'steps': {'from': 0, 'to': 2},
      });
      expect((await AppleSyncHistory.load(date)).entries, isEmpty);
      await measuredDay();
      expect(await exportEnergy(), 1);
      expect(samples(), hasLength(4));
      final history = await AppleSyncHistory.load(date);
      expect(history.summaries.singleWhere((s) => s.type == HealthPermType.steps).total, 41);
      expect(history.summaries.singleWhere((s) => s.type == HealthPermType.activeEnergy).total,
          closeTo(41 * 70 * .00034, 1e-9));
    });

    test('late active intervals do not require sleep, a steps grant or a finalized day', () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(active, true);
      committed = const Profile();
      await measuredDay(finalized: false);
      expect(await exportEnergy(), 0);
      expect(saves, isEmpty);
      committed = const Profile(weightKg: 80);
      clock = DateTime.fromMillisecondsSinceEpoch((midnight + 22050) * 1000);
      expect(await exportEnergy(), 0, reason: 'no partial snapshot');
      clock = clock.add(const Duration(minutes: 2));
      expect(await exportEnergy(), 1);
      expect(samples().map((s) => s['type']), ['active_energy', 'active_energy']);
      expect(await exportEnergy(forceRetry: true), 0);
      saves.clear();
      grants['active_energy'] = 'denied';
      await measuredDay(finalized: false, shorter: true);
      expect(await exportEnergy(), 0);
      expect(saves, isEmpty);
      grants['active_energy'] = 'authorized';
      expect(await exportEnergy(), 1);
      expect(samples().single['value'], 12 * 80 * .00034);
      expect(saves.single['retire'], {'active_energy': {'from': 1, 'to': 2}});
    });

    test('resting without a day result grows, shrinks and closes at local midnight', () async {
      await (await SharedPreferences.getInstance()).setBool(resting, true);
      clock = DateTime(2026, 11, 1, 23, 30);
      final start = DateTime(2026, 11, 1);
      final next = DateTime(2026, 11, 2);
      final hours = next.difference(start).inHours;
      await exportEnergy();
      final elapsed = (saves.last['samples'] as List).cast<Map>();
      expect(elapsed, hasLength(hours));
      final estimate = relayEnergyForDay(
        dayId: '2026-11-01',
        now: clock,
        profile: const Profile(ageYears: 30, heightCm: 175, weightKg: 80, sex: 'm'),
        strapSteps: null,
      );
      expect(elapsed.map((s) => s['value']), estimate.restingBuckets!.map((s) => s.kcal));
      expect(elapsed.fold<double>(0, (sum, s) => sum + (s['value'] as num)),
          closeTo(estimate.restingKcal!, 1e-9));
      expect(samples().last['end'], clock.millisecondsSinceEpoch);
      saves.clear();
      expect(await exportEnergy(forceRetry: true), 0);
      expect(saves, isEmpty);
      clock = start.add(const Duration(minutes: 40));
      await exportEnergy();
      expect(saves.single['retire'], {'basal_energy': {'from': 1, 'to': hours}});
      expect(samples().single['end'], clock.millisecondsSinceEpoch);
      saves.clear();
      clock = start.add(const Duration(minutes: 55));
      await exportEnergy();
      expect(samples().single['time'], start.millisecondsSinceEpoch);
      expect(samples().single['end'], clock.millisecondsSinceEpoch);
      await LocalDb.close();
      saves.clear();
      clock = next.add(const Duration(minutes: 10));
      exporter = HealthExporter(isApple: true, now: () => clock);
      await exportEnergy();
      expect(saves.map((s) => s['day']), ['2026-11-01', '2026-11-02']);
      expect((saves.first['samples'] as List).last['end'], next.millisecondsSinceEpoch);
      expect(samples().last['time'], next.millisecondsSinceEpoch);
      expect(samples().last['end'], clock.millisecondsSinceEpoch);
    });
  });

  for (final (name, device, family, count, allowed) in [
    ('secondary counter', 'secondary', 'gen5', 670, true),
    ('secondary HR only', 'secondary', 'gen4', null, true),
    ('unstamped primary', '', null, 670, false),
    ('primary family change', '', 'gen4', null, false),
  ]) {
    test('Apple strap steps with $name in a gap', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      grants
        ..clear()
        ..['steps'] = 'authorized'
        ..['active_energy'] = 'authorized';
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('health_share_active_energy', true);
      const profile = Profile(weightKg: 80);
      exporter = HealthExporter(isApple: true, now: () => DateTime(2026, 8, 3));
      final db = await LocalDb.instance;
      for (final (id, offset, steps, stamp) in [
        ('', 0, 500, 'gen5'), (device, 60, count, family), ('', 120, 620, 'gen5'),
      ]) {
        final ts = midnight + 3600 + offset;
        await db.insert('decoded_onehz', {
          'device_id': id, 'rec_ts': ts, 'ts_ms': ts * 1000,
          'counter': ts, 'device_family': stamp, 'step_count': steps, 'hr': 72,
        });
      }
      await LocalDb.close();
      final engine = DerivationEngine();
      Future<Map<String, dynamic>> derive() async {
        final loaded = await engine.debugLoadOwnedSubstrate(
            midnight, midnight + 86399, day: date);
        final sub = loaded.slice(midnight, midnight + 86400);
        if (family == 'gen4') expect(sub.deviceFamily, isNull);
        final bundle = <String, dynamic>{};
        DerivationEngine.applyDayActivity(
          isIOS: true, daySub: sub, bundle: bundle, scalars: {},
          profile: profile, dayStartSec: midnight,
          dayCalendarEndSec: midnight + 86400, dataNowSec: midnight + 3721,
          sleepOnsetSec: 0, sleepOffsetSec: 0, liveStepsReal: 350,
        );
        return bundle;
      }
      final first = await derive();
      final bundle = await derive();
      expect(bundle['steps'], first['steps']);
      await LocalDb.putDayResult(dayId: date, algoVersion: kAlgoVersion,
          windowJson: '{}', finalized: true, payloadJson: jsonEncode(bundle));
      await LocalDb.close();
      expect(bundle['steps']['value'], allowed ? 120 : null);
      expect(await exporter.exportAll(energyProfile: () => profile), allowed ? 1 : 0);
      if (!allowed) {
        expect(samples(), isEmpty);
        return;
      }
      expect(samples().map((s) => s['type']), ['steps', 'active_energy']);
      expect(samples().map((s) => s['value']), [120, 120 * 80 * .00034]);
      expect(samples().last['time'], (midnight + 3600) * 1000);
    });
  }

  for (final olderPending in [false, true]) {
    test('replaced Apple day exports once after reopen, older pending=$olderPending', () async {
      grants['steps'] = 'authorized';
      if (olderPending) {
        await LocalDb.putDayResult(dayId: '2026-07-29', algoVersion: 41,
            windowJson: '{}', finalized: true, payloadJson: '{}');
      }
      await LocalDb.putDayResult(dayId: date, algoVersion: 40, windowJson: '{}',
          finalized: true, payloadJson: '{"scalars":{"rhr":50},"steps":{"source":"phone","value":350}}');
      expect(await exporter.exportAll(), 3);
      expect(samples().map((s) => s['value']), [50, 52, 53]);
      saves.clear();
      await measuredDay();
      await LocalDb.close();
      final reopened = HealthExporter(isApple: true);
      expect(await reopened.exportAll(), 1);
      expect(samples().map((s) => s['value']), [12, 29]);
      expect(await reopened.exportAll(forceRetry: true), 0);
      expect(saves, hasLength(1));
    });
  }

  test('imported scalars never displace local band minutes', () async {
    grants['heart_rate'] = 'authorized';
    await LocalDb.putDayResult(
      dayId: '2026-07-31',
      algoVersion: 41,
      payloadJson: '{"scalars":{"rhr":99}}',
      windowJson: '{}',
      source: 'whoop_export',
      series: {'rhr': 99},
      finalized: true,
    );
    final ts = DateTime(2026, 7, 31, 16).millisecondsSinceEpoch ~/ 1000;
    await (await LocalDb.instance).insert('decoded_onehz', {
      'rec_ts': ts,
      'ts_ms': ts * 1000,
      'counter': 1,
      'hr': 63,
    });
    expect(await exporter.exportAll(), 3);
    expect(samples().map((s) => s['value']), [63, 52, 53]);
  });

  for (final beforeMidnight in [true, false]) {
    final first = beforeMidnight ? 'before' : 'after';
    test('finalized import first synced $first midnight sends only late band minutes', () async {
      grants
        ..clear()
        ..['heart_rate'] = 'authorized';
      final nextDay = DateTime(2026, 7, 31);
      final last = SyntheticDay.sec(nextDay) - 60;
      var clock = nextDay.add(Duration(seconds: beforeMidnight ? -55 : 5));
      exporter = HealthExporter(isApple: true, now: () => clock);
      await measuredDay(imported: true);
      await edRows(last - 60, last - 59, hr: 62);
      // A later secondary reading hides the change from a day-wide maximum.
      await edRows(last + 1, last + 2, id: 'secondary', hr: 155);
      expect(await exporter.exportAll(), 1);
      expect(samples().single['value'], 62);
      expect(await LocalDb.getCursor('health_export_through') ?? '', beforeMidnight ? '' : date);
      saves.clear();
      await LocalDb.close();
      clock = nextDay.add(const Duration(minutes: 1));
      exporter = HealthExporter(isApple: true, now: () => clock);
      await edRows(last, last + 1, hr: 68);
      expect(await exporter.exportAll(), 1);
      expect(samples().single, {'type': 'heart_rate', 'time': last * 1000, 'value': 68});
      expect(await exporter.exportAll(forceRetry: true), 0);
      expect(saves, hasLength(1));
      saves.clear();
      await edRows(last, last + 1, hr: 72);
      saved = false;
      expect(await exporter.exportAll(), 0);
      expect(samples().single['value'], 72);
      saves.clear();
      saved = true;
      expect(await exporter.exportAll(), 1);
      expect(samples().single['value'], 72);
      expect(await exporter.exportAll(), 0);
      expect(saves, hasLength(1));
    });
  }

  test('missing replacement data never clears or completes the day', () async {
    grants
      ..clear()
      ..['resp_rate'] = 'authorized';
    expect(await exporter.exportAll(), 1);
    expect(samples().single['value'], 14);
    expect(await LocalDb.getCursor('health_export_through'), '2026-08-01');
    expect(await exporter.exportAll(forceRetry: true), 0);
    expect(saves, hasLength(1));
  });

  test('off, missing grants and a failed sheet cannot report ready', () async {
    SharedPreferences.setMockInitialValues({});
    expect(await exporter.request(), HealthLinkState.needsPermission);
    expect(await exporter.exportAll(forceRetry: true), 0);
    expect(requests, isEmpty);
    await (await SharedPreferences.getInstance()).setBool(
      kHealthSyncPref,
      true,
    );
    completed = false;
    expect(await exporter.request(), HealthLinkState.needsPermission);
    completed = true;
    grants
      ..['resting_hr'] = 'denied'
      ..['resp_rate'] = 'notDetermined'
      ..['hrv'] = 'unknown'
      ..['workout'] = 'authorized';
    expect(await exporter.request(), HealthLinkState.needsPermission);
    expect(await exporter.exportAll(reset: true), 0);
    expect(saves, isEmpty);
    expect(await LocalDb.getCursor('health_export_through'), isNull);
  });

  test('only authorized vitals, no legacy clears or workout exports', () async {
    expect(await exporter.request(), HealthLinkState.ready);
    expect(requests.single['types'], [
      'RESTING_HEART_RATE',
      'RESPIRATORY_RATE',
      'HEART_RATE',
      'SLEEP_IN_BED',
      'STEPS',
    ]);
    expect(
      requests.single['permissions'],
      List.filled(5, HealthDataAccess.WRITE.index),
    );
    expect(
      await exporter.exportWorkout({'start_ts': 1, 'end_ts': 20}),
      isFalse,
    );
    expect(await exporter.exportAll(), 2);
    expect(samples().map((s) => s['type']), ['resting_hr', 'resting_hr']);
    saves.clear();
    await LocalDb.close();
    grants.addAll({
      'heart_rate': 'authorized',
      'hrv': 'authorized',
      'resp_rate': 'authorized',
    });
    final db = await LocalDb.instance;
    final ts = DateTime(2026, 8, 1, 9).millisecondsSinceEpoch ~/ 1000;
    for (final device in ['', 'other', 'unlabelled']) {
      await db.insert('decoded_onehz', {
        'rec_ts': ts,
        'ts_ms': ts * 1000,
        'counter': 1,
        'hr': device.isEmpty ? 72 : 180,
        'source': device == 'other' ? 'chest' : null,
        'device_id': device,
      });
    }
    expect(await exporter.exportAll(), 1);
    expect(samples().map((s) => s['value']), [14, 72],
        reason: 'expanding grants must not replay the two saved resting rates');
    expect(await exporter.exportAll(forceRetry: true), 0);
    expect(saves, hasLength(1));
  });

  test(
    'refused saves do not advance; switch off stops the following day',
    () async {
      saved = false;
      expect(await exporter.exportAll(), 0);
      expect(await LocalDb.getCursor('health_export_through') ?? '', '');
      saves.clear();
      saved = switchOff = true;
      expect(await exporter.exportAll(forceRetry: true), 1);
      expect(saves.single['day'], '2026-08-01');
      expect(await LocalDb.getCursor('health_export_through'), '2026-08-01');
      expect(await exporter.exportAll(forceRetry: true), 0);
      expect(saves, hasLength(1));
    },
  );

  test(
    'no native writer (non-iOS host) reads as unsupported, not failed',
    () async {
      final writer = HealthKitRmssdWriter(
        channel: const MethodChannel('nothing/here'),
      );
      expect(await writer.requestAuthorization(), 'unsupported');
      expect(await writer.status(), 'unsupported');
    },
  );

  test('finalized primary minute corrections survive reopen without replaying vitals', () async {
    grants['heart_rate'] = 'authorized';
    final ts = DateTime(2026, 8, 1, 9).millisecondsSinceEpoch ~/ 1000;
    final db = await LocalDb.instance;
    for (final (second, hr) in [(ts, 60), (ts + 120, 70)]) {
      await db.insert('decoded_onehz', {
        'device_id': '', 'ts_ms': second * 1000, 'rec_ts': second, 'counter': second, 'hr': hr,
      });
    }
    expect(await exporter.exportAll(), 2);
    expect(samples().where((m) => m['type'] == 'heart_rate').map((m) => m['value']), [60, 70]);
    saves.clear();
    await db.update('decoded_onehz', {'hr': 68}, where: 'rec_ts = ?', whereArgs: [ts]);
    await LocalDb.close();
    exporter = HealthExporter(isApple: true);
    saved = false;
    expect(await exporter.exportAll(), 0);
    expect(samples().single, {'type': 'heart_rate', 'time': ts * 1000, 'value': 68});
    saved = true;
    expect(await exporter.exportAll(), 1);
    expect(saves.last, saves.first);
    expect(saves, hasLength(2));
    expect(await exporter.exportAll(forceRetry: true), 0);
    expect(saves, hasLength(2));
  });

  test('a matching legacy day receipt restores minute acknowledgements without a replay', () async {
    grants..clear()..['heart_rate'] = 'authorized';
    const day = '2026-08-01';
    final ts = localDayStartSec(day)! + 9 * 3600;
    await edRows(ts, ts + 1, hr: 60);
    await edRows(ts + 120, ts + 121, hr: 70);
    expect(await exporter.exportAll(), 1);
    saves.clear();
    await LocalDb.deleteCursor('health_apple_minutes:$day');
    const retryKey = 'health_export_retry_state';
    final prior = (await LocalDb.getCursor(retryKey))!;
    await LocalDb.setCursor(retryKey, prior.replaceAll(':hr2:', ':hr:'));
    expect(await exporter.exportAll(), 0);
    expect(saves, isEmpty);
    await edRows(ts, ts + 1, hr: 68);
    expect(await exporter.exportAll(), 1);
    expect(samples().single, {'type': 'heart_rate', 'time': ts * 1000, 'value': 68});
  });

  test('ordinary and reset never send legacy nightly HRV after upgrade', () async {
    grants..clear()..['hrv'] = 'authorized'..['rmssd'] = 'authorized';
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('health_share_rmssd', true);
    await LocalDb.setCursor('health_apple_digest:hrv:$date', 'old SDNN');
    await LocalDb.setCursor('health_apple_digest:rmssd:$date', 'old RMSSD');
    expect(await exporter.requestRmssdIfUndecided(), isFalse);
    expect(await exporter.check(), HealthLinkState.needsPermission);
    expect(appleOptionalChoices(prefs), isEmpty);
    for (final (source, devices, partial, family) in [
      ('band', '', false, 'gen5'),
      ('band', '', true, 'gen5'),
      ('band', 'other', false, 'gen5'),
      ('band', ',other', false, 'gen5'),
      (null, null, false, 'gen5'),
      ('whoop_export', '', false, 'gen5'),
      ('band', '', false, 'unknown'),
      ('band', '', false, 'gen4'),
    ]) {
      await LocalDb.putDayResult(
        dayId: date, algoVersion: kAlgoVersion, partial: partial, finalized: !partial,
        deviceFamily: family, coverageDevices: devices, source: source,
        windowJson: '{}', series: const {'rmssd': 68},
        payloadJson: jsonEncode({
          'date': date, 'device_family': family, 'imported': source == 'whoop_export',
          'scalars': {'sdnn_window': family == 'gen4' ? 43 : 42, 'rmssd': 68},
          'sleep': {'window': {'value': {
            'onset_ms': (midnight - 3600) * 1000, 'offset_ms': (midnight + 21600) * 1000,
          }}},
        }),
      );
      for (final reset in [false, true]) {
        saves.clear();
        await exporter.exportAll(reset: reset);
        expect(samples(), isEmpty,
            reason: '$source/$devices/$partial/$family reset=$reset');
        expect(await exporter.exportAll(), 0);
        expect(await exporter.catchUpRmssd(), 0);
        expect(await LocalDb.getCursor('health_apple_digest:hrv:$date'), 'old SDNN');
        expect(await LocalDb.getCursor('health_apple_digest:rmssd:$date'), 'old RMSSD');
      }
    }
  });

  test('a Gen5 wake date cannot turn overnight raw counts into Celsius', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('health_share_wrist_temperature', true);
    final truth = SyntheticDay(DateTime.parse(date));
    for (final (raw, points) in truth.primaryBatches().take(14)) {
      await LocalDb.commitSyncBatch(raw, points, deviceFamily: 'gen5');
    }
    final db = await LocalDb.instance;
    final now = truth.start.add(const Duration(hours: 14));
    exporter = HealthExporter(isApple: true, now: () => now,
        deleteTimeout: const Duration(milliseconds: 100));
    messenger.setMockMethodCallHandler(auth, (call) async {
      if (call.method == 'writeStatus') {
        return [
          {'type': 'wrist_temperature', 'status': 'authorized'},
          {'type': 'rmssd', 'status': 'authorized'},
        ];
      }
      expect(call.method, 'saveMeasurement');
      saves.add(call.arguments as Map);
      expect(saves.last['type'], 'wrist_temperature');
      return 'written';
    });
    final repo = LocalRepositoryImpl(getProfileMap: () => const {});
    Future<bool> deriveAndSave({double? expectedCelsius}) async {
      expect(await DerivationEngine().runDays(edProfile, {date}, force: true), 1);
      final payload = (await LocalDb.dayResult(date))!['payload_json'] as String;
      final night = jsonDecode(payload) as Map;
      expect(night['device_family'], 'gen5');
      expect(night['scalars']['skin_temp_adc'], 3300);
      expect((await repo.getPastNight(date))?.skinTemperatureC, expectedCelsius);
      return await exporter.exportAll() == 1;
    }
    // Both units look numerically identical. Only the source columns differ.
    await db.rawUpdate('UPDATE decoded_onehz SET skin_temp_c = 33');
    await db.rawUpdate('UPDATE decoded_onehz SET skin_temp_cand = 3300 '
        'WHERE rec_ts < ?', [midnight]);
    expect(await deriveAndSave(), isFalse);
    await db.rawUpdate('UPDATE decoded_onehz SET skin_temp_cand = NULL, '
        'device_family = NULL WHERE rec_ts < ?', [midnight]);
    expect(await deriveAndSave(), isFalse);
    expect(saves, isEmpty);
    await db.rawUpdate("UPDATE decoded_onehz SET device_family = 'gen5' "
        'WHERE rec_ts < ?', [midnight]);
    await edRows(midnight, midnight + 30, id: 'other');
    await db.rawUpdate("UPDATE decoded_onehz SET skin_temp_cand = 30000 WHERE device_id = 'other'");
    await prefs.setBool('health_share_rmssd', true);
    expect(await deriveAndSave(expectedCelsius: 33), isTrue);
    expect(saves.map((s) => s['type']), ['wrist_temperature']);
    expect(saves.last['value'], 33.0);
    expect(await LocalDb.getCursor('health_apple_digest:rmssd:$date'), isNull);
    expect(await LocalDb.getCursor('health_apple_digest:wrist_temperature:$date'), isNotEmpty);
    await LocalDb.close();
    expect(await exporter.exportAll(), 0);
    expect(await exporter.exportAll(forceRetry: true), 0);
    expect(saves, hasLength(1));
    await prefs.setBool('health_share_rmssd', false);
    await prefs.setBool('health_share_wrist_temperature', false);
    expect(await exporter.exportAll(reset: true), 0);
    expect(saves, hasLength(1), reason: 'prior grants cannot revive disabled choices');
    await prefs.setBool('health_share_rmssd', true);
    await prefs.setBool('health_share_wrist_temperature', true);
    final reopened = await LocalDb.instance;
    final original = (await LocalDb.dayResult(date))!['payload_json'] as String;
    final altered = jsonDecode(original) as Map;
    altered['scalars']['skin_temp_adc'] = 3310;
    await reopened.update('day_result', {'payload_json': jsonEncode(altered)},
        where: 'day_id = ?', whereArgs: [date]);
    await LocalDb.putMetricSeriesValue(date, 'skin_temp_adc', 3310);
    final receipt = await LocalDb.getCursor('health_apple_digest:wrist_temperature:$date');
    saves.clear();
    expect(await exporter.exportAll(reset: true), 0);
    expect(saves, isEmpty,
        reason: 'matching scalars are not proof of the measured Celsius mean');
    expect(await LocalDb.getCursor('health_apple_digest:wrist_temperature:$date'), receipt);
    await reopened.update('day_result', {'payload_json': original},
        where: 'day_id = ?', whereArgs: [date]);
    await LocalDb.putMetricSeriesValue(date, 'skin_temp_adc', 3300);
    await reopened.rawUpdate("UPDATE metric_method SET method = 'device' "
        "WHERE date = ? AND key = 'skin_temp_adc'", [date]);
    saves.clear();
    expect(await exporter.exportAll(reset: true), 0);
    expect(saves, isEmpty, reason: 'an unverified temperature method cannot authorize a save');
    await reopened.rawUpdate("UPDATE decoded_rr SET device_family = 'gen4' "
        "WHERE device_id = '' AND rec_ts < ?", [midnight]);
    expect(await DerivationEngine().runDays(edProfile, {date}, force: true), 1);
    saves.clear();
    expect(await exporter.exportAll(reset: true), 1);
    expect(saves.map((s) => s['type']), ['wrist_temperature'],
        reason: 'mixed RR generations must not suppress independent Gen5 Celsius');
    await reopened.rawDelete("DELETE FROM metric_method WHERE date = ? AND key = 'skin_temp_adc'", [date]);
    expect(await exporter.exportAll(reset: true), 0);
    expect(saves, hasLength(1), reason: 'a missing method cannot authorize another write');
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a daytime strap switch does not disqualify a verified Gen5 night', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('health_share_wrist_temperature', true);
    await prefs.setBool('health_share_rmssd', true);
    final truth = SyntheticDay(DateTime.parse(date));
    for (final (raw, points) in truth.primaryBatches().take(14)) {
      await LocalDb.commitSyncBatch(raw, points, deviceFamily: 'gen5');
    }
    final db = await LocalDb.instance;
    await db.rawUpdate('UPDATE decoded_onehz SET skin_temp_c = 33.8');
    await edRows(midnight + 36000, midnight + 36060, family: 'gen4');
    final engine = DerivationEngine();
    expect(await engine.runDays(edProfile, {date}, force: true), 1);
    final payload = (await LocalDb.dayResult(date))!['payload_json'] as String;
    final night = jsonDecode(payload) as Map;
    expect(night['device_family'], isNull);
    final scalars = night['scalars'] as Map;
    final repo = LocalRepositoryImpl(getProfileMap: () => const {});
    expect((await repo.getPastNight(date))?.skinTemperatureC, 33.8);
    expect(scalars['sdnn_quiet'], isPositive);
    expect(scalars['sdnn_quiet'], isNot(scalars['sdnn_window']));
    final writes = <String, num>{};
    messenger.setMockMethodCallHandler(auth, (call) async {
      if (call.method == 'writeStatus') {
        return [
          for (final type in ['hrv', 'rmssd', 'wrist_temperature'])
            {'type': type, 'status': 'authorized'},
        ];
      }
      final args = call.arguments as Map;
      if (call.method == 'saveVitals') {
        final sample = (args['samples'] as List).single as Map;
        writes[sample['type'] as String] = sample['value'] as num;
        return true;
      }
      expect(call.method, 'saveMeasurement');
      expect(args['type'], 'wrist_temperature');
      writes[args['type'] as String] = args['value'] as num;
      return 'written';
    });
    await exporter.exportAll();
    expect(writes, {'wrist_temperature': 33.8});
    expect(await LocalDb.getCursor('health_apple_digest:wrist_temperature:$date'), isNotEmpty);
    for (final type in ['hrv', 'rmssd']) {
      expect(await LocalDb.getCursor('health_apple_digest:$type:$date'), isNull);
    }
    writes.clear();
    expect(await exporter.exportAll(), 0);
    expect(writes, isEmpty);
    Future<void> replay(Map current, Set<String> expected) async {
      await db.update('day_result', {'payload_json': jsonEncode(current)},
          where: 'day_id = ?', whereArgs: [date]);
      writes.clear();
      await exporter.exportAll(reset: true);
      expect(writes.keys, unorderedEquals(expected));
    }
    await replay({...night, 'clinical': {}}, {'wrist_temperature'});
    final proofs = night['health_night_proofs'] as Map;
    expect(proofs, isNot(contains('sdnn_window')));
    final onlySdnn = {
      ...night,
      'health_night_proofs': {'sdnn_quiet': proofs['sdnn_quiet']},
    };
    await replay(onlySdnn, {});
    expect((await repo.getPastNight(date))?.skinTemperatureC, isNull);
    for (final quiet in [null, 0, 'invalid']) {
      await replay({
        ...night, 'scalars': {...scalars, 'sdnn_quiet': quiet},
      }, {'wrist_temperature'});
    }
    await replay({
      ...night, 'health_night_proofs': {...proofs, 'sdnn_quiet': 'stale'},
    }, {'wrist_temperature'});
    final indexProof = LocalDb.healthNightMetricProof(
      night['health_sleep_proof'], 'sdnn_window', scalars['sdnn_window'],
      'gen5', seriesMethodFor('gen5')!('sdnn_window'),
    );
    await replay({
      ...night, 'health_night_proofs': {'sdnn_window': indexProof},
    }, {});
    final method = seriesMethodFor('gen5')!('rmssd');
    await db.insert('metric_method', {
      'date': date, 'key': 'rmssd', 'method': method.method,
      'family': method.family, 'class': method.cls,
    });
    await replay(onlySdnn, {});
    await replay({...night, 'health_night_proofs': {}}, {});
    await db.delete('metric_method', where: 'date = ? AND key = ?', whereArgs: [date, 'rmssd']);
    await replay({...night, 'coverage': {...night['coverage'] as Map, 'rr_beats': 900}},
        {'wrist_temperature'});
    await replay(night, {'wrist_temperature'});
    for (final source in ['manual', 'confirmed']) {
      await LocalDb.putSleepOverride(dayId: date, onsetTs: midnight - 1800,
          offsetTs: midnight + 6 * 3600, source: source);
      writes.clear();
      expect(await exporter.exportAll(reset: true), 0);
      expect(writes, isEmpty);
      expect(await engine.runDays(edProfile, {date}, force: true), 1);
      await exporter.exportAll(reset: true);
      expect(writes.keys, unorderedEquals(['wrist_temperature']), reason: source);
    }
    expect(await db.rawUpdate('UPDATE decoded_rr SET rr_ms = rr_ms + 1 WHERE rec_ts = ?', [midnight]),
        greaterThan(0));
    writes.clear();
    expect(await exporter.exportAll(reset: true), 0);
    expect(writes, isEmpty);
    expect(await db.rawUpdate("UPDATE decoded_rr SET device_family = 'gen4' "
        "WHERE device_id = '' AND rec_ts < ?", [midnight]), greaterThan(0));
    expect(await engine.runDays(edProfile, {date}), 1);
    await exporter.exportAll(reset: true);
    expect(writes, {'wrist_temperature': 33.8},
        reason: 'mixed overnight beats cannot authorize either HRV type');
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('Recovery HRV asks only after opt-in and only while undecided', () async {
    final prefs = await SharedPreferences.getInstance();
    final calls = <String>[];
    var status = 'notDetermined';
    var disable = false;
    messenger.setMockMethodCallHandler(rmssd, (call) async {
      calls.add(call.method);
      if (disable) await prefs.setInt('health_rmssd_from_ms', 0);
      if (call.method == 'requestAuthorization') status = 'authorized';
      return status;
    });
    expect(await exporter.requestRmssdIfUndecided(), isFalse);
    await prefs.setInt('health_rmssd_from_ms', midnight * 1000);
    await prefs.setBool(kHealthSyncPref, false);
    expect(await exporter.requestRmssdIfUndecided(), isFalse);
    expect(calls, isEmpty);
    await prefs.setBool(kHealthSyncPref, true);
    for (final decision in ['unsupported', 'unknown', 'denied', 'authorized']) {
      status = decision;
      expect(await exporter.requestRmssdIfUndecided(), isFalse);
      expect(calls, ['status']);
      calls.clear();
    }
    status = 'notDetermined';
    disable = true;
    expect(await exporter.requestRmssdIfUndecided(), isFalse);
    expect(calls, ['status']);
    calls.clear();
    disable = false;
    await prefs.setInt('health_rmssd_from_ms', midnight * 1000);
    expect(await Future.wait([
      exporter.requestRmssdIfUndecided(),
      exporter.requestRmssdIfUndecided(),
    ]), [true, false]);
    expect(await exporter.requestRmssdIfUndecided(), isFalse);
    expect(calls, ['status', 'requestAuthorization', 'status', 'status']);
    expect(requests, isEmpty);
  });

  test('Recovery HRV foreground waits for the shell and verifies the sheet result', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('health_rmssd_from_ms', midnight * 1000);
    final app = _AppleApp(exporter)..healthSyncEnabled = true;
    addTearDown(app.dispose);
    final calls = <String>[];
    var status = 'notDetermined';
    messenger.setMockMethodCallHandler(rmssd, (call) async {
      calls.add(call.method);
      if (call.method == 'requestAuthorization') {
        status = 'denied';
        return 'authorized';
      }
      return status;
    });
    await app.maybeRequestRmssdHealth();
    expect(calls, isEmpty);
    app.allowRmssdPrompt();
    await app.maybeRequestRmssdHealth();
    expect(calls, ['status', 'requestAuthorization', 'status']);
    await app.maybeRequestRmssdHealth();
    expect(calls.where((c) => c == 'requestAuthorization'), hasLength(1));
    expect(saves, isEmpty);
    expect(requests, isEmpty);
  });

  test('Recovery HRV waits for an active startup even when lifecycle is unknown', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('health_rmssd_from_ms', midnight * 1000);
    final app = _AppleApp(exporter)..healthSyncEnabled = true..allowRmssdPrompt();
    addTearDown(app.dispose);
    final calls = <String>[];
    messenger.setMockMethodCallHandler(rmssd, (call) async {
      calls.add(call.method);
      return call.method == 'status' ? 'notDetermined' : 'denied';
    });
    binding.resetInternalState();
    expect(binding.lifecycleState, isNull);
    await app.maybeRequestRmssdHealth();
    expect(await exporter.request(), HealthLinkState.needsPermission);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await app.maybeRequestRmssdHealth();
    expect(await exporter.request(), HealthLinkState.needsPermission);
    expect(calls, isEmpty);
    expect(requests, isEmpty);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await app.maybeRequestRmssdHealth();
    expect(calls, ['status', 'requestAuthorization']);
  });

  test('Recovery HRV defers a paused permission check until one active resume', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('health_rmssd_from_ms', midnight * 1000);
    final app = _AppleApp(exporter)..healthSyncEnabled = true..allowRmssdPrompt();
    addTearDown(app.dispose);
    final started = Completer<void>();
    final held = Completer<String>();
    final prompts = <AppLifecycleState?>[];
    var status = 'notDetermined';
    messenger.setMockMethodCallHandler(rmssd, (call) async {
      if (call.method == 'status') {
        if (started.isCompleted) return status;
        started.complete();
        return held.future;
      }
      expect(call.method, 'requestAuthorization');
      prompts.add(binding.lifecycleState);
      return status = 'denied';
    });
    final pending = app.maybeRequestRmssdHealth();
    await started.future;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    held.complete(status);
    await pending;
    await app.maybeRequestRmssdHealth();
    expect(await exporter.request(), HealthLinkState.needsPermission);
    expect(prompts, isEmpty);
    expect(requests, isEmpty);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await app.maybeRequestRmssdHealth();
    await app.maybeRequestRmssdHealth();
    expect(prompts, [AppLifecycleState.resumed]);
  });

  test('2.1 requests only selected types and ignores stale grants after cancellation', () async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
    final app = _AppleApp(exporter);
    addTearDown(app.dispose);
    final prompted = <String>[];
    messenger.setMockMethodCallHandler(auth, (call) async {
      final types = (call.arguments as Map)['types'];
      expect(types, ['steps']);
      if (call.method == 'requestWrite') {
        prompted.addAll((types as List).cast<String>());
        return false;
      }
      expect(call.method, 'writeStatus');
      return [
        {'type': 'steps', 'status': 'denied'},
        {'type': 'sleep', 'status': 'authorized'},
      ];
    });
    expect(await app.saveAppleSelection({HealthPermType.workout}), isFalse);
    expect(await app.saveAppleSelection({}), isFalse);
    expect(app.healthSyncEnabled, isFalse);
    expect(await app.saveAppleSelection({HealthPermType.steps}), isTrue);
    expect(prompted, ['steps']);
    expect(app.healthPermissions, {'steps': HealthWriteAuth.denied});
    expect(app.healthState, HealthLinkState.needsPermission);
    expect(await exporter.canShareAppleSleep(), isFalse);
    expect(await exporter.check(), HealthLinkState.needsPermission);
    expect(requests, isEmpty);
    expect(saves, isEmpty);
  });

  test('2.1 legacy narrowing excludes measured Steps despite stale grants on reopen', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('health_hrv_from_ms', 12345);
    await Prefs.reload();
    grants
      ..clear()
      ..addAll({'steps': 'authorized', 'sleep': 'authorized', 'hrv': 'authorized'});
    final app = _AppleApp(exporter)
      ..healthSyncEnabled = true
      ..healthOptional = appleOptionalChoices(prefs);
    addTearDown(app.dispose);
    await measuredDay();
    // Refuse the control write so both counter spans remain eligible for retry.
    saved = false;
    await exporter.exportAll();
    expect(samples().map((s) => s['value']), [12, 29]);
    saves.clear();
    saved = true;
    expect(await app.saveAppleSelection(app.healthCore.difference({HealthPermType.steps})), isTrue);
    await LocalDb.close();
    await Prefs.reload();
    exporter = HealthExporter(isApple: true);
    expect(await exporter.exportAll(forceRetry: true), 1);
    expect(saves.single['sleep'], isNotNull);
    expect(samples(), isEmpty);
    expect(await app.saveAppleSelection({}), isTrue);
    await LocalDb.close();
    await Prefs.reload();
    exporter = HealthExporter(isApple: true);
    expect(await exporter.permissionStatuses(), {'hrv': HealthWriteAuth.authorized});
    expect(await exporter.exportAll(reset: true), 0);
    expect(saves, hasLength(1));
    expect(Prefs.appleCoreChoice, '');
    expect((await Prefs.readStored())['health_hrv_from_ms'], 12345);
    expect(requests, isEmpty);
  });

  test('2.1 reductions never prompt or retain stale grants after the last removal', () async {
    SharedPreferences.setMockInitialValues({
      kHealthSyncPref: true,
      Prefs.appleCoreTypes: 'steps,sleep',
      'health_rmssd_from_ms': 12345,
    });
    await Prefs.reload();
    grants.addAll({'steps': 'authorized', 'sleep': 'authorized', 'rmssd': 'authorized'});
    final app = _AppleApp(exporter)
      ..healthSyncEnabled = true
      ..healthOptional = {HealthPermType.rmssd};
    addTearDown(app.dispose);
    expect(await app.saveAppleSelection({HealthPermType.steps}), isTrue);
    expect(app.healthPermissions.keys, unorderedEquals(['steps', 'rmssd']));
    expect(await app.saveAppleSelection({}), isTrue);
    expect(app.healthPermissions, {'rmssd': HealthWriteAuth.authorized});
    expect((await Prefs.readStored())['health_rmssd_from_ms'], 12345);
    expect(await app.setHealthOptional(HealthPermType.rmssd, false), isTrue);
    expect(await app.saveAppleSelection({}), isTrue);
    expect(app.healthSyncEnabled, isTrue);
    expect(await exporter.permissionStatuses(), isEmpty);
    expect(await exporter.request(), HealthLinkState.needsPermission);
    expect(await exporter.canShareAppleSleep(), isFalse);
    expect(requests, isEmpty);
    expect(saves, isEmpty);
  });

  test('2.1 core review never asks again for existing optional choices', () async {
    SharedPreferences.setMockInitialValues({
      kHealthSyncPref: true,
      Prefs.appleCoreTypes: 'steps,sleep',
      'health_share_active_energy': true,
      'health_rmssd_from_ms': 12345,
    });
    await Prefs.reload();
    final prompted = <String>[];
    messenger.setMockMethodCallHandler(auth, (call) async {
      if (call.method == 'requestWrite') {
        prompted.addAll(((call.arguments as Map)['types'] as List).cast<String>());
        return true;
      }
      expect(call.method, 'writeStatus');
      return [
        {'type': 'steps', 'status': 'authorized'},
        {'type': 'sleep', 'status': 'denied'},
      ];
    });
    expect(await exporter.request(coreOnly: true), HealthLinkState.ready);
    expect(prompted, unorderedEquals(['steps', 'sleep']));
    expect(await exporter.canShareAppleSleep(), isFalse);
    expect((await Prefs.readStored())['health_rmssd_from_ms'], 12345);
    expect(requests, isEmpty);
  });

  test('Recovery HRV Settings and resume cannot open overlapping prompts', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('health_rmssd_from_ms', midnight * 1000);
    final app = _AppleApp(exporter)..healthSyncEnabled = true..allowRmssdPrompt();
    addTearDown(app.dispose);
    final prompts = <String>[];
    final started = Completer<void>();
    final held = Completer<bool>();
    messenger.setMockMethodCallHandler(auth, (call) async {
      if (call.method == 'writeStatus') return [];
      expect(call.method, 'requestWrite');
      expect((call.arguments as Map)['types'], contains('rmssd'));
      prompts.add(call.method);
      started.complete();
      return held.future;
    });
    messenger.setMockMethodCallHandler(rmssd, (call) async {
      if (call.method == 'status') return 'notDetermined';
      prompts.add(call.method);
      return 'denied';
    });
    final settings = app.requestHealth();
    await started.future;
    await app.maybeRequestRmssdHealth();
    held.complete(false);
    await settings;
    expect(prompts, ['requestWrite']);
    await app.maybeRequestRmssdHealth();
    expect(prompts, ['requestWrite', 'requestAuthorization']);
  });

  test('Recovery HRV resume respects withdrawal while Settings also requests access', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('health_rmssd_from_ms', midnight * 1000);
    final app = _AppleApp(exporter)..healthSyncEnabled = true..allowRmssdPrompt();
    addTearDown(app.dispose);
    final started = Completer<void>();
    final held = Completer<String>();
    final calls = <String>[];
    messenger.setMockMethodCallHandler(rmssd, (call) async {
      calls.add(call.method);
      if (!started.isCompleted) started.complete();
      return held.future;
    });
    final resume = app.maybeRequestRmssdHealth();
    await started.future;
    await app.requestHealth();
    await app.requestHealth(measurement: HealthPermType.rmssd);
    await prefs.setInt('health_rmssd_from_ms', 0);
    held.complete('notDetermined');
    await resume;
    await app.maybeRequestRmssdHealth();
    expect(calls, ['status']);
    expect(requests, isEmpty);
  });

  test('optional grants are scoped to stored choices and distinct from SDNN', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('health_share_heartbeat_series', true);
    await prefs.setBool('health_share_oxygen_saturation', true);
    final asked = <List<Object?>>[];
    messenger.setMockMethodCallHandler(rmssd, (call) async {
      expect(call.method, 'status');
      return 'unsupported';
    });
    messenger.setMockMethodCallHandler(auth, (call) async {
      final types = (call.arguments as Map)['types'] as List<Object?>;
      expect(types, isNot(contains('heartbeat_series')));
      expect(types, isNot(contains('oxygen_saturation')));
      if (call.method == 'requestWrite') {
        asked.add(types);
        return true;
      }
      if (call.method != 'writeStatus') unexpected.add(call.method);
      return [
        for (final e in const {
          'rmssd': 'unsupported',
          'wrist_temperature': 'denied',
          'resp_rate': 'notDetermined',
          'oxygen_saturation': 'authorized',
          'heartbeat_series': 'authorized',
        }.entries) {'type': e.key, 'status': e.value},
      ];
    });
    expect(await exporter.check(), HealthLinkState.needsPermission);
    for (final e in appleMeasurementPrefs.entries) {
      if (appleHrvPrefs.containsKey(e.key)) {
        await prefs.setInt(e.value, midnight * 1000);
      } else {
        await prefs.setBool(e.value, true);
      }
      await exporter.request(measurement: e.key);
      if (e.key == HealthPermType.rmssd) {
        expect(asked, isEmpty);
      } else {
        expect(asked.last, [e.key.key]);
      }
    }
    final statuses = await exporter.permissionStatuses();
    expect(statuses['hrv'], HealthWriteAuth.unknown);
    expect(statuses['rmssd'], HealthWriteAuth.unsupported);
    expect(statuses['wrist_temperature'], HealthWriteAuth.denied);
    expect(statuses['resp_rate'], HealthWriteAuth.notDetermined);
    expect(statuses, isNot(contains('oxygen_saturation')));
    expect(statuses, isNot(contains('heartbeat_series')));
    expect(await exporter.check(), HealthLinkState.needsPermission);
    expect(asked, hasLength(2));
    expect(requests, isEmpty);
  });

  test('leftover oxygen and reconstructed beats never block or join ordinary vitals', () async {
    await (await SharedPreferences.getInstance()).setBool('health_share_heartbeat_series', true);
    await (await SharedPreferences.getInstance()).setBool('health_share_oxygen_saturation', true);
    await LocalDb.putMetricSeriesValue('2026-08-01', 'spo2', 96);
    grants['oxygen_saturation'] = 'authorized';
    grants['heartbeat_series'] = 'authorized';
    final db = await LocalDb.instance;
    final second = DateTime(2026, 8, 1).millisecondsSinceEpoch ~/ 1000;
    for (final device in ['', 'other']) {
      for (final (index, offset) in [-150, 350, 850].indexed) {
        await db.insert('decoded_rr', {
          'device_id': device, 'device_family': 'gen5', 'ts_ms': second * 1000,
          'rec_ts': second, 'beat_index': index, 'rr_ts_ms': second * 1000,
          'rr_ms': 500, 'beat_ts_ms': second * 1000 + offset,
        });
      }
    }
    expect(await exporter.exportAll(), 2);
    expect(samples().map((m) => m['type']), ['resting_hr', 'resting_hr']);
    await db.rawUpdate("UPDATE decoded_rr SET rr_ms = 490 WHERE device_id = '' AND beat_index = 1");
    await LocalDb.close();
    expect(await exporter.exportAll(forceRetry: true), 0);
    expect(saves, hasLength(2));
    final receipts = await (await LocalDb.instance).query('sync_cursor',
        where: "name LIKE 'health%heartbeat%' OR name LIKE 'health%oxygen%'");
    expect(receipts, isEmpty);
  });

}
