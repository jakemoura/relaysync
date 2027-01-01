import 'dart:typed_data';

import 'package:openstrap_analytics/onehz.dart';

/// Select before checking proof. An invalid quiet result is a refusal, not
/// permission to substitute the index. Only pre-window bundles use clinical HRV.
({String key, num value})? selectedSleepSdnn(Map<String, dynamic> bundle) {
  final scalars = bundle['scalars'];
  if (scalars is Map &&
      (scalars.containsKey('sdnn_window') || scalars.containsKey('sdnn_quiet'))) {
    final index = scalars['sdnn_window'];
    if (index is! num || !index.isFinite || index <= 0) return null;
    final quiet = scalars['sdnn_quiet'];
    if (quiet == null) return (key: 'sdnn_window', value: index);
    if (quiet is! num || !quiet.isFinite || quiet <= 0) return null;
    return (key: 'sdnn_quiet', value: quiet);
  }
  if (bundle case {
    'clinical': {'hrv_time': {'value': {'sdnn_index_ms': num index}}},
  }) {
    if (index.isFinite && index > 0) return (key: 'sdnn_index_ms', value: index);
  }
  return null;
}

/// Scan before splitting into windows. One second of clock quantization
/// belongs to the whole run, not to each side of a window boundary.
Uint8List overcountedBeats(List<double> beats, List<double> timesMs) {
  final suspect = Uint8List(beats.length);
  const tolerance = kRrCoverageCeiling * 1000;
  bool contiguous(double rr, double gap) =>
      rr >= 300 && rr <= 2000 && gap >= 0 && gap <= rr + 1000;
  var excess = 0.0;
  var start = 1;
  for (var i = 1; i < beats.length; i++) {
    final gap = timesMs[i] - timesMs[i - 1];
    final rr = beats[i];
    excess += rr - kRrCoverageCeiling * gap;
    if (!contiguous(rr, gap) || excess <= 0) {
      start = i + 1;
      excess = 0;
      continue;
    }
    // Keep the clock allowance consumed, but don't carry excess from
    // already rejected beats into an otherwise clean neighboring window.
    if (excess > tolerance) {
      suspect.fillRange(start, i + 1, 1);
      start = i + 1;
      excess = tolerance;
    }
  }
  if (!suspect.contains(1)) return suspect;

  // A run can include a legitimate pair at either edge. Localize the
  // conflict from both directions: an ordered run of beat ends rounded to
  // seconds can gain less than one second on its recorded clock. Remove
  // only the offending interval from this accounting, never from the data.
  final affected = Uint8List(beats.length);
  void locate(int first, int limit, int step) {
    var lead = 0.0;
    for (var i = first; i != limit; i += step) {
      final gap = timesMs[i] - timesMs[i - 1];
      final rr = beats[i];
      lead += rr - gap;
      if (!contiguous(rr, gap) || lead <= 0) {
        lead = 0;
      } else if (lead >= 1000) {
        if (suspect[i] != 0) affected[i] = 1;
        lead = lead > rr ? lead - rr : 0;
      }
    }
  }

  locate(1, beats.length, 1);
  locate(beats.length - 1, 0, -1);
  return affected;
}

/// Require both elapsed time and beat support, not just a count. The 90%
/// minimum is RelaySync's screening rule, not a published WHOOP threshold.
bool supportedBeatWindow(
  List<double> beats,
  List<double> timesMs,
  int lo,
  int hi,
  int widthMs, {
  int minBeats = kMinDiffsPerRmssdWindow + 1,
  Uint8List? overcounted,
}) {
  if (beats.length != timesMs.length || hi - lo < minBeats) return false;
  final span = timesMs[hi - 1] - timesMs[lo] + beats[lo];
  if (span < widthMs * 0.9) return false;
  final affected = overcounted ?? overcountedBeats(beats, timesMs);
  var banked = 0.0;
  for (var i = lo; i < hi; i++) {
    final rr = beats[i];
    if (affected[i] != 0 || !rr.isFinite || rr < 300 || rr > 2000) return false;
    // Edge permits up to one second of timestamp quantization.
    if (i > lo) {
      final gap = timesMs[i] - timesMs[i - 1];
      if (!gap.isFinite || gap < 0 || gap > rr + 1000) return false;
    }
    banked += rr;
  }
  return banked >= widthMs * 0.9 && banked <= kRrCoverageCeiling * span;
}

