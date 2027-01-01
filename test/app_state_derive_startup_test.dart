// Start-up and the derive scheduler: the scheduler's durable jobs are
// recovered, and a foreground start rolls up pending activity reviews while a
// headless one leaves them for the next resume.

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/health/health_export.dart';
import 'package:openstrap_edge/health/health_permission_status.dart';
import 'package:openstrap_edge/health/phone_pedometer.dart';
import 'package:openstrap_edge/integrations/ecg_report.dart' show loadReportContext;
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/sync/background_sync.dart';

import 'support/app_state_derive_harness.dart';

const _db = 'openstrap_app_state_derive_startup.db';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() => deriveDbSetUp(_db));
  tearDownAll(() => deriveDbTearDown(_db));
  setUp(deriveDbReset);

  AppState make({HealthExporter? healthExporter}) {
    final a = AppState.forTesting(healthExporter: healthExporter);
    addTearDown(() async {
      // The fire-and-forget tails of start-up read the database and notify.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      a.dispose();
    });
    return a;
  }

  for (final (active, resting) in [(false, false), (true, false), (false, true), (true, true)]) {
    test('iPhone upgrade keeps energy choices ($active, $resting) but not '
        'legacy phone steps or workouts', () async {
      SharedPreferences.setMockInitialValues({
        'onboard.completed': true,
        'health_sync': true,
        'health_share_active_energy': active,
        'health_share_basal_energy': resting,
        'phone_steps': true,
        'health_auto_import_workouts': true,
        'consent_telemetry': false,
        'update_checks_enabled': false,
      });
      await Prefs.reload();
      final db = await LocalDb.instance;
      await LocalDb.putSession({
        'id': 'old', 'type': 'run', 'start_ts': 100, 'status': 'live',
        'created_at': 100000,
      });
      final before = await db.query('sessions');
      addTearDown(() => db.delete('sessions', where: "id = 'old'"));
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const auth = MethodChannel('openstrap/health_auth');
      const plugin = MethodChannel('flutter_health');
      const device = MethodChannel('openstrap/device_actions');
      final calls = <String>[];
      final checked = <String>{};
      for (final channel in [auth, plugin, phoneStepsChannel, device]) {
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (channel == device && call.method == 'capabilities') return [];
          if (channel == auth && call.method == 'writeStatus') {
            checked.addAll(((call.arguments as Map)['types'] as List).cast<String>());
            return [for (final type in checked) {'type': type, 'status': 'denied'}];
          }
          calls.add('${channel.name}.${call.method}');
          return false;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      }
      final app = make(healthExporter: HealthExporter(isApple: true));
      app.debugRefreshActivityReviews = (_) async => true;
      await app.debugInit();
      expect(app.initialized, isTrue, reason: app.initError);
      await until(() => app.healthState != HealthLinkState.unknown);
      expect(app.healthSyncEnabled, isTrue);
      expect(app.healthOptional, {
        if (active) HealthPermType.activeEnergy,
        if (resting) HealthPermType.basalEnergy,
      });
      expect(checked.contains('active_energy'), active);
      expect(checked.contains('basal_energy'), resting);
      expect(checked, isNot(contains('workout')));
      expect(app.healthState, HealthLinkState.needsPermission);
      expect(app.phoneStepsEnabled, isFalse);
      expect(await app.syncPhoneSteps(), 0);
      expect(await app.healthSyncNow(), 0);
      await app.debugReconcileOrphanedLiveWorkout();
      app.startWorkout(workoutId: 'new', type: 'run');
      expect(app.activeWorkout, isNull);
      expect(app.workoutTicking, isFalse);
      expect(await db.query('sessions'), before);
      expect(calls, isEmpty);
    });
  }

  for (final hadProfile in [false, true]) {
    test('cold start does not promote an unconfirmed profile (previous: $hadProfile)',
        () async {
      SharedPreferences.setMockInitialValues({
        'local_profile_json': '{"weight_kg":71.5,"age":30,"height_cm":175,"sex":"m"}',
        Prefs.backupProfileUnconfirmed: hadProfile,
        'consent_telemetry': false,
        'update_checks_enabled': false,
      });
      await Prefs.reload();
      final app = make();
      app.debugRefreshActivityReviews = (_) async => true;
      await app.debugInit();
      expect(app.initialized, isTrue, reason: app.initError);
      expect(app.user, isNull);
      expect((await loadHeadlessProfile()).weightKg, isNull);
      expect((await loadReportContext(atSec: 100)).weightKg, isNull);
      expect(await app.updateProfile({'name': 'Fixture'}), {'name': 'Fixture'});
      expect((await loadHeadlessProfile()).weightKg, isNull);
      await app.updateProfile({'weight_kg': 72});
      await Prefs.reload();
      expect((await loadHeadlessProfile()).weightKg, 72);
      expect((await loadReportContext(atSec: 100)).weightKg, 72);
    });
  }

  test('startup, background sync and reports use only confirmed fields', () async {
    SharedPreferences.setMockInitialValues({
      'local_profile_json': '{"age":36,"weight_kg":71.5,"height_cm":175}',
      Prefs.backupProfileUnconfirmed: ['weight_kg'],
      'consent_telemetry': false,
      'update_checks_enabled': false,
    });
    await Prefs.reload();
    final app = make();
    app.debugRefreshActivityReviews = (_) async => true;
    await app.debugInit();
    expect(app.initialized, isTrue, reason: app.initError);
    expect(app.user, {'age': 36, 'height_cm': 175});
    final background = await loadHeadlessProfile();
    final report = await loadReportContext(atSec: 100);
    expect(background.weightKg, isNull);
    expect(report.weightKg, isNull);
    expect(background.ageYears, 36);
    expect(report.age, 36);
    await app.updateProfile({'height_cm': 177});
    expect((await loadHeadlessProfile()).weightKg, isNull);
    expect((await loadReportContext(atSec: 100)).heightCm, 177);
    await app.updateProfile({'weight_kg': 72});
    expect((await loadHeadlessProfile()).weightKg, 72);
    expect((await loadReportContext(atSec: 100)).weightKg, 72);
  });

  test('a foreground start-up rolls up pending activity reviews once',
      () async {
    final app = make();
    var calls = 0;
    app.debugRefreshActivityReviews = (_) async {
      calls++;
      return true;
    };
    final revs = SignalLog(app);
    await app.debugInit();
    await until(() => calls > 0, what: 'start-up asked for the rollup');
    expect(calls, 1);
    expect(app.initialized, isTrue);
    await until(() => revs.revisions >= 2, what: 'opening and success bumps');
  });

  test('a headless start-up does not roll up', () async {
    final app = make();
    var calls = 0;
    app.debugRefreshActivityReviews = (_) async {
      calls++;
      return true;
    };
    await app.pauseForBackground();
    await app.debugInit();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(app.initialized, isTrue);
    expect(calls, 0);
  });

  test('start-up recovers a derive job a killed process left running',
      () async {
    final db = await LocalDb.instance;
    await LocalDb.enqueueDeriveJob(type: 'derive_light', reason: 'test');
    await db.update('compute_jobs', {'state': 'running'});
    expect(await LocalDb.computeJobs(state: 'queued', limit: 10), isEmpty);

    final app = make();
    app.debugRefreshActivityReviews = (_) async => true;
    await app.debugInit();
    expect(await LocalDb.computeJobs(state: 'queued', limit: 10), hasLength(1));
    expect(app.derivePending, isTrue);
  });
}
