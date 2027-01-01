import 'package:openstrap_analytics/onehz.dart'
    show Baselines, kMinDiffsPerRmssdWindow;

import '../data/day_label.dart' show dayLabelOf;
import '../data/local_repository.dart' show rmssdFromSessionEstimator;

/// Snapshot supplied by the exporter in the same read as the current result.
/// Use the actual sleep interval, including the offset second, not the day.
/// Group admitted decoded_rr rows by device_id, source and device_family
/// with COUNT(*) AS n. Include both skin_temp_c and skin_temp_cand on each
/// contributing decoded_onehz row. Never prefilter away conflicting owners.
class PrimaryNightEvidence {
  const PrimaryNightEvidence({
    required this.startMs,
    required this.endMs,
    required this.resultVersion,
    required this.seriesVersion,
    required this.seriesSource,
    required this.verifiedSleepProof,
    this.rrContributors = const [],
    this.temperatureContributors = const [],
  });

  final int startMs, endMs, resultVersion;
  final int? seriesVersion;
  final String? seriesSource;

  /// Recomputed from current inputs and candidate, not copied from the payload.
  final String? verifiedSleepProof;
  final Iterable<Map<String, Object?>> rrContributors, temperatureContributors;
}

/// One observed sleep interval. Null means unavailable, never a deletion.
class PrimaryMeasurements {
  const PrimaryMeasurements._({
    this.start,
    this.end,
    this.primaryRrVerified = false,
    this.rmssdMs,
    this.skinTemperatureC,
  });

  final DateTime? start;
  final DateTime? end;

  /// Independent of RMSSD availability. Keep using the existing SDNN selector.
  final bool primaryRrVerified;
  final double? rmssdMs;
  final double? skinTemperatureC;

  // Neither WHOOP decoder exposes a validated saturation percentage. The
  // dashboard's imported series and the Gen5 candidate byte are not sources.
  double? get oxygenPercent => null;

  // Neither stored RR column contains individual measured endpoints AND gaps.
  bool get heartbeatSeriesSupported => false;
}

/// The caller verifies the current wake, recording device and input ownership
/// across the entire night, not just the wake day's family or a saved edge.
/// This maps Edge's measured session aggregate, not individual five-minute
/// samples. No WHOOP beat series: beat_ts_ms models positions from an anchor
/// and does not preserve the original rejected slots or gap markers.
PrimaryMeasurements primaryMeasurements(
  Map<String, dynamic> bundle, {
  required String wakeDay,
  required DateTime now,
  required bool imported,
  required bool partial,
  required bool primaryNightVerified,
  required PrimaryNightEvidence? evidence,
}) {
  const absent = PrimaryMeasurements._();
  final source = bundle['sleep_source'];
  final family = bundle['device_family'];
  final flags = bundle['flags'];
  if (!primaryNightVerified ||
      evidence == null ||
      evidence.resultVersion <= 0 ||
      evidence.seriesVersion != evidence.resultVersion ||
      evidence.seriesSource != 'band' ||
      imported ||
      partial ||
      bundle['date'] != wakeDay ||
      (family != null && family != 'gen4' && family != 'gen5') ||
      (source != 'auto' &&
          source != 'auto_fallback' &&
          source != 'manual' &&
          source != 'confirmed') ||
      (bundle['source'] != null && bundle['source'] != 'band') ||
      (bundle.containsKey('device_id') && bundle['device_id'] != '') ||
      bundle['has_sleep'] == false ||
      bundle['device_night'] == true ||
      bundle['synthetic'] == true ||
      bundle['imported'] == true ||
      bundle['import_snapshot'] == true ||
      bundle['partial'] == true ||
      bundle['skipped'] == true ||
      bundle['health_sleep_disputed'] == true ||
      (flags is List &&
          (flags.contains('SLEEP_REJECTED') ||
              flags.contains('NO_SLEEP_DETECTED')))) {
    return absent;
  }

  // A confirmed edit is verified against the live override by the caller.
  // Automatic windows must also match the stored calculation's input revision.
  if (source == 'auto' || source == 'auto_fallback') {
    final proof = evidence.verifiedSleepProof;
    if (proof == null ||
        proof.isEmpty ||
        proof != bundle['health_sleep_proof']) {
      return absent;
    }
  }

  if (bundle case {
    'sleep': {
      'window': {'value': {'onset_ms': num from, 'offset_ms': num to}},
      'accounting': {'value': {'tst_sec': num asleep}},
    },
    'scalars': Map scalars,
  }) {
    if (!from.isFinite ||
        !to.isFinite ||
        from <= 0 ||
        to <= from ||
        to > now.millisecondsSinceEpoch ||
        from != evidence.startMs ||
        to != evidence.endMs ||
        to - from > Duration.millisecondsPerDay ||
        !asleep.isFinite ||
        asleep <= 0 ||
        // Edge counts the last sampled second in sleep accounting.
        asleep > (to - from) / 1000 + 1) {
      return absent;
    }
    final end = DateTime.fromMillisecondsSinceEpoch(to.toInt());
    if (dayLabelOf(end) != wakeDay) return absent;
    final clinical = bundle['clinical'];
    final session = clinical is Map ? clinical['rmssd_sleep_session'] : null;
    final coverage = bundle['coverage'];
    final beats = coverage is Map ? coverage['rr_beats'] : null;
    final primaryRr =
        beats is int && _primaryIntervals(evidence, beats, family);
    return PrimaryMeasurements._(
      start: DateTime.fromMillisecondsSinceEpoch(from.toInt()),
      end: end,
      primaryRrVerified: primaryRr,
      rmssdMs: primaryRr ? _sessionRmssd(session, scalars['rmssd']) : null,
      skinTemperatureC: family == 'gen4'
          ? null
          : primaryWristTemperature(evidence.temperatureContributors, scalars, coverage),
    );
  }
  return absent;
}

