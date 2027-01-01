import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart'
    show RenderParagraph, RenderRepaintBoundary;
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/sync/reset_gate.dart';
import 'package:openstrap_edge/sync/sync_policy.dart';
import 'package:openstrap_edge/ui2/profile/relay_settings.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'support/bundled_fonts.dart';
import 'support/failing_preferences_store.dart';

class _Store extends SharedPreferencesStorePlatform {
  final data = <String, Object>{};
  final writes = <Object>[];
  Completer<bool>? gate;

  @override
  Future<bool> clear() async => throw UnsupportedError('Unexpected clear');
  @override
  Future<bool> remove(String key) async =>
      throw UnsupportedError('Unexpected remove');
  @override
  Future<Map<String, Object>> getAll() async => Map.of(data);
  @override
  Future<bool> setValue(String type, String key, Object value) async {
    writes.add(value);
    final pending = gate;
    gate = null;
    if (pending != null && !await pending.future) return false;
    data[key] = value;
    return true;
  }
}

Future<void> _render(WidgetTester t, String name) async {
  const output = String.fromEnvironment('INTERVAL_RENDERS');
  if (output.isEmpty) return;
  final boundary = t.renderObject<RenderRepaintBoundary>(
    find.byKey(const Key('capture')),
  );
  await t.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 2);
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    await File('$output/$name.png').writeAsBytes(png!.buffer.asUint8List());
    image.dispose();
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadFonts);
  late AppState app;
  late _Store store;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store = _Store();
    SharedPreferencesStorePlatform.instance = store;
    await Prefs.reload();
    app = AppState.forTesting()..initialized = true;
  });
  tearDown(() {
    app.dispose();
    SharedPreferences.setMockInitialValues({});
  });

  test('only stored supported integer seconds override the default', () async {
    for (final value in <Object>[60, 42, '61', 61.0, true, 300, 61, 900]) {
      store.data['flutter.${Prefs.backgroundSyncKey}'] = value;
      await Prefs.reload();
      expect(
        app.backgroundSyncInterval.seconds,
        value is int && [61, 900].contains(value) ? value : 300,
      );
    }
  });

  for (final throws in [false, true]) {
    test(
      'a committed write is announced despite a late ${throws ? "exception" : "refusal"}',
      () async {
        expect(
          await app.setBackgroundSyncInterval(BackgroundSyncInterval.fifteen),
          isTrue,
        );
        SharedPreferencesStorePlatform.instance = FailingPreferencesStore(
          store,
          key: Prefs.backgroundSyncKey,
          throws: throws,
        );
        final changes = <int>[];
        app.addListener(() => changes.add(app.backgroundSyncInterval.seconds));
        expect(
          await app.setBackgroundSyncInterval(BackgroundSyncInterval.one),
          isTrue,
        );
        expect(changes, [61]);
        expect(store.writes, [900, 61]);
        await Prefs.reload();
        expect(Prefs.backgroundSyncSeconds, 61);
        expect(app.backgroundSyncInterval, BackgroundSyncInterval.one);
      },
    );
  }

  test('a refused default write is not a confirmed five-minute save', () async {
    final changes = <int>[];
    app.addListener(() => changes.add(app.backgroundSyncInterval.seconds));
    store.gate = Completer<bool>()..complete(false);
    expect(
      await app.setBackgroundSyncInterval(BackgroundSyncInterval.five),
      isFalse,
    );
    expect(changes, isEmpty);
    expect(Prefs.backgroundSyncSeconds, isNull);
    expect(app.backgroundSyncInterval, BackgroundSyncInterval.five);
  });

  test(
    'a slow change cannot publish a draft or overwrite a newer choice',
    () async {
      final gate = store.gate = Completer<bool>();
      final first = app.setBackgroundSyncInterval(BackgroundSyncInterval.one);
      final last = app.setBackgroundSyncInterval(
        BackgroundSyncInterval.fifteen,
      );
      await pumpEventQueue();
      expect(store.writes, [61]);
      expect(app.backgroundSyncInterval, BackgroundSyncInterval.five);
      gate.complete(true);
      expect(await first, isTrue);
      expect(await last, isTrue);
      expect(store.writes, [61, 900]);
      await Prefs.reload();
      expect(app.backgroundSyncInterval, BackgroundSyncInterval.fifteen);
      final failed = store.gate = Completer<bool>();
      final request = app.setBackgroundSyncInterval(BackgroundSyncInterval.one);
      await pumpEventQueue();
      failed.completeError(StateError('storage unavailable'));
      expect(await request, isFalse);
      expect(app.backgroundSyncInterval, BackgroundSyncInterval.fifteen);
      ResetGate.enter();
      try {
        expect(
          await app.setBackgroundSyncInterval(BackgroundSyncInterval.five),
          isFalse,
        );
      } finally {
        ResetGate.leave();
      }
      expect(store.writes, [61, 900, 61]);
    },
  );

  Future<AppLocalizations> show(
    WidgetTester t,
    String lang,
    Size size,
    double scale,
  ) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = size;
    t.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pumpWidget(
      RepaintBoundary(
        key: const Key('capture'),
        child: ChangeNotifierProvider<AppState>.value(
          value: app,
          child: MaterialApp(
            key: ValueKey((lang, size, scale)),
            debugShowCheckedModeBanner: false,
            locale: Locale(lang),
            theme: buildTheme(Brightness.dark),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const RelaySettings(),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    return AppLocalizations.of(t.element(find.byType(RelaySettings)))!;
  }

  Future<void> tap(WidgetTester t, String label) async {
    final text = find.text(label).last;
    await t.ensureVisible(text);
    await t.pumpAndSettle();
    await t.tap(text);
    await t.pumpAndSettle();
    // The storage queue can have a predecessor outside the widget's fake clock.
    await t.runAsync(() => pumpEventQueue());
    await t.pumpAndSettle();
  }

  Future<void> checkSettings(
    WidgetTester t,
    String lang,
    Size size,
    double scale,
  ) async {
    store.writes.clear();
    final l = await show(t, lang, size, scale);
    final prefix = '$lang-${size.width.toInt()}-$scale';
    expect(find.text(l.syncIntervalFive), findsOneWidget);
    await _render(t, '$prefix-settings');
    await tap(t, l.syncIntervalTitle);
    await _render(t, '$prefix-choices');
    for (final title in [
      l.syncIntervalOne,
      l.syncIntervalFive,
      l.syncIntervalFifteen,
    ]) {
      final label = find.text(title).last;
      expect(t.renderObject<RenderParagraph>(label).didExceedMaxLines, isFalse);
      final option = find.semantics.byLabel(title).evaluate().single;
      expect(
        option.flagsCollection.isSelected,
        title == l.syncIntervalFive ? ui.Tristate.isTrue : ui.Tristate.isFalse,
      );
      expect(
        option.getSemanticsData().hasAction(ui.SemanticsAction.tap),
        isTrue,
      );
      expect(option.rect.shortestSide, greaterThanOrEqualTo(44));
    }
    await t.ensureVisible(find.text(l.actionCancel));
    await t.pumpAndSettle();
    if (scale == 2) await _render(t, '$prefix-hint');
    await tap(t, l.actionCancel);
    expect(store.writes, isEmpty);
    for (final (title, seconds) in [
      (l.syncIntervalOne, 61),
      (l.syncIntervalFifteen, 900),
      (l.syncIntervalFive, 300),
    ]) {
      await tap(t, l.syncIntervalTitle);
      await tap(t, title);
      expect(store.data['flutter.${Prefs.backgroundSyncKey}'], seconds);
      expect(find.text(title), findsOneWidget);
      if (seconds == 61 && scale == 2) {
        await _render(t, '$prefix-one-minute');
      }
      await Prefs.reload();
      final restored = AppState.forTesting();
      expect(restored.backgroundSyncInterval.seconds, seconds);
      restored.dispose();
    }
    expect(store.writes, [61, 900, 300]);
  }

  // The process-wide storage queue must stay on one widget test clock.
  testWidgets(
    'iOS Settings selects, cancels, persists and retries in EN/DE',
    (t) async {
      for (final lang in ['en', 'de']) {
        for (final (size, scale) in const [
          (Size(375, 667), 1.0),
          (Size(375, 667), 1.6),
          (Size(320, 568), 2.0),
        ]) {
          await checkSettings(t, lang, size, scale);
        }
      }
      final l = await show(t, 'de', const Size(320, 568), 2);
      store.gate = Completer<bool>()..complete(false);
      await tap(t, l.syncIntervalTitle);
      await tap(t, l.syncIntervalOne);
      expect(find.text(l.devicesRequestNotSaved), findsOneWidget);
      expect(
        t.getRect(find.text(l.devicesRequestNotSaved)).bottom,
        lessThanOrEqualTo(t.getRect(find.byType(ListView)).bottom),
      );
      expect(find.semantics.byLabel(l.devicesRequestNotSaved), findsOne);
      expect(find.text(l.syncIntervalFive), findsOneWidget);
      expect(store.data['flutter.${Prefs.backgroundSyncKey}'], 300);
      await tap(t, l.syncIntervalTitle);
      await tap(t, l.syncIntervalOne);
      expect(app.backgroundSyncInterval.seconds, 61);
      expect(find.text(l.devicesRequestNotSaved), findsNothing);
      expect(find.semantics.byLabel(l.devicesRequestNotSaved), findsNothing);

      void checkSelection(String selected) {
        for (final label in [
          l.syncIntervalOne,
          l.syncIntervalFive,
          l.syncIntervalFifteen,
        ]) {
          final option = find.semantics.byLabel(label).evaluate().single;
          expect(
            option.flagsCollection.isSelected,
            label == selected ? ui.Tristate.isTrue : ui.Tristate.isFalse,
          );
        }
        expect(find.byIcon(LucideIcons.check), findsOneWidget);
        final row = find
            .ancestor(of: find.text(selected).last, matching: find.byType(Row))
            .first;
        expect(
          find.descendant(of: row, matching: find.byIcon(LucideIcons.check)),
          findsOneWidget,
        );
      }

      final slow = store.gate = Completer<bool>();
      await tap(t, l.syncIntervalTitle);
      await tap(t, l.syncIntervalFive);
      await tap(t, l.syncIntervalTitle);
      checkSelection(l.syncIntervalOne);
      slow.complete(true);
      await t.pumpAndSettle();
      await t.runAsync(() => pumpEventQueue());
      await t.pumpAndSettle();
      expect(store.data['flutter.${Prefs.backgroundSyncKey}'], 300);
      checkSelection(l.syncIntervalFive);
      await tap(t, l.actionCancel);
      expect(find.text(l.syncIntervalFive), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets(
    'no iOS prompt control on Android',
    (t) async {
      final l = await show(t, 'en', const Size(375, 667), 1);
      expect(find.text(l.syncIntervalTitle), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
}
