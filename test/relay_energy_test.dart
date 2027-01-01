import 'package:openstrap_analytics/onehz.dart' show Calories;
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/compute/relay_energy.dart';
import 'package:test/test.dart';

const _profile = Profile(ageYears: 30, weightKg: 80, heightCm: 180, sex: 'm');
final _start = DateTime(2026, 1, 31);

RelayEnergyDay _day({
  Profile profile = _profile,
  int? steps,
  Iterable<RelayStepSpan>? spans,
  DateTime? now,
}) => relayEnergyForDay(
  dayId: '2026-01-31',
  now: now ?? DateTime(2026, 2, 1),
  profile: profile,
  strapSteps: steps,
  spans: spans,
);

RelayStepSpan _span(int first, int last, int steps) => (
  start: _start.add(Duration(seconds: first)),
  end: _start.add(Duration(seconds: last)),
  steps: steps,
);

double _sum(List<RelayEnergyBucket> buckets) =>
    buckets.fold<double>(0, (sum, b) => sum + b.kcal);

void main() {
  for (final (stored, canonical) in const [
    ('m', 'male'),
    ('f', 'female'),
    ('other', 'nonbinary'),
  ]) {
    test(
      'Edge resting rate for $stored matches with and without strap data',
      () {
        final profile = Profile.fromMap({
          'age': 47,
          'height_cm': 167.5,
          'weight_kg': 68.25,
          'sex': stored,
        });
        final rate = Calories.mifflinBmrKcalDay(68.25, 167.5, 47, canonical);
        final full = _day(profile: profile);
        expect(full.activeKcal, isNull);
        expect(full.restingKcal, closeTo(rate, 1e-10));
        expect(_sum(full.restingBuckets!), closeTo(rate, 1e-10));

        final now = _start.add(const Duration(hours: 7, minutes: 30));
        final overnight = _day(profile: profile, now: now);
        final withSteps = _day(
          profile: Profile.fromMap({...profile.toMap(), 'resting_hr': 90}),
          now: now,
          steps: 300,
          spans: [_span(60, 360, 300)],
        );
        expect(overnight.restingKcal, closeTo(rate * 7.5 / 24, 1e-10));
        expect(overnight.restingBuckets!.last.kcal, closeTo(rate / 48, 1e-10));
        expect(withSteps.restingBuckets, overnight.restingBuckets);
        expect(withSteps.restingKcal, overnight.restingKcal);
        expect(withSteps.activeKcal, closeTo(6.9615, 1e-12));
      },
    );
  }

  test('unknown, observed zero and corrected zero are distinct from a gap', () {
    for (final count in [null, -1]) {
      final day = _day(steps: count);
      expect(day.activeKcal, isNull);
      expect(day.activeBuckets, isNull);
      expect(day.restingKcal, 1780);
    }
    expect(
      _day(steps: 1, spans: [_span(0, 1, 1)]).activeKcal,
      closeTo(0.0272, 1e-12),
    );
    final corrected = _day(steps: 0, spans: const []);
    expect(corrected.activeKcal, 0);
    expect(corrected.activeBuckets, isEmpty);
    expect(_day(steps: 0).activeBuckets, isEmpty);
    expect(_day(steps: 0, spans: [_span(0, 1, 1)]).activeBuckets, isNull);
  });

  test('half-kcal totals round once, not at each measured interval', () {
    final day = _day(
      profile: const Profile(
        weightKg: 50,
        ageYears: 34,
        heightCm: 178,
        sex: 'male',
      ),
      steps: 2500,
      spans: [_span(0, 600, 1250), _span(600, 1200, 1250)],
    );
    expect(day.activeKcal!.round(), 43);
    expect(_sum(day.activeBuckets!), closeTo(42.5, 1e-12));
    expect(day.restingKcal!.round(), 1448);
    expect(_sum(day.restingBuckets!), closeTo(1447.5, 1e-10));
  });

  test('late steps replace, not add; tiny spans keep their full precision', () {
    final spans = [for (var i = 0; i < 100; i++) _span(i, i + 1, 1)];
    final first = _day(steps: 10, spans: spans.take(10));
    expect(first.activeKcal, closeTo(0.272, 1e-12));
    final late = _day(steps: 100, spans: spans);
    expect(late.activeKcal, closeTo(2.72, 1e-12));
    expect(_sum(late.activeBuckets!), closeTo(2.72, 1e-12));
    expect(late.activeBuckets!.last.end, spans.last.end);
    expect(_day(steps: 100, spans: spans).activeBuckets, late.activeBuckets);
    final edit = _day(
      profile: Profile.fromMap({
        'weight_kg': 62.5,
        'age': 30,
        'height_cm': 180,
        'sex': 'female',
      }),
      steps: 100,
      spans: spans,
    );
    expect(edit.activeKcal, closeTo(2.125, 1e-12));
    expect(_sum(edit.activeBuckets!), closeTo(2.125, 1e-12));
    expect(edit.restingKcal, 1439);
    expect(edit.activeBuckets!.first.start, spans.first.start);
  });

  test(
    'active needs only valid mass; resting needs explicit profile inputs',
    () {
      for (final weight in [null, double.nan, double.infinity, -1.0, 401.0]) {
        final day = _day(
          profile: Profile(
            ageYears: 30,
            weightKg: weight,
            heightCm: 180,
            sex: 'm',
          ),
          steps: 0,
        );
        expect(day.activeKcal, isNull);
        expect(day.activeBuckets, isNull);
        expect(day.restingKcal, isNull);
        expect(day.restingBuckets, isNull);
      }
      for (final profile in const [
        Profile(weightKg: 80),
        Profile(weightKg: 80, heightCm: 180, sex: 'm'),
        Profile(weightKg: 80, ageYears: 30, sex: 'm'),
        Profile(weightKg: 80, ageYears: 30, heightCm: 180),
        Profile(weightKg: 80, ageYears: 30, heightCm: 180, sex: '?'),
        Profile(weightKg: 80, ageYears: 0, heightCm: 180, sex: 'm'),
        Profile(weightKg: 80, ageYears: 30, heightCm: 5.8, sex: 'm'),
      ]) {
        final day = _day(profile: profile, steps: 10000);
        expect(day.activeKcal, closeTo(272, 1e-12));
        expect(day.restingKcal, isNull);
        expect(day.restingBuckets, isNull);
      }
      for (final sex in ['other', 'nonbinary']) {
        final profile = Profile.fromMap({..._profile.toMap(), 'sex': sex});
        expect(_day(profile: profile).restingKcal, 1697);
      }
    },
  );

  test('never invent export times or issue a partial or stale replacement', () {
    for (final spans in <List<RelayStepSpan>?>[
      null,
      [],
      [_span(0, 5, 1)],
      [_span(0, 5, 3)],
      [_span(-1, 1, 2)],
      [_span(1, 1, 2)],
      [_span(1, 11, 2)],
      [_span(0, 2, 1), _span(1, 3, 1)],
      [_span(2, 4, 1), _span(0, 2, 1)],
      [_span(0, 2, 2), _span(2, 4, 0)],
    ]) {
      final day = _day(
        now: _start.add(const Duration(seconds: 10)),
        steps: 2,
        spans: spans,
      );
      expect(day.activeKcal, closeTo(0.0544, 1e-12));
      expect(day.activeBuckets, isNull);
      expect(day.restingBuckets, hasLength(1));
    }
    expect(
      _day(steps: 2, spans: [_span(86399, 86401, 2)]).activeBuckets,
      isNull,
    );
    expect(
      _day(steps: 2, spans: [_span(86399, 86400, 2)]).activeBuckets,
      hasLength(1),
    );
  });

  test(
    'elapsed time includes sleep, clips the last hour and stops at midnight',
    () {
      final midnight = _day(now: _start);
      expect(midnight.restingKcal, 0);
      expect(midnight.restingBuckets, isEmpty);
      final now = DateTime(2026, 1, 31, 6, 15, 30, 500);
      final partial = _day(now: now.toUtc());
      expect(partial.restingKcal, closeTo(1780 * 22530.5 / 86400, 1e-10));
      final buckets = partial.restingBuckets!;
      expect(buckets, hasLength(7));
      expect(buckets.first.start, _start);
      expect(buckets.last.end, now);
      expect(_sum(buckets), closeTo(partial.restingKcal!, 1e-10));
      final full = _day(now: DateTime(2026, 2, 3));
      expect(full.restingBuckets!.last.end, DateTime(2026, 2, 1));
      expect(full.restingKcal, 1780);
      expect(_sum(full.restingBuckets!), closeTo(1780, 1e-10));
    },
  );

  test('invalid or future local days cannot produce replacement data', () {
    for (final key in ['bad', '2026-02-30', '2026-02-01', '2026-01-31Z']) {
      final day = relayEnergyForDay(
        dayId: key,
        now: _start,
        profile: _profile,
        strapSteps: 0,
      );
      expect(day.activeKcal, isNull);
      expect(day.restingKcal, isNull);
      expect(day.activeBuckets, isNull);
      expect(day.restingBuckets, isNull);
    }
  });

  // Run under TZ=America/New_York for 23/25 h and Australia/Lord_Howe for
  // half-hour transitions. Expected durations use the actual offset change.
  for (final key in ['2026-03-08', '2026-11-01', '2026-04-05', '2026-10-04']) {
    test(
      'local day $key accounts for gaps and repeated hours exactly once',
      () {
        final start = DateTime.parse(key);
        final end = DateTime(start.year, start.month, start.day + 1);
        final minutes =
            1440 + (start.timeZoneOffset - end.timeZoneOffset).inMinutes;
        final spans = [
          for (var i = 1; i <= 2; i++)
            (
              start: start.add(Duration(hours: i)),
              end: start.add(Duration(hours: i + 1)),
              steps: 100,
            ),
        ];
        final day = relayEnergyForDay(
          dayId: key,
          now: end,
          profile: _profile,
          strapSteps: 200,
          spans: spans,
        );
        final buckets = day.restingBuckets!;
        expect(buckets, hasLength((minutes / 60).ceil()));
        expect(buckets.first.start, start);
        expect(buckets.last.end, end);
        for (var i = 1; i < buckets.length; i++) {
          expect(buckets[i].start, buckets[i - 1].end);
          expect(buckets[i - 1].kcal, closeTo(1780 / 24, 1e-10));
        }
        expect(day.restingKcal, closeTo(1780 * minutes / 1440, 1e-10));
        expect(_sum(buckets), closeTo(day.restingKcal!, 1e-10));
        expect(_sum(day.activeBuckets!), closeTo(5.44, 1e-12));
        expect(day.activeBuckets!.last.start, buckets[2].start);
      },
    );
  }
}