bool _primaryIntervals(
  PrimaryNightEvidence evidence,
  int beats,
  Object? dayFamily,
) {
  if (beats < kMinDiffsPerRmssdWindow + 1) return false;
  Object? family = dayFamily;
  var count = 0;
  for (final row in evidence.rrContributors) {
    if (row case {
      'device_id': '',
      'source': null,
      'device_family': String device,
      'n': int n,
    }) {
      if ((device != 'gen4' && device != 'gen5') ||
          (family != null && family != device) ||
          n <= 0) {
        return false;
      }
      family = device;
      count += n;
    } else {
      return false;
    }
  }
  return count == beats;
}

/// Validate the saved mean against the selected overnight rows. Both history
/// and delivery check ownership and the saved method before calling this.
double? primaryWristTemperature(
  Iterable<Map<String, Object?>> contributors,
  Map scalars,
  Object? coverage,
) {
  final raw = scalars['skin_temp_adc'];
  final fraction = scalars['skin_temp_coverage_frac'];
  if (raw is! num ||
      !raw.isFinite ||
      (fraction != null &&
          !(fraction is num && fraction > 0 && fraction <= 1))) {
    return null;
  }
  final limits = Baselines.skinTempCfg;
  var total = 0, count = 0;
  for (final row in contributors) {
    if (row case {
      'device_id': '',
      'source': null,
      'device_family': 'gen5',
      'skin_temp_cand': null,
      'skin_temp_c': num c,
    }) {
      if (!c.isFinite || c < limits.minVal || c > limits.maxVal) return null;
      total += (c * 100).round();
      count++;
    } else {
      return null;
    }
  }
  // Check the stored Edge mean against its input, never replace a missing
  // scalar. The pinned Gen5 path requires sixty samples and uses centi-C.
  if (count < 60 || total / count != raw) return null;
  final seconds = coverage is Map ? coverage['sleep_seconds'] : null;
  if (fraction is num &&
      seconds is int &&
      seconds > 0 &&
      ((count / seconds).clamp(0, 1) * 10000).round() / 10000 != fraction) {
    return null;
  }
  return raw / 100;
}

double? _sessionRmssd(Object? session, Object? scalar) {
  if (!rmssdFromSessionEstimator(session)) return null;
  if (session case {
    'value': num displayed,
    'confidence': num confidence,
    'windows': int windows,
    'inputs_used': ['rr_sleep_window'],
  }) {
    // Edge stores the envelope to one decimal, but the scalar at full precision.
    if (scalar is num &&
        scalar > 0 &&
        (scalar * 10).isFinite &&
        confidence > 0 &&
        confidence <= 1 &&
        windows > 0 &&
        displayed == (scalar * 10).round() / 10) {
      return scalar.toDouble();
    }
  }
  return null;
}