/// Quiet SDNN is separate from Recovery HRV. Use full clock minutes inside
/// Deep sleep, so changes of heart rate between stages don't inflate SDNN.
double? quietSleepSdnn(
  List<double> nn,
  List<double> timesMs, {
  required double originMs,
  required int startSec,
  required int endSec,
  required List<String> stages,
}) {
  const minuteMs = 60000;
  const minimumMinutes = 20;
  if (startSec <= 0 ||
      endSec <= startSec ||
      !originMs.isFinite ||
      nn.length != timesMs.length ||
      stages.length < minimumMinutes * 60 ||
      nn.any((v) => !v.isFinite || v <= 0) ||
      hasRegressingBeatTimes(timesMs)) {
    return null;
  }
  final buckets = <int, List<double>>{};
  final affected = overcountedBeats(nn, timesMs);
  var usable = 0;
  for (var lo = 0, hi = 0; lo < nn.length; lo = hi) {
    final time = originMs + timesMs[lo];
    if (!time.isFinite) return null;
    final minute = (time / minuteMs).floor();
    final end = (minute + 1) * minuteMs;
    hi = lo + 1;
    while (hi < nn.length && originMs + timesMs[hi] < end) {
      hi++;
    }
    final offset = minute * 60 - startSec;
    if (offset < 0 ||
        offset + 60 > stages.length ||
        end > endSec * 1000 ||
        !stages.getRange(offset, offset + 60).every((s) => s == 'deep') ||
        !supportedBeatWindow(
          nn,
          timesMs,
          lo,
          hi,
          minuteMs,
          overcounted: affected,
        )) {
      continue;
    }
    (buckets[minute ~/ 5] ??= []).add(stddev(nn.sublist(lo, hi))!);
    usable++;
  }
  if (usable < minimumMinutes) return null;
  return mean([for (final bucket in buckets.values) median(bucket)!]);
}

/// WHOOP describes five-minute windows every 30 seconds, with extra weight
/// for deep and later sleep. The coefficients here are RelaySync's estimate.
/// https://www.community.whoop.com/t/hrv-extreme-spikes/6472/31
Metric<SessionRmssd> recoveryRmssd(
  List<double> rrMs,
  List<double> timesMs, {
  required int startSec,
  required int endSec,
  required List<String> stages,
}) {
  final session = sleepSessionRmssdDetail(
    rrMs,
    timesMs,
    startSec: startSec,
    endSec: endSec,
  );
  // Retain Edge's whole-session quality gate and unstaged-night behavior.
  final detail = session.value;
  if (detail == null || stages.isEmpty) return session;

  const width = 300;
  const step = 30;
  final duration = endSec - startSec;
  final affected = overcountedBeats(rrMs, timesMs);
  var lo = 0, hi = 0;
  var windows = 0;
  var total = 0.0, weights = 0.0;
  for (
    var offset = 0;
    offset + width <= duration && offset + width <= stages.length;
    offset += step
  ) {
    final start = startSec + offset;
    final end = start + width;
    while (lo < timesMs.length && timesMs[lo] < start * 1000) {
      lo++;
    }
    if (hi < lo) hi = lo;
    while (hi < timesMs.length && timesMs[hi] < end * 1000) {
      hi++;
    }
    if (!supportedBeatWindow(
      rrMs,
      timesMs,
      lo,
      hi,
      width * 1000,
      overcounted: affected,
    )) {
      continue;
    }

    // Do not stitch beats across a wake or a gap in the hypnogram.
    var deep = 0, asleep = 0;
    for (var i = offset; i < offset + width; i++) {
      switch (stages[i]) {
        case 'deep':
          deep++;
          asleep++;
        case 'light' || 'nrem' || 'rem':
          asleep++;
      }
    }
    if (asleep != width) continue;
    final sample = sleepSessionRmssdDetail(
      rrMs.sublist(lo, hi),
      timesMs.sublist(lo, hi),
      startSec: start,
      endSec: end,
    ).value;
    if (sample == null) continue;
    final weight = 1 + deep / width + (offset + width / 2) / duration;
    total += sample.rmssd * weight;
    weights += weight;
    windows++;
  }
  if (windows == 0) {
    return Metric<SessionRmssd>.absent(
      tier: session.tier,
      inputs_used: session.inputs_used,
      note: 'no complete usable five-minute sleep windows',
    );
  }
  return Metric<SessionRmssd>(
    value: SessionRmssd(
      rmssd: total / weights,
      windows: windows,
      rrCoverage: detail.rrCoverage,
      diffAcf1: detail.diffAcf1,
      overCountedWindows: detail.overCountedWindows,
      thinWindows: detail.thinWindows,
      minDiffsPerWindow: detail.minDiffsPerWindow,
    ),
    confidence: session.confidence,
    tier: session.tier,
    inputs_used: session.inputs_used,
    note:
        'RelaySync weighted sleep RMSSD (5 min, 30 s step); '
        'quality diagnostics use the original non-overlapping windows.',
  );
}
