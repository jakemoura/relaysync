import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/gestures/device_action.dart';
import 'package:openstrap_edge/gestures/gesture_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _ch = MethodChannel('openstrap/device_actions');

void _native(Future<Object?> Function(MethodCall) h) =>
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_ch, h);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(_ch, null));

  test('iPhone rejects restored workout gestures even without native capabilities', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    SharedPreferences.setMockInitialValues({'gesture_double_tap': 'workout_toggle'});
    _native((_) async => throw PlatformException(code: 'offline'));
    final s = GestureSettings();
    await s.bootstrap();
    expect(s.doubleTap, DeviceAction.none);
    expect(s.supported, isNot(contains(DeviceAction.workoutToggle)));
    expect(s.supported, contains(DeviceAction.logWater));
    await s.setDoubleTap(DeviceAction.logWater);
    await s.setDoubleTap(DeviceAction.workoutToggle);
    expect(s.doubleTap, DeviceAction.logWater);
    await s.bootstrap();
    expect(s.doubleTap, DeviceAction.logWater);
  });

  test('failed capability query keeps the saved native mapping', () async {
    SharedPreferences.setMockInitialValues({'gesture_double_tap': 'torch'});
    _native((_) async => throw PlatformException(code: 'boom'));
    final s = GestureSettings();
    await s.bootstrap();
    expect(s.doubleTap, DeviceAction.torch);
    expect((await SharedPreferences.getInstance()).getString('gesture_double_tap'), 'torch');
    expect(s.supported, contains(DeviceAction.torch));
  });

  test('a successful answer that lacks the saved action still resets it', () async {
    SharedPreferences.setMockInitialValues({'gesture_double_tap': 'torch'});
    _native((_) async => <String>['ringPhone']);
    final s = GestureSettings();
    await s.bootstrap();
    expect(s.doubleTap, DeviceAction.none);
    expect((await SharedPreferences.getInstance()).getString('gesture_double_tap'), 'none');
  });
}
