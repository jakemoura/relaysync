import 'package:openstrap_analytics/onehz.dart' show mean, median;

typedef OxygenBurst = ({
  int firstUnix,
  int lastUnix,
  int inRangeSeconds,
  double? medianRaw,
});

typedef OxygenBursts = ({
  int missingSeconds,
  int observedZeros,
  int outOfRange,
  List<OxygenBurst> bursts,
  double? oxygenEstimate,
});

typedef OxygenFragment = ({int lastUnix, List<double> values});

OxygenBursts summarizeBursts(
  Map<int, int> bySecond, {
  required int missing,
  Map<int, OxygenFragment> fragments = const {},
}) {
  final zeros = bySecond.values.where((raw) => raw == 0).length;
  final nonzero = [
    ...bySecond.keys.where((t) => bySecond[t] != 0),
    ...fragments.keys,
  ]..sort();
  final bursts = <OxygenBurst>[];
  var outOfRange = 0;
  for (var i = 0; i < nonzero.length;) {
    final first = nonzero[i];
    var last = first;
    final candidates = <double>[];
    // Nonzero status bytes participate in *timing*, not the median.
    do {
      final start = nonzero[i++];
      final fragment = fragments[start];
      last = fragment?.lastUnix ?? start;
      if (i < nonzero.length && nonzero[i] <= last) {
        throw const FormatException('Overlapping oxygen samples');
      }
      // A v3 histogram proves the whole nonzero interval but not the
      // order of its values. Combine them before taking a single median.
      if (fragment != null) {
        candidates.addAll(fragment.values);
        outOfRange += last - start + 1 - fragment.values.length;
        continue;
      }
      final raw = bySecond[start]!;
      if (raw >= 70 && raw <= 100) {
        candidates.add(raw.toDouble());
      } else {
        outOfRange++;
      }
    } while (i < nonzero.length && nonzero[i] - last <= 2);
    final eligible = candidates.length >= 5;
    bursts.add((
      firstUnix: first,
      lastUnix: last,
      inRangeSeconds: candidates.length,
      medianRaw: eligible ? median(candidates) : null,
    ));
  }
  return (
    missingSeconds: missing,
    observedZeros: zeros,
    outOfRange: outOfRange,
    bursts: List.unmodifiable(bursts),
    oxygenEstimate: oxygenEstimate(bursts),
  );
}

double? oxygenEstimate(Iterable<OxygenBurst> bursts) {
  final score = mean([for (final b in bursts) ?b.medianRaw]);
  return score == null ? null : (score * 10).round() / 10;
}
