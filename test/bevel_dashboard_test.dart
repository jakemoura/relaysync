import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/units_controller.dart';
import 'package:openstrap_edge/ui2/onboarding/profile_setup.dart';
import 'package:openstrap_edge/ui2/profile/health_store.dart';
import 'package:openstrap_edge/ui2/screens/bevel_dashboard.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'support/failing_preferences_store.dart';

class _ProfileStore extends InMemorySharedPreferencesStore {
  _ProfileStore() : super.empty();

  bool refuseNext = false;

  @override
  Future<bool> setValue(String type, String key, Object value) async {
    if (refuseNext && key == 'flutter.local_profile_json') {
      refuseNext = false;
      return false;
    }
    return super.setValue(type, key, value);
  }
}

class _Apple extends AppState {
  _Apple() : super.forTesting() {
    user = {'sex': 'other'};
  }

  @override
  String get onboardChoice => 'new';

  @override
  bool get healthIsApple => true;

  @override
  String get healthStoreName => 'Apple Health';
}

Widget _app(Widget home, {String language = 'en', double scale = 1}) => MaterialApp(
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  locale: Locale(language),
  builder: (c, child) => MediaQuery(
    data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)),
    child: child!,
  ),
  home: home,
);

void _screen(WidgetTester t, double width, double height) {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = Size(width, height);
  addTearDown(t.view.reset);
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('new display default survives setup; previous and restored choices win', () async {
    final units = await UnitsController.bootstrap();
    expect(units.isImperial, isTrue);
    await units.setSystem(units.system);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('onboard.completed', true);
    expect((await UnitsController.bootstrap()).isImperial, isTrue);
    await prefs.remove('units_system');
    expect((await UnitsController.bootstrap()).system, UnitSystem.metric);
    await prefs.clear();
    await prefs.setString('local_profile_json', '{}');
    expect((await UnitsController.bootstrap()).system, UnitSystem.metric);
    await prefs.clear();
    await prefs.setString('units_system', 'metric');
    await units.reloadFromPrefs();
    expect(units.isImperial, isFalse);
  });

  testWidgets('dashboard distinguishes zero, missing, live and stale; actions work', (t) async {
    _screen(t, 390, 844);
    final actions = <String>[];
    final units = UnitsController.seed(UnitSystem.imperial);
    Widget home(bool connected) => BevelDashboard(
      connected: connected,
      units: units,
      lastSync: DateTime(2026, 10, 5, 8, 15),
      batteryPct: 0,
      connectionAction: (label: 'Sync now', run: () => actions.add('connection')),
      onSettings: () => actions.add('settings'),
      onAlarm: () => actions.add('alarm'),
      alarmStatus: '06:45',
      warnings: [
        TextButton(onPressed: () => actions.add('retry'), child: const Text('Retry sync')),
      ],
      loadHistory: (_) async => [],
      wakeDay: '2026-10-05',
      isPrior: !connected,
      sleepWindow: (start: DateTime(2026, 10, 4, 23), end: DateTime(2026, 10, 5, 7)),
      readings: const {
        BevelMetric.heartRate: 63,
        BevelMetric.sleepMinutes: 450,
        BevelMetric.steps: 0,
        BevelMetric.activeKcal: 0,
        BevelMetric.restingKcal: 821,
        BevelMetric.skinTempC: 33,
        BevelMetric.experimentalOxygen: double.nan,
      },
      staleAt: {BevelMetric.restingKcal: DateTime(2026, 10, 4, 12)},
      missingReasons: const {BevelMetric.hrvMs: 'Waiting for strap'},
    );
    await t.pumpWidget(_app(home(true)));
    await t.pumpAndSettle();
    expect(find.text('Live heart rate'), findsOneWidget);
    expect(find.text('63 bpm'), findsOneWidget);
    expect(find.text('0%'), findsOneWidget);
    expect(t.getSemantics(find.text('0%')).label, contains('Battery · 0%'));
    expect(find.text('7h 30m'), findsOneWidget);
    expect(find.text('Waiting for strap'), findsOneWidget);
    expect(find.text('91.4 °F'), findsOneWidget);
    expect(find.text('0'), findsOneWidget);
    expect(find.text('0 kcal'), findsOneWidget);
    expect(find.text('821 kcal · Out of date'), findsOneWidget);
    expect(find.textContaining('Oct 4, 2026'), findsOneWidget);
    expect(find.textContaining('NaN'), findsNothing);
    expect(find.textContaining('Estimated'), findsNWidgets(2));
    expect(find.byType(BottomNavigationBar), findsNothing);
    expect(find.byType(TabBar), findsNothing);
    await t.tap(find.bySemanticsLabel('Settings'));
    await t.tap(find.text('Retry sync'));
    await t.tap(find.text('Connected'));
    await t.ensureVisible(find.text('06:45'));
    await t.pumpAndSettle();
    await t.tap(find.text('06:45'));
    expect(actions, ['settings', 'retry', 'connection', 'alarm']);
    await units.setSystem(UnitSystem.metric);
    await t.pump();
    expect(find.text('33.0 °C'), findsOneWidget);
    await t.pumpWidget(_app(home(false)));
    expect(find.text('Live heart rate'), findsNothing);
    expect(find.text('63 bpm · Out of date'), findsOneWidget);
    expect(find.text('Overnight · Oct 5, 2026 · Out of date'), findsOneWidget);
    expect(find.textContaining('Last night'), findsNothing);
  });

  testWidgets('oxygen uses the same percentage on Home and History', (t) async {
    _screen(t, 390, 1400);
    final units = UnitsController.seed(UnitSystem.metric);
    final row = find.byKey(const ValueKey(BevelMetric.experimentalOxygen));
    final calls = <BevelMetric>[];
    Future<void> show({bool? supported, num? value}) async {
      await t.pumpWidget(
        _app(
          BevelDashboard(
            connected: true,
            units: units,
            supportsOxygen: supported,
            onSettings: () {},
            onAlarm: () {},
            warnings: const [],
            readings: {BevelMetric.experimentalOxygen: value},
            loadHistory: (metric) async {
              calls.add(metric);
              return [BevelPoint(date: DateTime(2026, 4, 2), value: 97)];
            },
          ),
        ),
      );
      await t.pumpAndSettle();
    }

    await show();
    expect(row, findsNothing);
    await show(value: 101);
    expect(row, findsNothing);
    await show(supported: true, value: 97);
    expect(t.getSemantics(row).label, contains('97.0%'));
    expect(t.getSemantics(row).label, contains('SpO₂'));
    await show(value: 98);
    expect(row, findsOneWidget);
    await show(supported: false, value: 98);
    expect(row, findsNothing);
    await show(supported: true);
    expect(t.getSemantics(row).label, contains('No reading'));
    expect(calls, isEmpty);
    await t.tap(row);
    await t.pumpAndSettle();
    expect(calls, [BevelMetric.experimentalOxygen]);
    expect(find.text('97.0%'), findsOneWidget);
    expect(t.getSemantics(find.text('97.0%')).label, contains('97.0%'));
  });

  testWidgets('a hosted alarm owns its only action and opens on the existing navigator', (t) async {
    _screen(t, 320, 600);
    await t.pumpWidget(
      _app(
        BevelDashboard(
          connected: true,
          units: UnitsController.seed(UnitSystem.imperial),
          onSettings: () {},
          warnings: const [],
          readings: const {},
          loadHistory: (_) async => [],
          alarmEntry: Builder(
            builder: (c) => TextButton(
              onPressed: () => Navigator.of(c).push(
                MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('Editor'))),
              ),
              child: const Text('Alarm · 06:30'),
            ),
          ),
        ),
        scale: 2,
      ),
    );
    await t.pumpAndSettle();
    expect(find.textContaining('Alarm'), findsOneWidget);
    final entry = find.text('Alarm · 06:30');
    await t.ensureVisible(entry);
    await t.pumpAndSettle();
    expect(t.getSize(find.byType(TextButton)).width, 320 - 4 * S.x4);
    await t.tap(entry);
    await t.pumpAndSettle();
    expect(find.text('Editor'), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(entry, findsOneWidget);
  });

  testWidgets('history opens on demand, retries failures and distinguishes gaps from zero', (
    t,
  ) async {
    var calls = 0;
    await t.pumpWidget(
      _app(
        BevelDashboard(
          connected: false,
          units: UnitsController.seed(UnitSystem.metric),
          onSettings: () {},
          onAlarm: () {},
          warnings: const [],
          readings: const {},
          loadHistory: (metric) async {
            expect(metric, BevelMetric.hrvMs);
            if (++calls == 1) throw StateError('read failed');
            return [
              BevelPoint(date: DateTime(2026, 4, 2), value: null),
              BevelPoint(date: DateTime(2026, 4, 3), value: 0),
            ];
          },
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(calls, 0);
    await t.ensureVisible(find.text('HRV · RMSSD'));
    await t.pumpAndSettle();
    await t.tap(find.text('HRV · RMSSD'));
    await t.pumpAndSettle();
    expect(find.text('Could not load history.'), findsOneWidget);
    expect(t.getSemantics(find.text('Try again')).label, 'Try again');
    await t.tap(find.text('Try again'));
    await t.pumpAndSettle();
    expect(calls, 2);
    expect(find.textContaining('Entire Sleep'), findsOneWidget);
    expect(find.text('RMSSD'), findsOneWidget);
    expect(find.text('No reading'), findsOneWidget);
    expect(t.getTopLeft(find.text('0 ms')).dy, lessThan(t.getTopLeft(find.text('No reading')).dy));
    await t.tap(find.bySemanticsLabel('Back'));
    await t.pumpAndSettle();
    expect(find.text('HRV · RMSSD'), findsOneWidget);
  });

  testWidgets('Signal History keeps a provisional zero off the 90-day confirmed line', (t) async {
    _screen(t, 390, 844);
    final units = UnitsController.seed(UnitSystem.metric);
    addTearDown(units.dispose);
    final window = HistoryWindow(
      metric: BevelMetric.hrvMs, today: '2026-12-31', day: '2026-12-31', days: 90,
      onMetric: (_) {}, onDay: (_) {}, onDays: (_) {},
    );
    await t.pumpWidget(_app(BevelHistory(BevelMetric.hrvMs, units, (_) async => [
      BevelPoint(date: DateTime(2026, 12, 31), value: 0, pending: true),
      BevelPoint(date: DateTime(2026, 12, 30), value: null, pending: true),
      BevelPoint(date: DateTime(2026, 10, 3), value: 53),
    ], window: window)));
    await t.pumpAndSettle();
    final scrub = t.widget<Scrubber>(find.byType(Scrubber));
    expect(scrub.describe(1), contains('0 ms · Preliminary'));
    expect(scrub.describe(88 / 89), contains('Pending'));
    expect(scrub.describe(87 / 89), contains('No reading'));
    expect(scrub.describe(0), contains('53 ms'));
    final chart = t.widget<CustomPaint>(find.byWidgetPredicate(
      (w) => w is CustomPaint && w.painter is LineChart,
    )).painter! as LineChart;
    expect(chart.d, [53, ...List<double?>.filled(89, null)]);
  });

  testWidgets('an unconfirmed week is not empty HRV history', (t) async {
    _screen(t, 393, 852);
    final rows = [
      BevelPoint(date: DateTime(2026, 12, 31), value: 46, pending: true),
      BevelPoint(date: DateTime(2026, 12, 23), value: 58),
    ];
    await t.pumpWidget(_app(BevelDashboard(
      connected: false, units: UnitsController.seed(UnitSystem.metric),
      onSettings: () {}, onAlarm: () {}, warnings: const [], readings: const {},
      loadHistory: (_) async => rows,
    )));
    await t.pumpAndSettle();
    Future<void> open() async {
      await t.ensureVisible(find.text('HRV · RMSSD'));
      await t.pumpAndSettle();
      await t.tap(find.text('HRV · RMSSD'));
      await t.pumpAndSettle();
    }
    await open();
    final l = AppLocalizations.of(t.element(find.text('History')))!;
    final empty = find.text(l.metricDetailNoHistoryYet(l.healthRowHrv));
    expect(empty, findsNothing);
    expect(find.text('46 ms'), findsOneWidget);
    expect(find.text('58 ms'), findsOneWidget);
    expect(find.byType(Scrubber), findsNothing);
    await t.tap(find.text('30 days'));
    await t.pumpAndSettle();
    final chart = t.widget<Scrubber>(find.byType(Scrubber));
    expect(chart.describe(1), contains(l.relayNightPreliminary));
    expect(chart.describe(21 / 29), contains('58 ms'));
    final line = t.widget<CustomPaint>(find.byWidgetPredicate(
      (widget) => widget is CustomPaint && widget.painter is LineChart,
    )).painter! as LineChart;
    expect(line.d.whereType<double>(), [58]);
    await t.tap(find.text('7 days'));
    await t.pumpAndSettle();
    expect(empty, findsNothing);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    rows.clear();
    await open();
    expect(empty, findsOneWidget);
    expect(find.byType(Scrubber), findsNothing);
  });

  testWidgets('HRV scrub keeps calendar gaps and changing range does not reload', (t) async {
    _screen(t, 393, 852);
    var calls = 0;
    await t.pumpWidget(_app(BevelDashboard(
      connected: false, units: UnitsController.seed(UnitSystem.metric),
      onSettings: () {}, onAlarm: () {}, warnings: const [], readings: const {},
      loadHistory: (_) async {
        calls++;
        return [
          BevelPoint(date: DateTime(2026, 4, 1), value: 48),
          BevelPoint(date: DateTime(2026, 4, 8), value: 40),
          BevelPoint(date: DateTime(2026, 4, 10), value: 51),
        ];
      },
    )));
    await t.pumpAndSettle();
    await t.ensureVisible(find.text('HRV · RMSSD'));
    await t.pumpAndSettle();
    await t.tap(find.text('HRV · RMSSD'));
    await t.pumpAndSettle();
    await t.tap(find.text('7 days'));
    await t.pumpAndSettle();
    final slider = find.byType(Scrubber);
    final chart = t.widget<Scrubber>(slider);
    expect(chart.describe(5 / 6), contains('No reading'));
    expect(chart.describe(4 / 6), contains('40 ms'));
    expect(chart.describe(1), contains('51 ms'));
    await t.tapAt(t.getRect(slider).centerLeft + Offset(t.getSize(slider).width * 5 / 6, 0));
    await t.pumpAndSettle();
    expect(t.getSemantics(slider).value, contains('No reading'));
    await t.tap(find.text('30 days'));
    await t.pumpAndSettle();
    expect(t.widget<Scrubber>(slider).describe(20 / 29), contains('48 ms'));
    expect(calls, 1);
  });

  testWidgets('restored units reformat open temperature history without another read', (t) async {
    final units = await UnitsController.bootstrap();
    var reads = 0;
    await t.pumpWidget(_app(BevelDashboard(
      connected: true,
      units: units,
      onSettings: () {},
      onAlarm: () {},
      warnings: const [],
      readings: const {BevelMetric.skinTempC: 33},
      loadHistory: (_) async {
        reads++;
        return [BevelPoint(date: DateTime(2026, 9, 8), value: 33)];
      },
    )));
    await t.pumpAndSettle();
    await t.ensureVisible(find.text('91.4 °F'));
    await t.pumpAndSettle();
    await t.tap(find.text('91.4 °F'));
    await t.pumpAndSettle();
    expect(find.text('History'), findsOneWidget);
    expect(find.text('91.4 °F'), findsOneWidget);
    await (await SharedPreferences.getInstance()).setString('units_system', 'metric');
    await units.reloadFromPrefs();
    await t.pumpAndSettle();
    expect(find.text('33.0 °C'), findsOneWidget);
    expect(find.text('91.4 °F'), findsNothing);
    expect(reads, 1);
  });

  testWidgets('narrow translated dashboard and profile reflow with large type', (t) async {
    _screen(t, 320, 640);
    final units = UnitsController.seed(UnitSystem.metric);
    await t.pumpWidget(
      _app(
        BevelDashboard(
          connected: true,
          batteryPct: 92,
          lastSync: DateTime(2026, 10, 5, 8, 15),
          units: units,
          onSettings: () {},
          onAlarm: () {},
          readings: const {BevelMetric.heartRate: 123, BevelMetric.skinTempC: 32.5},
          warnings: const [],
          loadHistory: (_) async => [],
        ),
        language: 'de',
        scale: 3.1,
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('32,5 °C'), findsOneWidget);
    expect(find.text('Aktuelle Herzfrequenz'), findsOneWidget);
    expect(t.takeException(), isNull);
    await t.pumpWidget(
      _app(
        ProfileSetupView(bevel: true, initial: const {'sex': 'f'}, onSave: (_) async {}),
        language: 'de',
        scale: 3.1,
      ),
    );
    await t.pumpAndSettle();
    await t.scrollUntilVisible(
      find.byType(BigButton),
      400,
      scrollable: find.byType(Scrollable).first,
    );
    expect(t.takeException(), isNull);
  });

  testWidgets(
    'profile round trips an unsaved draft, retains stored precision and never enables cycle',
    (t) async {
      _screen(t, 390, 1800);
      final units = UnitsController.seed(UnitSystem.imperial);
      Map<String, dynamic>? saved;
      await t.pumpWidget(
        _app(
          ProfileSetupView(
            bevel: true,
            units: units,
            initial: const {'sex': 'f', 'height_cm': 167.635},
            onCycleTracking: (_) async => fail('hidden preference was changed'),
            onSave: (fields) async => saved = fields,
          ),
        ),
      );
      await t.pumpAndSettle();
      final fields = find.byType(TextField);
      expect(fields, findsNWidgets(4));
      expect(find.text('Cycle tracking'), findsNothing);
      await t.enterText(fields.at(3), '143,5');
      await t.tap(find.textContaining('Metric'));
      await t.pumpAndSettle();
      expect(fields, findsNWidgets(3));
      expect(units.isImperial, isFalse);
      await t.tap(find.textContaining('Imperial'));
      await t.pumpAndSettle();
      expect(find.text('143.5'), findsOneWidget);
      await t.tap(find.text('Continue'));
      await t.pumpAndSettle();
      expect(saved!['weight_kg'], closeTo(143.5 * 0.45359237, 1e-9));
      expect(saved!['height_cm'], 167.635);
      expect(saved!['sex'], 'f');
    },
  );

  testWidgets('a refused settings change keeps old labels and lets the user retry', (t) async {
    final store = SharedPreferencesStorePlatform.instance;
    SharedPreferencesStorePlatform.instance = FailingPreferencesStore(
      store,
      key: 'units_system',
      throws: false,
    );
    addTearDown(() => SharedPreferencesStorePlatform.instance = store);
    final units = UnitsController.seed(UnitSystem.imperial);
    await t.pumpWidget(_app(Scaffold(body: BevelUnitsPicker(units: units))));
    await t.pumpAndSettle();
    await t.tap(find.textContaining('Metric'));
    await t.pumpAndSettle();
    expect(find.text('Could not save. Try again.'), findsOneWidget);
    expect(units.isImperial, isTrue);
    await t.tap(find.textContaining('Metric'));
    await t.pumpAndSettle();
    expect(units.isImperial, isFalse);
    expect((await UnitsController.bootstrap()).isImperial, isFalse);
  });

  testWidgets('editing converts the open draft on preference change and never repeats Health', (
    t,
  ) async {
    _screen(t, 390, 1800);
    final units = UnitsController.seed(UnitSystem.metric);
    Map<String, dynamic>? saved;
    await t.pumpWidget(
      _app(
        ProfileSetupView(
          bevel: true,
          editing: true,
          units: units,
          initial: const {'sex': 'f', 'weight_kg': 80.2},
          onSave: (fields) async => saved = fields,
          healthBuilder: (_) => throw StateError('must not be called'),
        ),
      ),
    );
    await t.pumpAndSettle();
    final fields = find.byType(TextField);
    await t.enterText(fields.at(1), '177.8');
    await t.enterText(fields.at(2), '');
    await units.setSystem(UnitSystem.imperial);
    await t.pumpAndSettle();
    expect(find.text('5'), findsOneWidget);
    expect(find.text('10'), findsOneWidget);
    await t.tap(find.text('Save'));
    await t.pumpAndSettle();
    expect(saved, {'sex': 'f', 'height_cm': 177.8, 'weight_kg': null});
    expect(find.text('Apple Health'), findsNothing);
  });

  testWidgets('a corrected draft can adopt units restored during invalid input', (t) async {
    _screen(t, 390, 844);
    final units = await UnitsController.bootstrap();
    Map<String, dynamic>? saved;
    await t.pumpWidget(_app(ProfileSetupView(
      bevel: true,
      editing: true,
      units: units,
      initial: const {'sex': 'm', 'weight_kg': 72.625},
      onSave: (fields) async => saved = fields,
    )));
    await t.pumpAndSettle();
    final fields = find.byType(TextField);
    await t.enterText(fields.at(1), '5');
    await t.enterText(fields.at(2), '12');
    await (await SharedPreferences.getInstance()).setString('units_system', 'metric');
    await units.reloadFromPrefs();
    await t.pumpAndSettle();
    expect(find.text('12'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing, reason: 'restoring units is not a save attempt');
    await t.enterText(fields.at(2), '11.5');
    await t.ensureVisible(find.textContaining('Metric'));
    await t.pumpAndSettle();
    await t.tap(find.textContaining('Metric'));
    await t.pumpAndSettle();
    expect(find.text('HEIGHT (cm)'), findsOneWidget);
    expect(find.text('181.61'), findsOneWidget);
    await t.ensureVisible(find.text('Save'));
    await t.pumpAndSettle();
    expect(find.text('Save').hitTestable(), findsOneWidget);
    await t.tap(find.text('Save'));
    await t.pumpAndSettle();
    expect(saved!['height_cm'], closeTo(181.61, 1e-9));
    expect(saved!['weight_kg'], 72.625);
  });

  testWidgets('missing profile opens edit; a refused write keeps the draft until retry', (t) async {
    _screen(t, 375, 667);
    final original = SharedPreferencesStorePlatform.instance;
    final store = _ProfileStore();
    SharedPreferencesStorePlatform.instance = store;
    SharedPreferences.resetStatic();
    addTearDown(() {
      SharedPreferencesStorePlatform.instance = original;
      SharedPreferences.resetStatic();
    });
    final app = _Apple()..healthSyncEnabled = true;
    addTearDown(app.dispose);
    await app.updateProfile({'height_cm': 175, 'weight_kg': 68});
    final before = app.user!;
    store.refuseNext = true;
    final units = UnitsController.seed(UnitSystem.metric);
    const metric = BevelMetric.restingKcal;
    final row = find.byKey(const ValueKey(metric));
    final history = <BevelMetric>[];
    await t.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<AppState>.value(value: app),
          ChangeNotifierProvider.value(value: units),
        ],
        child: _app(
          Consumer<AppState>(
            builder: (context, state, _) => BevelDashboard(
              connected: false,
              units: units,
              onSettings: () {},
              onAlarm: () {},
              warnings: const [],
              readings: {metric: state.user?['age'] == null ? null : 0},
              missingReasons: const {metric: 'Profil vervollständigen'},
              profileActions: {
                metric: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const ProfileSetupScreen(bevel: true, editing: true),
                  ),
                ),
              },
              loadHistory: (metric) async {
                history.add(metric);
                return [];
              },
            ),
          ),
          language: 'de',
          scale: 1.6,
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.ensureVisible(row);
    await t.pumpAndSettle();
    final label = t.getSemantics(row).label;
    expect(label, contains('Profil vervollständigen'));
    expect(label, contains('Profil bearbeiten'));
    expect(label, isNot(contains('Verlauf')));
    await t.tap(row);
    await t.pumpAndSettle();
    expect(history, isEmpty);
    expect(find.byType(ProfileSetupScreen), findsOneWidget);
    await t.scrollUntilVisible(
      find.text('ALTER (Jahre)'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await t.enterText(find.byType(TextField).first, '38');
    final save = find.text('Speichern');
    await t.scrollUntilVisible(save, 250, scrollable: find.byType(Scrollable).first);
    await t.tap(save);
    await t.pumpAndSettle();
    final error = find.text('Konnte nicht gespeichert werden. Versuche es erneut.');
    expect(t.getSemantics(error).flagsCollection.isLiveRegion, isTrue);
    expect(find.byType(SnackBar), findsNothing);
    expect(find.textContaining('profile not saved'), findsNothing);
    expect(app.user, before);
    expect(app.healthSyncEnabled, isTrue);
    expect(jsonDecode((await store.getAll())['flutter.local_profile_json']! as String), before);
    final prefs = await SharedPreferences.getInstance();
    expect(jsonDecode(prefs.getString('local_profile_json')!), before);
    expect(save.hitTestable(), findsOneWidget);
    await t.tap(save);
    await t.pumpAndSettle();
    expect(app.user, {...before, 'age': 38});
    expect(jsonDecode((await store.getAll())['flutter.local_profile_json']! as String), app.user);
    expect(jsonDecode(prefs.getString('local_profile_json')!), app.user);
    expect(error, findsNothing);
    expect(find.byType(ProfileSetupScreen), findsNothing);
    await t.ensureVisible(row);
    await t.pumpAndSettle();
    expect(t.getSemantics(row).label, contains('Verlauf'));
    await t.tap(row);
    await t.pumpAndSettle();
    expect(history, [metric]);
  });

  testWidgets('invalid inches do not discard edits or advance to Health; failed saves can retry', (
    t,
  ) async {
    _screen(t, 390, 1600);
    var attempts = 0;
    await t.pumpWidget(
      _app(
        ProfileSetupView(
          bevel: true,
          initial: const {'sex': 'm'},
          healthBuilder: (_) => const Text('Health settings'),
          onSave: (fields) async {
            if (++attempts == 1) throw StateError('write refused');
            expect(fields['height_cm'], closeTo(71.5 * 2.54, 1e-9));
          },
        ),
      ),
    );
    await t.pumpAndSettle();
    final fields = find.byType(TextField);
    await t.enterText(fields.at(1), '5');
    await t.enterText(fields.at(2), '12');
    await t.tap(find.textContaining('Metric'));
    await t.pumpAndSettle();
    expect(find.text('12'), findsOneWidget);
    await t.tap(find.text('Continue'));
    expect(attempts, 0);
    await t.enterText(fields.at(2), '11.5');
    await t.tap(find.text('Continue'));
    await t.pumpAndSettle();
    expect(find.text('11.5'), findsOneWidget);
    expect(find.text('Apple Health'), findsNothing);
    await t.tap(find.text('Continue'));
    await t.pumpAndSettle();
    expect(attempts, 2);
    expect(find.text('Apple Health'), findsOneWidget);
  });

  for (final review in [false, true]) {
    testWidgets('Health only opens by request after the profile gate closes: review=$review', (
      t,
    ) async {
      _screen(t, 390, 1600);
      var saved = false;
      final app = _Apple();
      addTearDown(app.dispose);
      await t.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<AppState>.value(value: app),
            ChangeNotifierProvider(create: (_) => UnitsController.seed(UnitSystem.imperial)),
          ],
          child: _app(
            StatefulBuilder(
              builder: (_, update) => saved
                  ? const Scaffold(body: Text('Dashboard'))
                  : ProfileSetupScreen(bevel: true, onDone: () => update(() => saved = true)),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(t.getSemantics(find.textContaining('Metric')).label, 'Metric\ncm · kg · °C');
      expect(t.getSemantics(find.text('Continue')).label, 'Continue');
      await t.tap(find.text('Continue'));
      await t.pumpAndSettle();
      expect(saved, isTrue);
      expect(find.byType(HealthStoreScreen), findsNothing);
      expect(app.healthSyncEnabled, isFalse);
      for (final label in ['Review permissions', 'Skip for now']) {
        expect(t.getSemantics(find.text(label)).label, label);
      }
      await t.tap(find.text(review ? 'Review permissions' : 'Skip for now'));
      await t.pumpAndSettle();
      expect(find.byType(HealthStoreScreen), review ? findsOneWidget : findsNothing);
      expect(app.healthSyncEnabled, isFalse);
      if (review) {
        await t.binding.handlePopRoute();
        await t.pumpAndSettle();
      }
      expect(find.text('Dashboard'), findsOneWidget);
      expect((await UnitsController.bootstrap()).isImperial, isTrue);
    });
  }
}
