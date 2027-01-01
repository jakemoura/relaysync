import 'dart:math' as math;
import 'dart:typed_data';

import 'package:openstrap_analytics/onehz.dart' as ana;

import 'relay_recovery_hrv.dart';
import 'substrate.dart'
    show
        accelPlausible,
        dynamicAmplitudeG,
        kMaxPlausibleRrMs,
        kMinPlausibleRrMs,
        monotonizeBeatAxis,
        stillCutG;

/// Original interval and its placed beat_ts_ms, never the record-second
/// fallback, a chart timestamp or a reconstructed train of heartbeats.
typedef HrvBeat = ({
  int endMs,
  int rrMs,
  String deviceId,
  String? source,
  String family,
});

/// One measured gravity vector (g) at an absolute second. `worn` requires
/// current primary wear evidence; neither missing motion nor HR implies wear.
typedef HrvMotion = ({
  int sec,
  double ax,
  double ay,
  double az,
  bool worn,
  String deviceId,
  String? source,
  String family,
});

typedef PeriodicHrvSample = ({
  int startMs,
  int endMs,
  double? rmssdMs,
  double? sdnnMs,
});

const _minute = Duration.millisecondsPerMinute;
const _block = 5 * _minute;
// Bound the search for a packed clock cycle, not the evidence needed to pass.
const hrvPacketContextSec = _minute ~/ Duration.millisecondsPerSecond;
final hrvMotionLeadSec = ana.defaultGravityWindowS.ceil() - 1;

/// One closed five-minute window, not an average of sleep windows. As in Edge
/// 4b5ceb51, check raw beat-time before correction can stretch the clock.
({double value, int count, int first, int last})? daytimeSdnn(
  List<HrvBeat> beats,
  int block,
) {
  const minimum = ana.kMinDiffsPerRmssdWindow + 1;
  if (beats.length < minimum) return null;
  final rr = <double>[], times = <double>[];
  for (final beat in beats) {
    if (beat.endMs < block || beat.endMs >= block + _block) return null;
    rr.add(beat.rrMs.toDouble());
    times.add(beat.endMs.toDouble());
  }
  // Stock consumes record/slot order. Keep the raw times for the receipt.
  monotonizeBeatAxis(times);
  double banked(double v) => v >= 300 && v <= 2400 ? v : 0;
  var sum = 0.0;
  for (var i = 0; i < times.length; i++) {
    // withoutOverCountedWindows assigns raw beats by rounded second.
    if ((times[i] / 1000).round() >= (block + _block) ~/ 1000) break;
    sum += banked(rr[i]);
  }
  if (sum > ana.kRrCoverageCeiling * (_block + banked(rr.first))) return null;
  final cleaned = ana.correctRr(rr, rrTsMs: times);
  if (cleaned.nn.length < minimum) return null;
  // Edge groups by elapsed corrected time. One wall-clock block can
  // contain more than one supported group, without borrowing later beats.
  final groups = <int, List<int>>{};
  final origin = cleaned.nnTimesMs.first;
  for (var i = 0; i < cleaned.nn.length; i++) {
    final group = ((cleaned.nnTimesMs[i] - origin) / _block).floor();
    (groups[group] ??= []).add(i);
  }
  final deviations = <double>[];
  var first = block + _block, last = block, count = 0;
  for (final indices in groups.values) {
    if (indices.length < minimum) continue;
    deviations.add(ana.stddev([for (final i in indices) cleaned.nn[i]])!);
    count += indices.length;
    for (final i in indices) {
      final source = beats[cleaned.nnSourceIndex[i]];
      first = math.min(first, source.endMs - source.rrMs);
      last = math.max(last, source.endMs);
    }
  }
  final value = ana.mean(deviations);
  if (value == null) return null;
  return (value: value, count: count, first: first, last: last);
}

