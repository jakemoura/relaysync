import '../data/day_label.dart';
import 'metric.dart';
import 'payloads.dart';

/// One night's readings. [fromToday] only uses settled nights.
class OvernightVitals {
  const OvernightVitals._({
    this.wakeDay,
    this.isPrior = false,
    this.isUpdating = false,
    this.sleepMinutes,
    this.sleepWindow,
    ({DateTime start, DateTime end})? inProgressWindow,
    String? endSleepProof,
    this.restingBpm,
    this.hrvMs,
    this.respirationPerMinute,
    this.oxygenPercent,
    this.skinTemperatureC,
  }) : _inProgressWindow = inProgressWindow,
       _endSleepProof = endSleepProof;

  final String? wakeDay;
  final bool isPrior;
  final bool isUpdating;
  final num? sleepMinutes;
  final ({DateTime start, DateTime end})? sleepWindow;
  final ({DateTime start, DateTime end})? _inProgressWindow;
  final String? _endSleepProof;
  ({DateTime start, DateTime end})? get endSleepWindow =>
      sleepWindow ?? _inProgressWindow;

  bool matchesDetection(OvernightVitals? other) =>
      other != null &&
      wakeDay == other.wakeDay &&
      endSleepWindow == other.endSleepWindow &&
      _endSleepProof == other._endSleepProof;

  final int? restingBpm;
  final double? hrvMs;
  final double? respirationPerMinute;
  final double? oxygenPercent;
  final double? skinTemperatureC;

  /// Home and today's History row must never inherit a held-over night.
  static OvernightVitals? forDashboardDay(
    Map<String, dynamic> payload,
    String day,
  ) {
    if (payload['status'] case {
      'today_day': String today,
      'overnight_state': final state,
    } when today == day && dayLabelBefore(day, 0) == day) {
      if (state == 'ready') return OvernightVitals.fromToday(payload);
      // A building night may not yet have its first derived row.
      if (state == 'building' && payload['status']['recovery_state'] == null) {
        return OvernightVitals._(wakeDay: day, isUpdating: true);
      }
      return updatingForDashboard(payload);
    }
    return null;
  }

  bool get hasPreliminaryReadings =>
      isUpdating &&
      (sleepMinutes != null ||
          endSleepWindow != null ||
          restingBpm != null ||
          hrvMs != null ||
          respirationPerMinute != null ||
          skinTemperatureC != null);

  /// The provisional fields belong to today, not the settled `overnight_day`.
  static OvernightVitals? updatingForDashboard(Map<String, dynamic> today) {
    if (today['status'] case {
      'today_day': String day,
      'overnight_state': 'building' || 'missing',
      'recovery_state': 'night_in_progress' || 'provisional',
    }) {
      num? positive(Object? raw) {
        final metric = Metric.parse(raw);
        final value = metric.value;
        return metric.confidence > 0 &&
                value != null &&
                value.isFinite &&
                value > 0
            ? value
            : null;
      }

      final sleep = switch (today['sleep_provisional']) {
        {'provisional': true, 'duration_min': final minutes} => positive(
          minutes,
        ),
        _ => null,
      };
      final rest = switch (today['daily']) {
        {'resting_hr_provisional': final bpm} => positive(bpm)?.round(),
        _ => null,
      };
      final resp = switch (today['resp_provisional']) {
        {'provisional': true} => positive(
          today['resp_provisional'],
        )?.toDouble(),
        _ => null,
      };
      // Only these dedicated fields carry verified times and absolute Celsius.
      final verified = today['status']['recovery_state'] == 'provisional';
      return OvernightVitals._(
        wakeDay: day,
        isUpdating: true,
        sleepMinutes: sleep,
        sleepWindow: verified
            ? _window(day, today['sleep_window_provisional'])
            : null,
        inProgressWindow: _window(day, today['sleep_window_in_progress']),
        endSleepProof: switch (today['end_sleep_proof']) {
          String proof => proof,
          _ => null,
        },
        restingBpm: rest,
        hrvMs: _rmssd(today['sleep_rmssd_provisional']),
        respirationPerMinute: resp,
        skinTemperatureC: verified
            ? _temperature(today['skin_temp_c_provisional'])
            : null,
      );
    }
    return null;
  }

  factory OvernightVitals.fromToday(Map<String, dynamic> today) {
    final data = TodayData.fromJson(today);
    final status = data.status;
    final day = status?.overnightDay;
    final current = status?.todayDay;
    if (status == null ||
        day == null ||
        current == null ||
        dayLabelBefore(day, 0) != day ||
        dayLabelBefore(current, 0) != current ||
        (status.showingPriorOvernight
            ? status.overnightReady || day.compareTo(current) >= 0
            : !status.overnightReady || day != current)) {
      return const OvernightVitals._();
    }
    return OvernightVitals.fromSettled(
      day,
      today,
      isPrior: status.showingPriorOvernight,
    );
  }

  factory OvernightVitals.fromSettled(
    String day,
    Map<String, dynamic> payload, {
    required bool isPrior,
  }) {
    final data = TodayData.fromJson(payload);
    final sleep = data.sleepDuration;
    if (sleep.isEmpty || !sleep.value!.isFinite || sleep.value! <= 0) {
      return const OvernightVitals._();
    }

    final rest = data.restingHr;
    final bpm = rest.value;
    final resp = data.resp;
    final rate = resp?.value;
    final oxygen = payload['spo2_percent'];
    return OvernightVitals._(
      wakeDay: day,
      isPrior: isPrior,
      sleepMinutes: sleep.value,
      sleepWindow: _window(day, payload['sleep_window']),
      restingBpm: !rest.isEmpty && bpm != null && bpm.isFinite && bpm > 0
          ? bpm.round()
          : null,
      hrvMs: _rmssd(payload['sleep_rmssd']),
      respirationPerMinute:
          resp != null &&
              resp.confidence > 0 &&
              rate != null &&
              rate.isFinite &&
              rate > 0
          ? rate
          : null,
      oxygenPercent: oxygen is num && oxygen >= 70 && oxygen <= 100
          ? oxygen.toDouble()
          : null,
      skinTemperatureC: _temperature(payload['skin_temp_c']),
    );
  }

  static double? _rmssd(Object? raw) =>
      raw is num && raw.isFinite && raw >= 0 ? raw.toDouble() : null;

  static double? _temperature(Object? raw) =>
      raw is num && raw.isFinite && raw > 0 ? raw.toDouble() : null;

  static ({DateTime start, DateTime end})? _window(String day, Object? raw) {
    if (raw case {'onset_ms': num start, 'offset_ms': num end}) {
      if (start > 0 &&
          end > start &&
          end <= 8640000000000000 &&
          start % 1 == 0 &&
          end % 1 == 0) {
        final wake = DateTime.fromMillisecondsSinceEpoch(end.toInt());
        if (dayLabelOf(wake) == day) {
          return (
            start: DateTime.fromMillisecondsSinceEpoch(start.toInt()),
            end: wake,
          );
        }
      }
    }
    return null;
  }
}
