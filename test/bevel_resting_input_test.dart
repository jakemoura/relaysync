import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/units_controller.dart';
import 'package:openstrap_edge/ui2/screens/bevel_dashboard.dart';

void main() {
  testWidgets('resting energy displays independently of sleep, HR, steps and active energy', (
    t,
  ) async {
    final units = UnitsController.seed(UnitSystem.imperial);
    for (final (input, expected) in const [
      (482.7, '483 kcal'),
      (0, '0 kcal'),
      (null, 'No reading'),
    ]) {
      await t.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: BevelDashboard(
            units: units,
            connected: false,
            warnings: const [],
            readings: {BevelMetric.restingKcal: input},
            onSettings: () {},
            onAlarm: () {},
            loadHistory: (_) async => [],
          ),
        ),
      );
      await t.pumpAndSettle();
      final resting = find.byKey(const ValueKey(BevelMetric.restingKcal));
      expect(find.descendant(of: resting, matching: find.text(expected)), findsOneWidget);
      expect(
        find.descendant(of: resting, matching: find.textContaining('Estimated')),
        findsOneWidget,
      );
      final active = find.byKey(const ValueKey(BevelMetric.activeKcal));
      expect(find.descendant(of: active, matching: find.text('No reading')), findsOneWidget);
    }
  });
}
