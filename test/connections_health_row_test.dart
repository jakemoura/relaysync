// Connections carries the phone's health store row, which used to sit on
// Data & storage.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/health/health_export.dart';
import 'package:openstrap_edge/health/health_permission_status.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/theme/theme_controller.dart';
import 'package:openstrap_edge/ui2/profile/connected_apps.dart';
import 'package:openstrap_edge/ui2/profile/health_store.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

class _RefuseHealth extends InMemorySharedPreferencesStore {
  _RefuseHealth() : super.empty();
  String? refuse;
  bool commitBeforeRefusal = false;

  @override
  Future<bool> setValue(String type, String key, Object value) async {
    if (key != 'flutter.$refuse') return super.setValue(type, key, value);
    if (commitBeforeRefusal) await super.setValue(type, key, value);
    return false;
  }
}

class _AppleSettings extends AppState {
  _AppleSettings() : super.forTesting(healthExporter: HealthExporter(isApple: true));

  @override
  String get healthStoreName => 'Apple Health';
  @override
  bool get healthIsApple => true;
  int syncs = 0;
  @override
  Future<int> healthSyncNow() async => ++syncs;
}

class _PartialApple extends AppState {
  _PartialApple() : super.forTesting() {
    healthSyncEnabled = true;
    healthState = HealthLinkState.ready;
    healthPermissions = {
      'resting_hr': HealthWriteAuth.authorized,
      'sleep': HealthWriteAuth.denied,
      'steps': HealthWriteAuth.denied,
    };
  }

