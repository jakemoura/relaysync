import 'dart:async';
import 'dart:io';
import 'dart:ui' show ImageByteFormat, SemanticsAction, Tristate;

import 'package:flutter/cupertino.dart' as ios;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph, RenderRepaintBoundary;
import 'package:flutter/services.dart' show FontLoader, rootBundle;
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/models/overnight_vitals.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/clock_format.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/units_controller.dart';
import 'package:openstrap_edge/sync/paired_device.dart';
import 'package:openstrap_edge/ui2/screens/bevel_dashboard.dart';
import 'package:openstrap_edge/ui2/screens/relay_home.dart';
import 'package:openstrap_edge/ui2/screens/signal.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/bundled_fonts.dart';

const _date = '2026-12-18';
final _window = {
  'onset_ms': DateTime(2026, 12, 17, 22, 45).millisecondsSinceEpoch,
  'offset_ms': DateTime(2026, 12, 18, 6, 15).millisecondsSinceEpoch,
};

class _Repo extends LocalRepository {
  String state = 'provisional';
  Map<String, int> window = _window;
  String proof = 'original';
  int reads = 0;
  Completer<void>? refreshing;

  @override
  Future<Map<String, dynamic>> getToday() async {
    reads++;
    await refreshing?.future;
    final ready = state == 'final';
    return {
      'status': {
        'today_day': _date,
        'overnight_day': ready ? _date : '2026-12-17',
        'overnight_state': ready ? 'ready' : 'building',
        if (state != 'pending') 'recovery_state': state,
      },
      if (ready) ...{
        'sleep': {'duration_min': 450},
        'sleep_window': _window,
      } else if (state != 'pending') ...{
        'sleep_provisional': {'provisional': true, 'duration_min': 450},
        if (state == 'provisional') 'sleep_window_provisional': window,
        if (state == 'night_in_progress' && window.isNotEmpty)
          'sleep_window_in_progress': window,
        'end_sleep_proof': proof,
        'sleep_rmssd_provisional': 46,
        'daily': {'resting_hr_provisional': 52},
      },
    };
  }

  @override
  Future<Map<String, dynamic>> getSleepHistoryNight(String date) async => {};

  @override
  Future<Map<String, dynamic>> getDaySteps(String date) async => {
    'day_total': 120,
    'day_source': 'strap_counter',
  };
}

class _App extends AppState {
  _App() : super.forTesting() {
    paired = PairedDevice('primary', 'Synthetic');
    repo = morning;
  }
  final morning = _Repo();
  final endRequests = <String>[];

  @override
  Future<bool> endPreliminarySleep(String date, {OvernightVitals? expected}) {
    endRequests.add(date);
    return super.endPreliminarySleep(date, expected: expected);
  }

  @override
  bool syncingNow = false;

  void sync(bool active) {
    syncingNow = active;
    notifyListeners();
  }
}

final _button = find.byType(ios.CupertinoButton);
final _sheet = find.byType(ios.CupertinoActionSheet);
final _confirm = find.byWidgetPredicate(
  (w) => w is ios.CupertinoActionSheetAction && w.isDefaultAction,
);

Future<_App> _mount(
  WidgetTester t,
  Future<bool> Function(String)? endSleep, {
  Brightness brightness = Brightness.dark,
  bool compact = false,
  String state = 'provisional',
  DateTime Function()? now,
}) async {
  await t.runAsync(() async {
    await loadFonts();
    // The host runner otherwise substitutes square glyphs in native sheets.
    for (final family in ['CupertinoSystemText', 'CupertinoSystemDisplay']) {
      final loader = FontLoader(family);
      for (final weight in [400, 600]) {
        loader.addFont(rootBundle.load('assets/fonts/Manrope/Manrope-$weight.ttf'));
      }
      await loader.load();
    }
  });
  SharedPreferences.setMockInitialValues({});
  await Prefs.reload();
  final app = _App()..morning.state = state;
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = compact ? const Size(320, 568) : const Size(393, 852);
  t.platformDispatcher.textScaleFactorTestValue = compact ? 2 : 1;
  addTearDown(t.view.reset);
  addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
  final clock = ClockFormatController.seed(compact ? ClockFormat.h24 : ClockFormat.h12);
  addTearDown(clock.dispose);
  await t.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<AppState>(create: (_) => app),
        ChangeNotifierProvider(create: (_) => UnitsController.seed(UnitSystem.metric)),
      ],
      child: RepaintBoundary(
        key: const Key('capture'),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: buildTheme(brightness),
          locale: Locale(compact ? 'de' : 'en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: RelayHome(now: now ?? () => DateTime(2026, 12, 18, 6, 40), endSleep: endSleep),
        ),
      ),
    ),
  );
  await t.pumpAndSettle();
  return app;
}

