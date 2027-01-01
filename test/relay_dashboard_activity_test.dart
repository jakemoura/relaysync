import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_analytics/onehz.dart' show Calories;
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/state/relay_activity.dart';

class _Days extends LocalRepository {
  final rows = <String, Map<String, dynamic>>{};
  final reads = <String>[];

  @override
  Future<Map<String, dynamic>> getDaySteps(String date) async {
    reads.add(date);
    return rows[date] ?? const {};
  }
}

void main() {
  final now = DateTime(2026, 1, 31, 6);
  const day = '2026-01-31';
  const profile = {'weight_kg': 80, 'height_cm': 180, 'age': 30};

  test(
    'resting uses the pinned rate through sleep without a day row',
    () async {
      final repo = _Days();
      final data = await RelayActivity.load(repo, day);
      expect(data.steps, isNull);
      for (final label in ['male', 'female']) {
        final rate = Calories.mifflinBmrKcalDay(80, 180, 30, label);
        for (final sex in [label[0], label]) {
          final energy = data.energyAt(now, {...profile, 'sex': sex});
          expect(energy.restingKcal, rate / 4);
          expect(energy.activeKcal, isNull);
          expect(energy.restingBuckets, hasLength(6));
        }
      }
      expect(data.energyAt(now, profile).restingKcal, isNull);
      expect(repo.reads, [day]);
    },
  );

  test(
    'exact day counter distinguishes missing, zero and late corrections',
    () async {
      final repo = _Days();
      repo.rows[day] = {
        'day_source': 'phone',
        'day_total': 900,
        'total': 900,
        'calories': 999,
      };
      expect((await RelayActivity.load(repo, day)).steps, isNull);
      repo.rows[day] = {'day_source': 'strap_counter', 'day_total': 0};
      final zero = await RelayActivity.load(repo, day);
      expect(zero.steps, 0);
      expect(zero.energyAt(now, profile).activeKcal, 0);
      repo.rows[day]!['day_total'] = 1000;
      final corrected = await RelayActivity.load(repo, day);
      expect(corrected.energyAt(now, profile).activeKcal, closeTo(27.2, 1e-9));
      expect(
        corrected.energyAt(now, {'weight_kg': 60}).activeKcal,
        closeTo(20.4, 1e-9),
      );
      expect((await RelayActivity.load(repo, '2026-02-01')).steps, isNull);
      expect(repo.reads, [day, day, day, '2026-02-01']);
    },
  );
}
