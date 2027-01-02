import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/state/relay_dashboard_day.dart';

class _Repo extends LocalRepository {
  String today = '2026-06-22';
  String requestedDay = '2026-06-22';
  bool failSteps = false;
  bool failNight = false;
  Map<String, dynamic>? snapshot;

  @override
  Future<Map<String, dynamic>> getToday() async {
    if (failNight) throw Exception('synthetic night read');
    if (snapshot case final data?) return data;
    return {
      'status': {
        'today_day': today,
        'overnight_day': '2026-06-21',
        'overnight_state': 'building',
        'showing_prior_overnight': true,
      },
      'sleep': {'duration_min': 422},
      'sleep_provisional': {'duration_min': 146},
      'daily': {'resting_hr': 58, 'steps': 9000, 'calories': 350},
      'hrv_provisional': {'rmssd': 44},
    };
  }

  @override
  Future<Map<String, dynamic>> getDaySteps(String date) async {
    if (failSteps) throw Exception('synthetic counter read');
    expect(date, requestedDay);
    return {'day_total': 0, 'day_source': 'strap_counter'};
  }
}

void main() {
  final now = DateTime(2026, 6, 22, 6);
  const profile = {'age': 30, 'sex': 'm', 'weight_kg': 80, 'height_cm': 180};

  test(
    'the prior wake day cannot supply current activity or provisional HRV',
    () async {
      final data = await RelayDashboardDay.load(_Repo(), now);
      expect(data.sleepMinutes, isNull);
      expect(data.night?.wakeDay, '2026-06-22');
      expect(data.night?.isPrior, isFalse);
      expect(data.night?.isUpdating, isTrue);
      expect(data.night?.restingBpm, isNull);
      expect(data.night?.hrvMs, isNull);
      expect(data.activity.steps, 0);
      expect(data.activity.energyAt(now, profile).activeKcal, 0);
      expect(data.failed, isFalse);
    },
  );

  test(
    'a detected window alone is preliminary, not a verified headline',
    () async {
      final repo = _Repo();
      final onset = now.subtract(const Duration(hours: 8));
      repo.snapshot = {
        'status': {
          'today_day': repo.today,
          'overnight_state': 'building',
          'recovery_state': 'night_in_progress',
        },
        'sleep_window_in_progress': {
          'onset_ms': onset.millisecondsSinceEpoch.toDouble(),
          'offset_ms': now.millisecondsSinceEpoch.toDouble(),
        },
        'skin_temp_c_provisional': 33.4,
      };
      final night = (await RelayDashboardDay.load(repo, now)).night!;
      expect(night.hasPreliminaryReadings, isTrue);
      expect(night.endSleepWindow, (start: onset, end: now));
      expect(night.sleepWindow, isNull);
      expect(night.skinTemperatureC, isNull);
      final verified = now.subtract(const Duration(minutes: 10));
      repo.snapshot!['status']['recovery_state'] = 'provisional';
      repo.snapshot!['sleep_window_provisional'] = {
        'onset_ms': onset.millisecondsSinceEpoch,
        'offset_ms': verified.millisecondsSinceEpoch,
      };
      final next = (await RelayDashboardDay.load(repo, now)).night!;
      expect(next.endSleepWindow, (start: onset, end: verified));
      expect(next.sleepWindow, next.endSleepWindow);
    },
  );

  test('every subset of pending readings stays on its own wake date', () async {
    final repo = _Repo();
    final prior = await repo.getToday();
    final onset = DateTime(2026, 6, 21, 23);
    for (var mask = 0; mask < 64; mask++) {
      bool has(int bit) => mask & bit != 0;
      repo.snapshot = {
        ...prior,
        'status': {
          ...prior['status'] as Map,
          'overnight_state': has(1) ? 'building' : 'missing',
          'recovery_state': 'provisional',
        },
        'hrv': {'rmssd': 46, 'confidence': 1},
        'daily': {'resting_hr': 58, if (has(1)) 'resting_hr_provisional': 51},
        'hrv_provisional': {'rmssd': 99, 'provisional': true},
        if (has(2)) 'sleep_rmssd_provisional': 46,
        if (has(4))
          'sleep_provisional': {'duration_min': 300, 'provisional': true},
        if (has(8))
          'resp_provisional': {
            'value': 14,
            'confidence': 1,
            'provisional': true,
          },
        'skin_temp_c': 33,
        'skin_temp_provisional': {'dev_c': .3},
        'sleep_window': {
          'onset_ms': onset.millisecondsSinceEpoch,
          'offset_ms': now.millisecondsSinceEpoch,
        },
        if (has(16)) 'skin_temp_c_provisional': 32.4,
        if (has(32))
          'sleep_window_provisional': {
            'onset_ms': onset.millisecondsSinceEpoch.toDouble(),
            'offset_ms': now.millisecondsSinceEpoch.toDouble(),
          },
      };
      final night = (await RelayDashboardDay.load(repo, now)).night!;
      expect(night.wakeDay, repo.today);
      expect(night.isUpdating, isTrue);
      expect(night.hasPreliminaryReadings, mask != 0);
      expect(night.restingBpm, has(1) ? 51 : null);
      expect(night.hrvMs, has(2) ? 46 : null);
      expect(night.sleepMinutes, has(4) ? 300 : null);
      expect(night.respirationPerMinute, has(8) ? 14 : null);
      expect(night.skinTemperatureC, has(16) ? 32.4 : null);
      expect(night.sleepWindow, has(32) ? (start: onset, end: now) : null);
    }
  });

  test(
    'invalid early readings never use settled fields or a deviation',
    () async {
      final repo = _Repo();
      final end = now.millisecondsSinceEpoch;
      final prior = DateTime(2026, 6, 21, 6).millisecondsSinceEpoch;
      for (final (temperature, onset, wake, state) in [
        (double.nan, prior - 3600000, prior, 'provisional'),
        (double.infinity, end, 8640000000000001, 'provisional'),
        (0, end, end, 'provisional'),
        ({'value': 0.3}, 0, end, 'provisional'),
        (-1, end - .5, end, 'provisional'),
        ('32.5', end - 3600000, end + .5, 'provisional'),
        (32.5, end - 3600000, end, 'night_in_progress'),
      ]) {
        repo.snapshot = {
          'status': {
            'today_day': repo.today,
            'overnight_state': 'building',
            'recovery_state': state,
          },
          'sleep_window': {'onset_ms': end - 3600000, 'offset_ms': end},
          'skin_temp_c': 33,
          'skin_temp_provisional': {'dev_c': .3},
          'sleep_window_provisional': {'onset_ms': onset, 'offset_ms': wake},
          if (state == 'provisional')
            'sleep_window_in_progress': {'onset_ms': onset, 'offset_ms': wake},
          'skin_temp_c_provisional': temperature,
        };
        final night = (await RelayDashboardDay.load(repo, now)).night!;
        expect(night.hasPreliminaryReadings, isFalse);
        expect(night.sleepWindow, isNull);
        expect(night.endSleepWindow, isNull);
        expect(night.skinTemperatureC, isNull);
      }
    },
  );

  test('a late response across midnight cannot relabel a night', () async {
    final repo = _Repo();
    final status = {
      'today_day': repo.today,
      'overnight_state': 'building',
      'recovery_state': 'night_in_progress',
    };
    repo.snapshot = {
      'status': status,
      'sleep_provisional': {'duration_min': 392, 'provisional': true},
    };
    expect((await RelayDashboardDay.load(repo, now)).sleepMinutes, 392);
    final next = DateTime(2026, 6, 23);
    repo.requestedDay = '2026-06-23';
    expect((await RelayDashboardDay.load(repo, next)).night, isNull);
    repo.requestedDay = '2026-06-22';
    status['today_day'] = '2026-06-23';
    expect((await RelayDashboardDay.load(repo, now)).night, isNull);
  });

  test(
    'partial vitals never borrow missing values or override a rejected night',
    () async {
      final repo = _Repo();
      final status = {
        'today_day': repo.today,
        'overnight_state': 'building',
        'recovery_state': 'provisional',
      };
      repo.snapshot = {
        'status': status,
        'sleep_provisional': {'duration_min': 360},
        'daily': {
          'resting_hr_provisional': {'value': 52, 'confidence': 0},
          'readiness_provisional': 88,
        },
        'sleep_rmssd_provisional': 0,
        'resp_provisional': {
          'value': double.nan,
          'confidence': .5,
          'provisional': true,
        },
      };
      final partial = (await RelayDashboardDay.load(repo, now)).night!;
      expect(partial.isUpdating, isTrue);
      expect(partial.hrvMs, 0);
      expect(partial.sleepMinutes, isNull);
      expect(partial.restingBpm, isNull);
      expect(partial.respirationPerMinute, isNull);
      status['overnight_state'] = 'ready';
      status['overnight_day'] = repo.today;
      final rejected = (await RelayDashboardDay.load(repo, now)).night!;
      expect(rejected.isUpdating, isFalse);
      expect(rejected.hrvMs, isNull);
      expect(rejected.sleepMinutes, isNull);
    },
  );

  test(
    'a failed read preserves other facts and resting energy, then recovers',
    () async {
      final repo = _Repo()
        ..failSteps = true
        ..snapshot = {
          'status': {
            'today_day': '2026-06-22',
            'overnight_day': '2026-06-22',
            'overnight_state': 'ready',
          },
          'sleep': {'duration_min': 422},
          'daily': {'resting_hr': 58},
        };
      final first = await RelayDashboardDay.load(repo, now);
      expect(first.failed, isTrue);
      expect(first.night?.restingBpm, 58);
      expect(first.activity.steps, isNull);
      expect(first.activity.energyAt(now, profile).restingKcal, 445);
      repo
        ..failSteps = false
        ..failNight = true;
      final second = await RelayDashboardDay.load(repo, now);
      expect(second.failed, isTrue);
      expect(second.night, isNull);
      expect(second.activity.steps, 0);
      repo.failNight = false;
      expect((await RelayDashboardDay.load(repo, now)).failed, isFalse);
    },
  );
}