/// Judge a single closed block with Edge's sleep gate, not the stricter
/// continuous clock required to retry a legacy minute.
({double value, int count, int first, int last})? sleepBlockRmssd(
  List<HrvBeat> beats,
  int block,
) {
  if (beats.any((b) => b.endMs < block || b.endMs >= block + _block)) return null;
  final rr = [for (final b in beats) b.rrMs.toDouble()];
  final times = [for (final b in beats) b.endMs.toDouble()];
  monotonizeBeatAxis(times);
  final endSec = (block + _block) ~/ 1000;
  final detail = ana.sleepSessionRmssdDetail(
    rr, times, startSec: block ~/ 1000, endSec: endSec,
  ).value;
  if (detail == null) return null;

  // SessionRmssd exposes the value but not its supporting pairs. Mirror
  // _cleanWindowRuns (analytics 4011a04b) only for the HealthKit receipt.
  final indices = [
    for (var i = 0; i < rr.length; i++)
      if ((times[i] / 1000).round() < endSec && rr[i] >= 300 && rr[i] <= 2000) i,
  ];
  var previous = -2, count = 0, first = block + _block, last = block;
  for (final (pos, i) in indices.indexed) {
    final median = ana.median([
      for (var j = math.max(0, pos - 2); j <= math.min(indices.length - 1, pos + 2); j++)
        if (j != pos) rr[indices[j]],
    ])!;
    if ((rr[i] - median).abs() / median > 0.20) continue;
    if (i == previous + 1 && times[i] - times[previous] <= rr[i] + 1000) {
      count++;
      for (final b in [beats[previous], beats[i]]) {
        first = math.min(first, b.endMs - b.rrMs);
        last = math.max(last, b.endMs);
      }
    }
    previous = i;
  }
  return (value: detail.rmssd, count: count, first: first, last: last);
}

/// Try fully still minutes before isolated motion. Within each tier try the
/// old centre first, then outward, earlier first on ties. Prefer support for
/// all requested types within a tier, never a larger HRV. A reserved or
/// accepted minute is the only candidate for that block.
/// Packed Gen5 gaps require measured packet ends keyed by record second.
List<PeriodicHrvSample> periodicHrv({
  required List<HrvBeat> beats,
  required List<HrvMotion> motion,
  required int closedThroughMs,
  int? sdnnFromMs = 0,
  int? rmssdFromMs = 0,
  Set<int>? sdnnMinuteBlocks,
  Set<int>? rmssdMinuteBlocks,
  Map<int, int> pinnedStarts = const {},
  Set<int> packedStarts = const {},
  Map<int, int> packetEnds = const {},
  Set<int> uncertainSeconds = const {},
  Map<int, String>? heldReasons,
}) {
  if (beats.isEmpty || closedThroughMs <= 0) return const [];
  // Never sort away a clock reset.
  for (var i = 0; i < beats.length; i++) {
    if (beats[i].endMs <= 0 || (i > 0 && beats[i].endMs < beats[i - 1].endMs)) {
      return const [];
    }
  }
  for (var i = 0; i < motion.length; i++) {
    if (motion[i].sec <= 0 || (i > 0 && motion[i].sec < motion[i - 1].sec)) {
      return const [];
    }
  }

  final samples = <PeriodicHrvSample>[];
  final bySecond = {for (final row in motion) row.sec: row};
  final duplicates = <int>{
    for (var i = 1; i < motion.length; i++)
      if (motion[i].sec == motion[i - 1].sec) motion[i].sec,
  };
  final conflicts = <int>{
    ...uncertainSeconds,
    for (var i = 1; i < beats.length; i++)
      if (beats[i].endMs == beats[i - 1].endMs) beats[i].endMs ~/ 1000,
  };
  for (var lo = 0, hi = 0; lo < beats.length; lo = hi) {
    final block = beats[lo].endMs ~/ _block * _block;
    if (block > closedThroughMs - _block) break;
    final limit = block + _block;
    while (hi < beats.length && beats[hi].endMs < limit) {
      hi++;
    }
    // Intervals ending exactly on the right boundary belong to this minute.
    final stop = hi < beats.length && beats[hi].endMs == limit ? hi + 1 : hi;
    // Keep the same nearby clock evidence at block cuts as in the interior.
    var first = lo, last = stop;
    while (first > 0 && block - beats[first - 1].endMs <= kMaxPlausibleRrMs) {
      first--;
    }
    while (last < beats.length &&
        beats[last].endMs - limit <= kMaxPlausibleRrMs) {
      last++;
    }
    final nearby = beats.getRange(first, last);
    final times = [for (final b in nearby) b.endMs.toDouble()];
    final rr = [for (final b in nearby) b.rrMs.toDouble()];
    final affected = overcountedBeats(rr, times);
    final base = block ~/ 1000;
    final contexts = <String, List<HrvMotion>>{};
    for (var sec = base - hrvMotionLeadSec; sec < base + 300; sec++) {
      final row = bySecond[sec];
      if (row == null ||
          duplicates.contains(sec) ||
          !row.worn ||
          row.deviceId != '' ||
          row.source != null ||
          (row.family != 'gen4' && row.family != 'gen5') ||
          !accelPlausible(row.ax, row.ay, row.az)) {
        continue;
      }
      (contexts[row.family] ??= []).add(row);
    }
    final quiet = <int, String>{};
    final isolated = <int, String>{};
    for (final context in contexts.values) {
      final family = context.first.family;
      final cut = stillCutG(family);
      if (cut == null) continue;
      final amplitude = dynamicAmplitudeG(
        [for (final r in context) r.sec],
        [for (final r in context) r.ax],
        [for (final r in context) r.ay],
        [for (final r in context) r.az],
      );
      var valid = 0, still = 0;
      for (var i = 0; i < context.length; i++) {
        final sec = context[i].sec;
        if (i == 0 || sec != context[i - 1].sec + 1) {
          valid = still = 0;
        }
        valid++;
        final a = amplitude[i];
        still = a != null && a <= cut ? still + 1 : 0;
        if (valid < 60 + hrvMotionLeadSec) continue;
        final start = (sec - 59) * 1000;
        if (still >= 60) {
          quiet[start] = family;
        } else if (_isolatedMotion(amplitude, i, cut)) {
          isolated[start] = family;
        }
      }
    }
    final pin = pinnedStarts[block];
    final wantSdnn = sdnnFromMs != null && block >= sdnnFromMs &&
        (sdnnMinuteBlocks == null || sdnnMinuteBlocks.contains(block));
    final wantRmssd = rmssdFromMs != null && block >= rmssdFromMs &&
        (rmssdMinuteBlocks == null || rmssdMinuteBlocks.contains(block));
    if (!wantSdnn && !wantRmssd) continue;
    heldReasons?[block] = pin == null ? 'noStillMinute' : 'reservedHeld';
    PeriodicHrvSample? selected;
    for (final start in _starts(block, pin, quiet, isolated)) {
      if (selected != null &&
          quiet.containsKey(selected.startMs) &&
          isolated.containsKey(start)) {
        break;
      }
      final family = quiet[start] ?? isolated[start];
      if (pin == null) heldReasons?[block] = 'beatSupportHeld';
      final from = start - kMaxPlausibleRrMs;
      final to = start + _minute + kMaxPlausibleRrMs;
      if (conflicts.any((s) => s * 1000 <= to && (s + 1) * 1000 > from) ||
          nearby.any(
            (b) =>
                b.endMs >= from &&
                b.endMs <= to &&
                (b.deviceId != '' || b.source != null || b.family != family),
          )) {
        continue;
      }
      final sample = _measure(
        rr,
        times,
        affected,
        packedStarts,
        start,
        (from, to) => _packedClockAllowances(
          beats,
          packedStarts,
          packetEnds,
          conflicts,
          start,
          first + from,
          first + to,
        ),
        requireExactClock: isolated.containsKey(start),
      );
      if (sample == null) continue;
      if ((!wantSdnn || sample.sdnnMs != null) &&
          (!wantRmssd || sample.rmssdMs != null)) {
        selected = sample;
        break;
      }
      if (wantSdnn && wantRmssd) selected ??= sample;
    }
    if (selected != null) {
      heldReasons?.remove(block);
      samples.add(selected);
    }
  }
  return samples;
}

