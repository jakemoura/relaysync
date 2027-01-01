import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/onboarding/welcome.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

class _ChoiceStore extends InMemorySharedPreferencesStore {
  _ChoiceStore() : super.empty();

  final first = Completer<bool>();
  int writes = 0;

  @override
  Future<bool> setValue(String type, String key, Object value) {
    if (key == 'flutter.onboarding_choice' && ++writes == 1) {
      return first.future;
    }
    return super.setValue(type, key, value);
  }
}

void main() {
  for (final failure in ['channel error', 'refusal']) {
    testWidgets('welcome retries one failed choice after $failure', (t) async {
      final original = SharedPreferencesStorePlatform.instance;
      final store = _ChoiceStore();
      SharedPreferencesStorePlatform.instance = store;
      SharedPreferences.resetStatic();
      addTearDown(() {
        SharedPreferencesStorePlatform.instance = original;
        SharedPreferences.resetStatic();
        t.view.reset();
        t.platformDispatcher.clearTextScaleFactorTestValue();
      });
      await Prefs.reload();
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('unrelated', 'kept');
      final app = AppState.forTesting()..initialized = true;
      addTearDown(app.dispose);
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(375, 667);
      t.platformDispatcher.textScaleFactorTestValue = 1.6;
      await t.pumpWidget(ChangeNotifierProvider.value(
        value: app,
        child: MaterialApp(
          locale: const Locale('es'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Consumer<AppState>(
            builder: (_, state, _) => state.route == AppRoute.welcome
                ? const WelcomeScreen()
                : const SizedBox.shrink(),
          ),
        ),
      ));
      await t.pumpAndSettle();
      final l = AppLocalizations.of(t.element(find.byType(WelcomeScreen)))!;
      final setup = find.text(l.welcomeSetUpMyBand);
      await t.ensureVisible(setup);
      await t.pumpAndSettle();
      expect(setup.hitTestable(), findsOneWidget);
      await t.tap(setup);
      await t.tap(setup);
      await t.pump();
      expect(store.writes, 1);
      expect(app.route, AppRoute.welcome);
      if (failure == 'channel error') {
        store.first.completeError(PlatformException(code: 'channel-error'));
      } else {
        store.first.complete(false);
      }
      await t.pumpAndSettle();
      await t.pump(const Duration(seconds: 15));
      expect(t.takeException(), isNull);
      expect(app.route, AppRoute.welcome);
      expect(app.onboardChoice, isNull);
      expect(prefs.getString('onboarding_choice'), isNull);
      final retry = find.text(l.wellnessCouldNotSave);
      expect(retry.hitTestable(), findsOneWidget);
      final announcement = find.semantics.byLabel(l.wellnessCouldNotSave);
      expect(announcement, findsOneWidget);
      expect(
        announcement.evaluate().single,
        isSemantics(
          label: l.wellnessCouldNotSave,
          isLiveRegion: true,
          isButton: true,
          isEnabled: true,
          hasTapAction: true,
        ),
      );
      if (failure == 'channel error') {
        t.semantics.tap(announcement);
      } else {
        await t.tap(retry);
      }
      await t.pumpAndSettle();
      expect(announcement, findsNothing);
      expect(find.byType(WelcomeScreen), findsNothing);
      expect(store.writes, 2);
      expect(app.route, AppRoute.pairing);
      SharedPreferences.resetStatic();
      final restored = await SharedPreferences.getInstance();
      expect(restored.getString('onboarding_choice'), 'new');
      expect(restored.getString('unrelated'), 'kept');
      expect(app.healthSyncEnabled || app.phoneStepsEnabled, isFalse);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  }
}
