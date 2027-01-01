import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/units_controller.dart';
import 'package:openstrap_edge/ui2/onboarding/profile_setup.dart';
import 'package:openstrap_edge/ui2/pairing/pair_band_view.dart';
import 'package:openstrap_edge/ui2/profile/data.dart';
import 'package:openstrap_edge/ui2/profile/relay_settings.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'backup/backup_support.dart';
import 'support/bundled_fonts.dart';

void main() {
  testWidgets('Backup only offers a private 1.x export when the store exists', (t) async {
    final env = (await t.runAsync(() => BackupEnv.create('legacy_export_fixture.db')))!;
    addTearDown(env.dispose);
    await t.runAsync(loadFonts);
    final app = AppState.forTesting();
    addTearDown(app.dispose);
    Future<void> open() async {
      await t.pumpWidget(ChangeNotifierProvider.value(
        value: app,
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const DataScreen(section: DataSection.backup),
        ),
      ));
      await t.pumpAndSettle();
      final lookup = t.widget<FutureBuilder<bool>>(find.byType(FutureBuilder<bool>)).future!;
      var finished = false;
      lookup.then((_) => finished = true);
      for (var i = 0; i < 100 && !finished; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await t.pump();
      }
      expect(finished, isTrue);
      await t.pumpAndSettle();
    }

    await open();
    expect(find.text('Export 1.x data'), findsNothing);
    expect(find.text('Export'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
    final old = File('${env.docs.path}/whoop_bevel_sync.sqlite');
    await t.runAsync(() => old.writeAsString('synthetic'));
    await open();
    await t.tap(find.text('Export 1.x data'));
    // The screen's progress indicator stays active behind the prompt.
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    expect(find.text('Choose a passphrase'), findsOneWidget);
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    expect(find.text('Export 1.x data'), findsOneWidget);
    expect(old.readAsStringSync(), 'synthetic');
    expect(Directory('${env.root.path}/tmp').listSync(), isEmpty);
    expect(app.healthSyncEnabled, isFalse);
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets(
    'Settings keeps units inside Edit profile and hides legacy preferences',
    (t) async {
      await t.runAsync(loadFonts);
      SharedPreferences.setMockInitialValues({
        Prefs.devMode: true,
        'coach_use_apple': true,
        'units_system': 'imperial',
        'wbs.directHistoryConfirmed': true,
        'untouched': 'kept',
      });
      await Prefs.reload();
      final app = AppState.forTesting()..initialized = true;
      final units = await UnitsController.bootstrap();
      addTearDown(app.dispose);
      addTearDown(units.dispose);
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(375, 667);
      t.platformDispatcher.textScaleFactorTestValue = 1.6;
      addTearDown(t.view.reset);
      addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
      await t.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<AppState>.value(value: app),
            ChangeNotifierProvider<UnitsController>.value(value: units),
          ],
          child: MaterialApp(
            theme: buildTheme(Brightness.dark),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const RelaySettings(),
          ),
        ),
      );
      await t.pumpAndSettle();
      final l = AppLocalizations.of(t.element(find.byType(RelaySettings)))!;
      Future<void> open(Finder row) async {
        await t.scrollUntilVisible(
          row,
          120,
          scrollable: find.byType(Scrollable).first,
        );
        await t.pumpAndSettle();
        await t.tap(row);
        await t.pumpAndSettle();
      }

      expect(find.byType(BevelUnitsPicker), findsNothing);
      await open(find.text(l.profileEditProfile));
      final editor = t.widget<ProfileSetupScreen>(
        find.byType(ProfileSetupScreen),
      );
      expect(editor.editing && editor.bevel, isTrue);
      await open(find.textContaining(l.settingsUnitsMetric));
      expect(find.byType(BevelUnitsPicker), findsOneWidget);
      expect(find.text('${l.profileSetupWeightLabel} (kg)'), findsOneWidget);
      expect(units.isImperial, isFalse);
      expect((await UnitsController.bootstrap()).isImperial, isFalse);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(find.byType(BevelUnitsPicker), findsNothing);
      expect(
        find.textContaining(
          RegExp('coach|goal|training|cycle|developer', caseSensitive: false),
        ),
        findsNothing,
      );
      await open(find.text(l.devicesPairABand));
      expect(find.byType(PairBandView), findsNothing);
      expect(find.textContaining('Companion App Mode'), findsOneWidget);
      expect(find.textContaining('5.0'), findsOneWidget);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(find.byType(PairBandView), findsNothing);
      await open(find.text(l.devicesPairABand));
      await open(find.text(l.actionContinue));
      expect(find.byType(PairBandView), findsOneWidget);
      expect(find.text(l.pairWhoopRowLine), findsNothing);
      expect(find.text(l.pairingSkipForNow), findsNothing);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      await open(find.text(l.dataImportTitle));
      expect(find.byType(DataScreen), findsOneWidget);
      expect(find.text(l.dataImportFile), findsOneWidget);
      expect(find.text(l.settingsImportFoodCsvRowTitle), findsNothing);
      expect(find.text(l.dataFromYourPhone), findsNothing);
      expect(app.healthSyncEnabled, isFalse);
      expect(
        (await SharedPreferences.getInstance()).getString('untouched'),
        'kept',
      );
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );
}
