import '../compute/nap_edits.dart';
import '../data/activity_store.dart';
import '../data/day_label.dart';
import '../data/db.dart';
import '../data/local_repository.dart';
import '../models/overnight_vitals.dart';
import 'app_state.dart';
import 'live_sleep_policy.dart';

DateTime _instant(int seconds) => DateTime.fromMillisecondsSinceEpoch(seconds * 1000);

enum SleepRecovery { automatic, eveningPruned, unavailable }

Future<SleepRecovery> sleepRecovery(AppState app, String day) async {
  if (await app.sleepCorrectable(day, sleepSource: 'rejected')) {
    return SleepRecovery.automatic;
  }
  return await app.sleepDayKept(day)
      ? SleepRecovery.eveningPruned
      : SleepRecovery.unavailable;
}

class RelaySleepSession {
  const RelaySleepSession(
    this.day, {
    this.start,
    this.end,
    this.minutes,
    this.source,
    this.nap = false,
    this.updating = false,
    this.preliminaryWindow,
    this.night = const {},
  });

  final String day;
  final int? start, end;
  final num? minutes;
  final String? source;
  final bool nap, updating;
  final ({DateTime start, DateTime end})? preliminaryWindow;
  final Map<String, dynamic> night;

  // Display-only times must not become editable or reserve an interval.
  ({DateTime start, DateTime end})? get displayWindow {
    if (updating) return preliminaryWindow;
    final start = from, end = to;
    return start == null || end == null ? null : (start: start, end: end);
  }

  bool get removed => source == 'rejected';
  bool get manual => source == 'manual';
  // Travel can move a stored wake to a different local date. Keep the absolute
  // interval for overlap checks without presenting it as this day's clock time.
  bool get _matchesDay => nap || (!removed && end != null && dayLabelOf(_instant(end!)) == day);
  DateTime? get shiftedWake => !removed && end != null && !_matchesDay ? _instant(end!) : null;
  DateTime? get from => start == null || !_matchesDay ? null : _instant(start!);
  DateTime? get to => end == null || !_matchesDay ? null : _instant(end!);
  bool restoredBy(RelaySleepSession other) =>
      removed &&
      !other.removed &&
      day == other.day &&
      nap == other.nap &&
      other.from != null &&
      other.to != null &&
      start == other.start &&
      end == other.end &&
      (nap ||
          (other.night.isNotEmpty &&
              !other.updating &&
              (other.minutes ?? 0) > 0 &&
              other.night['health_sleep_disputed'] != true));

  bool sameEntry(RelaySleepSession other) =>
      day == other.day &&
      nap == other.nap &&
      start == other.start &&
      end == other.end &&
      source == other.source &&
      updating == other.updating;

  static Future<List<RelaySleepSession>> readDay(
    LocalRepository repo,
    String day, {
    Map<String, dynamic>? todayPayload,
    bool forHistory = false,
  }) => repo.sharingDayReads(() async {
    final night = await repo.getSleepHistoryNight(day);
    final edit = await LocalDb.getSleepOverride(day);
    final source = (edit?['source'] ?? night['sleep_source']) as String?;
    final start = (edit?['onset_ts'] ?? night['onset_ts']) as int?;
    final end = (edit?['offset_ts'] ?? night['wake_ts']) as int?;
    final interval = start != null && end != null && start > 0 && end > start;
    final window = interval && dayLabelOf(_instant(end)) == day;
    // A saved correction can predate its re-analysis. Never attach the
    // previous window's stages or duration to the user's new times.
    final matched =
        edit == null ||
        (source == night['sleep_source'] && start == night['onset_ts'] && end == night['wake_ts']);
    final today = todayLabel();
    final headline = day == today
        ? OvernightVitals.forDashboardDay(todayPayload ?? await repo.getTodayWithoutSleepHrv(), day)
        : todayPayload == null
        ? null
        : OvernightVitals.fromToday(todayPayload);
    final summary = headline?.wakeDay == day && (!interval || window) ? headline : null;
    final measured = window && matched ? night['duration_min'] as num? : null;
    // A pending placeholder is presentation only, never an entry for overlap checks.
    final useToday =
        forHistory &&
        day == today &&
        edit == null &&
        source != 'manual' &&
        source != 'rejected' &&
        (!interval || window);
    final pending = useToday && summary?.isUpdating == true;
    final preliminaryWindow = pending ? summary?.sleepWindow : null;
    final stagesMatch =
        preliminaryWindow == null ||
        ((preliminaryWindow.start.millisecondsSinceEpoch / 1000).round() == start &&
            (preliminaryWindow.end.millisecondsSinceEpoch / 1000).round() == end);
    final minutes = useToday
        ? summary?.sleepMinutes
        : measured ?? (edit == null ? summary?.sleepMinutes : null);
    final napData = await repo.getDayNaps(day);
    final naps = <int, RelaySleepSession>{};
    for (final n in (napData['naps'] as List? ?? const []).whereType<Map>()) {
      if (n case {'start': int s, 'end': int e} when e > s && s > 0) {
        naps[s] = RelaySleepSession(
          day,
          start: s,
          end: e,
          nap: true,
          minutes: n['duration_min'] as num?,
          source: n['source'] as String?,
        );
      }
    }
    // A typed interval is durable even before there is a derived day.
    // Do not resurrect auto-logged naps absorbed by a later night.
    final edits = await ActivityStore.napEdits(await LocalDb.instance, day);
    // A pending removal may still be present in yesterday's derived list.
    naps.removeWhere((s, row) => row.manual && !edits.any((edit) => edit.startSec == s));
    for (final edit in edits) {
      final s = edit.startSec, e = edit.endSec;
      final snapshot = edit.snapshot;
      final removed = edit.kind == NapEditKind.rejected;
      if (removed ||
          snapshot == null ||
          (snapshot['source'] == 'confirmed' && snapshot['auto_logged'] != true)) {
        naps[s] = RelaySleepSession(
          day,
          start: s,
          end: e,
          nap: true,
          minutes: removed
              ? null
              : snapshot == null
              ? (e - s) / 60
              : snapshot['duration_min'] as num?,
          source: removed
              ? 'rejected'
              : snapshot == null
              ? 'manual'
              : 'confirmed',
        );
      }
    }
    return [
      if (pending || edit != null || (interval && !useToday) || (minutes != null && minutes > 0))
        RelaySleepSession(
          day,
          source: source,
          minutes: minutes,
          preliminaryWindow: preliminaryWindow,
          start: interval ? start : null,
          end: interval ? end : null,
          updating:
              edit == null &&
              source != 'manual' &&
              (!interval || window) &&
              day == today &&
              (summary == null || summary.isUpdating),
          night:
              window &&
                  matched &&
                  stagesMatch &&
                  source != 'rejected' &&
                  (!useToday || measured == minutes)
              ? night
              : const {},
        ),
      ...naps.values,
    ];
  });

