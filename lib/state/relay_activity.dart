import '../compute/profile.dart';
import '../compute/relay_energy.dart';
import '../data/local_repository.dart';

/// Keep only the exact day's counter. Time and profile can change between
/// syncs, so neither energy estimate belongs in this snapshot.
class RelayActivity {
  final String dayId;
  final int? steps;

  const RelayActivity(this.dayId, this.steps);

  static Future<RelayActivity> load(LocalRepository repo, String dayId) async {
    final row = await repo.getDaySteps(dayId);
    final count = row['day_total'];
    return RelayActivity(
      dayId,
      row['day_source'] == 'strap_counter' && count is int && count >= 0
          ? count
          : null,
    );
  }

  RelayEnergyDay energyAt(DateTime now, Map<String, dynamic>? user) =>
      relayEnergyForDay(
        dayId: dayId,
        now: now,
        profile: Profile.fromMap(user),
        strapSteps: steps,
      );
}
