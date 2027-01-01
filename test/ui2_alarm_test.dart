// The band alarm screen's one piece of real logic left in the screen itself:
// the mapping that decides what it is allowed to claim about confirmation.
// (The single next-occurrence picker — and its `nextAt` arithmetic — is gone;
// the weekly schedule in state/alarm_schedule.dart is now the only thing that
// arms the band, and its occurrence math is tested there, with no widget tree
// needed.)
//
// The screen is otherwise a rendering of AppState, and its layout is covered
// by the profile goldens.

import 'dart:ui' show SemanticsAction;

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/alarm_schedule.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/clock_format.dart';
import 'package:openstrap_edge/theme/theme_controller.dart';
import 'package:openstrap_edge/ui2/profile/alarm.dart';
import 'package:openstrap_edge/ui2/ui2.dart' show F, Pressable, S;

import 'support/bundled_fonts.dart';

class _DashboardApp extends AppState {
  _DashboardApp() : super.forTesting();

  @override
  List<AlarmItem> alarms = const [];
  @override
  bool alarmConfirmed = false;
  @override
  bool alarmPending = false;

  final saves = <AlarmItem>[];

  @override
  Future<bool> saveAlarm(AlarmItem alarm) async {
    saves.add(alarm);
    return false; // The phone saved the change, but the band is offline.
  }

  void update(List<AlarmItem> saved, {DateTime? sent, bool confirmed = false,
      bool pending = false}) {
    alarms = saved;
    device.alarmEpoch = sent == null ? null : sent.millisecondsSinceEpoch ~/ 1000;
    alarmConfirmed = confirmed;
    alarmPending = pending;
    notifyListeners();
  }
}

