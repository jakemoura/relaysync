import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:clock/clock.dart';
import 'package:flutter/cupertino.dart' as ios;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/inputs/canonical.dart' show seriesMethodFor;
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/health/health_export.dart' show EntireSleepRmssd;
import 'package:openstrap_edge/health/health_permission_status.dart' show HealthPermType;
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/models/overnight_vitals.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/clock_format.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/relay_activity.dart';
import 'package:openstrap_edge/state/relay_sleep_history.dart';
import 'package:openstrap_edge/state/units_controller.dart';
import 'package:openstrap_edge/sync/paired_device.dart';
import 'package:openstrap_edge/ui2/profile/health_store.dart';
import 'package:openstrap_edge/ui2/profile/profile.dart' show SetRow;
import 'package:openstrap_edge/ui2/screens/bevel_dashboard.dart';
import 'package:openstrap_edge/ui2/screens/day_steps.dart';
import 'package:openstrap_edge/ui2/screens/relay_home.dart';
import 'package:openstrap_edge/ui2/screens/relay_oxygen.dart';
import 'package:openstrap_edge/ui2/screens/relay_sleep_history.dart';
import 'package:openstrap_edge/ui2/screens/sleep_detail.dart' show SleepData;
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'support/app_state_derive_harness.dart' show deriveDbSetUp, deriveDbTearDown;
import 'support/bundled_fonts.dart';
import 'support/ed2a_recalc_fixture.dart' show edRows;
import 'support/gen5_history_link.dart';
import 'support/guide_r2_pixels.dart';
import 'support/periodic_hrv_fixture.dart';
import 'support/oxygen_night.dart';

final today = todayLabel();
final prior = dayLabelBefore(today, 1)!;
final older = dayLabelBefore(today, 3)!;
const _db = 'relay_sleep_history_synthetic.db';

class _HeldOxygenStop extends RefuseOxygenStop {
  _HeldOxygenStop(super.delegate) : super(refuseMaster: false);

  final started = Completer<void>();
  final release = Completer<void>();

  @override
  Future<bool> setValue(String type, String name, Object value) async {
    if (name == 'flutter.$key' && value == 0) {
      started.complete();
      await release.future;
    }
    return delegate.setValue(type, name, value);
  }
}

class _Repo extends LocalRepositoryImpl {
  _Repo() : super(getProfileMap: () => null);
  bool updating = false;
  int? provisionalMinutes = 326;
  Completer<Map<String, dynamic>>? held;
  Map<String, dynamic>? snapshot;
  Future<void> Function()? afterNightRead;

  @override
  Future<Map<String, dynamic>> getDayNaps(String date) async {
    final result = await super.getDayNaps(date);
    final write = afterNightRead;
    if (date == older && write != null) {
      afterNightRead = null;
      await write();
    }
    return result;
  }

  @override
  Future<Map<String, dynamic>> getTodayWithoutSleepHrv() => getToday();

  @override
  Future<Map<String, dynamic>> getToday() async {
    if (held case final read?) return read.future;
    if (snapshot case final data?) return data;
    return updating
        ? {
            'status': {
              'today_day': today,
              'overnight_day': prior,
              'overnight_state': 'building',
              'showing_prior_overnight': true,
              'recovery_state': 'night_in_progress',
            },
            'sleep': {'duration_min': 420},
            if (provisionalMinutes != null)
              'sleep_provisional': {
                'duration_min': {'value': provisionalMinutes, 'confidence': .8},
                'provisional': true,
              },
          }
        : {};
  }

  @override
  Future<Map<String, num>> pastOxygenBefore(String date) async => {};
  @override
  Future<Map<String, dynamic>> getDaySteps(String date) async => {};
}

// Keep the two controlled dashboard reads independent of SQLite startup.
class _MidnightRepo extends _Repo {
  @override
  Future<Map<String, dynamic>> getSleepHistoryNight(String date) async => {};
}

class _PickerRepo extends _Repo {
  final oldDay = dayLabelBefore(today, 65)!;
  final reads = <String>[];
  Completer<num?>? delayed;
  bool fail = false;
  bool empty = false;

  @override
  Future<List<String>> availableDays() async => [
    for (var i = 0; i < 32; i++) dayLabelBefore(today, i)!,
    oldDay,
    dayLabelBefore(today, 90)!,
    dayLabelBefore(today, -1)!,
  ];

  @override
  Future<num?> primaryAverageHr(String date) async {
    reads.add(date);
    if (fail) throw StateError('synthetic read error');
    if (empty) return null;
    if (date == today) return delayed?.future ?? Future.value(67);
    if (date == oldDay) return 83;
    return date == prior ? 71 : null;
  }

  @override
  Future<OvernightVitals?> getPastNight(String date, {bool includeHrv = true}) async {
    if (date != prior && date != older) return null;
    return OvernightVitals.fromSettled(date, {
      'sleep': {'duration_min': 410},
      'daily': {'resting_hr': date == prior ? 54 : 55},
      if (includeHrv) 'sleep_rmssd': date == prior ? 51 : 58,
      'resp': {'value': 14.4, 'confidence': .9},
    }, isPrior: true);
  }

  @override
  Future<Map<String, dynamic>> getDaySteps(String date) async => {
    if (date == today || date == prior || date == older) ...{
      'day_total': date == prior
          ? 0
          : date == today
          ? 123
          : 6200,
      'day_source': 'strap_counter',
    },
  };
}

Map<String, dynamic> _early(Map<String, dynamic> snapshot, {int hour = 6}) {
  final wake = DateTime.parse(today).copyWith(hour: hour);
  return {
    ...snapshot,
    'status': {...snapshot['status'] as Map, 'recovery_state': 'provisional'},
    'sleep_window_provisional': {
      'onset_ms': wake.subtract(const Duration(hours: 7)).millisecondsSinceEpoch.toDouble(),
      'offset_ms': wake.millisecondsSinceEpoch.toDouble(),
    },
    'skin_temp_c_provisional': 32.4,
  };
}

Future<void> _night(String day, {required bool partial, double? rhr, int shiftHours = 0}) async {
  final midnight = localDayStartSec(day)! + shiftHours * 3600;
  final start = midnight - 3600;
  final end = start + (partial ? 336 : 430) * 60;
  final window = {'onset_ms': start * 1000, 'offset_ms': end * 1000};
  await LocalDb.putDayResult(
    dayId: day,
    algoVersion: kAlgoVersion,
    rhr: rhr,
    windowJson: jsonEncode(window),
    payloadJson: jsonEncode({
      'date': day,
      'sleep_source': 'auto',
      'sleep': {
        'window': {'value': window},
        'accounting': {
          'value': {
            'tst_sec': (partial ? 326 : 420) * 60,
            if (!partial) 'deep_sec': 3600,
            if (!partial) 'waso_sec': 600,
            'light_sec': (partial ? 246 : 280) * 60,
            'rem_sec': 4800,
          },
        },
      },
      'series': {
        'hypnogram': [
          {'start': start, 'end': midnight, 'stage': partial ? 'light' : 'deep'},
          {'start': midnight, 'end': midnight + 600, 'stage': partial ? 'unobserved' : 'wake'},
          {'start': midnight + 600, 'end': end - 4800, 'stage': 'light'},
          {'start': end - 4800, 'end': end, 'stage': 'rem'},
        ],
      },
    }),
  );
}

Future<void> _wait(WidgetTester t) async {
  await t.pump();
  for (var i = 0; i < 1500; i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await t.pump(const Duration(milliseconds: 100));
    if (find.byType(CircularProgressIndicator).evaluate().isEmpty && !t.binding.hasScheduledFrame) {
      return;
    }
  }
  fail('Sleep route did not settle');
}

Future<void> _settleOxygen(WidgetTester t, OxygenFixture fixture, {bool failed = false}) async {
  for (var i = 0; i < 300 && fixture.app.oxygen.value.busy; i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await t.pump(const Duration(milliseconds: 16));
  }
  await t.pumpAndSettle();
  expect(fixture.app.oxygen.value.busy, isFalse);
  expect(fixture.app.oxygen.value.failed, failed);
}

Future<void> _waitForChoice(WidgetTester t, OxygenFixture f) async {
  final master = find.byType(SwitchListTile);
  for (var i = 0; i < 300 && t.widget<SwitchListTile>(master).onChanged == null; i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await t.pump(const Duration(milliseconds: 16));
  }
  expect(t.widget<SwitchListTile>(master).onChanged, isNotNull);
  await _settleOxygen(t, f);
}

Future<void> _tap(WidgetTester t, Finder target) async {
  await t.ensureVisible(target);
  await t.pumpAndSettle();
  await t.tap(target);
  await _wait(t);
}

Future<void> _render(WidgetTester t, String name) async {
  const output = String.fromEnvironment('SLEEP_RENDERS');
  if (output.isEmpty) return;
  final boundary = t.renderObject<RenderRepaintBoundary>(find.byKey(const Key('capture')));
  await t.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 2);
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    await File('$output/$name.png').writeAsBytes(png!.buffer.asUint8List());
    image.dispose();
  });
}

Future<void> _home(
  WidgetTester t,
  _Repo repo, {
  bool large = false,
  bool paired = false,
  Brightness brightness = Brightness.dark,
  AppState? application,
  DateTime Function() now = DateTime.now,
}) async {
  await t.runAsync(loadFonts);
  final app = application ?? AppState.forTesting();
  if (paired) app.paired = PairedDevice('primary', 'SYNTH5', generation: 'gen5');
  app.repo = repo;
  if (application == null) addTearDown(app.dispose);
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = large ? const Size(320, 568) : const Size(390, 844);
  addTearDown(t.view.reset);
  t.platformDispatcher.textScaleFactorTestValue = large ? 2 : 1;
  addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
  await t.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<AppState>.value(value: app),
        ChangeNotifierProvider(create: (_) => UnitsController.seed(UnitSystem.metric)),
      ],
      child: RepaintBoundary(
        key: const Key('capture'),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          locale: Locale(large ? 'de' : 'en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: buildTheme(brightness),
          home: RelayHome(now: now),
        ),
      ),
    ),
  );
  await t.pumpAndSettle();
  if (application != null && app.paired?.generation == 'gen5') {
    // Drain Home's initial archive read while its widget clock is still live.
    var ready = false;
    unawaited(app.oxygen.refresh().then((_) => ready = true));
    for (var i = 0; !ready && i < 300; i++) {
      await _wait(t);
    }
    expect(ready, isTrue);
  }
}

Future<void> _open(WidgetTester t, _Repo repo, {bool large = false}) async {
  await _home(t, repo, large: large);
  await _tap(t, find.byKey(const ValueKey(BevelMetric.sleepMinutes)));
  expect(find.byType(RelaySleepHistory), findsOneWidget);
}

final _picker = find.byType(ios.CupertinoDatePicker);
final _segments = find.byType(ios.CupertinoSlidingSegmentedControl<bool>);

Future<ios.CupertinoDatePicker> _expand(WidgetTester t, String key) async {
  await _tap(t, find.byKey(ValueKey('sleep-$key')));
  expect(find.byType(CalendarDatePicker), findsNothing);
  expect(find.byType(TimePickerDialog), findsNothing);
  final wheel = t.widget<ios.CupertinoDatePicker>(_picker);
  expect(wheel.mode, ios.CupertinoDatePickerMode.dateAndTime);
  return wheel;
}

Future<void> _pick(WidgetTester t, String key, DateTime date) async {
  final wheel = await _expand(t, key);
  wheel.onDateTimeChanged(date);
  await t.pumpAndSettle();
  await _tap(t, find.byKey(ValueKey('sleep-$key')));
}

Finder _column(int count) => find.descendant(
  of: _picker,
  matching: find.byWidgetPredicate((w) {
    if (w is! ios.CupertinoPicker) return false;
    if (w.childDelegate case ListWheelChildLoopingListDelegate(:final children)) {
      return children.length == count;
    }
    return false;
  }),
);

