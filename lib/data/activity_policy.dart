import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;

// A restored preference or alternate UI theme must not enable these on iPhone.
bool get strapActivityOnly =>
    Platform.isIOS || defaultTargetPlatform == TargetPlatform.iOS;

void requireWorkoutSupport() {
  if (strapActivityOnly) throw UnsupportedError('Apple Watch manages workouts.');
}

/// A scalar alone can be a restored phone total, even on a Gen5 day.
int? strapDaySteps(Map<String, dynamic>? bundle) {
  final block = bundle?['steps'];
  if (block is! Map ||
      block['source'] != 'strap_counter' ||
      block['counter_calibration'] != null) {
    return null;
  }
  final value = block['value'];
  if (value is! int || value < 0 ||
      block['band_measured'] is! int || value != block['band_measured']) {
    return null;
  }
  final sources = block['by_source'];
  if (sources != null && (sources is! Map || sources.length != 1 ||
      sources['strap_counter'] is! int || sources['strap_counter'] != value)) {
    return null;
  }
  if (value == 0) {
    final coverage = block['counter_coverage'];
    final spans = block['spans'];
    if (coverage is! Map || spans is! List || spans.isNotEmpty) return null;
    final samples = coverage['samples'];
    final dropped = coverage['dropped_boundaries'];
    if (samples is! int || dropped is! int ||
        dropped < 0 || samples <= dropped + 1) {
      return null;
    }
  }
  return value;
}