Iterable<int> _starts(
  int block,
  int? pin,
  Map<int, String> quiet,
  Map<int, String> isolated,
) sync* {
  if (pin != null) {
    if (quiet.containsKey(pin) || isolated.containsKey(pin)) yield pin;
    return;
  }
  for (final tier in [quiet, isolated]) {
    if (tier.isEmpty) continue;
    for (var i = 0; i <= 240; i++) {
      final offset = i.isEven ? i ~/ 2 : -((i + 1) ~/ 2);
      final start = block + (120 + offset) * 1000;
      if (tier.containsKey(start)) yield start;
    }
  }
}

// An excursion must be bracketed by quiet seconds within this minute.
// Both adjacent two-second means must meet the original stillness cut,
// with no second excursion in the same gravity estimation window.
bool _isolatedMotion(List<double?> amplitude, int last, double cut) {
  int? previous;
  for (var i = last - 59; i <= last; i++) {
    final a = amplitude[i];
    if (a == null) return false;
    if (a <= cut) continue;
    if (i == last - 59 ||
        i == last ||
        (previous != null && i - previous <= hrvMotionLeadSec)) {
      return false;
    }
    final left = amplitude[i - 1], right = amplitude[i + 1];
    if (left == null ||
        right == null ||
        (left + a) / 2 > cut ||
        (right + a) / 2 > cut) {
      return false;
    }
    previous = i;
  }
  return true;
}

// The next RR accounts only for time ending at its own beat. A preceding
// hole large enough for a whole interval is unsupported, even if the next
// RR is long. Keep the stricter relative check for fast beats.
bool _unsupportedGap(num gap, num rr) =>
    gap - rr >= kMinPlausibleRrMs || gap >= 1.5 * rr;