bool _canSave(WidgetTester t) {
  final save = find.widgetWithText(ios.CupertinoButton, 'Save');
  return t.widget<ios.CupertinoButton>(save).onPressed != null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => deriveDbSetUp(_db));
  tearDown(() => deriveDbTearDown(_db));

  final picker = find.byKey(const Key('history-picker'));
  Finder option(BevelMetric metric) => find.byKey(ValueKey('pick-${metric.name}'));
  Future<void> select(WidgetTester t, BevelMetric metric) async {
    await _tap(t, picker);
    await _tap(t, option(metric));
  }

  testWidgets('Signal History switches in place, selects days and loads older dates only on demand', (t) async {
    final repo = _PickerRepo();
    await t.runAsync(() => _night(prior, partial: false));
    await _home(t, repo);
    await _tap(t, find.bySemanticsLabel('History'));
    final route = ModalRoute.of(t.element(picker));
    expect(find.descendant(of: picker, matching: find.text('Sleep')), findsOneWidget);
    expect(t.getSize(picker).shortestSide, greaterThanOrEqualTo(S.tap));
    expect(t.getSemantics(picker).flagsCollection.isButton, isTrue);
    await _render(t, 'history-sleep');
    await _tap(t, picker);
    expect(find.byType(PopupMenuItem<BevelMetric>), findsNWidgets(8));
    expect(t.getSemantics(option(BevelMetric.sleepMinutes)).flagsCollection.isSelected, ui.Tristate.isTrue);
    await _render(t, 'history-menu');
    await _tap(t, option(BevelMetric.heartRate));
    expect(ModalRoute.of(t.element(picker)), same(route));
    expect(find.text('Add sleep or nap'), findsNothing);
    expect(find.textContaining('Average heart rate'), findsOneWidget);
    expect(find.text('67 bpm'), findsOneWidget);
    expect(repo.reads, hasLength(7));
    await _render(t, 'history-hr');
    final plot = t.getRect(find.byType(Scrubber));
    await t.dragFrom(plot.centerLeft + const Offset(10, 0), Offset(plot.width - 20, 0));
    await _wait(t);
    expect(find.textContaining('Average heart rate'), findsOneWidget);
    expect(find.byType(Scrubber), findsOneWidget);
    await t.tap(find.bySemanticsLabel('Previous day'));
    await _wait(t);
    expect(t.getSemantics(find.byType(Scrubber)).value, contains('71 bpm'));
    await _tap(t, find.text('30 days'));
    expect(repo.reads, isNot(contains(repo.oldDay)));
    await _tap(t, find.text('90 days'));
    expect(repo.reads, contains(repo.oldDay));
    expect(repo.reads, isNot(contains(dayLabelBefore(today, 90))));
    expect(repo.reads, isNot(contains(dayLabelBefore(today, -1))));
    final graph = t.widget<Scrubber>(find.byType(Scrubber));
    expect(graph.describe(24 / 89), contains('83 bpm'));
    expect(graph.describe(25 / 89), contains('No reading'));
    await t.tap(find.bySemanticsLabel(RegExp('Choose a day')));
    await t.pumpAndSettle();
    final calendar = t.widget<DatePickerDialog>(find.byType(DatePickerDialog));
    expect(dayLabelOf(calendar.firstDate), dayLabelBefore(today, 89));
    expect(dayLabelOf(calendar.lastDate), today);
    Navigator.pop(t.element(find.byType(DatePickerDialog)), DateTime.parse(repo.oldDay));
    await _wait(t);
    expect(t.getSemantics(find.byType(Scrubber)).value, contains('83 bpm'));
    await _render(t, 'history-90');
    graph.onChanged(88 / 89);
    await _wait(t);
    await select(t, BevelMetric.hrvMs);
    expect(find.text('67 bpm'), findsNothing);
    expect(find.text('RMSSD'), findsOneWidget);
    expect(t.getSemantics(find.byType(Scrubber)).value, contains('51 ms'));
    await _tap(t, find.text('SDNN'));
    expect(find.text('51 ms'), findsNothing);
    expect(find.text('Overnight · SDNN'), findsOneWidget);
    expect(ModalRoute.of(t.element(picker)), same(route));
    await _tap(t, find.text('RMSSD'));
    expect(t.getSemantics(find.byType(Scrubber)).value, contains('51 ms'));
    await _tap(t, find.text('7 days'));
    await _render(t, 'history-hrv');
    await select(t, BevelMetric.sleepMinutes);
    expect(find.text('Add sleep or nap'), findsOneWidget);
    await _tap(t, find.byKey(ValueKey('history-day-$prior')));
    expect(find.text('Deep'), findsOneWidget);
    await t.binding.handlePopRoute();
    await _wait(t);
    expect(ModalRoute.of(t.element(picker)), same(route));
    await t.binding.handlePopRoute();
    await _wait(t);
    expect(find.byType(BevelDashboard), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Signal History sleep range keeps selected stages and older sessions reachable', (t) async {
    final repo = _PickerRepo();
    await t.runAsync(() async {
      await _night(prior, partial: false);
      await _night(repo.oldDay, partial: false);
      await _night(dayLabelBefore(today, 90)!, partial: false);
    });
    await _open(t, repo);
    final oldTile = find.byKey(ValueKey('sleep-${repo.oldDay}-main'));
    expect(oldTile, findsNothing);
    await _tap(t, find.text('30 days'));
    expect(oldTile, findsNothing);
    await _tap(t, find.text('90 days'));
    await _tap(t, find.bySemanticsLabel('Previous day'));
    expect(t.getTopLeft(oldTile).dy, lessThan(t.getTopLeft(find.byKey(ValueKey('sleep-$prior-main'))).dy));
    await _render(t, 'history-sleep-90');
    final expandedDay = dayLabelBefore(today, 90)!;
    final previous = find.byKey(ValueKey('sleep-$expandedDay-main'));
    expect(previous, findsNothing);
    await _tap(t, find.text('More'));
    expect(previous, findsOneWidget);
    void expectOldest() {
      expect(t.getTopLeft(previous).dy, lessThan(t.getTopLeft(oldTile).dy));
      expect(find.descendant(of: previous, matching: find.text('Deep')), findsOneWidget);
      expect(find.bySemanticsLabel('Previous day').hitTestable(), findsOneWidget);
      expect(t.getSemantics(find.bySemanticsLabel('Previous day')).getSemanticsData()
          .hasAction(ui.SemanticsAction.tap), isFalse);
    }
    await _tap(t, find.bySemanticsLabel('Previous day'));
    expectOldest();
    await _render(t, 'history-sleep-expanded');
    await _tap(t, find.bySemanticsLabel('Next day'));
    expect(t.getTopLeft(oldTile).dy, lessThan(t.getTopLeft(previous).dy));
    await _tap(t, find.bySemanticsLabel(RegExp('Choose a day')));
    final calendar = t.widget<DatePickerDialog>(find.byType(DatePickerDialog));
    expect(dayLabelOf(calendar.firstDate), expandedDay);
    Navigator.pop(t.element(find.byType(DatePickerDialog)), DateTime.parse(expandedDay));
    await _wait(t);
    expectOldest();
    await _tap(t, previous);
    expect(find.text(DateFormat.yMMMMd('en').format(DateTime.parse(expandedDay))), findsOneWidget);
    await t.binding.handlePopRoute();
    await _wait(t);
    expectOldest();
    await select(t, BevelMetric.heartRate);
    expect(t.getSemantics(find.byType(Scrubber)).value, contains('67 bpm'));
    await select(t, BevelMetric.sleepMinutes);
    await _tap(t, find.text('More'));
    await _tap(t, find.bySemanticsLabel('Previous day'));
    await _tap(t, find.bySemanticsLabel('Previous day'));
    expectOldest();
    await _tap(t, find.text('7 days'));
    expect(previous, findsNothing);
    expect(oldTile, findsNothing);
    await select(t, BevelMetric.heartRate);
    expect(t.getSemantics(find.byType(Scrubber)).value, contains('67 bpm'));
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Signal History ignores late metrics, shows gaps and retries the selected range', (t) async {
    final repo = _PickerRepo()..delayed = Completer<num?>();
    await _open(t, repo);
    await _tap(t, picker);
    await t.tap(option(BevelMetric.heartRate));
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(repo.reads, [today]);
    expect(find.text('30 days').hitTestable(), findsOneWidget);
    await t.tap(picker);
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    await t.tap(option(BevelMetric.restingBpm));
    await _wait(t);
    repo.delayed!.complete(173);
    await _wait(t);
    expect(find.textContaining('173 bpm'), findsNothing);
    expect(find.text('54 bpm'), findsOneWidget);
    expect(repo.reads, [today]);
    await _render(t, 'history-resting');
    await select(t, BevelMetric.breathsPerMinute);
    expect(find.textContaining('14.4'), findsWidgets);
    await _render(t, 'history-respiration');
    repo
      ..delayed = null
      ..fail = true;
    await select(t, BevelMetric.heartRate);
    await _tap(t, find.text('90 days'));
    expect(find.text('Could not load history.'), findsOneWidget);
    expect(find.byType(Scrubber), findsNothing);
    await _render(t, 'history-error');
    repo
      ..fail = false
      ..empty = true;
    await _tap(t, find.text('Try again'));
    expect(find.textContaining('Last 90 days'), findsOneWidget);
    expect(find.byType(Scrubber), findsNothing);
    await _render(t, 'history-empty');
    repo.empty = false;
    t.element(picker).read<AppState>().insightsRevision.value++;
    await _wait(t);
    expect(t.widget<Scrubber>(find.byType(Scrubber)).describe(24 / 89), contains('83 bpm'));
    await t.pumpWidget(const SizedBox.shrink());
  });

  for (final metric in [BevelMetric.activeKcal, BevelMetric.restingKcal]) {
    for (final swipe in [false, true]) {
      testWidgets('retained calories: ${metric.name} after profile save by ${swipe ? 'swipe' : 'tap'}', (t) async {
        await Prefs.reload();
        final app = AppState.forTesting()
          ..user = {'sex': 'm', 'age': 30, 'weight_kg': 75, 'height_cm': 180};
        addTearDown(app.dispose);
        await _home(t, _PickerRepo(), application: app);
        await _tap(t, find.bySemanticsLabel('History'));
        await select(t, BevelMetric.activeKcal);
        final active = metric == BevelMetric.activeKcal;
        if (!active) await _tap(t, find.text('Resting energy'));
        if (swipe) await _tap(t, find.text('30 days'));
        final days = swipe ? 30 : 7;
        final day = active && !swipe ? today : older;
        final scrub = find.byType(Scrubber);
        if (day == older) {
          t.widget<Scrubber>(scrub).onChanged((days - 3.5) / days);
          await _wait(t);
        }

        void checkHistory() {
          final trend = t.widget<BevelTrend>(find.byType(BevelTrend));
          expect(trend.metric, metric);
          expect(trend.window!.day, day);
          final plot = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is Bars);
          final bars = t.widget<CustomPaint>(plot).painter! as Bars;
          expect(bars.d, hasLength(days));
          final now = DateTime.now();
          final past = RelayActivity(older, 6200).energyAt(now, app.user);
          final pastKcal = active ? past.activeKcal! : past.restingKcal!;
          final todayKcal = RelayActivity(today, 123).energyAt(now, app.user).activeKcal!;
          final selected = day == today ? todayKcal : pastKcal;
          final label = NumberFormat.decimalPattern('en').format(selected.round());
          expect(
            [t.getSemantics(scrub).value, bars.d[days - 4], if (active) bars.d.last],
            [contains(' · $label kcal · '), pastKcal, if (active) todayKcal],
          );
        }

        checkHistory();
        final revision = app.insightsRevision.value;
        await _tap(t, find.bySemanticsLabel('Settings'));
        await _tap(t, find.text('Edit profile'));
        await t.enterText(find.byType(TextField).last, '100');
        expect(app.user!['weight_kg'], 75);
        await _tap(t, find.text('Save'));
        expect(app.user!['weight_kg'], 100);
        await _tap(t, find.bySemanticsLabel('Today'));
        final dashboard = t.widget<BevelDashboard>(find.byType(BevelDashboard));
        expect(dashboard.readings[BevelMetric.activeKcal], closeTo(4.182, .001));
        if (swipe) {
          await t.flingFrom(const Offset(275, 330), const Offset(-225, 0), 850);
          await _wait(t);
        } else {
          await _tap(t, find.bySemanticsLabel('History'));
        }
        expect(app.insightsRevision.value, revision);
        checkHistory();
        await t.pumpWidget(const SizedBox.shrink());
      });
    }
  }

  testWidgets('Signal History separates estimates, stale steps, measured zero and exact step drilldown', (t) async {
    final repo = _PickerRepo();
    final app = AppState.forTesting()
      ..user = {'sex': 'm', 'age': 30, 'weight_kg': 75, 'height_cm': 180};
    addTearDown(app.dispose);
    await _home(t, repo, application: app);
    await _tap(t, find.bySemanticsLabel('History'));
    await select(t, BevelMetric.steps);
    final scrub = find.byType(Scrubber);
    expect(t.getSemantics(scrub).value, contains('Out of date'));
    await t.tap(find.bySemanticsLabel('Previous day'));
    await _wait(t);
    expect(t.getSemantics(scrub).value, endsWith('0'));
    final bars = t.widget<CustomPaint>(find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is Bars)).painter! as Bars;
    expect(bars.d, [null, null, null, 6200, null, 0, 123]);
    await _render(t, 'history-steps');
    await _tap(t, find.text(DateFormat.yMMMd('en').format(DateTime.parse(prior))));
    expect(t.widget<DayStepsDetail>(find.byType(DayStepsDetail)).day, prior);
    await t.binding.handlePopRoute();
    await _wait(t);
    await select(t, BevelMetric.activeKcal);
    expect(t.getSemantics(scrub).value, contains('0 kcal'));
    expect(t.getSemantics(scrub).value, contains('Estimated'));
    await _render(t, 'history-active');
    await t.tap(find.text('Resting energy'));
    await _wait(t);
    expect(t.getSemantics(scrub).value, contains('Estimated'));
    expect(t.getSemantics(scrub).value, isNot(contains('· 0 kcal')));
    expect(find.text('Add sleep or nap'), findsNothing);
    await _render(t, 'history-resting-energy');
    await t.pumpWidget(const SizedBox.shrink());
  });

  for (final brightness in Brightness.values) {
    testWidgets('History activity bars distinguish unselected zero from gap in ${brightness.name}', (t) async {
      final app = AppState.forTesting()
        ..user = {'sex': 'm', 'age': 30, 'weight_kg': 75, 'height_cm': 180};
      addTearDown(app.dispose);
      await _home(t, _PickerRepo(), application: app, brightness: brightness);
      await _tap(t, find.bySemanticsLabel('History'));
      await select(t, BevelMetric.steps);
      for (final name in ['steps', 'active', 'resting-energy']) {
        if (name == 'active') await select(t, BevelMetric.activeKcal);
        if (name == 'resting-energy') await _tap(t, find.text('Resting energy'));
        final scrub = find.byType(Scrubber);
        final graph = t.getRect(scrub);
        final shot = await r2Raster(t, find.byKey(const Key('capture')));
        final bg = P.of(t.element(scrub)).bg;
        double contrast(int index) {
          final x = (graph.left + (index + .5) * graph.width / 7).floor();
          final rgb = shot.at(x, graph.bottom.floor() - 1);
          return P.contrast(Color.fromARGB(255, rgb[0], rgb[1], rgb[2]), bg);
        }
        expect(contrast(3), greaterThanOrEqualTo(3), reason: '$name: unselected reading');
        expect(contrast(5), greaterThanOrEqualTo(3), reason: '$name: unselected baseline');
        debugPrint('$name ${brightness.name} unselected contrast: ${contrast(5).toStringAsFixed(2)}');
        if (name != 'resting-energy') {
          expect(contrast(4), closeTo(1, .01), reason: '$name: missing day');
          expect(t.widget<Scrubber>(scrub).describe(5.5 / 7), contains('· 0'));
        }
        await _render(t, 'history-$name-${brightness.name}');
      }
      await t.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('History resting chart preserves synthetic zero and gap in ${brightness.name}', (t) async {
      // A complete day with a valid profile normally has a positive resting
      // estimate. Exercise this edge at the presentation boundary only.
      await t.runAsync(loadFonts);
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(390, 844);
      addTearDown(t.view.reset);
      final units = UnitsController.seed(UnitSystem.metric);
      addTearDown(units.dispose);
      final window = HistoryWindow(
        metric: BevelMetric.restingKcal, today: today, day: older, days: 7,
        onMetric: (_) {}, onDay: (_) {}, onDays: (_) {},
      );
      await t.pumpWidget(RepaintBoundary(
        key: const Key('capture'),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: buildTheme(brightness),
          home: BevelHistory(BevelMetric.restingKcal, units, (_) async => [
            BevelPoint(date: DateTime.parse(today), value: 0),
            BevelPoint(date: DateTime.parse(prior), value: null),
            BevelPoint(date: DateTime.parse(older), value: 1730),
          ], window: window),
        ),
      ));
      await t.pumpAndSettle();
      final plot = find.byType(Scrubber);
      final graph = t.getRect(plot);
      final shot = await r2Raster(t, find.byKey(const Key('capture')));
      final bg = P.of(t.element(plot)).bg;
      for (final i in [5, 6]) {
        final x = (graph.left + (i + .5) * graph.width / 7).floor();
        final rgb = shot.at(x, graph.bottom.floor() - 1);
        final contrast = P.contrast(Color.fromARGB(255, rgb[0], rgb[1], rgb[2]), bg);
        expect(contrast, i == 5 ? closeTo(1, .01) : greaterThanOrEqualTo(3));
      }
      await _render(t, 'resting-zero-fixture-${brightness.name}');
    });
  }

  testWidgets('Signal History large German menu keeps all eight choices reachable', (t) async {
    await _open(t, _PickerRepo(), large: true);
    await _tap(t, picker);
    await _render(t, 'history-menu-de-large');
    for (final item in find.byType(PopupMenuItem<BevelMetric>).evaluate().toList()) {
      final target = find.byKey(item.widget.key!);
      await t.ensureVisible(target);
      await t.pumpAndSettle();
      expect(t.getSize(target).shortestSide, greaterThanOrEqualTo(S.tap));
      expect(target.hitTestable(), findsOneWidget);
    }
    await _tap(t, option(BevelMetric.activeKcal));
    final l = AppLocalizations.of(t.element(picker))!;
    await _tap(t, find.text(l.customChartRangeDays(90)));
    final rest = t.renderObject<RenderParagraph>(find.text(l.bevelResting));
    final boxes = rest.getBoxesForSelection(TextSelection(baseOffset: 0, extentOffset: l.bevelResting.length));
    expect(boxes.map((box) => box.top).toSet(), hasLength(1));
    await _render(t, 'history-large-calories');
    await select(t, BevelMetric.restingBpm);
    await _render(t, 'history-large-resting');
    await _tap(t, find.bySemanticsLabel(l.metricDetailPreviousDay));
    await t.ensureVisible(find.byType(Scrubber));
    await _wait(t);
    expect(t.getSemantics(find.byType(Scrubber)).value, contains('54'));
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Blood Oxygen single tap requests write access and supports withdrawal retry', (t) async {
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final f = (await t.runAsync(() async {
      SharedPreferences.setMockInitialValues({'health_sync': true, Prefs.appleCoreTypes: ''});
      await Prefs.reload();
      final fixture = OxygenFixture(apple: true);
      await fixture.open(identity: Gen5HistoryLink.helloBody()..setAll(91, [50, 43, 2]));
      fixture.app.healthSyncEnabled = true;
      return fixture;
    }))!;
    const channel = MethodChannel('openstrap/health_auth');
    final requests = <Object?>[];
    var status = 'notDetermined';
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      final types = (call.arguments as Map)['types'] as List;
      if (call.method == 'requestWrite') {
        requests.add(types);
        status = 'authorized';
        return true;
      }
      expect(call.method, 'writeStatus');
      return [for (final type in types) {'type': type, 'status': status}];
    });
    addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    await _home(t, _Repo(), application: f.app);
    Navigator.of(t.element(find.byType(RelayHome))).push<void>(
      MaterialPageRoute(builder: (_) => const HealthStoreScreen()),
    );
    await _wait(t);
    final row = find.text('Blood Oxygen');
    await _tap(t, row);
    await _waitForChoice(t, f);
    expect(find.byType(AlertDialog), findsNothing);
    await _wait(t);
    expect(f.app.oxygen.sharing, isTrue);
    expect(requests, [['oxygen_saturation']]);
    t.view.physicalSize = const Size(390, 844);
    t.platformDispatcher.textScaleFactorTestValue = 1;
    await t.pumpAndSettle();
    await _render(t, 'oxygen-apple-enabled');
    status = 'denied';
    await t.runAsync(f.app.refreshHealthPermissions);
    await t.pumpAndSettle();
    expect(find.text('Apple Health: Denied'), findsOneWidget);
    expect(find.text('0 selected'), findsOneWidget);
    expect(find.textContaining('permissions denied'), findsNothing);
    expect(requests, [['oxygen_saturation']]);
    await _render(t, 'oxygen-apple-denied');
    final original = SharedPreferencesStorePlatform.instance;
    refuseOxygenStop();
    await _tap(t, row);
    await _waitForChoice(t, f);
    expect(f.app.oxygen.sharing, isFalse);
    expect(f.app.oxygen.value.enabled, isTrue);
    final retry = find.text('Sharing blocked. Tap to retry turning it off.');
    expect(retry, findsOneWidget);
    expect(f.app.oxygen.stopPending, isTrue);
    expect(find.byType(SnackBar), findsNothing);
    expect(await t.runAsync(() => LocalDb.getCursor(LocalDb.kOxygenShareDenied)), '1');
    await _render(t, 'oxygen-apple-stop-retry');
    final retryNode = t.getSemantics(find.descendant(
      of: find.widgetWithText(SetRow, 'Blood Oxygen'), matching: find.byType(Pressable),
    ).first);
    expect(retryNode.getSemanticsData().hasAction(ui.SemanticsAction.tap), isTrue);
    expect(retryNode.flagsCollection.isExpanded, ui.Tristate.none);
    SharedPreferencesStorePlatform.instance = original;
    retryNode.owner!.performAction(retryNode.id, ui.SemanticsAction.tap);
    await t.pump();
    await _waitForChoice(t, f);
    expect(retry, findsNothing);
    expect(find.byType(SnackBar), findsNothing);
    expect(find.text('Off · New nights only'), findsNothing);
    expect(find.text('Allow sharing'), findsNothing);
    expect(requests, [['oxygen_saturation']]);
    expect(f.app.oxygen.sharing, isFalse);
    expect(f.app.oxygen.stopPending, isFalse);
    expect(await t.runAsync(() => LocalDb.getCursor(LocalDb.kOxygenShareDenied)), isNull);
    expect((await Prefs.readStored())['health_oxygen_saturation_from_ms'], 0);
    expect(f.app.oxygen.value.enabled, isTrue);
    await _render(t, 'oxygen-apple-stop-complete');
    await t.pumpWidget(const SizedBox.shrink());
  });

  for (final german in [false, true]) {
    testWidgets('slow Blood Oxygen stop shows progress, never retry, German=$german', (t) async {
      const channel = MethodChannel('openstrap/health_auth');
      final calls = <String>[];
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return [{'type': 'oxygen_saturation', 'status': 'denied'}];
      });
      addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
      final f = (await t.runAsync(() async {
        SharedPreferences.setMockInitialValues({'health_sync': true, Prefs.appleCoreTypes: 'steps'});
        await Prefs.reload();
        final fixture = OxygenFixture(apple: true, date: prior);
        await fixture.open();
        fixture.app.healthSyncEnabled = true;
        await fixture.link.sync(fixture.rows);
        await fixture.saveNight();
        expect(await fixture.app.oxygen.setSharing(true), isTrue);
        await fixture.app.healthSyncNow();
        return fixture;
      }))!;
      await _home(t, _Repo(), application: f.app, large: german,
          brightness: german ? Brightness.light : Brightness.dark);
      t.view.physicalSize = const Size(320, 568);
      t.platformDispatcher.textScaleFactorTestValue = 2;
      await t.pumpAndSettle();
      final context = t.element(find.byType(RelayHome));
      final l = AppLocalizations.of(context)!;
      Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => const HealthStoreScreen()));
      await _wait(t);
      final original = SharedPreferencesStorePlatform.instance;
      final held = _HeldOxygenStop(original);
      SharedPreferencesStorePlatform.instance = held;
      addTearDown(() => SharedPreferencesStorePlatform.instance = original);
      final row = find.widgetWithText(SetRow, l.appleOxygenTitle);
      await t.scrollUntilVisible(row, 120, scrollable: find.byType(Scrollable).first);
      await t.pumpAndSettle();
      await t.tap(find.text(l.appleOxygenTitle));
      try {
        for (var i = 0; i < 300 && !held.started.isCompleted; i++) {
          await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
          await t.pump();
        }
        expect(held.started.isCompleted, isTrue);
        await t.pump(const Duration(seconds: 2));
        expect(f.app.oxygen.sharing, isFalse);
        expect(t.widget<SetRow>(row).onTap, isNull);
        expect(find.text(l.appleOxygenRetryStop), findsNothing);
        expect(find.text(l.logWorkoutSaving), findsOneWidget);
        await _render(t, 'oxygen-saving-${german ? "de" : "en"}');
        final saving = t.getSemantics(find.descendant(of: row, matching: find.byType(Pressable)).first);
        final label = '${l.appleOxygenTitle}. ${l.logWorkoutSaving}';
        final position = t.getRect(row);
        saving.owner!.performAction(saving.id, ui.SemanticsAction.tap);
        await t.pumpAndSettle();
        expect(find.text(l.profileSetupOptional), findsNothing);
        expect(t.getRect(row), position);
        expect(saving.label, label);
        expect(find.semantics.byLabel(label), findsOneWidget);
        expect(saving.flagsCollection.isLiveRegion, isTrue);
        expect(saving.flagsCollection.isExpanded, ui.Tristate.none);
        for (final action in [ui.SemanticsAction.tap, ui.SemanticsAction.expand, ui.SemanticsAction.collapse]) {
          expect(saving.getSemanticsData().hasAction(action), isFalse);
        }
        final measurements = find.widgetWithText(SetRow, l.relayHealthTypes);
        await t.ensureVisible(measurements);
        await t.pumpAndSettle();
        final picker = t.getSemantics(find.descendant(of: measurements, matching: find.byType(Pressable)).first);
        expect(picker.id, isNot(saving.id));
        expect(picker.flagsCollection.isExpanded, ui.Tristate.isFalse);
        expect(picker.getSemanticsData().hasAction(ui.SemanticsAction.tap), isTrue);
        picker.owner!.performAction(picker.id, ui.SemanticsAction.tap);
        await t.pumpAndSettle();
        expect(find.text(l.profileSetupOptional), findsOneWidget);
      } finally {
        held.release.complete();
        await _waitForChoice(t, f);
      }
      expect(find.text(l.appleOxygenRetryStop), findsNothing);
      expect(find.text(l.logWorkoutSaving), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      expect(f.app.oxygen.stopPending, isFalse);
      expect(f.app.oxygen.sharing, isFalse);
      expect(f.app.oxygen.value.nights[prior]?.value, 94.5);
      expect(f.app.healthCore, {HealthPermType.steps});
      expect((await Prefs.readStored())['health_sync'], isTrue);
      expect((await Prefs.readStored())['health_oxygen_saturation_from_ms'], 0);
      expect(calls, everyElement('writeStatus'));
      await t.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('mixed Blood Oxygen denial only counts reviewable measurements', (t) async {
    final f = (await t.runAsync(() async {
      SharedPreferences.setMockInitialValues({
        'health_sync': true, Prefs.appleCoreTypes: 'sleep,steps',
      });
      await Prefs.reload();
      final fixture = OxygenFixture(apple: true);
      await fixture.open();
      fixture.app.healthSyncEnabled = true;
      expect(await fixture.app.oxygen.setSharing(true), isTrue);
      return fixture;
    }))!;
    const channel = MethodChannel('openstrap/health_auth');
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'writeStatus');
      final types = (call.arguments as Map)['types'] as List;
      return [for (final type in types) {'type': type, 'status': type == 'steps' ? 'authorized' : 'denied'}];
    });
    addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    await _home(t, _Repo(), application: f.app);
    Navigator.of(t.element(find.byType(RelayHome))).push<void>(
      MaterialPageRoute(builder: (_) => const HealthStoreScreen()),
    );
    await _wait(t);
    expect(find.text('Apple Health: Denied'), findsOneWidget);
    final review = find.textContaining('1 of 2 permissions denied');
    expect(review, findsOneWidget);
    await _render(t, 'oxygen-apple-mixed');
    await _tap(t, review);
    final picker = find.byType(AppleSharingPicker);
    expect(find.descendant(of: picker, matching: find.text('Denied')), findsOneWidget);
    expect(find.descendant(of: picker, matching: find.text('Allowed')), findsOneWidget);
    expect(find.descendant(of: picker, matching: find.text('Blood Oxygen')), findsNothing);
    await _render(t, 'oxygen-apple-mixed-review');
    await _tap(t, find.text('Measurements'));
    expect(find.text('Apple Health: Denied'), findsOneWidget);
    expect(review, findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });

  for (final refuseMaster in [false, true]) {
    testWidgets('master off with pending oxygen retry refusedMaster=$refuseMaster', (t) async {
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      const channel = MethodChannel('openstrap/health_auth');
      final calls = <String>[];
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        expect(call.method, 'writeStatus');
        return [{'type': 'oxygen_saturation', 'status': 'denied'}];
      });
      addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
      final f = (await t.runAsync(() async {
        SharedPreferences.setMockInitialValues({'health_sync': true, Prefs.appleCoreTypes: ''});
        await Prefs.reload();
        final fixture = OxygenFixture(apple: true, date: prior);
        await fixture.open(identity: Gen5HistoryLink.helloBody()..setAll(91, [50, 43, 2]));
        fixture.app.healthSyncEnabled = true;
        await fixture.link.sync(fixture.rows);
        await fixture.saveNight();
        expect(await fixture.app.oxygen.setSharing(true), isTrue);
        await fixture.app.healthSyncNow();
        return fixture;
      }))!;
      await _home(t, _Repo(), application: f.app);
      Navigator.of(t.element(find.byType(RelayHome))).push<void>(
        MaterialPageRoute(builder: (_) => const HealthStoreScreen()),
      );
      await _wait(t);
      final master = find.byType(SwitchListTile);
      final retry = find.text('Sharing blocked. Tap to retry turning it off.');
      expect(t.widget<SwitchListTile>(master).value, isTrue);
      expect(f.app.oxygen.value.nights[prior]?.value, 94.5);
      final original = SharedPreferencesStorePlatform.instance;
      refuseOxygenStop(refuseMaster: refuseMaster);
      await _tap(t, master);
      await _waitForChoice(t, f);
      expect(t.widget<SwitchListTile>(master).value, refuseMaster);
      expect((await Prefs.readStored())['health_sync'], refuseMaster);
      expect(retry, findsOneWidget);
      expect(f.app.oxygen.sharing, isFalse);
      expect(find.byType(SnackBar), refuseMaster ? findsOneWidget : findsNothing);
      await _render(t, refuseMaster ? 'master-save-refused' : 'master-off-oxygen-pending');
      if (!refuseMaster) {
        SharedPreferencesStorePlatform.instance = original;
        await _tap(t, retry);
        await _waitForChoice(t, f);
        expect(t.widget<SwitchListTile>(master).value, isFalse);
        expect((await Prefs.readStored())['health_sync'], isFalse);
        expect((await Prefs.readStored())['health_oxygen_saturation_from_ms'], 0);
        expect(f.app.oxygen.stopPending, isFalse);
        expect(retry, findsNothing);
        expect(find.byType(SnackBar), findsNothing);
        await _render(t, 'master-off-oxygen-complete');
      }
      expect(f.app.oxygen.value.nights[prior]?.value, 94.5);
      expect(f.app.oxygen.sharing, isFalse);
      expect(calls, everyElement('writeStatus'));
      await t.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final revision in [1, 3]) {
    testWidgets('paired Gen5 connected off wrist hello=$revision', (t) async {
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final f = (await t.runAsync(() async {
        SharedPreferences.setMockInitialValues({'health_sync': true, Prefs.appleCoreTypes: ''});
        await Prefs.reload();
        final fixture = OxygenFixture(apple: true);
        await fixture.open(identity: Gen5HistoryLink.helloBody()..[0] = revision);
        fixture.app.healthSyncEnabled = true;
        fixture.app.device.wristOn = false;
        return fixture;
      }))!;
      await _home(t, _Repo(), application: f.app);
      expect(f.app.isConnected, isTrue);
      expect(find.text('Connected'), findsOneWidget);
      Navigator.of(t.element(find.byType(RelayHome))).push<void>(
        MaterialPageRoute(builder: (_) => const HealthStoreScreen()),
      );
      await _wait(t);
      await _tap(t, find.textContaining('Blood Oxygen'));
      await _waitForChoice(t, f);
      final reconnect = find.text('Connect your paired WHOOP 5.0 to enable estimates.');
      expect(reconnect, findsNothing);
      expect(find.text('Allow local estimates'), findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
    });
  }
  testWidgets('unpaired SpO₂ history explains how to start without asking for consent', (t) async {
    await _home(t, _Repo());
    await _tap(t, find.byKey(const ValueKey(BevelMetric.experimentalOxygen)));
    expect(find.text('Pair a WHOOP 5.0 to enable estimates.'), findsOneWidget);
    expect(find.text('Allow local estimates'), findsNothing);
    expect(find.textContaining('Check your paired'), findsNothing);
    await _render(t, 'unpaired-history');
    await t.pumpWidget(const SizedBox.shrink());
  });


  for (final layout in ['current', 'original', 'shifted', 'offline', 'unrelated link']) {
  testWidgets('Blood Oxygen row to scheduled single burst, $layout', (t) async {
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final consent = DateTime.fromMillisecondsSinceEpoch(localDayStartSec(prior)! * 1000 - 60000);
    var now = consent;
    final f = (await t.runAsync(() async {
      SharedPreferences.setMockInitialValues({'health_sync': true, Prefs.appleCoreTypes: ''});
      await Prefs.reload();
      final fixture = OxygenFixture(apple: true, date: prior, consentClock: Clock(() => now));
      if (layout == 'shifted') {
        await fixture.open(
          identity: Gen5HistoryLink.shiftedHello(),
          serial: null,
          pairedId: OxygenFixture.remote.toLowerCase(),
        );
        expect(fixture.app.paired!.serial, isNull);
        fixture.app.device.wristOn = false;
      } else {
        await fixture.open(identity: layout == 'original' ? (Gen5HistoryLink.helloBody()..setAll(91, [50, 43, 2])) : null);
        if (layout == 'offline') {
          await fixture.link.engine.debugDropLink();
          fixture.app.device.connection = 'disconnected';
        } else if (layout == 'unrelated link') {
          await fixture.link.engine.debugDropLink();
          await fixture.link.connect(id: 'AA:BB:CC:DD:EE:02', hello: false);
          fixture.app.device.connection = 'connected';
        }
      }
      fixture.app.healthSyncEnabled = true;
      return fixture;
    }))!;
    const channel = MethodChannel('openstrap/health_auth');
    final requests = <Object?>[];
    final writes = <Map>[];
    final calls = <String>[];
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      final args = call.arguments as Map;
      if (call.method == 'saveOxygenSaturation') {
        writes.add(args);
        return 'written';
      }
      final types = args['types'] as List;
      if (call.method == 'requestWrite') {
        requests.add(types);
        return true;
      }
      expect(call.method, 'writeStatus');
      return [for (final type in types) {'type': type, 'status': 'authorized'}];
    });
    addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    await _home(t, _Repo(), application: f.app);
    expect(find.text('Connected'), layout == 'offline' ? findsNothing : findsOneWidget);
    if (layout == 'shifted') await _render(t, 'paired-home');
    if (layout == 'offline') await _render(t, 'offline-home');
    Navigator.of(t.element(find.byType(RelayHome))).push<void>(
      MaterialPageRoute(builder: (_) => const HealthStoreScreen()),
    );
    await _wait(t);
    final row = find.textContaining('Blood Oxygen');
    if (layout == 'unrelated link') {
      await _tap(t, find.text('Measurements'));
      await _tap(t, find.byKey(const ValueKey(HealthPermType.steps)));
      await _tap(t, find.text('Request permissions'));
      await _waitForChoice(t, f);
      expect(f.app.healthCore, {HealthPermType.steps});
      expect(requests, [['steps']]);
      await _tap(t, find.text('Measurements'));
      await _render(t, 'unrelated-steps-saved');
      requests.clear();
    }
    await _tap(t, row);
    await _waitForChoice(t, f);
    expect(requests, isEmpty);
    expect(f.app.oxygen.sharing, isTrue);
    expect(find.byType(AlertDialog), findsNothing);
    now = DateTime.now();
    Future<void> syncAndWait() async {
      var settled = false;
      unawaited(f.app.healthSyncNow().then((_) => settled = true));
      for (var i = 0; i < 300 && !settled; i++) {
        await _wait(t);
      }
      expect(settled, isTrue);
    }
    // Drain the permission-triggered sync before the next night's transfer.
    await syncAndWait();
    expect(writes, isEmpty);
    if (layout == 'unrelated link') await _render(t, 'unrelated-saved');
    await t.pumpWidget(const SizedBox.shrink());
    await t.runAsync(() async {
      expect((await Prefs.readStored())['health_oxygen_saturation_from_ms'], consent.millisecondsSinceEpoch);
      if (layout == 'offline') {
        await f.restartApple();
        expect(f.app.oxygen.sharing, isTrue);
        await f.link.connect(identity: Gen5HistoryLink.shiftedHello());
      } else if (layout == 'unrelated link') {
        expect(f.app.oxygen.sharing, isTrue);
        expect((await PairedDevice.load())!.remoteId, OxygenFixture.remote);
        await f.link.sync(f.rows);
        await f.saveNight();
        expect(f.link.acknowledgements.single.$2, f.link.commits.single);
        expect(f.app.oxygen.value.nights, isEmpty);
        expect(writes, isEmpty);
        await f.link.engine.debugDropLink();
        await f.link.connect();
      }
      await f.link.sync([
        for (final (record, i) in [1, 2, 3, 4, 6, 7, 8, 59].indexed)
          f.frame(i, {1: 94, 2: 95, 3: 0, 4: 255, 6: 96, 7: 97, 8: 100}[i] ?? 0, record: record),
      ]);
      await f.saveNight();
      expect(f.link.acknowledgements, hasLength(layout == 'unrelated link' ? 2 : 1));
      expect(f.app.oxygen.value.failed, isFalse);
      expect(f.app.oxygen.value.nights[prior]?.value, 96);
      expect(f.app.oxygen.reading(prior)?.percent, 96);
    });
    for (var i = 0; i < 300 && writes.isEmpty; i++) {
      await _wait(t);
    }
    expect(writes, hasLength(1));
    expect(writes.single['day'], prior);
    expect(writes.single['value'], 96);
    expect(writes.single['consentFrom'], consent.millisecondsSinceEpoch);
    await t.runAsync(f.app.healthSyncNow);
    expect(writes, hasLength(1));
    expect(calls, everyElement(isIn(['writeStatus', 'requestWrite', 'saveOxygenSaturation'])));
  });
  }

  for (final german in [false, true]) {
    testWidgets('compact oxygen history and Apple Health row at 200%, German=$german', (t) async {
      final f = (await t.runAsync(() async {
        SharedPreferences.setMockInitialValues({'health_sync': true, Prefs.appleCoreTypes: ''});
        await Prefs.reload();
        final fixture = OxygenFixture(apple: true, date: prior);
        await fixture.open();
        fixture.app.healthSyncEnabled = true;
        await fixture.link.sync(fixture.rows);
        await fixture.saveNight();
        return fixture;
      }))!;
      await _home(t, _Repo(), application: f.app, large: german);
      t.view.physicalSize = const Size(320, 568);
      t.platformDispatcher.textScaleFactorTestValue = 2;
      await _wait(t);
      final context = t.element(find.byType(RelayHome));
      final l = AppLocalizations.of(context)!;
      final navigator = Navigator.of(context);
      navigator.push<void>(MaterialPageRoute(builder: (_) =>
          RelayOxygen(controller: f.app.oxygen, today: prior)));
      await _wait(t);
      expect(find.byType(BevelTrend), findsOneWidget);
      final reading = find.text(BevelMetric.formatOxygen(l, 94.5)!);
      await t.scrollUntilVisible(reading, 100, scrollable: find.byType(Scrollable).first);
      await _wait(t);
      expect(reading.hitTestable(), findsOneWidget);
      expect(find.byType(BigButton), findsNothing);
      expect(find.byType(TextButton), findsNothing);
      expect(t.takeException(), isNull);
      navigator.push<void>(MaterialPageRoute(builder: (_) => const HealthStoreScreen()));
      await _wait(t);
      final row = find.text(l.appleOxygenTitle);
      await t.scrollUntilVisible(row, 100, scrollable: find.byType(Scrollable).first);
      await _wait(t);
      expect(row.hitTestable(), findsOneWidget);
      expect(find.text(l.healthApplePastNights), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('oxygen history is available immediately after pairing', (t) async {
    final f = (await t.runAsync(() async {
      final fixture = OxygenFixture();
      await fixture.open();
      return fixture;
    }))!;
    await _home(t, _Repo(), application: f.app);
    await _tap(t, find.bySemanticsLabel('History'));
    await select(t, BevelMetric.experimentalOxygen);
    expect(f.app.oxygen.value.enabled, isTrue);
    expect(find.text('Allow local estimates'), findsNothing);
    expect(find.text('Stop and clear estimates'), findsNothing);
    expect(find.byType(BevelTrend), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });

  for (final zoom in [false, true]) {
  testWidgets('oxygen from primary frames to one dated row without local controls zoom=$zoom', (t) async {
    final suffix = zoom ? '-large' : '';
    final f = (await t.runAsync(() async {
      final fixture = OxygenFixture(date: prior, seconds: 7 * 3600);
      await fixture.open().timeout(const Duration(seconds: 12));
      final rows = fixture.rows;
      fixture.link.engine.debugClaimHistoryTask();
      for (var i = 0; i < rows.length; i += 900) {
        fixture.link.burst(rows.sublist(i, i + 900));
        await fixture.link.settle();
      }
      await fixture.link.complete();
      await fixture.saveNight().timeout(const Duration(seconds: 20));
      return fixture;
    }))!;
    final repo = _Repo()..snapshot = {
      'status': {'today_day': prior, 'overnight_day': prior, 'overnight_state': 'ready'},
      'sleep': {'duration_min': 420},
      'sleep_window': {
        'onset_ms': f.start * 1000, 'offset_ms': (f.start + f.seconds - 1) * 1000,
      },
      'spo2_percent': 97,
    };
    await _home(t, repo, application: f.app, now: () => DateTime.parse(prior).copyWith(hour: 12));
    final tile = find.byKey(const ValueKey(BevelMetric.experimentalOxygen));
    // Home reads sleep details from SQLite after the first frame.
    for (var i = 0; i < 300 && find.text('94.5%').evaluate().isEmpty; i++) {
      await _wait(t);
    }
    expect(find.text('SpO₂'), findsOneWidget);
    expect(f.link.acknowledgements, hasLength(28));
    if (!zoom) {
      await _tap(t, find.bySemanticsLabel('History'));
      await select(t, BevelMetric.experimentalOxygen);
      await t.tap(find.bySemanticsLabel('Previous day'));
      await _wait(t);
      expect(t.getSemantics(find.byType(Scrubber)).value, contains('94.5%'));
      final oxygenLine = t.widget<CustomPaint>(find.byWidgetPredicate(
          (w) => w is CustomPaint && w.painter is LineChart)).painter! as LineChart;
      expect(oxygenLine.axis!.max, lessThanOrEqualTo(100));
      expect(find.textContaining('97.0'), findsNothing);
      await _render(t, 'history-oxygen');
      expect(f.app.oxygen.value.enabled, isTrue);
      await t.binding.handlePopRoute();
      await _wait(t);
    }
    expect(find.text('94.5%'), findsOneWidget);
    expect(find.textContaining('97.0'), findsNothing);
    expect(t.getSemantics(tile).label, contains('SpO₂'));
    expect(t.getSemantics(tile).label, contains('94.5%'));
    expect(t.getSemantics(tile).label, isNot(matches(RegExp('Unverified|experimental'))));
    if (zoom) {
      t.view.physicalSize = const Size(320, 568);
      t.platformDispatcher.textScaleFactorTestValue = 2;
      await t.pumpAndSettle();
      await t.ensureVisible(tile);
      await t.pumpAndSettle();
    }
    await _render(t, 'oxygen-populated-home$suffix');
    await _tap(t, tile);
    expect(find.text('RelaySync uses data from your WHOOP 5.0 while you sleep. '
        'Incomplete nights may have no reading.'), findsOneWidget);
    await t.scrollUntilVisible(find.text('94.5%'), 120, scrollable: find.byType(Scrollable).first);
    await t.pumpAndSettle();
    expect(find.text('94.5%').hitTestable(), findsOneWidget);
    expect(t.getSemantics(find.text('94.5%')).label, contains('94.5%'));
    await _render(t, 'oxygen-populated-detail$suffix');
    expect(find.text('Stop and clear estimates'), findsNothing);
    expect(find.text('Allow local estimates'), findsNothing);
    expect(f.app.oxygen.value.nights[prior]?.value, 94.5);
    await t.pumpWidget(const SizedBox.shrink());
  }, timeout: const Timeout(Duration(minutes: 2)));
  }

  testWidgets('cold non-HRV histories never scan overnight beat pages', (t) async {
    await _home(t, _Repo());
    final home = find.byType(BevelDashboard);
    final app = t.element(home).read<AppState>();
    final dashboard = t.widget<BevelDashboard>(home);
    final noon = DateTime.parse(today).copyWith(hour: 12);
    await t.runAsync(() => withClock(Clock.fixed(noon), () async {
      for (final day in [today, prior, older]) {
        final start = localDayStartSec(day)! - 3600;
        final end = start + 8 * 3600;
        await recordHrvBlock((start + 300) * 1000, spread: 20);
        await recordHrvBlock((end - 600) * 1000, spread: 50);
        await (await LocalDb.instance).update('decoded_onehz', {'skin_temp_c': 33.4},
            where: 'rec_ts >= ? AND rec_ts < ?', whereArgs: [start, end]);
        final bounds = {'onset_ms': start * 1000, 'offset_ms': end * 1000};
        await LocalDb.putDayResult(
          dayId: day, algoVersion: kAlgoVersion, source: 'band',
          deviceFamily: 'gen5', coverageDevices: '', seriesMethod: seriesMethodFor('gen5'),
          series: const {'skin_temp_adc': 3340},
          windowJson: jsonEncode(bounds),
          payloadJson: jsonEncode({
            'date': day, 'device_family': 'gen5', 'sleep_source': 'auto', 'data_edge_sec': end + 7200,
            'sleep': {
              'window': {'value': bounds},
              'accounting': {'value': {'tst_sec': end - start}},
            },
            'scalars': {'rhr': 52, 'resp_rate': 14.3, 'rmssd': 97, 'skin_temp_adc': 3340},
          }),
        );
      }
      await LocalDb.refreshComputeFreshness();
      final reads = <String, int>{};
      for (final metric in [BevelMetric.restingBpm, BevelMetric.skinTempC,
          BevelMetric.breathsPerMinute, BevelMetric.hrvMs]) {
        app.repo = LocalRepositoryImpl(getProfileMap: () => null);
        final before = EntireSleepRmssd.pageReads;
        final points = await dashboard.loadHistory(metric);
        reads[metric.name] = EntireSleepRmssd.pageReads - before;
        expect(points, hasLength(3));
        expect(points.map((p) => p.value), everyElement(switch (metric) {
          BevelMetric.restingBpm => equals(52),
          BevelMetric.skinTempC => equals(33.4),
          BevelMetric.breathsPerMinute => equals(14.3),
          _ => inInclusiveRange(28, 30),
        }));
      }
      expect(reads.remove('hrvMs'), greaterThan(0));
      expect(reads, {'restingBpm': 0, 'skinTempC': 0, 'breathsPerMinute': 0});
    }));
    await t.pumpWidget(const SizedBox.shrink());
  });

  for (final large in [false, true]) {
    void expectEntireSleepInterval() {
      expect(find.textContaining(large ? 'Fünf-Minuten-Messungen' : 'five-minute readings'), findsOneWidget);
      expect(find.textContaining(large ? 'Ein-Minuten' : 'one-minute'), findsNothing);
    }

    testWidgets('Entire Sleep explains the interval with empty history, large: $large', (t) async {
      await _home(t, _Repo(), large: large, paired: true);
      await _tap(t, find.byKey(const ValueKey(BevelMetric.hrvMs)));
      final l = AppLocalizations.of(t.element(find.byType(BevelHistory)))!;
      expect(find.text(l.metricDetailNoHistoryYet(l.healthRowHrv)), findsOneWidget);
      expectEntireSleepInterval();
      await t.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('Entire Sleep from stored samples to Home and detail, large: $large', (t) async {
      final repo = _Repo();
      final midnight = localDayStartSec(today)!;
      final noon = DateTime.parse(today).copyWith(hour: 12);
      await t.runAsync(() => withClock(Clock.fixed(noon), () async {
        await recordHrvBlock((midnight - 900) * 1000, spread: 20);
        await recordHrvBlock((midnight + 5 * 3600) * 1000, spread: 50);
        await edRows(midnight + 9 * 3600, midnight + 9 * 3600 + 1, family: 'gen5');
        await _night(today, partial: false);
        await LocalDb.refreshComputeFreshness();
        repo.snapshot = await LocalRepositoryImpl(getProfileMap: () => null).getToday();
      }));
      await _home(t, repo, now: () => noon, large: large, paired: true);
      final dashboard = find.byType(BevelDashboard);
      // Home awaits the database-backed stage read after loading the snapshot.
      for (var i = 0; i < 300 && t.widget<BevelDashboard>(dashboard).wakeDay == null; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await t.pump();
      }
      final l = AppLocalizations.of(t.element(dashboard))!;
      final ms = t.widget<BevelDashboard>(dashboard).readings[BevelMetric.hrvMs];
      expect(ms, closeTo(math.sqrt(198 / 298) * 35, 1e-9));
      final label = '${ms!.round()} ${l.wearableUnitMs}';
      expect(find.text(label), findsOneWidget);
      expect(find.text(l.bandFirmwareUnavailable), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('Oxygen signal|Nightly comparison|Manual SpO')), findsNothing);
      final size = large ? 'large' : 'phone';
      if (large) {
        await t.ensureVisible(find.byKey(const ValueKey(BevelMetric.hrvMs)));
        await t.pumpAndSettle();
      }
      await _render(t, 'entire-$size');
      await _tap(t, find.byKey(const ValueKey(BevelMetric.hrvMs)));
      expect(find.text(l.relayEntireSleepHrv), findsOneWidget);
      expectEntireSleepInterval();
      if (large) {
        await t.scrollUntilVisible(find.text(label), 140, scrollable: find.byType(Scrollable).first);
        await t.pumpAndSettle();
      }
      expect(find.text(label), findsOneWidget);
      await _render(t, 'rmssd-$size');
      await t.binding.handlePopRoute();
      await _wait(t);
      await _tap(t, find.byKey(const ValueKey(BevelMetric.experimentalOxygen)));
      expect(find.text(l.relayStrapOxygenMissing), findsOneWidget);
      expect(find.textContaining('signal'), findsNothing);
      await _render(t, 'oxygen-$size');
      await t.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('midnight clears Home on the first frame even with two outstanding reads', (t) async {
    var now = DateTime.parse('${today}T23:59:59');
    final repo = _MidnightRepo()..updating = true;
    final before = _early(await repo.getToday());
    repo.snapshot = before;
    await _home(t, repo, now: () => now);
    BevelDashboard home() => t.widget(find.byType(BevelDashboard));
    expect(home().readings[BevelMetric.sleepMinutes], 326);
    expect(home().sleepWindow!.end.hour, 6);
    expect(home().readings[BevelMetric.skinTempC], 32.4);
    final app = t.element(find.byType(BevelDashboard)).read<AppState>();
    final late = Completer<Map<String, dynamic>>();
    repo.held = late;
    app.insightsRevision.value++;
    await t.pump();
    final next = Completer<Map<String, dynamic>>();
    repo.held = next;
    now = now.add(const Duration(seconds: 1));
    await t.pump(const Duration(seconds: 1));
    expect(home().readings[BevelMetric.sleepMinutes], isNull);
    expect(home().sleepWindow, isNull);
    expect(home().readings[BevelMetric.skinTempC], isNull);
    expect(find.text('5h 26m'), findsNothing);
    late.complete(before);
    await t.pump();
    expect(home().readings[BevelMetric.sleepMinutes], isNull);
    expect(home().sleepWindow, isNull);
    expect(home().readings[BevelMetric.skinTempC], isNull);
    next.complete({
      'status': {
        'today_day': dayLabelOf(now),
        'overnight_day': today,
        'overnight_state': 'building',
        'showing_prior_overnight': true,
        'recovery_state': 'night_in_progress',
      },
      'sleep': {'duration_min': 326},
      'daily': {'resting_hr_provisional': 51},
    });
    await t.pumpAndSettle();
    expect(home().wakeDay, dayLabelOf(now));
    expect(home().readings[BevelMetric.sleepMinutes], isNull);
    expect(home().readings[BevelMetric.restingBpm], 51);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('sleep detail follows withdrawal and confirmation without reopening', (t) async {
    final repo = _Repo()..updating = true;
    repo.snapshot = {
      ..._early(await repo.getToday()),
      'daily': {'resting_hr_provisional': 52},
    };
    await t.runAsync(() => _night(prior, partial: false, rhr: 57));
    await _home(t, repo);
    final sleep = find.byKey(const ValueKey(BevelMetric.sleepMinutes));
    await t.ensureVisible(sleep);
    await t.pumpAndSettle();
    await _render(t, 'home-preliminary');
    await _tap(t, find.byKey(const ValueKey(BevelMetric.restingBpm)));
    expect(find.text('52 bpm'), findsOneWidget);
    await _render(t, 'resting-history');
    await t.binding.handlePopRoute();
    await _wait(t);
    await _tap(t, sleep);
    final tile = find.byKey(ValueKey('sleep-$today-main'));
    Finder tileTime(int hour) =>
        find.descendant(of: tile, matching: find.textContaining(formatClock(hour, 0)));
    expect(tileTime(6), findsOneWidget);
    final app = t.element(find.byType(RelaySleepHistory)).read<AppState>();
    repo.snapshot = _early(await repo.getToday(), hour: 7);
    app.insightsRevision.value++;
    await _wait(t);
    expect(tileTime(6), findsNothing);
    expect(tileTime(7), findsOneWidget);
    await _tap(t, tile);
    expect(find.text('5h 26m'), findsOneWidget);
    expect(find.text('Sleep · Preliminary'), findsOneWidget);
    expect(find.textContaining(formatClock(7, 0)), findsOneWidget);
    expect(find.text('Change the times'), findsNothing);
    await _render(t, 'sleep-preliminary');
    repo.snapshot = _early(await repo.getToday(), hour: 8);
    app.insightsRevision.value++;
    await _wait(t);
    expect(find.textContaining(formatClock(7, 0)), findsNothing);
    expect(find.textContaining(formatClock(8, 0)), findsOneWidget);
    repo.snapshot = null;
    repo.provisionalMinutes = null;
    app.insightsRevision.value++;
    await _wait(t);
    expect(find.text('Sleep · Pending'), findsOneWidget);
    expect(find.text('5h 26m'), findsNothing);
    expect(find.textContaining('End ·'), findsNothing);
    expect(find.textContaining('Start ·'), findsNothing);
    await _render(t, 'sleep-pending');
    repo.snapshot = {
      'status': {'today_day': today, 'overnight_day': today, 'overnight_state': 'ready'},
      'sleep': {'duration_min': 395},
    };
    app.insightsRevision.value++;
    await _wait(t);
    expect(find.text('6h 35m'), findsOneWidget);
    expect(find.textContaining('Pending'), findsNothing);
    expect(find.textContaining('Preliminary'), findsNothing);
    await t.pumpWidget(const SizedBox.shrink());
  });

  test('exact date never borrows yesterday, even with a provisional headline', () async {
    final repo = _Repo()..updating = true;
    await _night(prior, partial: false);
    expect(await repo.getSleepHistoryNight(today), isEmpty);
    final rows = (await RelaySleepSession.load(repo, 30)).rows;
    expect(rows.map((r) => r.minutes), [326, 420]);
    expect(rows.first.night, isEmpty);
    expect(rows.first.to, isNull);
    expect(rows.last.night['deep_min'], 60);
    repo.provisionalMinutes = null;
    final pending = (await RelaySleepSession.load(repo, 30)).rows;
    expect(pending.first.day, today);
    expect(pending.first.updating, isTrue);
    expect(pending.first.minutes, isNull);
    expect(pending.last.minutes, 420);
    repo.snapshot = _early(await repo.getToday());
    final windowOnly = (await RelaySleepSession.load(repo, 30)).rows.first;
    expect(windowOnly.displayWindow!.end.hour, 6);
    expect(windowOnly.minutes, isNull);
    expect(windowOnly.from, isNull);
    expect(windowOnly.to, isNull);
    expect(await RelaySleepSession.readDay(repo, today), isEmpty);
    repo.snapshot = null;
    await _night(today, partial: true);
    expect((await RelaySleepSession.load(repo, 30)).rows.first.minutes, isNull);
    repo.provisionalMinutes = 350;
    final revised = (await RelaySleepSession.load(repo, 30)).rows.first;
    expect(revised.minutes, 350);
    expect(revised.night, isEmpty);
    repo.provisionalMinutes = 326;
    repo.snapshot = _early(await repo.getToday());
    final moved = (await RelaySleepSession.load(repo, 30)).rows.first;
    expect(moved.displayWindow!.end.hour, 6);
    expect(moved.minutes, 326);
    expect(moved.night, isEmpty);
    expect(moved.start, localDayStartSec(today)! - 3600);
  });

  test('shifted automatic night reserves time but cannot supply stages to another date', () async {
    final repo = _Repo();
    await _night(prior, partial: false, shiftHours: -8);
    final shifted = (await RelaySleepSession.readDay(repo, prior)).single;
    expect(shifted.to, isNull);
    expect(shifted.night, isEmpty);
    expect(shifted.minutes, isNull);
    expect((await RelaySleepSession.load(repo, 30)).rows.single.day, prior);
    repo.updating = true;
    expect((await RelaySleepSession.load(repo, 30)).rows.map((r) => r.day), [today, prior]);
    final start = DateTime.parse(prior).subtract(const Duration(hours: 7));
    expect(
      await checkSleepEntry(repo, start, start.add(const Duration(hours: 1)), nap: false),
      SleepEntryError.conflict,
    );
  });

  for (final manual in [false, true]) {
    testWidgets('shifted ${manual ? "manual" : "automatic"} night explains the reserved time', (t) async {
      final midnight = localDayStartSec(prior)!;
      await t.runAsync(() async {
        if (manual) {
          await LocalDb.putSleepOverride(
            dayId: prior,
            onsetTs: midnight - 9 * 3600,
            offsetTs: midnight - 2 * 3600,
            source: 'manual',
          );
        } else {
          await _night(prior, partial: false, shiftHours: -8);
        }
      });
      await _open(t, _Repo());
      final localDate = DateFormat.yMMMd('en').format(DateTime.parse(dayLabelBefore(prior, 1)!));
      final explanation = find.textContaining('In this time zone, you woke up on $localDate');
      expect(explanation, findsOneWidget);
      expect(find.text('No history for Sleep yet'), findsNothing);
      if (!manual) await _render(t, 'shifted-history');
      await _tap(t, find.byKey(ValueKey('sleep-$prior-main')));
      expect(explanation, findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('still prevents overlaps')), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('Deep|Hypnogram|7h 0m')), findsNothing);
      expect(find.textContaining('End ·'), findsNothing);
      expect(find.textContaining('No stages recorded'), findsNothing);
      await _render(t, manual ? 'shifted-manual' : 'shifted-auto');
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('a saved night cannot be added again under a new local wake date', (t) async {
    final midnight = DateTime.parse(prior);
    final start = midnight.subtract(const Duration(hours: 9));
    final end = midnight.subtract(const Duration(hours: 2));
    await t.runAsync(
      () => LocalDb.putSleepOverride(
        dayId: prior,
        onsetTs: start.millisecondsSinceEpoch ~/ 1000,
        offsetTs: end.millisecondsSinceEpoch ~/ 1000,
        source: 'manual',
      ),
    );
    final repo = _Repo();
    await _open(t, repo);
    await _tap(t, find.text('Add sleep or nap'));
    await _pick(t, 'start', start);
    await _pick(t, 'end', end);
    await _tap(t, find.text('Save'));
    expect(find.textContaining('Check the latest sleep and nap entries'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
    await t.runAsync(() async {
      await LocalDb.close();
      expect(await LocalDb.sleepOverrideDays(), {prior});
      expect(
        await checkSleepEntry(
          repo,
          end.subtract(const Duration(minutes: 1)),
          end.add(const Duration(minutes: 15)),
          nap: true,
        ),
        SleepEntryError.conflict,
      );
      expect(
        await checkSleepEntry(repo, end, end.add(const Duration(minutes: 15)), nap: true),
        isNull,
      );
    });
  });

  testWidgets('a partial stage trace keeps both blank edges of the selected night', (t) async {
    final midnight = localDayStartSec(prior)!;
    final repo = _Repo();
    await t.runAsync(() async {
      await _night(prior, partial: false);
      final record = await LocalDb.dayResult(prior);
      final payload = jsonDecode(record!['payload_json'] as String) as Map;
      payload['sleep']['accounting']['value'] = {'tst_sec': 7200, 'rem_sec': 7200};
      payload['series']['hypnogram'] = [
        {'start': midnight + 3600, 'end': midnight + 10800, 'stage': 'rem'},
      ];
      await LocalDb.rewriteDayPayload(prior, kAlgoVersion, jsonEncode(payload));
      final night = await repo.getSleepHistoryNight(prior);
      expect(SleepData.stageAt(night, midnight + 3599), (true, null));
      expect(SleepData.stageAt(night, midnight + 3600), (true, SleepStage.rem));
      expect(SleepData.stageAt(night, midnight + 10800), (true, null));
    });
    await _open(t, repo);
    await _tap(t, find.byKey(ValueKey('sleep-$prior-main')));
    final plot = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is Hypnogram);
    final lane = find.ancestor(of: plot, matching: find.byType(Row)).first;
    expect(t.getSize(plot).width / t.getSize(lane).width, closeTo(120 / 430, 1 / 240));
    await _render(t, 'partial-stage');
    await t.pumpWidget(const SizedBox());
  });

  for (final undo in [false, true]) {
    testWidgets('a newer wake survives stale ${undo ? "undo" : "save"} and reopen', (t) async {
      final repo = _Repo();
      final midnight = localDayStartSec(older)!;
      Future<void> write(int hours) => LocalDb.putSleepOverride(
        dayId: older,
        onsetTs: midnight - 3600,
        offsetTs: midnight + hours * 3600,
        source: 'manual',
      );
      await t.runAsync(() => write(6));
      await _open(t, repo);
      await _tap(t, find.byKey(ValueKey('sleep-$older-main')));
      if (undo) {
        await _tap(t, find.text('Back to automatic'));
      } else {
        await _tap(t, find.text('Change the times'));
        await _pick(t, 'end', DateTime.parse(older).add(const Duration(hours: 6, minutes: 15)));
      }
      repo.afterNightRead = () => write(7);
      await _tap(t, find.text(undo ? 'Back to automatic' : 'Save').last);
      expect(find.textContaining('The record changed. Nothing was applied.'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
      await t.runAsync(LocalDb.close);
      final persisted = await t.runAsync(() => LocalDb.getSleepOverride(older));
      expect(persisted?['offset_ts'], midnight + 7 * 3600);
    });
  }

  Future<void> checkRefreshRetry(WidgetTester t, {required bool done}) async {
    final wake = DateTime.parse(older).add(const Duration(hours: 6));
    await _tap(t, find.text('Add sleep or nap'));
    await _pick(t, 'start', wake.subtract(const Duration(hours: 7)));
    await _pick(t, 'end', wake);
    await t.runAsync(() async {
      final db = await LocalDb.instance;
      await db.execute('''
        CREATE TEMP TRIGGER fail_refresh BEFORE INSERT ON compute_freshness
        WHEN NEW.key = 'today' AND EXISTS (SELECT 1 FROM sleep_override)
        BEGIN SELECT RAISE(ABORT, 'synthetic refresh failure'); END
      ''');
    });
    await _tap(t, find.text('Save'));
    expect(find.textContaining('Your change is saved'), findsOneWidget);
    expect(find.text('Cancel'), findsNothing);
    expect(find.text('Save'), findsNothing);
    await _render(t, 'saved-pending');
    final stored = await t.runAsync(() => LocalDb.getSleepOverride(older));
    expect(stored?['offset_ts'], wake.millisecondsSinceEpoch ~/ 1000);
    await t.runAsync(() async {
      final db = await LocalDb.instance;
      await db.execute('''
        CREATE TEMP TRIGGER refuse_resave BEFORE INSERT ON sleep_override
        BEGIN SELECT RAISE(ABORT, 'should only refresh'); END
      ''');
    });
    const failure = 'Your change is still saved. History couldn’t refresh. Try again or tap Done.';
    for (var attempt = 0; attempt < 2; attempt++) {
      await _tap(t, find.text('Try again'));
      expect(find.text(failure), findsOneWidget);
      expect(t.takeAnnouncements().where((a) => a.message == failure), hasLength(1));
      expect(await t.runAsync(() => LocalDb.getSleepOverride(older)), stored);
    }
    if (done) {
      t.view.physicalSize = const Size(320, 568);
      t.platformDispatcher.textScaleFactorTestValue = 2;
      await t.pumpAndSettle();
      expect(find.text(failure), findsOneWidget);
      await _render(t, 'refresh-failed-large');
      await t.scrollUntilVisible(find.text('Done'), 160);
      await _tap(t, find.text('Done'));
    } else {
      await _render(t, 'refresh-failed');
      await t.runAsync(() async => (await LocalDb.instance).execute('DROP TRIGGER fail_refresh'));
      await _tap(t, find.text('Try again'));
    }
    expect(find.byKey(ValueKey('sleep-$older-main')), findsOneWidget);
    await t.pumpWidget(const SizedBox());
    await t.runAsync(LocalDb.close);
    expect(await t.runAsync(() => LocalDb.getSleepOverride(older)), stored);
    await _open(t, _Repo());
    await _tap(t, find.byKey(ValueKey('sleep-$older-main')));
    await _tap(t, find.text('Back to automatic'));
    await _tap(t, find.text('Back to automatic').last);
    expect(await t.runAsync(LocalDb.sleepOverrideDays), isEmpty);
  }

  test('cross-midnight pending edits, adjacent naps, invalid and future windows', () async {
    final repo = _Repo();
    final base = DateTime.parse(older);
    DateTime at(int m) => DateTime(base.year, base.month, base.day, 0, m);
    Future<SleepEntryError?> check(int a, int b, {bool nap = true}) =>
        checkSleepEntry(repo, at(a), at(b), nap: nap);
    expect(await check(0, 4), SleepEntryError.invalid);
    expect(await check(0, 181), SleepEntryError.invalid);
    expect(await check(0, 0, nap: false), SleepEntryError.invalid);
    expect(await check(9, 0), SleepEntryError.invalid);
    expect(await check(0, 961, nap: false), SleepEntryError.invalid);
    expect(await check(0, 5), isNull);
    expect(await check(0, 180), isNull);
    expect(await check(6000, 6030), SleepEntryError.future);
    await LocalDb.putNapEdit(
      dayId: dayLabelOf(at(-5)),
      startTs: at(-5).millisecondsSinceEpoch ~/ 1000,
      endTs: at(25).millisecondsSinceEpoch ~/ 1000,
      source: 'manual',
    );
    expect(await check(10, 30), SleepEntryError.conflict);
    expect(await check(10, 300, nap: false), SleepEntryError.conflict);
    expect(await check(25, 40), isNull);
    await LocalDb.putSleepOverride(
      dayId: older,
      onsetTs: at(30).millisecondsSinceEpoch ~/ 1000,
      offsetTs: at(380).millisecondsSinceEpoch ~/ 1000,
      source: 'manual',
    );
    expect(await check(29, 40), SleepEntryError.conflict);
    expect(await check(400, 450, nap: false), SleepEntryError.conflict);
  });

  test('pending correction cannot borrow old stages or replace another wake date', () async {
    final repo = _Repo();
    await _night(prior, partial: false);
    final original = (await RelaySleepSession.readDay(repo, prior)).single;
    final newEnd = original.to!.subtract(const Duration(minutes: 20));
    expect(
      await checkSleepEntry(repo, original.from!, newEnd, nap: false, replacing: original),
      isNull,
    );
    expect(
      await checkSleepEntry(
        repo,
        original.from!,
        original.from!.add(const Duration(minutes: 35)),
        nap: false,
        replacing: original,
      ),
      SleepEntryError.conflict,
    );
    await LocalDb.putSleepOverride(
      dayId: prior,
      onsetTs: original.start!,
      offsetTs: newEnd.millisecondsSinceEpoch ~/ 1000,
      source: 'manual',
    );
    final pending = (await RelaySleepSession.readDay(repo, prior)).single;
    expect(pending.manual, isTrue);
    expect(pending.minutes, isNull);
    expect(pending.night, isEmpty);
    expect(
      await checkSleepEntry(repo, original.from!, newEnd, nap: false, replacing: original),
      SleepEntryError.conflict,
    );
  });

  Future<void> checkPrunedNight(WidgetTester t) async {
    final midnight = localDayStartSec(prior)!;
    final repo = _Repo();
    await t.runAsync(() async {
      await _night(prior, partial: false, rhr: 52);
      await edRows(midnight + 43200, midnight + 43201);
    });
    final original = await t.runAsync(() => repo.getSleepHistoryNight(prior));
    expect(original!['duration_min'], 420);
    await _open(t, repo);
    final tile = find.byKey(ValueKey('sleep-$prior-main'));
    await _tap(t, tile);
    await _tap(t, find.text('Not sleep'));
    expect(find.textContaining('Removal is permanent'), findsOneWidget);
    await _tap(t, find.text('Cancel'));
    expect(await t.runAsync(() => repo.getSleepHistoryNight(prior)), original);
    await _tap(t, find.text('Not sleep'));
    // A pruning pass while the dialog is up invalidates the original consent.
    await t.runAsync(() => LocalDb.setCursor(LocalDb.kDecodedPrunedBeforeCursor, '$midnight'));
    await _tap(t, find.text('Not sleep').last);
    expect(await t.runAsync(() => LocalDb.getSleepOverride(prior)), isNull);
    final stale = find.textContaining('The record changed. Nothing was applied.');
    expect(t.getSemantics(stale).flagsCollection.isLiveRegion, isTrue);
    await _render(t, 'stale-confirmation');
    expect(find.text('Not sleep'), findsNothing);
    expect(find.text('Change the times'), findsNothing);
    expect(await t.runAsync(() => repo.getSleepHistoryNight(prior)), original);
    await t.pumpWidget(const SizedBox());
    await t.runAsync(LocalDb.close);
    await _open(t, _Repo());
    await _tap(t, tile);
    expect(find.textContaining('Automatic sleep can’t be restored'), findsOneWidget);
    expect(find.textContaining('can’t edit this night’s times in History'), findsOneWidget);
    expect(find.text('Not sleep'), findsNothing);
    await _render(t, 'pruned-protected');
    // A rejection from an older app cannot become reversible just because
    // its re-analysis dropped all readiness fields.
    await t.runAsync(() async {
      final app = AppState.forTesting()..repo = repo;
      try {
        await expectLater(app.rejectSleep(prior), throwsA(isA<SleepCorrectionUnavailable>()));
        expect(await LocalDb.getSleepOverride(prior), isNull);
        await LocalDb.putSleepOverride(
          dayId: prior,
          onsetTs: original['onset_ts'] as int,
          offsetTs: original['wake_ts'] as int,
          source: 'rejected',
        );
        await LocalDb.putDayResult(
          dayId: prior,
          algoVersion: kAlgoVersion,
          windowJson: '{}',
          payloadJson: jsonEncode({'date': prior, 'sleep_source': 'rejected'}),
        );
        expect(await app.sleepCorrectable(prior), isFalse);
        await expectLater(
          app.clearSleepOverride(prior),
          throwsA(isA<SleepCorrectionUnavailable>()),
        );
        expect((await LocalDb.getSleepOverride(prior))!['source'], 'rejected');
      } finally {
        app.dispose();
      }
    });
    await t.pumpWidget(const SizedBox());
    await t.runAsync(LocalDb.close);
    await _open(t, _Repo());
    await _tap(t, tile);
    expect(find.textContaining('Undo'), findsNothing);
    expect(find.textContaining('This can’t be undone'), findsOneWidget);
    await _render(t, 'pruned-removed');
    await t.pumpWidget(const SizedBox());
  }

  testWidgets('Home opens exact updating and prior stages, gaps and unstaged nap', (t) async {
    final repo = _Repo()..updating = true;
    final nap = localDayStartSec(prior)! + 14 * 3600;
    await t.runAsync(() async {
      await _night(today, partial: true);
      await _night(prior, partial: false);
      await LocalDb.putNapEdit(dayId: prior, startTs: nap, endTs: nap + 1800, source: 'manual');
      await LocalDb.putNapEdit(
        dayId: prior,
        startTs: nap + 7200,
        endTs: nap + 9000,
        source: 'manual',
      );
    });
    await _open(t, repo);
    expect(find.bySemanticsLabel(RegExp('Oxygen signal|Nightly comparison|Manual SpO')), findsNothing);
    await _render(t, 'history');
    final date = find.byKey(ValueKey('history-day-$prior'));
    await _tap(t, date);
    expect(find.text('Deep'), findsOneWidget);
    await t.binding.handlePopRoute();
    await _wait(t);
    expect(find.text('Sleep · Preliminary'), findsOneWidget);
    expect(find.text('Readings may change as we confirm your sleep.'), findsOneWidget);
    final plots = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is Hypnogram);
    await _tap(t, find.byKey(ValueKey('sleep-$today-main')));
    expect(find.text('Sleep · Preliminary'), findsOneWidget);
    expect(plots, findsNWidgets(2));
    expect(find.textContaining('End ·'), findsNothing);
    expect(find.text('Deep'), findsNothing);
    expect(find.text('Awake'), findsNothing);
    expect(find.text('REM'), findsOneWidget);
    expect(find.textContaining('Gaps in stage data'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('Hypnogram.*Gaps in stage data')), findsOneWidget);
    await _render(t, 'updating');
    await t.binding.handlePopRoute();
    await _wait(t);
    await _tap(t, find.byKey(ValueKey('sleep-$prior-main')));
    expect(find.text('Deep'), findsOneWidget);
    expect(find.text('Awake'), findsOneWidget);
    expect(find.textContaining('Gaps in stage data'), findsNothing);
    expect(find.text('0h 10m'), findsOneWidget);
    expect(find.textContaining('End ·'), findsOneWidget);
    await _render(t, 'prior');
    await t.binding.handlePopRoute();
    await _wait(t);
    await _tap(t, find.byKey(ValueKey('sleep-$prior-$nap')));
    expect(plots, findsNothing);
    expect(find.text('No stages recorded for this session.'), findsOneWidget);
    await _render(t, 'nap');
    await _tap(t, find.text('Delete'));
    final dialog = find.byType(AlertDialog);
    for (final minute in [0, 30]) {
      expect(
        find.descendant(of: dialog, matching: find.textContaining(formatClock(14, minute))),
        findsOneWidget,
      );
    }
    await _render(t, 'nap-delete');
    await _tap(t, find.text('Cancel'));
    expect(await t.runAsync(() => LocalDb.napEdits(prior)), hasLength(2));
    await t.pumpWidget(const SizedBox());
  });

  Future<void> checkNapRefreshRetry(WidgetTester t, {required bool automatic}) async {
    final start = DateTime.parse('${older}T${automatic ? 14 : 13}:00');
    final id = start.millisecondsSinceEpoch ~/ 1000;
    final neighbor = DateTime.parse('${older}T17:00').millisecondsSinceEpoch ~/ 1000;
    if (!automatic) {
      await t.runAsync(() => LocalDb.putNapEdit(
        dayId: older, startTs: neighbor, endTs: neighbor + 900, source: 'manual',
      ));
    }
    await _tap(t, find.text('Add sleep or nap'));
    await _tap(t, find.text('Nap'));
    await _pick(t, 'start', start);
    await _pick(t, 'end', start.add(const Duration(minutes: 30)));
    await t.runAsync(() async {
      final db = await LocalDb.instance;
      await db.execute('''
        CREATE TEMP TRIGGER fail_refresh BEFORE INSERT ON day_result
        WHEN NEW.day_id = '$older'
        BEGIN SELECT RAISE(ABORT, 'synthetic nap refresh failure'); END
      ''');
    });
    await _tap(t, find.text('Save'));
    expect(find.textContaining('Your change is saved'), findsOneWidget);
    expect(find.text('Save'), findsNothing);
    expect(find.text('Cancel'), findsNothing);
    final saved = await t.runAsync(() => LocalDb.napEdits(older));
    expect(saved?.map((row) => row['start_ts']), unorderedEquals([
      if (automatic) id - 3600, id, neighbor,
    ]));
    await t.runAsync(() async {
      final db = await LocalDb.instance;
      for (final op in ['INSERT', 'UPDATE', 'DELETE']) {
        await db.execute('''
          CREATE TEMP TRIGGER refuse_$op BEFORE $op ON sleep_nap
          BEGIN SELECT RAISE(ABORT, 'retry must not write naps'); END
        ''');
      }
    });
    final failure = AppLocalizations.of(t.element(find.text('Done')))!.relaySleepRefreshFailed;
    for (var attempt = 0; attempt < 2; attempt++) {
      await _tap(t, find.text('Try again'));
      expect(find.text(failure), findsOneWidget);
      expect(t.takeAnnouncements().where((a) => a.message == failure), hasLength(1));
      expect(await t.runAsync(() => LocalDb.activityReviewPending(older)), isTrue);
    }
    await t.runAsync(() async => (await LocalDb.instance).execute('DROP TRIGGER fail_refresh'));
    if (automatic) {
      final done = await t.startGesture(t.getCenter(find.text('Done')));
      final refreshed = find.textContaining('Sleep history has refreshed for this day');
      for (var i = 0; i < 400 && refreshed.evaluate().isEmpty; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await t.pump(const Duration(milliseconds: 50));
      }
      expect(t.getSemantics(refreshed).flagsCollection.isLiveRegion, isTrue);
      expect(find.text('Try again'), findsNothing);
      await _render(t, 'nap-refreshed');
      await done.up();
      await _wait(t);
    } else {
      await _tap(t, find.text('Try again'));
    }
    expect(find.byKey(ValueKey('sleep-$older-$id')), findsOneWidget);
    expect(find.byKey(ValueKey('sleep-$older-$neighbor')), findsOneWidget);
    await t.pumpWidget(const SizedBox());
    await t.runAsync(LocalDb.close);
    expect(await t.runAsync(() => LocalDb.napEdits(older)), saved);
    expect(await t.runAsync(() => LocalDb.activityReviewPending(older)), isFalse);
    final refreshed = await t.runAsync(() => _Repo().getDayNaps(older));
    expect(refreshed?['nap_min'], automatic ? 75 : 45);
  }

  for (final brightness in Brightness.values) {
    for (final scale in [1.0, 2.0]) {
      testWidgets('iOS sleep editor ${brightness.name} ${scale}x: inline wheels and validation', (t) async {
        t.platformDispatcher.alwaysUse24HourFormatTestValue = brightness == Brightness.light;
        addTearDown(t.platformDispatcher.clearAlwaysUse24HourTestValue);
        await _home(t, _Repo(), brightness: brightness);
        await _tap(t, find.byKey(const ValueKey(BevelMetric.sleepMinutes)));
        await _tap(t, find.text('Add sleep or nap'));
        t.view.physicalSize = Size(scale == 2 ? 375 : 390, 812);
        t.platformDispatcher.textScaleFactorTestValue = scale;
        await t.pumpAndSettle();
        expect(find.text('Cancel'), findsOneWidget);
        expect(find.text('Add sleep'), findsOneWidget);
        expect(_canSave(t), isTrue);
        expect(t.widget<ios.CupertinoSlidingSegmentedControl<bool>>(_segments).groupValue, isFalse);
        for (final control in ['Cancel', 'Save']) {
          final button = find.widgetWithText(ios.CupertinoButton, control);
          expect(t.getSize(button).shortestSide, greaterThanOrEqualTo(S.tap));
        }
        final name = 'editor-${brightness.name}-$scale';
        await _render(t, '$name-sleep');
        final sleep = await _expand(t, 'start');
        expect(sleep.minimumDate, DateTime(1970));
        expect(sleep.use24hFormat, brightness == Brightness.light);
        expect(sleep.maximumDate!.isAfter(DateTime.now()), isFalse);
        await _tap(t, find.text('Nap'));
        expect(find.text('30m'), findsOneWidget);
        final start = t.widget<ios.CupertinoDatePicker>(_picker).initialDateTime;
        expect(start, isNot(sleep.initialDateTime));
        await _render(t, '$name-nap');
        final end = await _expand(t, 'end');
        expect(end.initialDateTime.difference(start), const Duration(minutes: 30));
        expect(end.initialDateTime.isAfter(DateTime.now()), isFalse);
        expect(t.getBottomRight(_picker).dy, lessThanOrEqualTo(812));
        await _render(t, '$name-end');
        await _expand(t, 'start');
        await t.drag(_column(60), Offset(0, start.minute < 5 ? -55 : 55));
        await t.pumpAndSettle();
        expect(find.text('30m'), findsNothing);
        final changed = t.widget<ios.CupertinoDatePicker>(_picker).initialDateTime;
        final endWheel = await _expand(t, 'end');
        endWheel.onDateTimeChanged(changed);
        await t.pumpAndSettle();
        expect(_canSave(t), isFalse);
        expect(find.textContaining('A nap is between'), findsOneWidget);
        endWheel.onDateTimeChanged(DateTime.now().add(const Duration(minutes: 5)));
        await t.pumpAndSettle();
        expect(_canSave(t), isFalse);
        expect(find.textContaining("That nap hasn't finished"), findsOneWidget);
        await _tap(t, find.text('Sleep'));
        expect(_canSave(t), isFalse);
        expect(find.textContaining('Enter sleep that has already ended'), findsOneWidget);
        expect(t.takeException(), isNull);
        await _tap(t, find.text('Cancel'));
        expect(await t.runAsync(LocalDb.napEditDays), isEmpty);
        await t.pumpWidget(const SizedBox());
      });
    }
  }

  testWidgets('iOS sleep editor rejects skipped hours only on a local spring-forward', (t) async {
    final spring = DateTime(2025, 3, 9, 1, 30);
    final gap = DateTime(2025, 3, 9, 2, 30).hour != 2;
    await _open(t, _Repo());
    await _tap(t, find.text('Add sleep or nap'));
    await _pick(t, 'start', spring);
    await _pick(t, 'end', DateTime(2025, 3, 9, 4, 30));
    expect(find.text(gap ? '2h 0m' : '3h 0m'), findsOneWidget);
    await _expand(t, 'start');
    final hour = t.widget<ios.CupertinoPicker>(_column(24)).scrollController!;
    hour.jumpToItem(2);
    await t.pumpAndSettle();
    expect(_canSave(t), !gap);
    hour.jumpToItem(3);
    await t.pumpAndSettle();
    expect(_canSave(t), isTrue);
    expect(find.text('1h 0m'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('iOS sleep editor keeps the wheel reachable and reveals conflicts at 200% German', (t) async {
    await t.runAsync(() => _night(prior, partial: false));
    await _open(t, _Repo(), large: true);
    await _tap(t, find.text('Schlaf oder Nickerchen hinzufügen'));
    await _tap(t, find.text('Nickerchen'));
    await _pick(t, 'start', DateTime.parse('${prior}T14:10'));
    await _pick(t, 'end', DateTime.parse('${prior}T14:15'));
    await _expand(t, 'end');
    final save = find.widgetWithText(ios.CupertinoButton, 'Speichern');
    final minute = _column(60);
    final center = t.getCenter(minute);
    final viewport = t.getRect(find.ancestor(of: _picker, matching: find.byType(SingleChildScrollView)));
    await t.drag(minute, const Offset(0, 55));
    await t.pumpAndSettle();
    expect(t.widget<ios.CupertinoButton>(save).onPressed, isNull);
    expect(t.getCenter(minute).dy, closeTo(center.dy, 1));
    expect(minute.hitTestable(), findsOneWidget);
    final rule = t.getRect(find.textContaining('5 Min. – 3 Std.'));
    expect(viewport.intersect(rule), rule);
    await _render(t, 'editor-invalid-de');
    await t.drag(minute, const Offset(0, -55));
    await t.pumpAndSettle();
    expect(t.widget<ios.CupertinoButton>(save).onPressed, isNotNull);
    await _render(t, 'editor-corrected-de');

    await _pick(t, 'start', DateTime.parse('${prior}T02:00'));
    await _pick(t, 'end', DateTime.parse('${prior}T02:30'));
    await _expand(t, 'end');
    await t.tap(save);
    await _wait(t);
    final conflict = find.textContaining('Ein Nickerchen dauert zwischen');
    expect(t.getTopLeft(conflict).dy, inInclusiveRange(viewport.top, viewport.bottom - S.tap));
    expect(await t.runAsync(LocalDb.napEditDays), isEmpty);
    await _render(t, 'editor-conflict-de');
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('empty History, manual edits, saved refresh retry and pruned night rejection', (
    t,
  ) async {
    final repo = _Repo();
    await _open(t, repo);
    final add = find.text('Add sleep or nap');
    await _render(t, 'empty');
    await _tap(t, add);
    await _tap(t, find.text('Cancel'));
    expect(await t.runAsync(LocalDb.sleepOverrideDays), isEmpty);
    await _tap(t, add);
    final wake = DateTime.parse(older).add(const Duration(hours: 7));
    await _pick(t, 'start', wake.subtract(const Duration(hours: 8)));
    await _pick(t, 'end', wake);
    await _render(t, 'entry');
    await t.tap(find.text('Save'));
    await t.tap(find.text('Save'));
    await _wait(t);
    expect(await t.runAsync(LocalDb.sleepOverrideDays), {older});
    await t.binding.handlePopRoute();
    await _wait(t);
    await _tap(t, find.byKey(const ValueKey(BevelMetric.sleepMinutes)));
    await _tap(t, find.byKey(ValueKey('sleep-$older-main')));
    expect(find.text('No stages recorded for this session.'), findsOneWidget);
    await _tap(t, find.text('Change the times'));
    expect(_segments, findsNothing);
    expect((await _expand(t, 'start')).initialDateTime, wake.subtract(const Duration(hours: 8)));
    expect((await _expand(t, 'end')).initialDateTime, wake);
    t.widget<ios.CupertinoPicker>(_column(60)).scrollController!.jumpToItem(12);
    await t.pumpAndSettle();
    expect(find.text('8h 12m'), findsOneWidget);
    await _render(t, 'editor-change-times');
    await _tap(t, find.text('Save'));
    final edited = await t.runAsync(() => LocalDb.getSleepOverride(older));
    expect(edited?['onset_ts'], wake.subtract(const Duration(hours: 8)).millisecondsSinceEpoch ~/ 1000);
    expect(edited?['offset_ts'], wake.add(const Duration(minutes: 12)).millisecondsSinceEpoch ~/ 1000);
    await _tap(t, find.text('Back to automatic'));
    await _tap(t, find.text('Back to automatic').last);
    expect(await t.runAsync(LocalDb.sleepOverrideDays), isEmpty);

    // Exercise both writers on the same AppState and freshness queue.
    await _tap(t, find.text('Add sleep or nap'));
    void checkChoice(String label, bool selected) {
      final node = t.getSemantics(find.bySemanticsLabel(label));
      expect(node.label, label);
      expect(node.flagsCollection.isButton, isTrue);
      expect(node.flagsCollection.isSelected, selected ? ui.Tristate.isTrue : ui.Tristate.isFalse);
      expect(node.getSemanticsData().hasAction(ui.SemanticsAction.tap), isTrue);
    }

    checkChoice('Sleep', true);
    checkChoice('Nap', false);
    await _tap(t, find.text('Nap'));
    checkChoice('Sleep', false);
    checkChoice('Nap', true);
    final start = DateTime.parse(older).add(const Duration(hours: 23, minutes: 55));
    await _pick(t, 'start', start);
    await _pick(t, 'end', start);
    expect(_canSave(t), isFalse);
    expect(find.textContaining('A nap is between'), findsOneWidget);
    expect(await t.runAsync(LocalDb.napEditDays), isEmpty);
    await _pick(t, 'end', start.add(const Duration(minutes: 30)));
    await _expand(t, 'end');
    final minutes = t.widget<ios.CupertinoPicker>(_column(60)).scrollController!;
    minutes.jumpToItem(minutes.selectedItem - 5);
    await t.pumpAndSettle();
    expect(find.text('25m'), findsOneWidget);
    await _tap(t, find.text('Save'));
    expect(await t.runAsync(LocalDb.napEditDays), {older});
    final nap = await t.runAsync(() => LocalDb.napEdits(older));
    expect(nap!.single['end_ts'], start.add(const Duration(minutes: 25)).millisecondsSinceEpoch ~/ 1000);
    await _tap(t, add);
    await _tap(t, find.text('Nap'));
    await _pick(t, 'start', start);
    await _pick(t, 'end', start.add(const Duration(minutes: 25)));
    await _tap(t, find.text('Save'));
    expect(find.textContaining("can't overlap another nap"), findsOneWidget);
    expect(await t.runAsync(() => LocalDb.napEdits(older)), hasLength(1));
    await _tap(t, find.text('Cancel'));
    await t.binding.handlePopRoute();
    await _wait(t);
    await _tap(t, find.byKey(const ValueKey(BevelMetric.sleepMinutes)));
    final id = start.millisecondsSinceEpoch ~/ 1000;
    await _tap(t, find.byKey(ValueKey('sleep-$older-$id')));
    await _tap(t, find.text('Delete'));
    await _tap(t, find.text('Delete').last);
    expect(await t.runAsync(LocalDb.napEditDays), isEmpty);
    // Keep the static freshness queue in one widget test's fake clock.
    await checkRefreshRetry(t, done: false);
    await checkRefreshRetry(t, done: true);
    await checkNapRefreshRetry(t, automatic: false);
    await _open(t, _Repo());
    await checkNapRefreshRetry(t, automatic: true);
    await checkPrunedNight(t);
  });

  testWidgets('German removal warning fits before scrolling at 320x568 and 200%', (t) async {
    final repo = _Repo();
    final midnight = localDayStartSec(prior)!;
    await t.runAsync(() async {
      await _night(prior, partial: false, rhr: 52);
      await edRows(midnight + 43200, midnight + 43201);
    });
    final original = await t.runAsync(() => repo.getSleepHistoryNight(prior));
    await _open(t, repo, large: true);
    final tile = find.byKey(ValueKey('sleep-$prior-main'));
    await _tap(t, tile);
    await t.scrollUntilVisible(find.text('Kein Schlaf'), 220);
    await _tap(t, find.text('Kein Schlaf'));
    final dialog = find.byType(AlertDialog);
    Finder inside(Finder target) => find.descendant(of: dialog, matching: target);
    final warning = inside(find.textContaining('Löschung endgültig'));
    void checkWarning() {
      final viewport = t.getRect(inside(find.byType(SingleChildScrollView)));
      final bounds = t.getRect(warning);
      expect(viewport.intersect(bounds), bounds);
      expect(bounds.bottom, lessThan(t.getTopLeft(inside(find.textContaining('Beginn'))).dy));
      final spoken = t.semantics.simulatedAccessibilityTraversal().map((n) => n.label).join('\n');
      expect(
        spoken,
        matches(RegExp(r'Löschung endgültig.*Beginn.*Ende.*Abbrechen.*Kein Schlaf', dotAll: true)),
      );
    }
    checkWarning();
    t.view.physicalSize = const Size(390, 844);
    await t.pumpAndSettle();
    t.view.physicalSize = const Size(320, 568);
    await t.pumpAndSettle();
    checkWarning();
    expect(inside(find.textContaining(formatClock(23, 0))), findsOneWidget);
    expect(inside(find.textContaining(formatClock(6, 10))), findsOneWidget);
    final cancel = inside(find.text('Abbrechen')).hitTestable();
    final confirm = inside(find.widgetWithText(TextButton, 'Kein Schlaf')).hitTestable();
    expect(confirm, findsOneWidget);
    expect(t.getSemantics(cancel).getSemanticsData().hasAction(ui.SemanticsAction.tap), isTrue);
    await _render(t, 'warning-de');
    await t.tap(cancel);
    await _wait(t);
    expect(dialog, findsNothing);
    expect(await t.runAsync(() => repo.getSleepHistoryNight(prior)), original);
    expect(await t.runAsync(() => LocalDb.getSleepOverride(prior)), isNull);
    await t.scrollUntilVisible(find.text('Kein Schlaf'), 220);
    await _tap(t, find.text('Kein Schlaf'));
    await t.runAsync(() => LocalDb.setCursor(LocalDb.kDecodedPrunedBeforeCursor, '$midnight'));
    await t.tap(confirm);
    await _wait(t);
    expect(find.text('Kein Schlaf'), findsNothing);
    await t.pumpWidget(const SizedBox());
    await t.runAsync(LocalDb.close);
    await _open(t, _Repo(), large: true);
    await _tap(t, tile);
    await t.scrollUntilVisible(find.text('Schlaf oder Nickerchen hinzufügen'), 220);
    await t.pumpAndSettle();
    expect(find.textContaining('im Verlauf nicht ändern'), findsOneWidget);
    expect(find.text('Kein Schlaf'), findsNothing);
    await _render(t, 'protected-de');
    expect(await t.runAsync(() => repo.getSleepHistoryNight(prior)), original);
    expect(await t.runAsync(() => LocalDb.getSleepOverride(prior)), isNull);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('narrow German history and editor reflow at double text size', (t) async {
    await _open(t, _Repo(), large: true);
    await _tap(t, find.text('Schlaf oder Nickerchen hinzufügen'));
    await _render(t, 'large-de');
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });
}
