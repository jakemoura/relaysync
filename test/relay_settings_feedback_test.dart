import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart'
    show RenderParagraph, RenderRepaintBoundary;
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/units_controller.dart';
import 'package:openstrap_edge/ui2/profile/relay_settings.dart';
import 'package:openstrap_edge/ui2/screens/relay_home.dart';
import 'package:openstrap_edge/ui2/screens/signal.dart' show SignalBar;
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/link.dart' show LinkDelegate;
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

import 'support/bundled_fonts.dart';

const _issues = 'https://github.com/jakemoura/relaysync/issues';

class _SettingsApp extends AppState {
  _SettingsApp() : super.forTesting();

  @override
  String get healthStoreName => defaultTargetPlatform == TargetPlatform.iOS
      ? 'Apple Health'
      : super.healthStoreName;
}

class _Launcher extends UrlLauncherPlatform {
  final calls = <(String, PreferredLaunchMode)>[];
  final refused = Completer<bool>();
  final stale = Completer<bool>();

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    calls.add((url, options.mode));
    return switch (calls.length) {
      1 => throw Exception('No handler'),
      2 => refused.future,
      3 => stale.future,
      _ => true,
    };
  }
}

Future<void> _capture(WidgetTester t, String name) async {
  const output = String.fromEnvironment('FEEDBACK_RENDERS');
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
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
    app = _SettingsApp()..initialized = true;
  });
  tearDown(() => app.dispose());

  Future<AppLocalizations> showSettings(
    WidgetTester t, {
    String lang = 'en',
    Brightness brightness = Brightness.dark,
    Size size = const Size(375, 667),
    double scale = 1,
    bool shell = false,
    Future<bool> Function(Uri)? launch,
  }) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = size;
    t.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pumpWidget(
      RepaintBoundary(
        key: const Key('capture'),
        child: MultiProvider(
          providers: [
            ChangeNotifierProvider.value(value: app),
            if (shell)
              ChangeNotifierProvider(
                create: (_) => UnitsController.seed(UnitSystem.metric),
              ),
          ],
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            locale: Locale(lang),
            theme: buildTheme(brightness),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: shell
                ? const RelayHome()
                : RelaySettings(openExternalUrl: launch),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    if (shell) {
      t.state<RelayHomeState>(find.byType(RelayHome)).showSettings();
      await t.pumpAndSettle();
    }
    final l = AppLocalizations.of(t.element(find.byType(RelaySettings)))!;
    expect(l.localeName, lang);
    await t.scrollUntilVisible(
      find.text(l.settingsGroupFeedback),
      200,
      scrollable: find
          .descendant(
            of: find.byType(RelaySettings),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await t.pumpAndSettle();
    return l;
  }

  for (final lang in ['en', 'de']) {
    final brightness = lang == 'de' ? Brightness.light : Brightness.dark;
    testWidgets(
      '$lang RelayHome keeps launch failures above SignalBar and retries',
      (t) async {
        final previous = UrlLauncherPlatform.instance;
        final launcher = _Launcher();
        UrlLauncherPlatform.instance = launcher;
        addTearDown(() => UrlLauncherPlatform.instance = previous);
        final l = await showSettings(
          t,
          lang: lang,
          brightness: brightness,
          size: const Size(320, 568),
          scale: 2,
          shell: true,
        );
        final title = find.text(l.settingsReportIssueRowTitle);
        final sub = find.text(l.relayFeedbackSub);
        final error = find.text(l.relayFeedbackOpenFailed);
        final alert = find.semantics.byLabel(l.relayFeedbackOpenFailed);
        final scroll = Scrollable.of(t.element(title)).position;
        scroll.jumpTo(scroll.maxScrollExtent);
        await t.pumpAndSettle();
        final bar = t.getRect(find.byType(SignalBar));
        final top = t
            .getTopLeft(
              find.ancestor(of: title, matching: find.byType(ListView)),
            )
            .dy;
        void visible(Finder text) {
          expect(
            t.renderObject<RenderParagraph>(text).didExceedMaxLines,
            isFalse,
          );
          final rect = t.getRect(text);
          expect(rect.top, greaterThanOrEqualTo(top));
          expect(rect.bottom, lessThanOrEqualTo(bar.top));
          expect(text.hitTestable(at: const Alignment(0, .95)), findsOneWidget);
        }

        Future<void> tap() async {
          await t.tap(sub);
          await t.pumpAndSettle();
        }

        final name = 'shell-$lang-${brightness.name}-320-2.0';
        final capture = defaultTargetPlatform == TargetPlatform.iOS;
        visible(title);
        visible(sub);
        if (capture) await _capture(t, name);
        for (var attempt = 1; attempt <= 2; attempt++) {
          await tap();
          expect(launcher.calls, hasLength(attempt));
          if (attempt == 2) {
            expect(error, findsNothing);
            expect(alert, findsNothing);
            launcher.refused.complete(false);
            await t.pumpAndSettle();
          }
          visible(error);
          visible(title);
          visible(sub);
          expect(alert.evaluate().single.flagsCollection.isLiveRegion, isTrue);
          debugPrint(
            '$name attempt $attempt: error bottom ${t.getRect(error).bottom}, '
            'SignalBar top ${bar.top}',
          );
          if (capture && attempt == 1) await _capture(t, '$name-error');
        }
        await tap();
        expect(error, findsNothing);
        expect(alert, findsNothing);
        await tap();
        launcher.stale.complete(false);
        await t.pumpAndSettle();
        expect(error, findsNothing);
        expect(alert, findsNothing);
        expect(
          launcher.calls,
          List.filled(4, (_issues, PreferredLaunchMode.externalApplication)),
        );
      },
      variant: const TargetPlatformVariant({
        TargetPlatform.iOS,
        TargetPlatform.android,
      }),
    );
  }

  testWidgets('retry clears a throw and ignores an older failure', (t) async {
    final stale = Completer<bool>();
    final retry = Completer<bool>();
    final calls = <Uri>[];
    final l = await showSettings(
      t,
      launch: (uri) {
        calls.add(uri);
        return switch (calls.length) {
          1 => stale.future,
          2 => throw Exception('No handler'),
          _ => retry.future,
        };
      },
    );
    final error = find.text(l.relayFeedbackOpenFailed);
    Future<void> tap() async {
      await t.tap(find.text(l.settingsReportIssueRowTitle));
      await t.pumpAndSettle();
    }

    await tap();
    await tap();
    expect(error, findsOneWidget);
    await tap();
    expect(error, findsNothing);
    retry.complete(true);
    await t.pumpAndSettle();
    stale.complete(false);
    await t.pumpAndSettle();
    expect(calls, List.filled(3, Uri.parse(_issues)));
    expect(error, findsNothing);
    expect(find.semantics.byLabel(l.relayFeedbackOpenFailed), findsNothing);
  });

  for (final (lang, size, scale) in [
    ('en', const Size(375, 667), 1.0),
    ('de', const Size(375, 667), 1.0),
    for (final locale in AppLocalizations.supportedLocales)
      (locale.languageCode, const Size(320, 568), 2.0),
  ]) {
    final brightness = lang == 'de' ? Brightness.light : Brightness.dark;
    final name = '$lang-${brightness.name}-${size.width.toInt()}-$scale';
    testWidgets(
      '$name: external feedback and visible failure',
      (t) async {
        final l = await showSettings(
          t,
          lang: lang,
          brightness: brightness,
          size: size,
          scale: scale,
          launch: (_) async => false,
        );
        final viewport = t.getRect(find.byType(ListView));
        void checkText(String label) {
          final text = find.text(label);
          expect(
            t.renderObject<RenderParagraph>(text).didExceedMaxLines,
            isFalse,
          );
          expect(t.getRect(text).top, greaterThanOrEqualTo(viewport.top));
          expect(t.getRect(text).bottom, lessThanOrEqualTo(viewport.bottom));
        }

        checkText(l.settingsGroupFeedback);
        checkText(l.settingsReportIssueRowTitle);
        checkText(l.relayFeedbackSub);
        expect(find.byIcon(LucideIcons.arrowUpRight), findsOneWidget);
        final title = l.settingsReportIssueRowTitle;
        final node = find.semantics
            .byLabel(RegExp(RegExp.escape(title)))
            .evaluate()
            .single;
        expect(
          node.label,
          '$title. ${l.relayFeedbackSub}. ${l.rowOpensOutsideApp}',
        );
        expect(
          node.getSemanticsData().hasAction(ui.SemanticsAction.tap),
          isTrue,
        );
        expect(node.rect.shortestSide, greaterThanOrEqualTo(44));
        final capture =
            defaultTargetPlatform == TargetPlatform.iOS &&
            (lang == 'en' || lang == 'de');
        if (capture) await _capture(t, name);
        await t.tap(find.text(title));
        await t.pumpAndSettle();
        checkText(l.relayFeedbackOpenFailed);
        final alert = find.semantics
            .byLabel(l.relayFeedbackOpenFailed)
            .evaluate()
            .single;
        expect(alert.flagsCollection.isLiveRegion, isTrue);
        if (scale == 2 && capture) {
          await _capture(t, '$name-error');
        }
      },
      variant: TargetPlatformVariant({
        TargetPlatform.iOS,
        if (lang == 'en' || lang == 'de') TargetPlatform.android,
      }),
    );
  }
}
