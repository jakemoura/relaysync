// The Watch receives a hand-written allowlist, even before a restored App
// Group snapshot is refreshed by Dart.
//
// Same shape as ios_ask_plist_test.dart: platform config asserted from Dart so
// a key added to WidgetService.push() and forgotten on the watch fails CI.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/widget/widget_service.dart';

void main() {
  test('iPhone exposes breathing but no workout or phone-step plugin', () {
    final runner = File('ios/Runner/AppDelegate.swift').readAsStringSync();
    expect(runner, contains('BreathingLiveActivityBridge.register('));
    expect(runner, contains('HealthAuthBridge.register('));
    expect(runner, contains('HealthKitRmssdWriter.register('));
    for (final plugin in ['LiveActivityBridge', 'PedometerBridge', 'HealthRouteBridge',
      'HealthKitSleepWriter']) {
      expect(RegExp('\\b$plugin\\.register\\(').hasMatch(runner), isFalse,
          reason: plugin);
    }
  });

  test('widget registration retains only factual glances', () {
    final bundle = File('ios/OpenStrapWidget/OpenStrapWidgetBundle.swift')
        .readAsStringSync();
    expect(bundle, isNot(contains('OpenStrapBreathingLiveActivity()')));
    expect(bundle, isNot(contains('OpenStrapWidget()')));
    expect(bundle, contains('OpenStrapVitalsWidget()'));
    expect(bundle, contains('OpenStrapBatteryWidget()'));
    expect(bundle, contains('OpenStrapOvernightWidget()'));
    expect(bundle, isNot(contains('OpenStrapWidgetLiveActivity()')));
    final live = File('ios/OpenStrapWidget/OpenStrapWidgetLiveActivity.swift')
        .readAsStringSync();
    expect(live, isNot(contains('EndSessionIntent')));
  });

  final bridge = File('ios/WatchBridge.swift').readAsStringSync();
  final metrics =
      File('ios/OpenStrapWatch Watch App/WatchMetrics.swift').readAsStringSync();

  // Every quoted string inside the four `private static let …Keys = [...]`.
  Set<String> mirrored() {
    final out = <String>{};
    final lists = RegExp(r'static let \w+Keys = \[([^\]]*)\]', multiLine: true);
    for (final m in lists.allMatches(bridge)) {
      out.addAll(RegExp(r'"([^"]+)"').allMatches(m.group(1)!).map((e) => e.group(1)!));
    }
    return out;
  }

  const watchNeeds = [
    'rhr', 'hrv', 'sleep_min', 'updated_at', 'has_data', 'overnight_why',
    'ring_sleep_tile_frac',
  ];
  final retired = [
    'readiness',
    'readiness_tier',
    'readiness_band',
    'coach_line',
    'sleep_need_min',
    'strain',
    for (final k in WidgetService.fingerprintKeyOrder)
      if (k.startsWith('ring_recovery_')) k,
  ];

  test('the watch bridge mirrors facts, not coaching or old recovery rings', () {
    final keys = mirrored();
    expect(keys.intersection(retired.toSet()), isEmpty);
    expect(bridge, contains('"vitals_only": true'));
    for (final k in watchNeeds) {
      expect(keys, contains(k), reason: '$k is written for the widgets but '
          'never reaches the watch');
    }
  });

  test('the watch ignores old score mode even before its first refresh', () {
    expect(metrics, contains('vitalsOnly: true'));
    for (final k in watchNeeds) {
      expect(metrics, contains('forKey: "$k"'),
          reason: 'WatchMetrics.load() never reads $k');
    }
  });
}
