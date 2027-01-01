// A wearable-only install has no band: the band's own rows (its alarm, the
// zone-alert buzz, double-tap, step calibration) would open screens that can
// only say "the band is not connected". With a band they show as before.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/health/health_export.dart' show HealthLinkState;
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/profile/settings.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

Future<void> _pump(WidgetTester t, {required bool hasBand}) async {
  // Tall enough that the lazy list builds every group.
  t.view.physicalSize = const Size(390 * 3, 3000 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(MaterialApp(
    theme: buildTheme(Brightness.light),
    home: MoreSettingsView(
        units: 'Metric', appearance: 'Dark', phoneSteps: true, hasBand: hasBand,
        zoneAlertEnabled: true),
  ));
  await t.pump();
}

void main() {
  testWidgets('iPhone keeps strap controls without phone or workout actions',
      (t) async {
    await _pump(t, hasBand: true);
    for (final row in ['HR zone alert', 'Target zone', 'Workouts', 'Steps',
      'Step calibration', 'Map on workouts', 'Crash reports', 'Report an issue',
      'Something went wrong?']) {
      expect(find.text(row), findsNothing, reason: row);
    }
    for (final row in ['Alarm', 'Double-tap', 'Heart rate alert']) {
      expect(find.text(row), findsOneWidget, reason: row);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('iPhone Health status describes selected readings, not workouts',
      (t) async {
    await _pump(t, hasBand: true);
    final context = t.element(find.byType(MoreSettingsView));
    final copy = healthSyncSub(context, true, HealthLinkState.ready, 'Apple Health');
    expect(copy, isNot(contains('workouts')));
    expect(copy, contains('Each data type needs your permission.'));
    expect(copy, contains('Heart and breathing readings and strap steps can sync throughout the day.'));
    expect(copy, contains('Sleep stages can sync after RelaySync confirms '
        'your wake-up time and sleep data.'));
    expect(copy, contains('Energy is optional.'));
    expect(healthStoreSub(context, true, HealthLinkState.ready, 'Apple Health', const {}),
        copy);
    expect(healthSyncSub(context, true, HealthLinkState.needsPermission, 'Apple Health'),
        contains('No confirmed write access'));
    expect(healthSyncSub(context, false, HealthLinkState.ready, 'Apple Health'),
        contains('Off'));
    await t.pumpWidget(MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Builder(builder: (c) => Text(
        healthSyncSub(c, true, HealthLinkState.ready, 'Apple Health'),
      )),
    ));
    await t.pumpAndSettle();
    expect(find.text(copy), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('no band: none of the band-only rows', (t) async {
    await _pump(t, hasBand: false);
    for (final row in ['Alarm', 'HR zone alert', 'Double-tap', 'Step calibration']) {
      expect(find.text(row, skipOffstage: false), findsNothing, reason: row);
    }
  });

  testWidgets('a band: the band rows are there', (t) async {
    await _pump(t, hasBand: true);
    for (final row in ['Alarm', 'HR zone alert', 'Double-tap', 'Step calibration']) {
      expect(find.text(row, skipOffstage: false), findsOneWidget, reason: row);
    }
  });
}
