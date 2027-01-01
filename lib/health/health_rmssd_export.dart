// HealthKit RMSSD authorization (iOS 27+). Both sampled HRV types are
// delivered by HealthAuthBridge, never by the former per-night channel.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class HealthKitRmssdWriter {
  HealthKitRmssdWriter({
    this.channel = const MethodChannel('openstrap/healthkit_rmssd'),
  });

  final MethodChannel channel;

  /// The native answer, or 'unsupported' where no native writer is
  /// registered (a non-iOS host), or 'failed' on an error or a call that
  /// never answers.
  /// A null [timeout] waits for the answer: for the permission sheet, which
  /// is paced by the user and always answered.
  Future<String> _call(
    String method, {
    Duration? timeout = const Duration(seconds: 30),
  }) async {
    try {
      final answer = channel.invokeMethod<String>(method);
      return await (timeout == null ? answer : answer.timeout(timeout)) ??
          'failed';
    } on MissingPluginException {
      return 'unsupported';
    } on TimeoutException catch (e) {
      debugPrint('[health] rmssd $method: $e');
      return 'failed';
    } on PlatformException catch (e) {
      debugPrint('[health] rmssd $method: $e');
      return 'failed';
    }
  }

  /// The write grant as HealthKit reports it: 'authorized', 'denied',
  /// 'notDetermined', or 'unsupported'. Never prompts.
  Future<String> status() => _call('status');

  /// Shows the HealthKit sheet while the type is undecided, and completes
  /// when the user answers. Only called for an acknowledged opt-in.
  Future<String> requestAuthorization() =>
      _call('requestAuthorization', timeout: null);
}