// Allowances are keyed by the beat ending each placement discrepancy.
// A missing clock proof is distinct from a clock with no local allowance.
Map<int, int>? _packedClockAllowances(
  List<HrvBeat> beats,
  Set<int> packedStarts,
  Map<int, int> packetEnds,
  Set<int> uncertainSeconds,
  int start,
  int lo,
  int hi,
) {
  final end = start + _minute;
  final left = start ~/ 1000, right = end ~/ 1000;
  final before = packetEnds[left - 2], after = packetEnds[right + 1];
  if (before == null ||
      after == null ||
      !packetEnds.containsKey(left - 1) ||
      !packetEnds.containsKey(right)) {
    return null;
  }
  // Clock error builds between compressed pairs. Follow it out to a
  // measured pair on each flank, not a fixed number of seconds. A missing
  // leading beat can otherwise hide the peak just beyond the last anchor.
  var first = lo, last = hi;
  while (first > 0 && !packedStarts.contains(beats[first].endMs)) {
    if (beats[first].endMs < start - _minute) return null;
    first--;
  }
  while (last < beats.length && !packedStarts.contains(beats[last].endMs)) {
    if (beats[last].endMs > end + _minute) return null;
    last++;
  }
  if (first == 0 || last + 1 >= beats.length) return null;
  first--;
  last++;
  while (first > 0 && beats[first].endMs > before) {
    first--;
  }
  while (last < beats.length && beats[last].endMs < after) {
    last++;
  }
  if (last >= beats.length ||
      beats[first].endMs < start - _minute ||
      beats[last].endMs > end + _minute ||
      uncertainSeconds.any(
        (s) =>
            s >= beats[first].endMs ~/ 1000 && s <= beats[last].endMs ~/ 1000,
      )) {
    return null;
  }
  final allowances = <int, int>{};
  var drift = 0, minDrift = 0, maxDrift = 0;
  var onPacketClock = false;
  for (var i = first; i <= last; i++) {
    final b = beats[i];
    if (b.deviceId != '' || b.source != null || b.family != 'gen5') {
      return null;
    }
    if (i == first) continue;
    final gap = b.endMs - beats[i - 1].endMs;
    if (gap < 100 ||
        _unsupportedGap(gap, b.rrMs) ||
        (gap <= b.rrMs / 2 && !packedStarts.contains(b.endMs))) {
      return null;
    }
    drift += gap - b.rrMs;
    if (drift < minDrift) minDrift = drift;
    if (drift > maxDrift) maxDrift = drift;
    if (maxDrift - minDrift >= 1000) return null;
    // A coincidental one-second step after irregular singleton beats is
    // not proof of a cycle. Follow measured anchors from pair to pair.
    final anchor = packetEnds[b.endMs ~/ 1000] == b.endMs;
    if (packedStarts.contains(beats[i - 1].endMs)) {
      onPacketClock = anchor && gap == b.rrMs;
      continue;
    }
    if (gap > b.rrMs / 2) {
      onPacketClock = onPacketClock && anchor && gap == 1000;
      continue;
    }
    if (!onPacketClock) continue;

    // Match only positive placement errors immediately before this
    // compression. Never carry unused credit into another run.
    var remaining = b.rrMs - gap;
    for (var j = i - 1; j > first && remaining > 0; j--) {
      final placed = beats[j];
      if (packedStarts.contains(beats[j - 1].endMs) || placed.rrMs >= 1000) {
        break;
      }
      final explained = math.min(1000 - placed.rrMs, remaining);
      allowances[placed.endMs] = explained;
      remaining -= explained;
    }
    allowances[b.endMs] = b.rrMs - gap - remaining;
  }
  return allowances;
}