  static Future<({List<RelaySleepSession> rows, bool more})> load(
    LocalRepository repo,
    int limit,
  ) async {
    final today = todayLabel();
    final payload = await repo.getTodayWithoutSleepHrv();
    final settled = OvernightVitals.fromToday(payload);
    final dates =
        {
            today,
            ?settled.wakeDay,
            ...await repo.availableDays(),
            ...await LocalDb.sleepOverrideDays(),
            ...await LocalDb.napEditDays(),
          }.where((d) => d.compareTo(today) <= 0 && dayLabelBefore(d, 0) == d).toList()
          ..sort((a, b) => b.compareTo(a));
    final rows = <RelaySleepSession>[];
    for (final day in dates.take(limit)) {
      final sessions = await readDay(
        repo,
        day,
        todayPayload: day == today || day == settled.wakeDay ? payload : null,
        forHistory: true,
      );
      rows.addAll(
        sessions.where(
          (r) =>
              r.nap ||
              r.manual ||
              r.removed ||
              r.updating ||
              r.shiftedWake != null ||
              (r.minutes ?? 0) > 0,
        ),
      );
    }
    return (rows: rows, more: dates.length > limit);
  }
}

enum SleepEntryError { invalid, future, conflict }

/// Nights are filed by wake date, naps by onset. Compare absolute windows
/// across both calendar boundaries, including edits still awaiting derivation.
Future<SleepEntryError?> checkSleepEntry(
  LocalRepository repo,
  DateTime from,
  DateTime to, {
  required bool nap,
  RelaySleepSession? replacing,
}) async {
  final s = from.millisecondsSinceEpoch ~/ 1000;
  final e = to.millisecondsSinceEpoch ~/ 1000;
  if (nap
      ? !manualNapWindowIsValid(s, e)
      : LiveSleepPolicy.resolve(s, e).verdict != LiveSleepVerdict.ok) {
    return SleepEntryError.invalid;
  }
  if (!manualNapWindowHasEnded(e, DateTime.now().millisecondsSinceEpoch ~/ 1000)) {
    return SleepEntryError.future;
  }
  final day = dayLabelOf(nap ? from : to);
  if (replacing != null && replacing.day != day) return SleepEntryError.conflict;
  if (nap && await LocalDb.napOverlapsMainSleep(s, e)) return SleepEntryError.conflict;
  var found = replacing == null;
  // A date-line crossing can shift a stored label by two calendar dates.
  final first = dayLabelOf(from), last = dayLabelOf(to);
  for (final date in {
    for (final bound in {first, last})
      for (var shift = -2; shift <= 2; shift++) dayLabelBefore(bound, shift)!,
  }) {
    final rows = await RelaySleepSession.readDay(repo, date);
    for (final row in rows) {
      if (replacing != null && row.sameEntry(replacing)) {
        found = true;
        continue;
      }
      if (!row.nap && !nap && date == day) return SleepEntryError.conflict;
      if (row.removed) {
        if (nap && row.nap && row.start == s) return SleepEntryError.conflict;
        continue;
      }
      if (row.start == null && (date == first || date == last)) {
        return SleepEntryError.conflict;
      }
      if (row.start != null && row.end != null && s < row.end! && e > row.start!) {
        return SleepEntryError.conflict;
      }
    }
  }
  return found ? null : SleepEntryError.conflict;
}
