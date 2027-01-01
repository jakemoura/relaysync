import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/units_controller.dart';
import 'package:openstrap_edge/ui2/onboarding/profile_setup.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('imperial and metric drafts survive repeated toggles and a refused save', (t) async {
    SharedPreferences.setMockInitialValues({});
    final units = await UnitsController.bootstrap();
    expect(units.isImperial, isTrue);
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 1600);
    addTearDown(t.view.reset);
    const initial = {'sex': 'f', 'height_cm': 171.2345, 'weight_kg': 65.4321};
    final attempts = <Map<String, dynamic>>[];
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: ProfileSetupView(
          bevel: true,
          units: units,
          initial: initial,
          onSave: (fields) async {
            attempts.add(fields);
            if (attempts.length == 1) throw StateError('refused');
          },
        ),
      ),
    );
    await t.pumpAndSettle();
    Future<void> tap(String label) async {
      await t.tap(find.textContaining(label));
      await t.pumpAndSettle();
    }

    await tap('Metric');
    await tap('Imperial');
    await tap('Continue');
    expect(attempts.single, initial);
    final fields = find.byType(TextField);
    await t.enterText(fields.at(0), '34');
    await t.enterText(fields.at(1), '5');
    await t.enterText(fields.at(2), '9.25');
    await t.enterText(fields.at(3), '151,75');
    await tap('Metric');
    expect(find.text('175.9'), findsOneWidget);
    await t.enterText(fields.at(2), '68,35');
    await tap('Imperial');
    expect(find.text('9.25'), findsOneWidget);
    await tap('Metric');
    expect(find.text('68.35'), findsOneWidget);
    await tap('Continue');
    expect(attempts.length, 2);
    expect(attempts.last['height_cm'], closeTo(69.25 * 2.54, 1e-9));
    expect(attempts.last['weight_kg'], 68.35);
    expect(attempts.last['age'], 34);
    expect((await UnitsController.bootstrap()).system, UnitSystem.metric);
  });
}
