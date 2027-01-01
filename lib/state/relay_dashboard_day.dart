import 'package:flutter/foundation.dart' show debugPrint;

import '../data/day_label.dart';
import '../data/local_repository.dart';
import '../models/overnight_vitals.dart';
import 'relay_activity.dart';

class RelayDashboardDay {
  final RelayActivity activity;
  final OvernightVitals? night;
  num? get sleepMinutes => night?.sleepMinutes;
  final bool failed;

  const RelayDashboardDay._(
    this.activity,
    this.night,
    this.failed,
  );

  static Future<RelayDashboardDay> load(LocalRepository repo, DateTime now) =>
      repo.sharingDayReads(() async {
        final day = dayLabelOf(now);
        var failed = false;
        Future<T?> read<T>(Future<T> Function() query) async {
          try {
            return await query();
          } on Exception catch (error) {
            failed = true;
            debugPrint('[dashboard] read failed: ${error.runtimeType}');
            return null;
          }
        }

        final (payload, activity) = await (
          read(repo.getToday),
          read(() => RelayActivity.load(repo, day)),
        ).wait;
        final night = payload == null
            ? null
            : OvernightVitals.forDashboardDay(payload, day);
        return RelayDashboardDay._(
          activity ?? RelayActivity(day, null),
          night,
          failed,
        );
      });
}