PeriodicHrvSample? _measure(
  List<double> rr,
  List<double> times,
  Uint8List affected,
  Set<int> packedStarts,
  int start,
  Map<int, int>? Function(int, int) packedClockAllowances, {
  required bool requireExactClock,
}) {
  final end = start + _minute;
  var lo = 0;
  while (lo < times.length && times[lo] <= start) {
    lo++;
  }
  var hi = lo;
  while (hi < times.length && times[hi] <= end) {
    hi++;
  }
  if (hi - lo < 2) return null;
  // Check the original clock before slicing or accumulating NN time. The
  // adjacent anchors and a straddler can expose a replay or a missing edge
  // beat even though none of those context intervals belongs in the math.
  var packed = false;
  for (var i = lo == 0 ? 1 : lo; i <= hi && i < times.length; i++) {
    final gap = times[i] - times[i - 1];
    // Never combine the motion fallback with a timing tolerance or
    // compressed packet exception inside the measured run.
    if (requireExactClock &&
        (i > lo || times[i - 1] >= start) &&
        (i < hi || times[i] - rr[i] < end) &&
        gap != rr[i]) {
      return null;
    }
    if (gap <= rr[i] / 2) {
      // Two beats in one verified Gen5 packet can compress its leading
      // gap. A replay, or drift beyond one packet, is not that exception.
      if (gap < 100 || !packedStarts.contains(times[i])) return null;
      packed = true;
    }
    final holeTouchesMinute = times[i - 1] < end && times[i] - rr[i] > start;
    if (holeTouchesMinute && _unsupportedGap(gap, rr[i])) return null;
  }
  if (packed && requireExactClock) return null;
  final allowances = packed
      ? packedClockAllowances(lo, hi)
      : const <int, int>{};
  if (allowances == null) return null;
  // Intervals end at the beat. Omit a straddling interval in full; never
  // shorten it or count an interval ending at the left boundary.
  final crossesStart = lo < hi && times[lo] - rr[lo] < start;
  final crossesEnd = hi < times.length && times[hi] - rr[hi] < end;
  bool validEdge(int i) => rr[i] >= 300 && rr[i] <= 2000;
  if ((crossesStart && !validEdge(lo)) || (crossesEnd && !validEdge(hi))) {
    return null;
  }
  if (crossesStart) lo++;
  if (!supportedBeatWindow(
    rr,
    times,
    lo,
    hi,
    _minute,
    minBeats: 2,
    overcounted: affected,
  )) {
    return null;
  }
  // A crossing proves just its portion inside the minute. Use its inner
  // endpoint as the boundary, never its RR in the statistics.
  final left = crossesStart ? times[lo - 1] : start;
  final right = crossesEnd ? times[hi] - rr[hi] : end;
  var banked = 0.0, uncovered = 0.0, overlap = 0.0;
  void countGap(double gap, double? beatEnd) {
    if (gap == 0) return;
    final allowed = allowances[beatEnd] ?? 0;
    if (gap > allowed) uncovered += gap - allowed;
    if (-gap > allowed) overlap += -gap - allowed;
  }

  var fixedSecond = !crossesEnd || times[hi] - times[hi - 1] == 1000;
  var minDrift = 0.0, maxDrift = 0.0;
  for (var i = lo; i < hi; i++) {
    final begin = times[i] - rr[i];
    if (begin < start) return null;
    final gap = begin - (i == lo ? left : times[i - 1]);
    if (gap >= kMinPlausibleRrMs) return null;
    countGap(gap, times[i]);
    if ((i > lo || crossesStart) && times[i] - times[i - 1] != 1000) {
      fixedSecond = false;
    }
    banked += rr[i];
    final drift = times[i] - left - banked;
    if (drift < minDrift) minDrift = drift;
    if (drift > maxDrift) maxDrift = drift;
  }
  final tail = right - times[hi - 1];
  final deficit = right - left - banked;
  if (banked > _minute ||
      tail >= kMinPlausibleRrMs ||
      deficit.abs() >= kMinPlausibleRrMs) {
    return null;
  }
  // An uncovered tail without a crossing has no measured interval to
  // justify an allowance. Keep the balanced one-second clock independent.
  countGap(tail, crossesEnd ? times[hi] : null);
  final balanced =
      fixedSecond && deficit == 0 && maxDrift - minDrift < kMinPlausibleRrMs;
  if (!balanced &&
      (uncovered >= kMinPlausibleRrMs || overlap >= kMinPlausibleRrMs)) {
    return null;
  }
  final cleaned = ana.correctRr(
    rr.sublist(lo, hi),
    rrTsMs: times.sublist(lo, hi),
  );
  if (cleaned.droppedCount != 0 ||
      cleaned.correctedCount != 0 ||
      cleaned.nn.length != hi - lo) {
    return null;
  }
  final hrv = ana.hrvTime(cleaned.nn, nnTimesMs: cleaned.nnTimesMs).value;
  double? positive(double? v) => v != null && v.isFinite && v > 0 ? v : null;
  // The jitter verdict concerns successive differences, not interval levels.
  final sdnn = positive(hrv?.sdnn);
  final rmssd = hrv?.diffAcf1 == null ? null : positive(hrv?.rmssd);
  if (sdnn == null && rmssd == null) return null;
  return (startMs: start, endMs: end, rmssdMs: rmssd, sdnnMs: sdnn);
}
