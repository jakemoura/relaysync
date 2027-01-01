import 'package:openstrap_analytics/onehz.dart' show Calories;

import '../data/day_label.dart';
import 'profile.dart';

typedef RelayEnergyBucket = ({DateTime start, DateTime end, double kcal});
typedef RelayStepSpan = ({DateTime start, DateTime end, int steps});

/// An unrounded snapshot, not a delta to add to an earlier sync.
/// Null buckets mean no safe replacement, even when a daily total is known.
/// An empty active list represents a confirmed zero, not missing history.
class RelayEnergyDay {
  final double? activeKcal;
  final double? restingKcal;
  final List<RelayEnergyBucket>? activeBuckets;
  final List<RelayEnergyBucket>? restingBuckets;

  const RelayEnergyDay._({
    this.activeKcal,
    this.restingKcal,
    this.activeBuckets,
    this.restingBuckets,
  });
}

/// [strapSteps] is the accepted raw strap count for [dayId], never a phone
/// total or a cached calorie scalar. Pass its matching [spans] for export.
/// Re-evaluate with the current profile and counter after edits or late syncs.
RelayEnergyDay relayEnergyForDay({
  required String dayId,
  required DateTime now,
  required Profile profile,
  required int? strapSteps,
  Iterable<RelayStepSpan>? spans,
}) {
  final start = DateTime.tryParse(dayId);
  if (start == null || dayLabelOf(start) != dayId || now.isBefore(start)) {
    return const RelayEnergyDay._();
  }
  final midnight = DateTime.fromMillisecondsSinceEpoch(
    localDayEndSec(dayId)! * 1000,
  );
  final end = now.isBefore(midnight) ? now.toLocal() : midnight;
  final kg = profile.weightKg;
  if (kg == null || !plausibleWeightKg(kg)) return const RelayEnergyDay._();

  final rate = _restingRate(profile, kg);
  final measured = strapSteps != null && strapSteps >= 0;
  return RelayEnergyDay._(
    activeKcal: measured ? _activeKcal(strapSteps, kg) : null,
    activeBuckets: measured
        ? _activeBuckets(strapSteps, kg, spans, start, end)
        : null,
    restingKcal: rate == null ? null : _restingKcal(rate, start, end),
    restingBuckets: rate == null ? null : _restingBuckets(rate, start, end),
  );
}

double _activeKcal(int steps, double kg) => steps * kg * 0.00034;

List<RelayEnergyBucket>? _activeBuckets(
  int steps,
  double kg,
  Iterable<RelayStepSpan>? spans,
  DateTime start,
  DateTime end,
) {
  if (spans == null) return steps == 0 ? const [] : null;
  final buckets = <RelayEnergyBucket>[];
  var remaining = steps;
  var previousEnd = start;
  for (final span in spans) {
    if (span.steps <= 0 ||
        span.steps > remaining ||
        span.start.isBefore(previousEnd) ||
        !span.end.isAfter(span.start) ||
        span.end.isAfter(end)) {
      return null;
    }
    buckets.add((
      start: span.start.toLocal(),
      end: span.end.toLocal(),
      kcal: _activeKcal(span.steps, kg),
    ));
    remaining -= span.steps;
    previousEnd = span.end;
  }
  return remaining == 0 ? List.unmodifiable(buckets) : null;
}

double? _restingRate(Profile profile, double kg) {
  final age = profile.ageYears;
  final height = profile.heightCm;
  final sex = profile.sex?.toLowerCase();
  // Only an explicit choice may use the analytics package's midpoint.
  if (age == null ||
      !plausibleAgeYears(age) ||
      height == null ||
      !plausibleHeightCm(height) ||
      !const {'m', 'male', 'f', 'female', 'other', 'nonbinary'}.contains(sex)) {
    return null;
  }
  final rate = Calories.mifflinBmrKcalDay(
    kg,
    height,
    age.toDouble(),
    workoutSex(sex),
  );
  return rate > 0 ? rate : null;
}

// Mifflin gives a rate per 24 elapsed hours, not per calendar day.
double _restingKcal(double rate, DateTime start, DateTime end) =>
    rate * end.difference(start).inMicroseconds / Duration.microsecondsPerDay;

List<RelayEnergyBucket> _restingBuckets(
  double rate,
  DateTime start,
  DateTime end,
) {
  final buckets = <RelayEnergyBucket>[];
  var from = start;
  while (from.isBefore(end)) {
    final next = from.add(const Duration(hours: 1));
    final to = next.isAfter(end) ? end : next;
    buckets.add((start: from, end: to, kcal: _restingKcal(rate, from, to)));
    from = to;
  }
  return List.unmodifiable(buckets);
}