Future<void> _capture(WidgetTester t, String name) async {
  final dir = Platform.environment['END_SLEEP_CAPTURES'];
  if (dir == null) return;
  final boundary = t.renderObject<RenderRepaintBoundary>(find.byKey(const Key('capture')));
  await t.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 2);
    final bytes = await image.toByteData(format: ImageByteFormat.png);
    image.dispose();
    await File('$dir/$name.png').writeAsBytes(bytes!.buffer.asUint8List());
  });
}

void main() {
  final platform = TargetPlatformVariant.only(TargetPlatform.iOS);

  testWidgets('End Sleep appears at wake, not one second before', (t) async {
    var now = DateTime(2026, 12, 18, 6, 40);
    final app = await _mount(t, null, state: 'night_in_progress', now: () => now);
    final wake = now.add(const Duration(seconds: 1));
    app.morning.window = {..._window, 'offset_ms': wake.millisecondsSinceEpoch};
    app.insightsRevision.value++;
    await t.pumpAndSettle();
    expect(_button, findsNothing);
    now = wake;
    await t.pump(const Duration(seconds: 1));
    await t.pumpAndSettle();
    expect(_button.hitTestable(), findsOneWidget);
    expect(t.widget<BevelDashboard>(find.byType(BevelDashboard)).sleepWindow, isNull);
  }, variant: platform);

  testWidgets('End Sleep rechecks the clock before saving the sheet', (t) async {
    var now = DateTime.fromMillisecondsSinceEpoch(_window['offset_ms']!);
    final app = await _mount(t, null, state: 'night_in_progress', now: () => now);
    final l = AppLocalizations.of(t.element(_button))!;
    await t.tap(_button);
    await t.pumpAndSettle();
    now = now.subtract(const Duration(seconds: 1));
    await t.tap(_confirm);
    await t.pumpAndSettle();
    expect(app.endRequests, isEmpty);
    expect(_button, findsNothing);
    expect(find.text(l.relaySleepRecordChanged), findsOneWidget);
  }, variant: platform);

  testWidgets('default End Sleep forwards the in-progress wake day and respects a busy rejection', (t) async {
    final app = await _mount(t, null, state: 'night_in_progress');
    final l = AppLocalizations.of(t.element(_button))!;
    await t.tap(_button);
    await t.pumpAndSettle();
    app.busy = true;
    await t.tap(_confirm);
    await t.pumpAndSettle();
    expect(app.endRequests, [_date]);
    expect(find.text(l.relayEndSleepError), findsOneWidget);
    expect(_button.hitTestable(), findsOneWidget);
  }, variant: platform);

  testWidgets('in-progress sleep requires a detected window and explicit confirmation', (t) async {
    final calls = <String>[];
    late final _App app;
    app = await _mount(t, (date) async {
      calls.add(date);
      app.morning.state = 'final';
      return true;
    }, state: 'night_in_progress');
    final l = AppLocalizations.of(t.element(_button))!;
    app.morning.window = {};
    app.insightsRevision.value++;
    await t.pumpAndSettle();
    expect(find.textContaining(l.relayNightPreliminary), findsOneWidget);
    expect(_button, findsNothing);
    app.morning.window = _window;
    app.insightsRevision.value++;
    await t.pumpAndSettle();
    await t.tap(_button);
    await t.pumpAndSettle();
    await t.tap(find.text(l.actionCancel));
    await t.pumpAndSettle();
    expect(calls, isEmpty);
    await t.tap(_button);
    await t.pumpAndSettle();
    await t.tap(_confirm);
    await t.pumpAndSettle();
    expect(calls, [_date]);
    expect(_button, findsNothing);
    expect(find.textContaining(l.relayNightPreliminary), findsNothing);
  }, variant: platform);

  testWidgets('both preliminary states can end, never during sync', (t) async {
    final calls = <String>[];
    final app = await _mount(t, (date) async {
      calls.add(date);
      return true;
    });
    for (final state in ['pending', 'night_in_progress', 'final', 'provisional']) {
      app.morning.state = state;
      app.insightsRevision.value++;
      await t.pumpAndSettle();
      final preliminary = state == 'provisional' || state == 'night_in_progress';
      expect(find.text('End Sleep'), preliminary ? findsOneWidget : findsNothing);
      if (state == 'night_in_progress') {
        expect(t.widget<BevelDashboard>(find.byType(BevelDashboard)).sleepWindow, isNull);
        app.sync(true);
        await t.pumpAndSettle();
        expect(_button, findsNothing);
        app.sync(false);
        await t.pumpAndSettle();
        expect(_button.hitTestable(), findsOneWidget);
      }
    }
    await t.tap(_button);
    await t.pumpAndSettle();
    app.sync(true);
    await t.pumpAndSettle();
    await t.tap(_confirm);
    await t.pumpAndSettle();
    expect(calls, isEmpty);
    expect(find.text('End Sleep'), findsNothing);
    expect(find.byType(SnackBar), findsOneWidget);
    app.sync(false);
    await t.pumpAndSettle();
    expect(_button, findsOneWidget);
  }, variant: platform);

  testWidgets('prior readings cannot offer End Sleep even with a callback', (t) async {
    final units = UnitsController.seed(UnitSystem.metric);
    addTearDown(units.dispose);
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: BevelDashboard(
          units: units,
          connected: true,
          warnings: const [],
          readings: const {BevelMetric.sleepMinutes: 450},
          loadHistory: (_) async => [],
          onAlarm: () {},
          wakeDay: '2026-12-17',
          isPrior: true,
          onEndSleep: () => fail('prior night'),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('End Sleep'), findsNothing);
  }, variant: platform);

  for (final (state, delayed) in [
    ('provisional', false), ('provisional', true),
    ('night_in_progress', false), ('night_in_progress', true),
  ]) {
    testWidgets('End Sleep requires a fresh confirmation after revision ($state, delayed: $delayed)', (
      t,
    ) async {
      final calls = <String>[];
      final app = await _mount(t, (date) async {
        calls.add(date);
        return true;
      }, state: state);
      final l = AppLocalizations.of(t.element(_button))!;
      t.semantics.tap(find.semantics.byLabel(l.relayEndSleep));
      await t.pumpAndSettle();
      expect(find.text(l.relayEndSleepBody('10:45 PM – 6:15 AM')), findsOneWidget);
      app.morning.window = {
        ..._window,
        'offset_ms': DateTime(2026, 12, 18, 6, 25).millisecondsSinceEpoch,
      };
      final held = app.morning.refreshing = delayed ? Completer<void>() : null;
      app.insightsRevision.value++;
      await t.pumpAndSettle();
      expect(app.morning.reads, 2);
      await t.tap(_confirm);
      await t.pumpAndSettle();
      expect(calls, isEmpty);
      held?.complete();
      await t.pumpAndSettle();
      expect(calls, isEmpty);
      expect(find.text(l.relaySleepRecordChanged), findsOneWidget);
      await t.tap(_button);
      await t.pumpAndSettle();
      expect(find.text(l.relayEndSleepBody('10:45 PM – 6:25 AM')), findsOneWidget);
      expect(find.text(l.relaySleepRecordChanged), findsNothing);
      app.morning.state = 'final';
      app.insightsRevision.value++;
      await t.pumpAndSettle();
      await t.tap(_confirm);
      await t.pumpAndSettle();
      expect(calls, isEmpty);
      expect(find.byType(SnackBar), findsNothing);
      expect(_button, findsNothing);
    }, variant: platform);
  }

  testWidgets('replaced detection needs fresh consent even when times match', (t) async {
    final app = await _mount(t, null, state: 'night_in_progress');
    final l = AppLocalizations.of(t.element(_button))!;
    await t.tap(_button);
    await t.pumpAndSettle();
    app.morning.proof = 'corrected';
    app.insightsRevision.value++;
    await t.pumpAndSettle();
    await t.tap(_confirm);
    await t.pumpAndSettle();
    expect(app.endRequests, isEmpty);
    expect(find.text(l.relaySleepRecordChanged), findsOneWidget);
    expect(_button.hitTestable(), findsOneWidget);
  }, variant: platform);

  testWidgets('cancel does nothing; confirm once, disable while saving and reload', (t) async {
    final calls = <String>[];
    final saved = Completer<bool>();
    final app = await _mount(t, (date) {
      calls.add(date);
      return saved.future;
    });
    final reads = app.morning.reads;
    await t.tap(_button);
    await t.pumpAndSettle();
    expect(_sheet, findsOneWidget);
    expect(find.text('End sleep now?'), findsOneWidget);
    expect(find.textContaining('10:45 PM – 6:15 AM'), findsNWidgets(2));
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    expect(calls, isEmpty);
    expect(app.morning.reads, reads);
    await t.tap(_button);
    await t.pumpAndSettle();
    await t.tap(_confirm);
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(t.widget<ios.CupertinoButton>(_button).onPressed, isNull);
    expect(t.getSemantics(_button).flagsCollection.isEnabled, Tristate.isFalse);
    final saving = AppLocalizations.of(t.element(_button))!.activitySummarySaving;
    expect(t.getSemantics(_button).value, saving);
    expect(t.getSemantics(_button).flagsCollection.isLiveRegion, isTrue);
    expect(t.getSemantics(_button).getSemanticsData().hasAction(SemanticsAction.tap), isFalse);
    expect(find.byType(ios.CupertinoActivityIndicator), findsOneWidget);
    await t.tap(_button);
    expect(calls, [_date]);
    await _capture(t, 'saving-dark');
    app.morning.state = 'final';
    final refresh = app.morning.refreshing = Completer<void>();
    saved.complete(true);
    await t.pump();
    expect(t.widget<ios.CupertinoButton>(_button).onPressed, isNull);
    expect(t.getSemantics(_button).value, saving);
    refresh.complete();
    await t.pumpAndSettle();
    expect(app.morning.reads, greaterThan(reads));
    expect(find.text('End Sleep'), findsNothing);
    expect(find.textContaining('Preliminary'), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
  }, variant: platform);

  for (final (compact, throws) in [(false, false), (true, false), (false, true)]) {
    testWidgets('rejected confirmation recovers (compact: $compact, throws: $throws)', (t) async {
      var calls = 0;
      late final _App app;
      app = await _mount(t, (_) async {
        if (++calls == 1) {
          if (throws) throw StateError('synthetic failure');
          return false;
        }
        app.morning.state = 'final';
        return true;
      }, compact: compact);
      final l = AppLocalizations.of(t.element(_button))!;
      if (compact) {
        await Scrollable.ensureVisible(
          t.element(find.textContaining(l.relayNightPreliminary)),
          alignment: .08,
        );
        await t.pumpAndSettle();
      }
      await t.tap(_button);
      await t.pumpAndSettle();
      await t.tap(_confirm);
      await t.pumpAndSettle();
      final error = compact || throws ? l.sleepLiveEndFailed : l.relayEndSleepError;
      expect(find.text(error), findsOneWidget);
      expect(find.byType(ios.CupertinoActivityIndicator), findsNothing);
      expect(_button.hitTestable(), findsOneWidget);
      if (compact) expect(find.byType(SnackBar), findsNothing);
      if (!throws) await _capture(t, compact ? 'retry-de-320-200-dark' : 'retry-dark');
      await t.tap(_button);
      await t.pumpAndSettle();
      expect(_sheet, findsOneWidget);
      expect(find.text(error), findsNothing);
      await t.tap(_confirm);
      await t.pumpAndSettle();
      expect(calls, 2);
      expect(find.text(error), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      expect(_button, findsNothing);
      if (!throws) await _capture(t, compact ? 'settled-de-320-200-dark' : 'settled-dark');
    }, variant: platform);
  }

  testWidgets('compact refusal reveals the full notice above navigation and allows immediate retry', (t) async {
    var calls = 0;
    late final _App app;
    app = await _mount(t, (_) async {
      if (++calls == 1) return false;
      app.morning.state = 'final';
      return true;
    }, state: 'night_in_progress', compact: true, brightness: Brightness.light);
    final l = AppLocalizations.of(t.element(_button))!;
    await t.dragFrom(const Offset(140, 425), const Offset(0, -324));
    await t.pumpAndSettle();
    final barTop = t.getTopLeft(find.byType(SignalBar)).dy;
    expect(t.getBottomLeft(_button).dy, lessThanOrEqualTo(barTop));
    await t.tap(_button);
    await t.pumpAndSettle();
    await t.tap(_confirm);
    await t.pumpAndSettle();
    final error = find.text(l.sleepLiveEndFailed);
    final bounds = t.getRect(error);
    expect(bounds.bottom, lessThanOrEqualTo(barTop));
    expect(bounds.top, greaterThanOrEqualTo(t.getBottomLeft(_button).dy));
    expect(t.getTopLeft(_button).dy, greaterThanOrEqualTo(0));
    expect(_button.hitTestable(), findsOneWidget);
    await _capture(t, 'retry-in-progress-de-320-200-light');
    await t.tap(_button);
    await t.pumpAndSettle();
    expect(error, findsNothing);
    await t.tap(_confirm);
    await t.pumpAndSettle();
    expect(calls, 2);
    expect(_button, findsNothing);
  }, variant: platform);

  testWidgets('End Sleep retry preserves unrelated feedback already showing', (t) async {
    await _mount(t, (_) async => false);
    final messenger = ScaffoldMessenger.of(t.element(_button));
    final other = messenger.showSnackBar(
      const SnackBar(content: Text('Other action'), duration: Duration(minutes: 1)),
    );
    await t.pumpAndSettle();
    await t.tap(_button);
    await t.pumpAndSettle();
    await t.tap(_confirm);
    await t.pumpAndSettle();
    await t.tap(_button);
    await t.pumpAndSettle();
    expect(find.text('Other action'), findsOneWidget);
    other.close();
    await t.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);
  }, variant: platform);

  for (final brightness in Brightness.values) {
    for (final (compact, state) in [
      (false, 'provisional'), (true, 'provisional'),
      (brightness == Brightness.light, 'night_in_progress'),
    ]) {
      final prefix = state == 'night_in_progress' ? 'in-progress-' : '';
      final name = '$prefix${compact ? 'de-320-200' : 'en-393'}-${brightness.name}';
      testWidgets('accessible End Sleep header and sheet: $name', (t) async {
        await _mount(t, (_) async => true, brightness: brightness, compact: compact, state: state);
        final l = AppLocalizations.of(t.element(_button))!;
        final title = find.textContaining(l.relayNightPreliminary);
        final range = compact ? '22:45 – 06:15' : '10:45 PM – 6:15 AM';
        if (state == 'night_in_progress') {
          expect(find.textContaining(range), findsNothing);
          expect(t.widget<BevelDashboard>(find.byType(BevelDashboard)).sleepWindow, isNull);
        }
        if (compact) {
          await Scrollable.ensureVisible(t.element(title), alignment: .08);
          await t.pumpAndSettle();
          expect(t.getTopLeft(_button).dy, greaterThanOrEqualTo(t.getBottomLeft(title).dy));
        } else {
          expect(t.getCenter(_button).dy, closeTo(t.getCenter(title).dy, 1));
          expect(t.getTopRight(_button).dx, 393 - S.x5);
        }
        expect(_button.hitTestable(), findsOneWidget);
        expect(t.getSize(_button).shortestSide, greaterThanOrEqualTo(44));
        final node = t.getSemantics(_button);
        expect(node.label, l.relayEndSleep);
        expect(node.flagsCollection.isButton, isTrue);
        expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
        for (final text in [title, find.text(l.relayEndSleep)]) {
          final paragraph = t.renderObject<RenderParagraph>(text);
          expect(paragraph.didExceedMaxLines, isFalse);
          expect(t.getRect(text).right, lessThanOrEqualTo(t.view.physicalSize.width));
        }
        expect(t.takeException(), isNull);
        await _capture(t, 'today-$name');
        await t.tap(_button);
        await t.pumpAndSettle();
        expect(find.text(l.relayEndSleepBody(range)), findsOneWidget);
        expect(_confirm.hitTestable(), findsOneWidget);
        expect(find.text(l.actionCancel).hitTestable(), findsOneWidget);
        expect(t.takeException(), isNull);
        await _capture(t, 'sheet-$name');
      }, variant: platform);
    }
  }
}
