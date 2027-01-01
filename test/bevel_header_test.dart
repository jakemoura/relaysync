import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/clock_format.dart';
import 'package:openstrap_edge/state/units_controller.dart';
import 'package:openstrap_edge/ui2/screens/bevel_dashboard.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

import 'support/bundled_fonts.dart';

void _expectWholeWords(RenderParagraph text, String label) {
  for (final word in RegExp(r'\S+').allMatches(label)) {
    final boxes = text.getBoxesForSelection(
      TextSelection(baseOffset: word.start, extentOffset: word.end),
    );
    expect(boxes.map((box) => box.top).toSet(), hasLength(1), reason: word[0]);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadFonts);

  test('Signal captions, status and selected tabs clear AA in both appearances', () {
    for (final dark in [false, true]) {
      final p = RelayInk(false, dark: dark);
      final frost = Color.alphaBlend(p.frost, p.bg);
      for (final surface in [p.card, p.bg, frost]) {
        expect(P.contrast(p.ink3, surface), greaterThanOrEqualTo(4.5));
        for (final color in [RelayInk.green, RelayInk.amber, p.coral, p.hot, RelayInk.blue, RelayInk.violet]) {
          final tint = p.on(color);
          final chip = Color.alphaBlend(tint.withValues(alpha: .1), surface);
          expect(P.contrast(tint, chip), greaterThanOrEqualTo(4.5));
        }
      }
    }
  });

  for (final (language, bold) in [('de', false), ('pt', false), ('pt', true)]) {
    testWidgets(
      '$language unpaired Home keeps large pairing and Settings targets separate, bold: $bold',
      (t) async {
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = const Size(320, 568);
        t.platformDispatcher.textScaleFactorTestValue = 2;
        t.platformDispatcher.accessibilityFeaturesTestValue = FakeAccessibilityFeatures(
          boldText: bold,
        );
        addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
        addTearDown(t.view.reset);
        addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
        final actions = <String>[];
        final units = UnitsController.seed(UnitSystem.metric);
        addTearDown(units.dispose);
        await t.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            locale: Locale(language),
            home: Builder(
              builder: (context) {
                final l = AppLocalizations.of(context)!;
                void pair() => actions.add('pair');
                return BevelDashboard(
                  units: units,
                  connected: false,
                  connectionAction: (label: l.devicesPairABand, run: pair),
                  readings: const {},
                  warnings: [
                    StatusCard(
                      l.devicesNoBandPaired,
                      l.pairingSkipNote,
                      fix: l.devicesPairABand,
                      onFix: pair,
                    ),
                  ],
                  onSettings: () => actions.add('settings'),
                  onAlarm: () {},
                  loadHistory: (_) async => [],
                );
              },
            ),
          ),
        );
        await t.pumpAndSettle();
        final l = AppLocalizations.of(t.element(find.byType(BevelDashboard)))!;
        final gear = find.bySemanticsLabel(l.settingsNavTitle);
        for (final label in [l.devicesNotConnected, l.devicesWornUnknown]) {
          final text = t.renderObject<RenderParagraph>(find.text(label).first);
          _expectWholeWords(text, label);
          expect(text.textScaler.scale(F.cap.fontSize!), F.cap.fontSize! * 2);
          expect(t.getRect(find.text(label).first).overlaps(t.getRect(gear)), isFalse);
        }
        expect(find.text(l.appTitle), findsOneWidget);
        expect(find.text(l.devicesSyncNow), findsNothing);
        expect(gear.hitTestable(), findsOneWidget);
        expect(t.getSize(gear).shortestSide, greaterThanOrEqualTo(S.tap));
        await t.tap(gear);
        await t.tap(find.text(l.devicesNotConnected));
        await t.ensureVisible(find.text(l.devicesPairABand));
        await t.tap(find.text(l.devicesPairABand));
        expect(actions, ['settings', 'pair', 'pair']);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );
  }

  for (final (language, scale, width) in [
    ('de', 2.0, 320.0),
    ('pt', 2.0, 320.0),
    ('pt', 1.3, 320.0),
    for (final width in [375.0, 390.0, 393.0, 402.0]) ('en', 1.0, width),
  ]) {
    testWidgets(
      '$language $width ${scale}x controls stay anchored on first receipt',
      (t) async {
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = Size(width, 568);
        addTearDown(t.view.reset);
        final clock = ClockFormatController.seed(
          language == 'en' ? ClockFormat.h12 : ClockFormat.h24,
        );
        addTearDown(clock.dispose);
        addTearDown(ClockFormatController.debugReset);
        final units = UnitsController.seed(UnitSystem.metric);
        addTearDown(units.dispose);
        final actions = <String>[];
        Future<void> show({DateTime? stamp, bool receiving = false}) async {
          await t.pumpWidget(
            MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              locale: Locale(language),
              builder: (c, child) => MediaQuery(
                data: MediaQuery.of(c).copyWith(
                  textScaler: TextScaler.linear(scale),
                  highContrast: true,
                  disableAnimations: true,
                  padding: EdgeInsets.only(top: language == 'pt' ? 20 : 44),
                ),
                child: child!,
              ),
              home: BevelDashboard(
                units: units,
                connected: receiving,
                lastSync: stamp,
                readings: const {},
                warnings: const [],
                syncPhase: receiving ? SyncPhase.syncing : null,
                onSync: receiving ? null : () => actions.add('sync'),
                onSettings: () => actions.add('settings'),
                onAlarm: () {},
                loadHistory: (_) async => [],
              ),
            ),
          );
          await t.pump();
        }

        await show();
        final l = AppLocalizations.of(t.element(find.byType(BevelDashboard)))!;
        final gear = find.bySemanticsLabel(l.settingsNavTitle);
        final saved = t.getRect(gear);
        final sync = t.getRect(find.bySemanticsLabel(l.devicesSyncNow));
        expect(saved.top, greaterThanOrEqualTo(language == 'pt' ? 20 : 44));
        final syncPoint = sync.topCenter + const Offset(0, 1);
        final gearPoint = saved.topCenter + const Offset(0, 1);
        final evening = DateTime(2026, 2, 28, 22, 58);
        await t.tapAt(syncPoint);
        for (final stamp in [
          evening,
          if (language == 'en') ...[DateTime(2026, 3, 28, 22, 57), DateTime(2026, 12, 28, 22, 57)],
          if (language == 'pt') ...[DateTime(2026, 1, 28, 22, 57), DateTime(2026, 3, 28, 22, 57)],
          for (var month = 1; month <= 12; month++) DateTime(2026, month, 28, 10, 42),
          DateTime(2026, 5, 8, 8, 8),
        ]) {
          await show(stamp: stamp, receiving: true);
          expect(t.getRect(find.bySemanticsLabel(l.devicesSyncing)), sync, reason: '$stamp');
          expect(t.getRect(gear), saved, reason: '$stamp');
          final time = find.descendant(
            of: find.textContaining(formatClockOf(stamp)),
            matching: find.byType(RichText),
          );
          expect(t.renderObject<RenderParagraph>(time).didExceedMaxLines, isFalse);
          if (language == 'en' && stamp == evening) {
            expect(find.bySemanticsLabel('Feb 28, 2026 · 10:58 PM'), findsOneWidget);
          }
        }
        await show(stamp: evening, receiving: true);
        await t.tapAt(syncPoint);
        await t.tapAt(gearPoint);
        await show(stamp: evening);
        expect(t.getRect(find.bySemanticsLabel(l.devicesSyncNow)), sync);
        expect(t.getRect(gear), saved);
        await t.tapAt(syncPoint);
        await t.tapAt(gearPoint);
        expect(actions, ['sync', 'settings', 'sync', 'settings']);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );
  }

  for (final (language, scale) in [('de', 2.0), ('en', 2.0), ('en', 1.3), ('en', 1.0)]) {
    testWidgets(
      '$language Home at ${scale}x keeps Settings and Sync in reach',
      (t) async {
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = const Size(320, 568);
        t.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(t.view.reset);
        addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
        final actions = <String>[];
        final units = UnitsController.seed(UnitSystem.metric);
        addTearDown(units.dispose);
        await t.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            locale: Locale(language),
            home: BevelDashboard(
              units: units,
              connected: false,
              readings: const {},
              warnings: const [],
              onSync: () => actions.add('sync'),
              onSettings: () => actions.add('settings'),
              onAlarm: () {},
              loadHistory: (_) async => [],
            ),
          ),
        );
        await t.pumpAndSettle();
        final l = AppLocalizations.of(t.element(find.byType(BevelDashboard)))!;
        expect(find.text(l.appTitle), findsOneWidget);
        final saved = find.text(l.bevelLastSync);
        final syncAction = find.bySemanticsLabel(l.devicesSyncNow);
        expect(t.getTopLeft(syncAction).dy, lessThan(S.tap));
        final sync = t.renderObject<RenderParagraph>(find.text(l.devicesSyncNow));
        final settings = find.bySemanticsLabel(l.settingsNavTitle);
        final syncBoxes = sync.getBoxesForSelection(
          TextSelection(baseOffset: 0, extentOffset: l.devicesSyncNow.length),
        );
        expect(sync.didExceedMaxLines, isFalse);
        expect(syncBoxes.map((box) => box.top).toSet(), hasLength(language == 'de' ? 2 : 1));
        expect(sync.textScaler.scale(F.head.fontSize!), F.head.fontSize! * scale);
        for (final label in [l.devicesSyncNow, l.bevelLastSync]) {
          _expectWholeWords(t.renderObject<RenderParagraph>(find.text(label)), label);
        }
        expect(t.getSize(settings).shortestSide, greaterThanOrEqualTo(S.tap));
        expect(t.getSize(syncAction).shortestSide, greaterThanOrEqualTo(S.tap));
        expect(t.getRect(settings).overlaps(t.getRect(syncAction)), isFalse);
        expect(t.getRect(settings).overlaps(t.getRect(saved)), isFalse);
        expect(settings.hitTestable(), findsOneWidget);
        await t.tapAt(t.getRect(settings).bottomLeft + const Offset(2, -2));
        await t.tap(syncAction);
        await t.pumpAndSettle();
        expect(actions, ['settings', 'sync']);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );
  }
}