void main() {
  group('RelayAlarmEntry', () {
    late _DashboardApp app;
    const wake = AlarmItem(
      id: 'wake',
      hour: 7,
      minute: 0,
      weekdaysMask: kAlarmEveryDayMask,
      smartWindowMinutes: 30,
    );
    setUp(() {
      ClockFormatController.seed(ClockFormat.h24);
      app = _DashboardApp();
    });
    tearDown(() {
      app.dispose();
      ClockFormatController.debugReset();
    });

    Future<void> mount(WidgetTester t, {Locale? locale}) =>
        t.pumpWidget(MultiProvider(
          providers: [
            ChangeNotifierProvider<AppState>.value(value: app),
            ChangeNotifierProvider(
              create: (_) => ThemeController.seed(AppThemeChoice.dark, Brightness.dark),
            ),
          ],
          child: MaterialApp(
            locale: locale,
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            home: const Scaffold(
              body: SingleChildScrollView(
                padding: EdgeInsets.symmetric(horizontal: 32),
                child: RelayAlarmEntry(),
              ),
            ),
          ),
        ));

    testWidgets('opens the existing alarm screen and returns without a write',
        (t) async {
      await mount(t);
      await t.tap(find.text('Set an alarm'));
      await t.pumpAndSettle();
      expect(find.byType(AlarmScreen), findsOneWidget);
      expect(find.text('Add alarm'), findsOneWidget);
      Navigator.of(t.element(find.byType(AlarmScreen))).pop();
      await t.pumpAndSettle();
      expect(find.text('Set an alarm'), findsOneWidget);
      expect(app.alarms, isEmpty);
      expect(app.alarmEpoch, isNull);
    });

    testWidgets('keeps offline edits separate from band confirmation on remount',
        (t) async {
      await withClock(Clock.fixed(DateTime(2027, 1, 4, 6)), () async {
        final sent = DateTime(2027, 1, 4, 7);
        await mount(t);
        app.update([wake]);
        await t.pump();
        expect(find.text('Saved: Mon 07:00 · Sync needed'), findsOneWidget);
        expect(find.text('Smart wake · 30 min'), findsOneWidget);
        app.update([wake], sent: sent, pending: true);
        await t.pump();
        expect(find.text('Band: Mon 07:00 · Waiting'), findsOneWidget);
        app.update([wake], sent: sent);
        await t.pump();
        expect(find.text('Band: Mon 07:00 · Not confirmed'), findsOneWidget);
        app.update([wake.copyWith(hour: 8)], sent: sent, confirmed: true);
        await t.pumpWidget(const SizedBox());
        await mount(t);
        expect(find.text('Saved: Mon 08:00 · Sync needed\nBand: Mon 07:00 · Confirmed'),
            findsOneWidget);
        for (final saved in [
          [wake.copyWith(enabled: false)],
          <AlarmItem>[],
        ]) {
          app.update(saved, sent: sent, confirmed: true);
          await t.pumpWidget(const SizedBox());
          await mount(t);
          expect(find.text('No upcoming alarm on phone · Sync needed\nBand: Mon 07:00 · Confirmed'),
              findsOneWidget);
        }
        app.update([]);
        await t.pump();
        expect(find.text('Set an alarm'), findsOneWidget);
      });
    });

    testWidgets('refreshes a saved one-time alarm and a later band time',
        (t) async {
      var now = DateTime(2027, 1, 4, 6, 59);
      await withClock(Clock(() => now), () async {
        app.update(
          const [AlarmItem(id: 'once', hour: 7, minute: 0, onceDate: '2027-01-04')],
          sent: DateTime(2027, 1, 4, 7, 1),
          confirmed: true,
        );
        await mount(t);
        expect(find.textContaining('Saved: Mon 07:00'), findsOneWidget);
        now = now.add(const Duration(minutes: 1));
        await t.pump(const Duration(minutes: 1));
        expect(find.textContaining('Band: Mon 07:01 · Confirmed'), findsOneWidget);
        expect(find.textContaining('Saved:'), findsNothing);
        now = now.add(const Duration(minutes: 1));
        await t.pump(const Duration(minutes: 1));
        expect(find.text('Fired or missed'), findsOneWidget);
        expect(find.textContaining('Confirmed'), findsNothing);
      });
    });

    group('bundled fonts', () {
      setUpAll(loadFonts);

      Future<void> showEdit(WidgetTester t, String language, {
        Size size = const Size(320, 568),
        double scale = 2,
      }) async {
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = size;
        t.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(t.view.reset);
        addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
        app.update([wake.copyWith(hour: 8, smartWindowMinutes: 0)],
            sent: DateTime(2027, 1, 4, 7), confirmed: true);
        await mount(t, locale: Locale(language));
        await t.pumpAndSettle();
      }

      for (final language in ['en', 'de']) {
        for (final (size, scale) in const [
          (Size(320, 568), 2.0),
          (Size(375, 667), 1.6),
          (Size(375, 667), 1.0),
        ]) {
          testWidgets('$language existing list Add at $size ${scale}x',
              (t) async {
            await withClock(Clock.fixed(DateTime(2027, 1, 4, 6)), () async {
              await showEdit(t, language, size: size, scale: scale);
              await t.tap(find.byType(RelayAlarmEntry));
              await t.pumpAndSettle();
              final l = AppLocalizations.of(t.element(find.byType(AlarmScreen)))!;
              final action = language == 'de' ? 'Wecker hinzufügen' : 'Add alarm';
              final add = find.text(action);
              final target = find.ancestor(
                  of: add, matching: find.byType(Pressable));
              await t.scrollUntilVisible(target, 160);
              await t.pumpAndSettle();
              final label = t.renderObject<RenderParagraph>(add);
              expect(label.didExceedMaxLines, isFalse, reason: action);
              expect(label.textScaler.scale(F.cap.fontSize!),
                  F.cap.fontSize! * scale);
              final boxes = label.getBoxesForSelection(
                  TextSelection(baseOffset: 0, extentOffset: action.length));
              expect(boxes.map((box) => box.top).toSet(), hasLength(1));
              final bounds = t.getRect(target).intersect(Offset.zero & size);
              for (final box in boxes) {
                final glyphs = box.toRect().shift(t.getTopLeft(add));
                expect(bounds.intersect(glyphs), glyphs);
              }
              final button = find.semantics.byLabel(action).evaluate().single;
              expect(button.flagsCollection.isButton, isTrue);
              expect(button.getSemanticsData().hasAction(SemanticsAction.tap),
                  isTrue);
              expect(button.rect.shortestSide, greaterThanOrEqualTo(S.tap));
              await t.tap(add);
              await t.pumpAndSettle();
              expect(find.text(l.alarmNewTitle), findsOneWidget);
              expect(app.saves, isEmpty);
              await t.tap(find.text(l.actionSave));
              await t.pumpAndSettle();
              expect(app.saves.single.id, isEmpty);
              expect(app.alarms.single.id, 'wake');
              expect(find.text(l.alarmSavedNotOnBand), findsOneWidget);
            });
          }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
        }

        testWidgets('$language announces each time once and accepts a semantic tap',
            (t) async {
          await withClock(Clock.fixed(DateTime(2027, 1, 4, 6)), () async {
            await showEdit(t, language);
            final labels = t.semantics
                .simulatedAccessibilityTraversal()
                .map((node) => node.label)
                .join('\n');
            for (final time in ['08:00', '07:00']) {
              expect(time.allMatches(labels), hasLength(1), reason: labels);
            }
            final (title, status) = language == 'de'
                ? ('Smarter Wecker', 'Gespeichert: Mo 08:00 · Sync nötig\n'
                    'Band: Mo 07:00 · Bestätigt')
                : ('Smart alarm', 'Saved: Mon 08:00 · Sync needed\n'
                    'Band: Mon 07:00 · Confirmed');
            expect(find.text(status), findsOneWidget);
            final entry = find.semantics.byLabel('$title: $status');
            expect(entry, findsOneWidget);
            expect(entry.evaluate().single.flagsCollection.isButton, isTrue);
            t.semantics.tap(entry);
            await t.pumpAndSettle();
            expect(find.byType(AlarmScreen), findsOneWidget);
          });
        });

        testWidgets('$language keeps band digits together and removal reachable',
            (t) async {
          await withClock(Clock.fixed(DateTime(2027, 1, 4, 6)), () async {
            await showEdit(t, language);
            await t.tap(find.byType(RelayAlarmEntry));
            await t.pumpAndSettle();
            final hero = find.textContaining('07:00');
            final paragraph = t.renderObject<RenderParagraph>(hero);
            final start = paragraph.text.toPlainText().indexOf('07:00');
            final boxes = paragraph.getBoxesForSelection(
                TextSelection(baseOffset: start, extentOffset: start + 5));
            expect(boxes.map((b) => b.top).toSet(), hasLength(1));
            expect(boxes.last.right, lessThanOrEqualTo(paragraph.size.width));
            final l = AppLocalizations.of(t.element(find.byType(AlarmScreen)))!;
            final subtitle = t.renderObject<RenderParagraph>(find.text(l.alarmNavSub));
            expect(subtitle.didExceedMaxLines, isFalse,
                reason: 'The band, not the phone, is the wake device');
            Future<void> keepAlarm() async {
              final (remove, keep) = language == 'de'
                  ? ('Entfernen', 'Behalten')
                  : ('Remove', 'Keep it');
              expect(find.text(l.relayAlarmRemoveWarning), findsOneWidget);
              for (final label in [remove, keep]) {
                final button = find.text(label);
                expect(button, findsOneWidget);
                await t.ensureVisible(button);
                await t.pumpAndSettle();
                expect(button.hitTestable(), findsOneWidget);
              }
              await t.tap(find.text(keep));
              await t.pumpAndSettle();
              expect(find.text(l.relayAlarmRemoveWarning), findsNothing);
            }

            final row = find.text('08:00');
            await t.scrollUntilVisible(row, 180);
            await t.pumpAndSettle();
            expect(row.hitTestable(), findsOneWidget);
            await t.drag(row, const Offset(-240, 0));
            await t.pumpAndSettle();
            await keepAlarm();
            expect(row.hitTestable(), findsOneWidget);
            await t.tap(row);
            await t.pumpAndSettle();
            expect(find.text(l.actionCancel).hitTestable(), findsOneWidget);
            expect(find.text(l.actionSave).hitTestable(), findsOneWidget);
            final once = find.text(l.alarmTypeOneTime);
            await t.ensureVisible(once);
            await t.pumpAndSettle();
            await t.tap(once);
            await t.pumpAndSettle();
            final date = find.text(l.alarmDateRowTitle);
            await t.ensureVisible(date);
            await t.pumpAndSettle();
            expect(date.hitTestable(), findsOneWidget);
            final delete = find.text(l.napsDeleteLabel);
            await t.ensureVisible(delete);
            await t.pumpAndSettle();
            await t.tap(delete);
            await t.pumpAndSettle();
            await keepAlarm();
            expect(delete.hitTestable(), findsOneWidget);
            expect(find.text(l.alarmDateRowTitle), findsOneWidget);
          });
        });
      }
    });
  });

  group('what the screen may claim', () {
    test('an unconfirmed alarm never says it will fire', () {
      // The band confirms separately (event 56) and might never do so; after a
      // relaunch there is no live confirmation at all, only the epoch on disk.
      for (final s in [AlarmArmState.unknown, AlarmArmState.pending]) {
        final view = AlarmScreenView(state: s, armedAt: DateTime(2026, 8, 22));
        expect(AlarmScreenView.stateLabel(s), isNot(contains('Confirmed')));
        expect(view.state, s);
      }
      expect(AlarmScreenView.stateLabel(AlarmArmState.confirmed),
          contains('Confirmed'));
    });
  });

  group('a fired alarm', () {
    setUp(() => ClockFormatController.seed(ClockFormat.h24));
    tearDown(ClockFormatController.debugReset);

    Future<void> pump(WidgetTester t, DateTime now) => t.pumpWidget(
        MaterialApp(
            home: AlarmScreenView(
                firedAt: DateTime(2026, 8, 22, 6, 30), now: now)));

    testWidgets('says it fired for the rest of that day', (t) async {
      // the next alarm is armed the moment this one fires, so without this
      // the row just swaps times and a real fire reads like a fault
      await pump(t, DateTime(2026, 8, 22, 9));
      expect(find.text('Fired at 06:30'), findsOneWidget);
    });

    testWidgets('and not the day after', (t) async {
      await pump(t, DateTime(2026, 8, 23, 9));
      expect(find.textContaining('Fired at'), findsNothing);
    });
  });

  group('the alarm screen', () {
    setUp(() => ClockFormatController.seed(ClockFormat.h24));
    tearDown(ClockFormatController.debugReset);

    testWidgets('an alarm that passed earlier today is not later today',
        (t) async {
      // band out of range, so the spent epoch is still armed at 09:00
      await t.pumpWidget(MaterialApp(
          home: AlarmScreenView(
              armedAt: DateTime(2026, 8, 22, 7, 30),
              state: AlarmArmState.confirmed,
              now: DateTime(2026, 8, 22, 9))));
      expect(find.textContaining('In the past'), findsOneWidget);
      expect(find.text('Later today'), findsNothing);
    });

    testWidgets('one still ahead today is', (t) async {
      await t.pumpWidget(MaterialApp(
          home: AlarmScreenView(
              armedAt: DateTime(2026, 8, 22, 21),
              state: AlarmArmState.confirmed,
              now: DateTime(2026, 8, 22, 9))));
      expect(find.text('Later today'), findsOneWidget);
    });
  });

  group('the home door', () {
    // The time follows the user's clock format; pin the 24-hour one.
    setUp(() => ClockFormatController.seed(ClockFormat.h24));
    tearDown(ClockFormatController.debugReset);

    // A fixed clock: whether the alarm is still ahead is relative to now.
    Future<void> pump(WidgetTester t, DateTime? at, AlarmArmState s,
            {DateTime? now}) =>
        t.pumpWidget(MaterialApp(
            home: Scaffold(
                body: Builder(
                    builder: (c) => alarmDoor(c, at, s,
                        now: now ?? DateTime(2026, 8, 21, 22))))));

    testWidgets('no alarm offers to set one', (t) async {
      await pump(t, null, AlarmArmState.none);
      expect(find.text('Set an alarm'), findsOneWidget);
    });

    testWidgets('an armed alarm shows its day, time and real state',
        (t) async {
      // 2026-08-22 is a Saturday.
      await pump(t, DateTime(2026, 8, 22, 7, 30), AlarmArmState.unknown);
      expect(find.text('Sat 07:30 · Not confirmed'), findsOneWidget);
    });

    testWidgets('a spent alarm says so instead of passing as the next one',
        (t) async {
      // Fired (or missed) while the link was down: the epoch is still saved.
      await pump(t, DateTime(2026, 8, 22, 7, 30), AlarmArmState.confirmed,
          now: DateTime(2026, 8, 22, 9));
      expect(find.textContaining('Confirmed'), findsNothing);
      expect(find.textContaining('Sat 07:30 · In the past'), findsOneWidget);
    });
  });

  group('the at-a-glance tile', () {
    setUp(() => ClockFormatController.seed(ClockFormat.h24));
    tearDown(ClockFormatController.debugReset);

    Future<void> pump(WidgetTester t, DateTime? at, AlarmArmState s,
            {DateTime? now}) =>
        t.pumpWidget(MaterialApp(
            home: Scaffold(
                body: Builder(
                    builder: (c) => alarmGlanceCard(c, at, s,
                        now: now ?? DateTime(2026, 8, 21, 22))))));

    testWidgets('no alarm says it is not set', (t) async {
      await pump(t, null, AlarmArmState.none);
      expect(find.text('Not set'), findsOneWidget);
      expect(find.text('Set an alarm'), findsOneWidget);
    });

    testWidgets('an armed alarm shows its time, day and real state',
        (t) async {
      await pump(t, DateTime(2026, 8, 22, 7, 30), AlarmArmState.unknown);
      expect(find.text('07:30'), findsOneWidget);
      expect(find.text('Tomorrow · Not confirmed'), findsOneWidget);
    });

    testWidgets('a spent alarm does not pass as the next one', (t) async {
      await pump(t, DateTime(2026, 8, 22, 7, 30), AlarmArmState.confirmed,
          now: DateTime(2026, 8, 22, 9));
      expect(find.textContaining('Confirmed'), findsNothing);
      expect(find.text('Fired or missed'), findsOneWidget);
    });

    // Home rebuilds only on new data or a changed alarm. With the band out of
    // range neither comes, so the tile has to notice the time passing itself.
    testWidgets('turns to fired or missed when the alarm passes on screen',
        (t) async {
      final at = clock.now().add(const Duration(minutes: 5));
      await t.pumpWidget(MaterialApp(
          home: Scaffold(
              body: Builder(
                  builder: (c) =>
                      alarmGlanceCard(c, at, AlarmArmState.confirmed)))));
      expect(find.textContaining('Confirmed'), findsOneWidget);

      await t.pump(const Duration(minutes: 6));
      expect(find.textContaining('Confirmed'), findsNothing);
      expect(find.text('Fired or missed'), findsOneWidget);
    });
  });
  group('the test buzz', () {
    setUp(() => ClockFormatController.seed(ClockFormat.h24));
    tearDown(ClockFormatController.debugReset);

    // The app gets no signal when the strap stops buzzing, so the confirmation
    // may only say the command was sent, and repeat taps must not queue one
    // 4-second snackbar each and keep "buzzing" on screen long after the band
    // has stopped.
    testWidgets('says the buzz was sent, once, however often it is tapped',
        (t) async {
      final now = DateTime(2026, 8, 22, 9);
      await t.pumpWidget(MaterialApp(
          home: AlarmScreenView(
              armedAt: DateTime(2026, 8, 23, 6, 30),
              state: AlarmArmState.confirmed,
              connected: true,
              now: now,
              onTest: () async {})));
      final button = find.text('Test the buzz');
      await t.ensureVisible(button);
      for (var i = 0; i < 3; i++) {
        await t.tap(button);
        await t.pump();
      }
      await t.pump(const Duration(milliseconds: 750));
      expect(find.text('Buzz sent to the band'), findsOneWidget);
      expect(find.textContaining('Buzzing'), findsNothing);
      // One snackbar's lifetime later nothing is left waiting in the queue.
      await t.pump(const Duration(seconds: 5));
      await t.pump(const Duration(seconds: 1));
      expect(find.text('Buzz sent to the band'), findsNothing);
    });

    testWidgets('a result that lands while the last one is leaving replaces it',
        (t) async {
      // Tap, let the message show, tap again (its exit starts), and tap a
      // third time mid-exit: only the latest may follow, not a queue of two.
      await t.pumpWidget(MaterialApp(
          home: AlarmScreenView(
              armedAt: DateTime(2026, 8, 23, 6, 30),
              state: AlarmArmState.confirmed,
              connected: true,
              now: DateTime(2026, 8, 22, 9),
              onTest: () async {})));
      final button = find.text('Test the buzz');
      await t.ensureVisible(button);
      Future<void> step(int ms) async {
        for (var i = 0; i < ms ~/ 50; i++) {
          await t.pump(const Duration(milliseconds: 50));
        }
      }

      await t.tap(button);
      await step(1000);
      await t.tap(button);
      await step(50);
      await t.tap(button);
      await step(1000);
      // The latest message is up, alone.
      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.text('Buzz sent to the band'), findsOneWidget);
      // One message's enter, 4 s on screen and exit, with a second of slack;
      // a second queued message would still be showing here.
      await step(6000);
      expect(find.text('Buzz sent to the band'), findsNothing);
    });

    testWidgets('the fall-back-asleep row shows only with an alarm on',
        (t) async {
      await t.binding.setSurfaceSize(const Size(800, 3000));
      addTearDown(() => t.binding.setSurfaceSize(null));
      var taps = 0;
      Future<void> pump(List<AlarmItem> alarms) => t.pumpWidget(
          MaterialApp(
              home: AlarmScreenView(
                  connected: true,
                  alarms: alarms,
                  onToggleBackToSleep: () async => taps++)));
      const row = 'Buzz again if my heart rate drops back to sleep level';
      await pump(const [
        AlarmItem(
            id: 'a1',
            hour: 6,
            minute: 30,
            weekdaysMask: kAlarmEveryDayMask,
            enabled: false),
      ]);
      expect(find.text(row), findsNothing);
      await pump(const [
        AlarmItem(
            id: 'a1',
            hour: 6,
            minute: 30,
            weekdaysMask: kAlarmEveryDayMask,
            enabled: true),
      ]);
      await t.tap(find.text(row));
      await t.pump();
      expect(taps, 1);
    });
  });

  group('multi-alarm screen and editor', () {
    setUp(() => ClockFormatController.seed(ClockFormat.h24));
    tearDown(ClockFormatController.debugReset);

    testWidgets('lists recurring and one-time alarms with labels and toggles',
        (t) async {
      String? toggledId;
      bool? toggledTo;
      await t.pumpWidget(MaterialApp(
          home: AlarmScreenView(
              connected: true,
              now: DateTime(2026, 12, 14, 9),
              alarms: const [
                AlarmItem(
                  id: 'a1',
                  hour: 6,
                  minute: 30,
                  weekdaysMask: kAlarmWeekdaysMask,
                  label: 'Work',
                  smartWindowMinutes: 15,
                ),
                AlarmItem(
                  id: 'a2',
                  hour: 5,
                  minute: 15,
                  weekdaysMask: kAlarmOneTime,
                  onceDate: '2026-12-16',
                  label: 'Flight',
                ),
              ],
              onToggleAlarm: (id, on) async {
                toggledId = id;
                toggledTo = on;
              })));
      expect(find.text('Alarms'), findsOneWidget);
      expect(find.text('06:30'), findsNWidgets(2)); // Saved time and window end.
      expect(find.bySemanticsLabel('06:15 – 06:30'), findsOneWidget);
      expect(find.text('Work · Weekdays'), findsOneWidget);
      expect(find.text('Smart wake · 15 min'), findsOneWidget);
      expect(find.text('05:15'), findsOneWidget);
      expect(find.textContaining('Flight · One-time'), findsOneWidget);
      expect(find.text('Add alarm'), findsOneWidget);

      await t.tap(find.bySemanticsLabel('06:30 · On'));
      await t.pump();
      expect(toggledId, 'a1');
      expect(toggledTo, isFalse);
    });

    testWidgets('empty state shows Add alarm and allows offline editing',
        (t) async {
      await t.pumpWidget(MaterialApp(
          home: AlarmScreenView(
              connected: false,
              now: DateTime(2026, 12, 14, 9),
              alarms: const [])));
      expect(find.text('The band is not connected'), findsOneWidget);
      expect(find.text('Add alarm'), findsOneWidget);
    });

    testWidgets('editor creates a recurring multi-day alarm or a one-time alarm',
        (t) async {
      AlarmItem? saved;
      await t.pumpWidget(MaterialApp(
          home: AlarmScreenView(
              connected: true,
              now: DateTime(2026, 12, 14, 9),
              alarms: const [],
              onSaveAlarm: (a) async => saved = a)));

      // Open editor and switch to Weekends + Smart wake 30 min + label.
      await t.tap(find.text('Add alarm'));
      await t.pumpAndSettle();
      expect(find.text('New alarm'), findsOneWidget);
      await t.tap(find.text('Weekends'));
      await t.pump();
      await t.ensureVisible(find.text('30 min'));
      await t.tap(find.text('30 min'));
      await t.pump();
      await t.ensureVisible(find.byType(TextField));
      await t.enterText(find.byType(TextField), 'Sleep in');
      await t.ensureVisible(find.text('Save'));
      await t.tap(find.text('Save'));
      await t.pumpAndSettle();

      expect(saved, isNotNull);
      expect(saved!.isRecurring, isTrue);
      expect(saved!.weekdaysMask, kAlarmWeekendsMask);
      expect(saved!.smartWindowMinutes, 30);
      expect(saved!.label, 'Sleep in');

      // Open editor again and switch to One-time.
      saved = null;
      await t.tap(find.text('Add alarm'));
      await t.pumpAndSettle();
      await t.tap(find.text('One-time'));
      await t.pump();
      await t.ensureVisible(find.text('Save'));
      await t.tap(find.text('Save'));
      await t.pumpAndSettle();

      expect(saved, isNotNull);
      expect(saved!.isOneTime, isTrue);
      expect(saved!.weekdaysMask, kAlarmOneTime);
      expect(saved!.onceDate, '2026-12-15');
    });

    testWidgets('shows same-day note when two alarms share a day', (t) async {
      await t.pumpWidget(MaterialApp(
          home: AlarmScreenView(
              connected: true,
              now: DateTime(2026, 12, 14, 5), // Monday 05:00
              alarms: const [
                AlarmItem(
                    id: 'a1',
                    hour: 6,
                    minute: 30,
                    weekdaysMask: kAlarmWeekdaysMask),
                AlarmItem(
                    id: 'a2',
                    hour: 14,
                    minute: 0,
                    weekdaysMask: kAlarmOneTime,
                    onceDate: '2026-12-14'),
              ])));
      expect(find.textContaining('holds one alarm at a time'), findsOneWidget);
    });

    testWidgets('editing a disabled alarm preserves enabled=false', (t) async {
      AlarmItem? saved;
      await t.pumpWidget(MaterialApp(
          home: AlarmScreenView(
              connected: true,
              now: DateTime(2026, 12, 14, 9),
              alarms: const [
                AlarmItem(
                  id: 'paused',
                  hour: 6,
                  minute: 30,
                  weekdaysMask: kAlarmWeekdaysMask,
                  label: 'Old',
                  enabled: false,
                ),
              ],
              onSaveAlarm: (a) async => saved = a)));

      await t.tap(find.text('06:30'));
      await t.pumpAndSettle();
      await t.ensureVisible(find.byType(TextField));
      await t.enterText(find.byType(TextField), 'Renamed');
      await t.ensureVisible(find.text('Save'));
      await t.tap(find.text('Save'));
      await t.pumpAndSettle();

      expect(saved, isNotNull);
      expect(saved!.label, 'Renamed');
      expect(saved!.enabled, isFalse);
    });

    testWidgets('failed swipe-to-delete keeps row intact without crashing',
        (t) async {
      var attempts = 0;
      await t.pumpWidget(MaterialApp(
          home: AlarmScreenView(
              connected: true,
              now: DateTime(2026, 12, 14, 9),
              alarms: const [
                AlarmItem(
                  id: 'a1',
                  hour: 6,
                  minute: 30,
                  weekdaysMask: kAlarmWeekdaysMask,
                  label: 'Work',
                ),
              ],
              onDeleteAlarm: (_) async {
                attempts++;
                throw Exception('Band busy');
              })));

      await t.drag(find.text('06:30'), const Offset(-400, 0));
      await t.pumpAndSettle();
      expect(find.textContaining('The band may still buzz'), findsOneWidget);
      await t.tap(find.text('Remove'));
      await t.pumpAndSettle();

      expect(attempts, 1);
      expect(find.text('06:30'), findsOneWidget);
      expect(find.text('Band busy'), findsOneWidget);
    });

    testWidgets('date picker clamps stored one-time date > 365 days ahead',
        (t) async {
      await t.pumpWidget(MaterialApp(
          home: AlarmScreenView(
        connected: true,
        now: DateTime(2026, 12, 17, 9),
        alarms: const [
          AlarmItem(
            id: 'far_once',
            hour: 7,
            minute: 30,
            weekdaysMask: kAlarmOneTime,
            onceDate: '2028-06-01', // > 365 days ahead of 2026-12-17
            enabled: true,
          ),
        ],
        onSaveAlarm: (_) async {},
      )));

      await t.tap(find.text('07:30'));
      await t.pumpAndSettle();
      await t.tap(find.text('Date'));
      await t.pumpAndSettle();

      // Picker opened without asserting initialDate <= lastDate.
      expect(find.byType(DatePickerDialog), findsOneWidget);
    });

    testWidgets('editor validates one-time save against live clock',
        (t) async {
      var current = DateTime(2026, 12, 17, 7, 29);
      AlarmItem? saved;
      await withClock(Clock(() => current), () async {
        await t.pumpWidget(MaterialApp(
            home: AlarmScreenView(
          connected: true,
          alarms: const [
            AlarmItem(
              id: 'once_730',
              hour: 7,
              minute: 30,
              weekdaysMask: kAlarmOneTime,
              onceDate: '2026-12-17',
              enabled: true,
            ),
          ],
          onSaveAlarm: (a) async => saved = a,
        )));

        // Open editor while 07:30 is still ahead (07:29).
        await t.tap(find.text('07:30'));
        await t.pumpAndSettle();

        // Advance clock past 07:30 before tapping Save.
        current = DateTime(2026, 12, 17, 7, 31);
        await t.tap(find.text('Save'));
        await t.pumpAndSettle();

        expect(saved, isNull);
        expect(find.text('Pick a time that is still ahead'), findsOneWidget);
      });
    });

    testWidgets(
        'spent disabled one-time alarm earlier today drops Today suffix',
        (t) async {
      await withClock(Clock.fixed(DateTime(2026, 12, 17, 14, 0)), () async {
        await t.pumpWidget(const MaterialApp(
            home: AlarmScreenView(
          connected: true,
          alarms: [
            AlarmItem(
              id: 'spent_today',
              hour: 7,
              minute: 0,
              weekdaysMask: kAlarmOneTime,
              onceDate: '2026-12-17',
              enabled: false,
            ),
            AlarmItem(
              id: 'ahead_today',
              hour: 18,
              minute: 0,
              weekdaysMask: kAlarmOneTime,
              onceDate: '2026-12-17',
              enabled: true,
            ),
          ],
        )));

        expect(find.text('One-time'), findsOneWidget);
        expect(find.text('One-time · Today'), findsOneWidget);
      });
    });
  });
}