  @override
  String get healthStoreName => 'Apple Health';
  @override
  bool get healthIsApple => true;
  @override
  List<HealthPermType> get healthPermTypes =>
      [HealthPermType.restingHr, HealthPermType.sleep, HealthPermType.steps];
  @override
  Future<void> refreshHealthPermissions() async {}
  int requests = 0;
  HealthPermType? lastMeasurement;
  @override
  Future<void> requestHealth({HealthPermType? measurement}) async {
    requests++;
    lastMeasurement = measurement;
  }
  @override
  Future<void> checkHealth() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await Prefs.ensureLoaded();
  });

  Future<void> pump(WidgetTester t, {AppState? app}) async {
    t.view.physicalSize = const Size(1170, 8000);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final theme = ChangeNotifierProvider<ThemeController>(
      create: (_) => ThemeController.seed(AppThemeChoice.light, Brightness.light),
    );
    await t.pumpWidget(MultiProvider(
      providers: [
        theme,
        if (app != null) ChangeNotifierProvider<AppState>.value(value: app),
      ],
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: buildTheme(Brightness.light),
        home: const ConnectedApps(),
      ),
    ));
    await t.pumpAndSettle();
  }

  Future<_RefuseHealth> installStore() async {
    final previous = SharedPreferencesStorePlatform.instance;
    final store = _RefuseHealth();
    SharedPreferencesStorePlatform.instance = store;
    SharedPreferences.resetStatic();
    addTearDown(() async {
      SharedPreferencesStorePlatform.instance = previous;
      SharedPreferences.resetStatic();
      await Prefs.reload();
    });
    await Prefs.reload();
    return store;
  }

  Future<void> disclose(WidgetTester t) async {
    expect(find.text('Active Energy'), findsNothing);
    await t.tap(find.text('Measurements'));
    await t.pumpAndSettle();
    expect(find.text('Active Energy'), findsOneWidget);
  }

  test('failed fresh selection restores every prior choice before a narrower retry', () async {
    final store = await installStore();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('health_share_active_energy', false);
    await prefs.setInt('health_hrv_from_ms', 0);
    final before = await Prefs.readStored();
    final app = _PartialApple()..healthSyncEnabled = false;
    addTearDown(app.dispose);
    for (final key in [Prefs.appleCoreTypes, ...appleOptionalPrefs.values, kHealthSyncPref]) {
      store.refuse = key;
      expect(await app.saveAppleSelection({...appleOptionalPrefs.keys, HealthPermType.sleep}), isFalse);
      expect(await Prefs.readStored(), before, reason: key);
      expect(app.healthSyncEnabled, isFalse);
      expect(app.healthOptional, isEmpty);
      expect(app.requests, 0);
    }
    store.refuse = null;
    expect(await app.saveAppleSelection({HealthPermType.steps}), isTrue);
    expect(app.healthCore, {HealthPermType.steps});
    expect(app.healthOptional, isEmpty);
    expect(app.requests, 1);
  });

  test('Apple settings and first-time selection cannot race each other', () async {
    await installStore();
    final app = _PartialApple()..healthSyncEnabled = false;
    addTearDown(app.dispose);
    final first = app.saveAppleSelection({HealthPermType.steps});
    expect(await app.setHealthSync(true), isFalse);
    expect(await first, isTrue);
    final optional = app.setHealthOptional(HealthPermType.activeEnergy, true);
    expect(await app.saveAppleSelection({}), isFalse);
    expect(await optional, isTrue);
    final off = app.setHealthSync(false);
    expect(await app.saveAppleSelection({}), isFalse);
    expect(await off, isTrue);
    final stored = await Prefs.readStored();
    expect(stored[kHealthSyncPref], isFalse);
    expect(stored[Prefs.appleCoreTypes], 'steps');
    expect(stored['health_share_active_energy'], isTrue);
    expect(app.requests, 2);
  });

  testWidgets('a refused opt-out stays visibly on and can be retried', (t) async {
    final store = await installStore();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(kHealthSyncPref, true);
    final app = _PartialApple();
    addTearDown(app.dispose);
    await pump(t, app: app);
    await t.tap(find.text('Apple Health'));
    await t.pumpAndSettle();
    store.refuse = kHealthSyncPref;
    await t.tap(find.byType(Switch));
    await t.pumpAndSettle();
    expect(app.healthSyncEnabled, isTrue);
    expect(find.byType(SnackBar), findsOneWidget);
    expect(app.requests, 0);
    store.refuse = null;
    await t.tap(find.byType(Switch));
    await t.pumpAndSettle();
    await prefs.reload();
    expect(app.healthSyncEnabled, isFalse);
    expect(prefs.getBool(kHealthSyncPref), isFalse);
    expect(find.text('Active Energy'), findsNothing);
    store.refuse = kHealthSyncPref;
    await t.tap(find.byType(Switch));
    await t.pumpAndSettle();
    expect(app.healthSyncEnabled, isFalse);
    expect(app.requests, 0);
    expect(prefs.getBool(kHealthSyncPref), isFalse);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  test('a failed energy switch cannot leak into a later choice', () async {
    final store = await installStore();
    store.refuse = 'health_share_active_energy';
    await (await SharedPreferences.getInstance()).setBool(kHealthSyncPref, true);
    final app = _PartialApple();
    addTearDown(app.dispose);
    expect(await app.setHealthOptional(HealthPermType.activeEnergy, true), isFalse);
    expect(app.requests, 0);
    expect(await app.setHealthOptional(HealthPermType.basalEnergy, true), isTrue);
    expect(app.healthOptional, {HealthPermType.basalEnergy});
    expect(app.requests, 1);
  });

  test('2.1 refused scope or HRV boundary cannot enable sharing or prompt', () async {
    final store = await installStore();
    final app = _PartialApple()..healthSyncEnabled = false;
    addTearDown(app.dispose);
    for (final key in [Prefs.appleCoreTypes, 'health_rmssd_from_ms']) {
      store.refuse = key;
      expect(await app.saveAppleSelection({HealthPermType.rmssd}), isFalse);
      expect(app.healthSyncEnabled, isFalse);
      expect(app.healthOptional, isEmpty);
      expect(app.requests, 0);
    }
    store.refuse = null;
    expect(await app.saveAppleSelection({HealthPermType.steps}), isTrue);
    expect(app.healthCore, {HealthPermType.steps});
    expect(app.healthOptional, isEmpty);
    expect(app.requests, 1);
  });

  testWidgets('2.1 a pending Sleep removal cannot request the old scope through Manage', (t) async {
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await installStore();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(kHealthSyncPref, true);
    await prefs.setString(Prefs.appleCoreTypes, 'sleep');
    await prefs.setInt('health_hrv_from_ms', 12345);
    await Prefs.reload();
    const channel = MethodChannel('openstrap/health_auth');
    final messenger = t.binding.defaultBinaryMessenger;
    final requests = <List<String>>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'requestWrite') {
        requests.add((call.arguments['types'] as List).cast<String>());
        return true;
      }
      expect(call.method, 'writeStatus');
      return [
        {'type': 'sleep', 'status': 'authorized'},
        {'type': 'hrv', 'status': requests.isEmpty ? 'notDetermined' : 'authorized'},
      ];
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final app = _AppleSettings()
      ..healthSyncEnabled = true
      ..healthOptional = appleOptionalChoices(prefs);
    addTearDown(app.dispose);
    await pump(t, app: app);
    await t.tap(find.text('Apple Health'));
    await t.pumpAndSettle();
    await disclose(t);
    final sleep = find.byKey(const ValueKey(HealthPermType.sleep));
    expect(find.text('Request permissions'), findsOneWidget);
    await t.tap(sleep);
    await t.pumpAndSettle();
    expect(find.text('Request permissions'), findsNothing);
    await t.tap(find.text('Measurements'));
    await t.pumpAndSettle();
    expect(find.text('Changes not saved yet'), findsOneWidget);
    expect(find.text('Request permissions'), findsNothing);
    expect(find.text('Save'), findsOneWidget);
    await t.tap(find.text('Measurements'));
    await t.pumpAndSettle();
    await t.tap(find.text('Active Energy'));
    await t.pumpAndSettle();
    expect(app.healthOptional, {HealthPermType.hrv});
    expect(requests, isEmpty);
    expect(app.healthSyncEnabled, isTrue);
    await t.tap(find.text('Save'));
    await t.pumpAndSettle();
    expect(find.text('Request permissions'), findsOneWidget);
    expect(requests, isEmpty);
    expect(app.syncs, 0);
    expect(await HealthExporter(isApple: true).canShareAppleSleep(), isFalse);
    await t.tap(find.text('Request permissions'));
    await t.pumpAndSettle();
    expect(requests, [['hrv']]);
    expect(app.healthPermissions, {'hrv': HealthWriteAuth.authorized});
    final stored = await Prefs.readStored();
    expect(stored[Prefs.appleCoreTypes], '');
    expect(stored['health_hrv_from_ms'], 12345);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  Future<void> retryRemoval(WidgetTester t, {required bool legacy}) async {
    final store = await installStore();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(kHealthSyncPref, true);
    if (legacy) {
      await prefs.setInt('health_hrv_from_ms', 12345);
    } else {
      await prefs.setString(Prefs.appleCoreTypes, 'steps');
    }
    await Prefs.reload();
    final app = _PartialApple()..healthOptional = appleOptionalChoices(prefs);
    addTearDown(app.dispose);
    await pump(t, app: app);
    await t.tap(find.text('Apple Health'));
    await t.pumpAndSettle();
    store.refuse = Prefs.appleCoreTypes;
    await disclose(t);
    final steps = find.byKey(const ValueKey(HealthPermType.steps));
    await t.tap(steps);
    await t.pumpAndSettle();
    await t.tap(find.text('Save'));
    await t.pumpAndSettle();
    expect(find.text('Could not save. Try again.'), findsOneWidget);
    expect(t.widget<Semantics>(steps).properties.checked, isFalse);
    expect(Prefs.appleCoreChoice, legacy ? null : 'steps');
    expect(app.healthCore, legacy ? appleCoreTypes : {HealthPermType.steps});
    expect(find.text('Request permissions'), findsNothing);
    store.refuse = null;
    await t.tap(find.text('Measurements'));
    await t.pumpAndSettle();
    expect(steps, findsNothing);
    await t.tap(find.text('Try again'));
    await t.pumpAndSettle();
    await Prefs.reload();
    expect(find.text('Saved'), findsNothing);
    expect(find.text('Save'), findsNothing);
    expect(app.requests, 0);
    if (legacy) {
      expect(app.healthCore, appleCoreTypes.difference({HealthPermType.steps}));
      expect((await Prefs.readStored())['health_hrv_from_ms'], 12345);
    } else {
      expect(app.healthCore, isEmpty);
      expect(find.text('Request permissions'), findsNothing);
    }
  }

  testWidgets('2.1 refused legacy narrowing leaves the key absent until retry',
      (t) => retryRemoval(t, legacy: true),
      variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  testWidgets('2.1 refused last removal shows an error and keeps the draft for retry',
      (t) => retryRemoval(t, legacy: false),
      variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  test('failed re-enable restores both HRV boundaries until a successful retry', () async {
    final store = await installStore();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(kHealthSyncPref, false);
    await prefs.setString(Prefs.appleCoreTypes, 'steps');
    await prefs.setInt('health_hrv_from_ms', 12345);
    await prefs.setInt('health_rmssd_from_ms', 67890);
    final before = await Prefs.readStored();
    final app = _PartialApple()
      ..healthSyncEnabled = false
      ..healthOptional = appleOptionalChoices(prefs);
    addTearDown(app.dispose);
    for (final committed in [false, true]) {
      store.commitBeforeRefusal = committed;
      for (final key in [...appleHrvPrefs.values, kHealthSyncPref]) {
        store.refuse = key;
        expect(await app.setHealthSync(true), isFalse);
        expect(await Prefs.readStored(), before, reason: '$key committed=$committed');
        expect(app.healthSyncEnabled, isFalse);
        expect(app.healthOptional, {HealthPermType.hrv, HealthPermType.rmssd});
        expect(app.requests, 0);
      }
    }
    store.refuse = null;
    final retry = DateTime.now().millisecondsSinceEpoch;
    expect(await app.setHealthSync(true), isTrue);
    final saved = await Prefs.readStored();
    expect(saved[kHealthSyncPref], isTrue);
    expect(saved['health_hrv_from_ms'], greaterThanOrEqualTo(retry));
    expect(saved['health_rmssd_from_ms'], saved['health_hrv_from_ms']);
    expect(app.requests, 1);
  });

  test('master re-enable advances only opted-in HRV boundaries', () async {
    final store = await installStore();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(kHealthSyncPref, true);
    await prefs.setInt('health_hrv_from_ms', 12345);
    await prefs.setBool('health_share_rmssd', true);
    final app = _PartialApple()..healthOptional = appleOptionalChoices(prefs);
    addTearDown(app.dispose);
    expect(app.healthOptional, {HealthPermType.hrv});
    expect(await app.setHealthSync(false), isTrue);
    store.refuse = 'health_hrv_from_ms';
    expect(await app.setHealthSync(true), isFalse);
    expect(app.healthSyncEnabled, isFalse);
    expect(app.requests, 0);
    store.refuse = null;
    final before = DateTime.now().millisecondsSinceEpoch;
    expect(await app.setHealthSync(true), isTrue);
    await prefs.reload();
    expect(prefs.getInt('health_hrv_from_ms'), greaterThanOrEqualTo(before));
    expect(prefs.get('health_rmssd_from_ms'), isNull);
    expect(appleOptionalChoices(prefs), {HealthPermType.hrv});
  });

  testWidgets('each Apple measurement needs a separate saved opt-in', (t) async {
    final store = await installStore();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(kHealthSyncPref, true);
    final app = _PartialApple();
    addTearDown(app.dispose);
    await pump(t, app: app);
    await t.tap(find.text('Apple Health'));
    await t.pumpAndSettle();
    expect(app.healthOptional, isEmpty);
    expect(app.requests, 0);
    await disclose(t);
    expect(find.textContaining('not core temperature'), findsOneWidget);
    expect(find.textContaining('Past nights can sync.'), findsOneWidget);
    expect(find.textContaining('new individual readings day and night'), findsNWidgets(2));
    expect(find.textContaining('keeps existing readings'), findsNWidgets(2));
    expect(find.text('Oxygen saturation'), findsNothing);
    expect(find.text('Heartbeat series'), findsNothing);
    store.refuse = 'health_rmssd_from_ms';
    expect(await app.setHealthOptional(HealthPermType.rmssd, true), isFalse);
    expect(app.requests, 0);
    store.refuse = null;
    for (final (title, type) in const [
      ('Recovery HRV (RMSSD)', HealthPermType.rmssd),
      ('HRV (SDNN)', HealthPermType.hrv),
      ('Wrist skin temperature', HealthPermType.wristTemperature),
    ]) {
      final before = app.requests;
      await t.tap(find.text(title));
      await t.pumpAndSettle();
      expect(app.lastMeasurement, type);
      expect(app.healthOptional, {type});
      await prefs.reload();
      expect(appleOptionalChoices(prefs), {type});
      await t.tap(find.text(title));
      await t.pumpAndSettle();
      expect(app.requests, before + 1);
      expect(app.healthOptional, isEmpty);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  Future<void> unfinishedSdnn(WidgetTester t,
      {required bool sleepAllowed, bool turnOffWriting = false}) async {
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await installStore();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(kHealthSyncPref, true);
    const channel = MethodChannel('openstrap/health_auth');
    final messenger = t.binding.defaultBinaryMessenger;
    final requests = <List<String>>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      final types = (call.arguments['types'] as List).cast<String>();
      if (call.method == 'requestWrite') {
        requests.add(types);
        if (!sleepAllowed && requests.length == 1) {
          throw PlatformException(code: 'unavailable');
        }
        return requests.length == 2;
      }
      expect(call.method, 'writeStatus');
      return [
        for (final type in types)
          {
            'type': type,
            'status': (type == 'sleep' && sleepAllowed) || (type == 'hrv' && requests.length == 2)
                ? 'authorized' : 'notDetermined',
          },
      ];
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final app = _AppleSettings()..healthSyncEnabled = true;
    addTearDown(app.dispose);
    await pump(t, app: app);
    await t.tap(find.text('Apple Health'));
    await t.pumpAndSettle();
    await disclose(t);
    await t.tap(find.text('HRV (SDNN)'));
    await t.pumpAndSettle();
    expect(requests.single, ['hrv']);
    expect(app.syncs, 0);
    expect(find.textContaining('No confirmed write access'), sleepAllowed ? findsNothing : findsOneWidget);
    expect(find.textContaining('Each data type needs your permission.'), findsNothing);
    expect(find.text('Allowed'), sleepAllowed ? findsOneWidget : findsNothing);
    expect(find.textContaining('Apple Health: Not asked.'), findsOneWidget);
    final retry = find.text('Try again: HRV (SDNN)');
    expect(retry, findsOneWidget);
    if (turnOffWriting) {
      final l = AppLocalizations.of(t.element(find.byType(HealthStoreScreen)))!;
      final write = l.settingsWriteToHealthStoreRowTitle(app.healthStoreName);
      expect(find.semantics.byLabel(write), findsOneWidget);
      await t.tap(find.text(write));
      await t.pumpAndSettle();
      await prefs.reload();
      expect(prefs.getBool(kHealthSyncPref), isFalse);
      expect(app.healthSyncEnabled, isFalse);
      expect(requests, [['hrv']]);
      expect(app.syncs, 0);
      expect(retry, findsNothing);
      return;
    }
    final start = prefs.getInt('health_hrv_from_ms');
    expect(start, isPositive);
    await t.pump(const Duration(seconds: 10));
    await t.pumpAndSettle();
    await t.tap(retry);
    await t.pumpAndSettle();
    expect(requests, [['hrv'], ['hrv']]);
    expect(app.syncs, 1);
    expect(prefs.getInt('health_hrv_from_ms'), start);
    expect(find.text('Allowed'), sleepAllowed ? findsOneWidget : findsNothing);
    expect(find.textContaining('Apple Health: Allowed.'), findsOneWidget);
    expect(find.textContaining('Apple Health: Not asked.'), findsNothing);
    expect(retry, findsNothing);
  }

  testWidgets('an unfinished SDNN request preserves Sleep access and retries only SDNN',
      (t) => unfinishedSdnn(t, sleepAllowed: true),
      variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  testWidgets('with Sleep allowed the Write label turns off sharing after a failed SDNN request',
      (t) => unfinishedSdnn(t, sleepAllowed: true, turnOffWriting: true),
      variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  testWidgets('an SDNN request error with no grants retains permission recovery',
      (t) => unfinishedSdnn(t, sleepAllowed: false),
      variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('partial Apple grants do not promise sleep or step sharing', (t) async {
    final app = _PartialApple();
    addTearDown(app.dispose);
    await pump(t, app: app);
    expect(find.textContaining('2 of 3 permissions denied'), findsOneWidget);
    await t.tap(find.text('Apple Health'));
    await t.pumpAndSettle();
    expect(find.textContaining('5 selected'), findsOneWidget);
    expect(find.textContaining('2 of 3 permissions denied'), findsOneWidget);
    expect(find.textContaining('Each data type needs your permission.'), findsNothing);
    await disclose(t);
    expect(find.text('Denied'), findsNWidgets(2));
    expect(find.text('Allowed'), findsOneWidget);
    expect(app.requests, 0);
    expect(app.healthOptional, isEmpty);
    await t.tap(find.text('Active Energy'));
    await t.pumpAndSettle();
    expect(app.healthOptional, {HealthPermType.activeEnergy});
    await t.tap(find.text('Resting Energy'));
    await t.pumpAndSettle();
    expect(app.healthOptional, {HealthPermType.activeEnergy, HealthPermType.basalEnergy});
    await t.tap(find.text('Active Energy'));
    await t.pumpAndSettle();
    expect(app.healthOptional, {HealthPermType.basalEnergy});
    expect(app.requests, 2);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('the health store row is on Connections and opens its screen',
      (t) async {
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    await pump(t, app: app);
    expect(find.text('Health Connect'), findsOneWidget);
    expect(find.text('Off. Nothing is written to Health Connect'),
        findsOneWidget);
    // It sits above the AI coach, under its own group.
    expect(
        t.getTopLeft(find.text('Health Connect')).dy,
        lessThan(t.getTopLeft(find.text('AI coach')).dy));

    await t.tap(find.text('Health Connect'));
    await t.pumpAndSettle();
    expect(find.byType(HealthStoreScreen), findsOneWidget);
    expect(find.text('Resting Energy'), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('a host without app state draws Connections without the row',
      (t) async {
    await pump(t);
    expect(find.text('AI coach'), findsOneWidget);
    expect(find.text('Health Connect'), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}
