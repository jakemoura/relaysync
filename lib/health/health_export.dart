// health_export.dart — write each day's derived metrics to the platform health
// store: Apple Health (HealthKit) on iOS, Google Health Connect on Android.
//
// Apple: opt-in vitals, wake-confirmed sleep, strap steps and optional energy.
// HealthKit sync identifiers update only matching samples without clearing
// a range. Workouts belong to Apple Watch, not this app.
// Never export proprietary scores, relative temperature or local unitless estimates.
//
// Health Connect: a day is exported AS SOON AS it's derived (no waiting
// for finalization). Because a recent day can re-derive, every export DELETES our
// prior samples for that day's window before writing fresh ones — so re-running
// never duplicates. Days in the contiguous FINALIZED prefix are immutable, so once
// exported they're skipped (tracked by the `health_export_through` cursor); the
// recent tail is re-written each pass until it finalizes.
//
// Nothing here throws — a missing/locked health store yields a HealthLinkState or
// a 0 count, never an exception.

import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:math' as math;
import 'dart:ui' show AppLifecycleState;

import 'package:android_intent_plus/android_intent.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart' show SchedulerBinding;
import 'package:flutter/services.dart';
import 'package:health/health.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart' show Database, DatabaseException, DatabaseExecutor;

import '../ble/adapters/signals.dart' show InputSignal;
import '../compute/derivation_engine.dart' show DerivationEngine, kAlgoVersion, kWakeConfirmMarginSec;
import '../compute/derive_prepare.dart' show substrateFromDecodedPage;
import '../compute/periodic_hrv.dart';
import '../compute/profile.dart';
import '../compute/relay_energy.dart';
import '../compute/relay_recovery_hrv.dart' show selectedSleepSdnn;
import '../compute/substrate.dart' show kMaxPlausibleRrMs, kNocturnalSearchLookbackSec, plausibleRrOrNull;
import '../data/activity_policy.dart';
import '../data/day_label.dart';
import '../data/db.dart';
import '../data/hrv_v18.dart';
import '../state/prefs.dart';
import '../state/experimental_oxygen.dart';
import '../sync/file_log.dart';
import 'apple_sync_history.dart';
import 'health_heart_rate_batch.dart';
import 'health_permission_status.dart';
import 'health_primary_measurements.dart';
import 'health_rmssd_export.dart';
import 'health_sleep_session.dart';
import 'health_weight_export.dart';
import 'legacy_intervals.dart';

part 'health_periodic_hrv.dart';
part 'apple_sync_record.dart';
part 'health_direct_oxygen.dart';

/// What we can do with the health store right now.
enum HealthLinkState {
  unknown,
  ready, // permission granted, can write
  needsPermission, // store available, user hasn't granted write access
  notInstalled, // Android: Health Connect not installed
  needsUpdate, // Android: Health Connect needs a Play update
  unsupported, // no health store on this device (iPad / simulator)
}

/// The user's "sync to Apple Health / Health Connect" switch. `AppState` owns
/// the toggle; the key lives here so an export seam reached without an
/// AppState can honour the same answer instead of keeping a second copy of the
/// string.
const String kHealthSyncPref = 'health_sync';

const appleEnergyPrefs = {
  HealthPermType.activeEnergy: 'health_share_active_energy',
  HealthPermType.basalEnergy: 'health_share_basal_energy',
};

const appleMeasurementPrefs = {
  ...appleHrvPrefs,
  HealthPermType.wristTemperature: 'health_share_wrist_temperature',
};

const appleOptionalPrefs = {...appleEnergyPrefs, ...appleMeasurementPrefs};

const appleCoreTypes = {
  HealthPermType.sleep, HealthPermType.steps, HealthPermType.heartRate,
  HealthPermType.restingHr, HealthPermType.respRate,
};

// Only installations that explicitly narrowed the original scope have a key.
Set<HealthPermType> appleCoreSelection(Object? stored) {
  if (stored == null) return appleCoreTypes;
  final keys = stored is String ? stored.split(',') : const <String>[];
  return appleCoreTypes.where((type) => keys.contains(type.key)).toSet();
}

enum _MeasurementWrite { unavailable, pending, unchanged, written }

Set<HealthPermType> appleOptionalChoices(SharedPreferences prefs) => {
  for (final e in appleOptionalPrefs.entries)
    if (_selected(e.key, prefs.get(e.value))) e.key,
};

bool _selected(HealthPermType type, Object? choice) =>
    appleHrvPrefs.containsKey(type) ? choice is int && choice > 0 : choice == true;

const _sleepHealthTypes = <HealthDataType>{
  HealthDataType.SLEEP_DEEP,
  HealthDataType.SLEEP_REM,
  HealthDataType.SLEEP_LIGHT,
  HealthDataType.SLEEP_AWAKE,
  // The night's envelope. Health Connect models it as a SleepSessionRecord
  // parent; HealthKit has no session record, so the enclosing bar is an
  // `inBed` sleepAnalysis sample. Only one of the two is ever asked for —
  // see `_types`. Native writers own delete+write on both stores; this set is
  // the authorization scope, not the plugin rewrite loop.
  HealthDataType.SLEEP_SESSION,
  HealthDataType.SLEEP_IN_BED,
};

/// The envelope type the OTHER store uses, which this one must never be sent.
///
/// SLEEP_SESSION is Health-Connect-only. Handing it to HealthKit is not a
/// harmless no-op: the plugin resolves an unknown key to bodyMass and runs a
/// sample query for a type we never asked permission for, which errors — and
/// the error path never calls back, so `delete()` never completes. That hangs
/// the day's export, which is the stall (#239/#225) this whole seam exists to
/// stop, re-entered through the delete side.
HealthDataType _foreignSleepEnvelope(bool isApplePlatform) => isApplePlatform
    ? HealthDataType.SLEEP_SESSION
    : HealthDataType.SLEEP_IN_BED;

List<HealthDataType> healthDeleteTypes({required bool isApplePlatform}) {
  if (isApplePlatform) return const [];
  // Sleep and (on Android) minute HR are owned by native replace writers.
  // Keeping sleep on the plugin delete list re-opens the HealthKit hang:
  // unknown keys map to bodyMass and `delete()` never callbacks.
  return <HealthDataType>[
    HealthDataType.RESTING_HEART_RATE,
    HealthDataType.HEART_RATE_VARIABILITY_RMSSD,
    HealthDataType.RESPIRATORY_RATE,
    HealthDataType.ACTIVE_ENERGY_BURNED,
    HealthDataType.BASAL_ENERGY_BURNED,
    HealthDataType.STEPS,
    HealthDataType.WORKOUT,
  ];
}

/// The kcal a workout sample carries, or null when it carries none.
///
/// Health Connect stores a workout's energy as a separate
/// TotalCaloriesBurnedRecord inserted in the same atomic batch, so without that
/// write permission the whole workout write fails. On both platforms the
/// session's kcal also stays in the day's hourly active energy, which is what
/// the store's daily active-energy total is built from.
@visibleForTesting
int? healthWorkoutEnergyKcal(
  Map<String, Object?> r, {
  required bool isApplePlatform,
}) => isApplePlatform ? (r['calories'] as num?)?.round() : null;

/// Does a `delete()` answer mean the window is now clear of OUR samples — i.e.
/// is it safe to write the replacement?
///
/// The two stores answer the EMPTY range differently, so the raw bool cannot be
/// read the same way on both, and reading it wrong breaks the delete-then-write
/// idempotency in opposite directions:
///
///   * Health Connect (`HealthPlugin.deleteData`) calls `deleteRecords` over a
///     time range and reports success unless it THREW. A zero-match range is a
///     normal success. So `false` there is always a genuine failure — a denied
///     permission, an unmapped type, a store error — and the samples we meant
///     to replace may well still be sitting there.
///
///   * HealthKit (`SwiftHealthPlugin.delete`) queries our own samples
///     (`HKSource.default()`) and hands whatever came back to
///     `HKHealthStore.delete`, which Apple documents as: "Deleting an empty
///     array fails with an `errorInvalidArgument` error." So on Apple `false`
///     is the NORMAL answer for a window we have never written — every FIRST
///     export of every day and every workout sees it — and it says nothing
///     about whether a real sample survived.
///
/// Hence: gate the write on Android, never on Apple. Trusting Apple's `false`
/// is not optimism, it is the only reading the platform supports; and the
/// HealthKit failures that CAN leave one of our samples behind (share
/// permission never requested, or denied) suppress the following write for the
/// same reason, so they cannot produce the duplicate this gate exists to stop.
///
/// Parameterised on [ios] rather than reading `Platform` for the same reason
/// [healthActivityForType] is — so a host-VM test can exercise both branches.
@visibleForTesting
bool healthDeleteClearedRange({required bool deleted, required bool ios}) =>
    deleted || ios;

/// Where a day's nightly RHR/HRV/resp samples go: the sleep midpoint, kept
/// inside [dayStart, dayEnd). The day's delete only covers its own window, so a
/// midpoint before midnight (a night mostly spent the evening before) would sit
/// in the previous day, where nothing clears it once that day is finalized, and
/// every rewrite of this day would stack another copy. Falls back to wake, then
/// noon.
@visibleForTesting
DateTime healthNightlyScalarTime({
  required num? onsetMs,
  required num? offsetMs,
  required DateTime dayStart,
  required DateTime dayEnd,
}) {
  bool inDay(DateTime t) => !t.isBefore(dayStart) && t.isBefore(dayEnd);
  if (onsetMs != null && offsetMs != null) {
    final mid = DateTime.fromMillisecondsSinceEpoch(
      ((onsetMs + offsetMs) / 2).round(),
    );
    if (inDay(mid)) return mid;
    final wake = DateTime.fromMillisecondsSinceEpoch(offsetMs.round());
    if (inDay(wake)) return wake;
  }
  return dayStart.add(const Duration(hours: 12));
}

/// Health Connect uses the headline RMSSD. Legacy Apple SDNN (test reference
/// only, never exported by the sampled writer) prefers quiet sleep,
/// otherwise the original five-minute index. Never the whole-night `sdnn`:
/// hours of HR drift roughly double it against what Apple Health and other
/// apps write as HRV SDNN (#315). A bundle derived before `sdnn_window`
/// existed (no `sdnn_window` key) falls back to its stored SDNN index, the
/// same statistic without the per-window beat floor.
@visibleForTesting
num? healthHrvExportValue(Map<String, dynamic> b, {required bool apple}) {
  if (apple) return selectedSleepSdnn(b)?.value;
  final scalars = b['scalars'];
  return scalars is Map && scalars['rmssd'] is num ? scalars['rmssd'] as num : null;
}

/// The step samples to write for a day: the strap's on-chip counter spans,
/// and only when that counter is the day's answer (`source: strap_counter`).
/// Any day the phone counted gets nothing, because the phone already writes
/// its own steps to the store and ours would double them.
@visibleForTesting
List<({DateTime start, DateTime end, int steps})> healthStepSpans(
  Map<String, dynamic> b,
) {
  final steps = b['steps'];
  if (steps is! Map || steps['source'] != 'strap_counter') return const [];
  final spans = steps['spans'];
  if (spans is! List) return const [];
  return [
    for (final s in spans)
      if (s is Map &&
          s['start_ts'] is int &&
          s['end_ts'] is int &&
          s['steps'] is int &&
          (s['steps'] as int) > 0 &&
          (s['end_ts'] as int) > (s['start_ts'] as int))
        (
          start: DateTime.fromMillisecondsSinceEpoch(
              (s['start_ts'] as int) * 1000),
          end: DateTime.fromMillisecondsSinceEpoch((s['end_ts'] as int) * 1000),
          steps: s['steps'] as int,
        ),
  ];
}

/// Cursor for the one-shot Apple Health sleep rewrite. Bump when the writer
/// changes enough that nights already sitting in HealthKit should be replaced
/// (plugin Core/in-bed misses, leftover 11pm fragments). Does not bump
/// `kAlgoVersion` — derived metrics are unchanged. `apple-native-2` (#315):
/// replay so every night's HRV SDNN already in HealthKit is replaced by the
/// short-window value ([healthHrvExportValue]).
const kHealthSleepExportEpoch = 'apple-native-2';
const kHealthSleepExportEpochCursor = 'health_sleep_export_epoch';

Future<void> ensureHealthSleepExportEpoch({
  required Future<String?> Function(String name) getCursor,
  required Future<void> Function(String name, String value) setCursor,
  String epoch = kHealthSleepExportEpoch,
  required bool isApplePlatform,
}) async {
  // APPLE ONLY. The cursor clear forces a full replay (up to 400 day
  // bundles: type deletes, hourly energy, the minute-HR batch) so nights
  // already in HealthKit get rewritten by the native writer. Nothing about
  // the HEALTH CONNECT writer changed with this epoch — clearing on Android
  // would replay every bundle for zero benefit. The caller passes the same
  // platform flag it already computes for the delete types.
  if (!isApplePlatform) return;
  if (await getCursor(kHealthSleepExportEpochCursor) == epoch) return;
  await setCursor('health_export_through', '');
  await setCursor('health_export_retry_state', '');
  await setCursor(kHealthSleepExportEpochCursor, epoch);
}

/// Hourly buckets spanning [dayStart, dayEnd), shared by the active/basal
/// energy writers. Each bucket is a real elapsed clock-hour (not 1/24th of the
/// day's span — that would give 57.5min/62.5min "hours" on DST-transition
/// days); the day's actual length (23/24/25 real hours) instead changes the
/// bucket count, with the final bucket clipped to dayEnd so it never spills
/// into the next calendar day. Today stops at [now]: its energy so far belongs
/// in the hours that have happened, not spread into ones that haven't.
@visibleForTesting
List<DateTime> healthEnergyBucketBounds(
  DateTime dayStart,
  DateTime dayEnd,
  DateTime now,
) {
  final end = now.isBefore(dayEnd) ? now : dayEnd;
  final bounds = <DateTime>[dayStart];
  while (bounds.last.isBefore(end)) {
    final next = bounds.last.add(const Duration(hours: 1));
    bounds.add(next.isAfter(end) ? end : next);
  }
  return bounds;
}

const kHealthStepsPrefixPurgeCursor = 'health_steps_prefix_purged';

/// One-shot purge of the legacy STEPS samples on days behind the export
/// [cursor]. The per-day purge only runs for days exportAll still exports, and
/// days already behind the cursor are never exported again, so on a store that
/// never had its cursor cleared those samples would stay forever.
///
/// Returns whether the purge is done. Until it is, nothing may write steps:
/// a purge that finishes later, behind an advanced cursor, deletes those and
/// nothing rewrites them. [deleteSteps] answers "is the range clear", already
/// read per platform (see [healthDeleteClearedRange]).
Future<bool> purgeLegacyStepsBehindCursor({
  required String cursor,
  required Future<String?> Function(String name) getCursor,
  required Future<void> Function(String name, String value) setCursor,
  required Future<bool> Function(DateTime start, DateTime end) deleteSteps,
}) async {
  if ((await getCursor(kHealthStepsPrefixPurgeCursor) ?? '').isNotEmpty) {
    return true;
  }
  // An empty cursor (first export, or a reset) still has to finish the purge
  // now, before this pass writes strap-counter steps.
  final d = DateTime.tryParse(cursor) ?? DateTime.now();
  try {
    // HealthKit and Health Connect only delete this app's own samples.
    final cleared = await deleteSteps(
      DateTime.fromMillisecondsSinceEpoch(0),
      DateTime(d.year, d.month, d.day + 1),
    );
    if (!cleared) return false;
    await setCursor(
        kHealthStepsPrefixPurgeCursor, cursor.isEmpty ? 'initial' : cursor);
    return true;
  } catch (e) {
    debugPrint('[health] purge legacy steps behind $cursor: $e');
    return false;
  }
}

bool shouldAttemptHealthExport({
  required int attempts,
  required int maxAttempts,
  required DateTime now,
  required DateTime? lastAttempt,
  required Duration backoff,
  DateTime? lastSuccess,
  Duration minRewriteInterval = Duration.zero,
  bool force = false,
}) {
  if (force) return true;
  // Success-side throttle for the re-written recent tail: a NON-finalized day
  // that just exported cleanly is byte-identical minutes later, but exportAll
  // runs on every drain/derive pass, so without this the full delete+rewrite
  // (hourly buckets + minute HR) hit the health store every ~10 min around the
  // clock. Finalized days pass Duration.zero and are unaffected; forceRetry
  // and finalization (which resets the retry entry) still bypass.
  // A future stamp (clock corrected backwards) counts as elapsed.
  if (lastSuccess != null) {
    final since = now.difference(lastSuccess);
    if (!since.isNegative && since < minRewriteInterval) return false;
  }
  if (attempts >= maxAttempts) return false;
  if (lastAttempt == null) return true;
  final waited = now.difference(lastAttempt);
  return waited.isNegative || waited >= backoff;
}

bool shouldAttemptHealthBulkExport({
  required int attempts,
  required int maxAttempts,
  required DateTime now,
  required DateTime? lastAttempt,
  required Duration backoff,
  required bool prioritySleepAlreadyWritten,
  DateTime? lastSuccess,
  Duration minRewriteInterval = Duration.zero,
  bool force = false,
}) {
  // A non-zero rewrite interval means the mutable recent tail (today and the
  // not-yet-finalized days). Its failures retry on that same cadence, with no
  // escalating backoff and no cap: it is delete-then-write anyway, and one
  // failing write (a type the user denied, a store that errors while the phone
  // is locked during background syncs) fails every pass, so the 2h/6h/24h
  // tiers and then the cap froze today's minute HR in Health until the day
  // finalized, days later. A failing tail day never moves the cursor, so there
  // is nothing for a cap to unwedge here.
  final tail = minRewriteInterval > Duration.zero;
  return shouldAttemptHealthExport(
    attempts: tail ? 0 : attempts,
    maxAttempts: maxAttempts,
    now: now,
    lastAttempt: lastAttempt,
    backoff: tail ? minRewriteInterval : backoff,
    lastSuccess: lastSuccess,
    minRewriteInterval: minRewriteInterval,
    force: force || prioritySleepAlreadyWritten,
  );
}

class PrioritySleepExportResult {
  const PrioritySleepExportResult({
    required this.date,
    required this.succeeded,
  });

  final String? date;
  final bool succeeded;
}

Future<PrioritySleepExportResult> exportNewestPrioritySleep({
  required Iterable<MapEntry<String, Map<String, dynamic>>> newestFirstDays,
  required Future<bool> Function(Map<String, dynamic>) write,
}) async {
  for (final day in newestFirstDays) {
    if (normalizeHealthSleepSession(day.value) == null) continue;
    return PrioritySleepExportResult(
      date: day.key,
      succeeded: await write(day.value),
    );
  }
  return const PrioritySleepExportResult(date: null, succeeded: true);
}

Future<PrioritySleepExportResult> exportPrioritySleepBeforeBulk({
  required Iterable<MapEntry<String, Map<String, dynamic>>> newestFirstDays,
  required Future<bool> Function(Map<String, dynamic>) write,
  required Future<void> Function(String? androidSleepAlreadyWritten) exportBulk,
}) async {
  PrioritySleepExportResult priorityResult;
  try {
    priorityResult = await exportNewestPrioritySleep(
      newestFirstDays: newestFirstDays,
      write: write,
    );
  } catch (e) {
    debugPrint('[health] write priority Android sleep session: $e');
    priorityResult = PrioritySleepExportResult(
      date: newestFirstDays
          .where((d) => normalizeHealthSleepSession(d.value) != null)
          .firstOrNull
          ?.key,
      succeeded: false,
    );
  }
  // A failed sleep write must not hold the rest of the export. Health Connect
  // grants each type separately, so a user who leaves Sleep off (another app
  // owns it) fails this write on every pass; holding bulk behind it meant no
  // heart rate, RHR, HRV, energy or workouts ever reached the store. Bulk is
  // told nothing was written, so it retries the sleep as part of that day and
  // the day stays out of the cursor until the whole day lands.
  await exportBulk(priorityResult.succeeded ? priorityResult.date : null);
  return priorityResult;
}

/// The newest due day carrying a sleep session. Each day is gated BEFORE it is
/// decoded: today is never finalized and is re-gated on every ~10 min pass, so
/// decoding first threw the bundle away on most passes.
Future<MapEntry<T, Map<String, dynamic>>?> findDuePrioritySleepDay<T>({
  required Iterable<T> newestFirstDays,
  required bool Function(T day) isDue,
  required Future<Map<String, dynamic>?> Function(T day) load,
}) async {
  for (final day in newestFirstDays) {
    if (!isDue(day)) continue;
    final bundle = await load(day);
    if (bundle == null || bundle['skipped'] == true) continue;
    if (normalizeHealthSleepSession(bundle) != null) {
      return MapEntry(day, bundle);
    }
  }
  return null;
}

/// The export cursor that puts [date] back in front of it, or null when [date]
/// is already ahead (an empty cursor means nothing has been skipped yet).
/// exportAll skips every day at or before the cursor, so an edit to a day
/// behind it would otherwise never be written again.
String? healthExportCursorBefore(String cursor, String date) {
  if (cursor.isEmpty || cursor.compareTo(date) < 0) return null;
  final d = DateTime.parse(date);
  return dayLabelOf(DateTime(d.year, d.month, d.day - 1));
}

/// Drops the success stamps for [date] and every day after it, so an edit to
/// a day sitting above the cursor (an older day still retrying) is written
/// again instead of being skipped as already exported. Failure entries keep
/// their backoff. True when anything was removed.
bool dropHealthExportStampsFrom(Map<String, dynamic> retryState, String date) {
  final before = retryState.length;
  retryState.removeWhere(
    (d, v) => d.compareTo(date) >= 0 && v is Map && v['ok_ms'] != null,
  );
  return retryState.length != before;
}

class HealthExportSingleFlight {
  Future<int>? _inFlight;
  bool _inFlightForced = false;
  Future<int>? _forcedNext;

  /// A derive can finish after the running pass read its rows. Coalesce
  /// those updates into the next pass, not the now-stale one.
  Future<int> afterCurrent(Future<int> Function() export) async {
    final current = _forcedNext ?? _inFlight;
    if (current != null) {
      try {
        await current;
      } catch (e) {
        debugPrint('[health] previous export failed: $e');
      }
    }
    return run(export);
  }

  /// [force] is a caller that needs a forced pass (Sync now). Handing it a
  /// running non-forced pass skips the backing-off and given-up days only a
  /// forced pass revives, so it gets its own pass once that one ends.
  Future<int> run(Future<int> Function() export, {bool force = false}) {
    final current = _inFlight;
    if (current != null) {
      if (!force || _inFlightForced) return current;
      return _forcedNext ??= current
          .then<void>((_) {}, onError: (Object _) {})
          .then((_) {
            _forcedNext = null;
            return run(export, force: true);
          });
    }

    late final Future<int> operation;
    operation = Future<int>.sync(export).whenComplete(() {
      if (identical(_inFlight, operation)) _inFlight = null;
    });
    _inFlight = operation;
    _inFlightForced = force;
    return operation;
  }
}

/// Serializes calls through a chained tail Future so overlapping ops run one
/// at a time instead of interleaving. Unlike [HealthExportSingleFlight]
/// (which coalesces concurrent IDENTICAL calls into one shared result), every
/// call here still runs — just never concurrently with another.
///
/// [HealthExporter] uses one of these to close the exportAll-vs-exportWorkout
/// race on `HealthDataType.WORKOUT`: both do their own delete-then-write on
/// the same singleton, and `healthDeleteClearedRange`'s Apple semantics can't
/// tell "delete found nothing yet" apart from "delete cleared a survivor", so
/// two interleaved passes can both proceed to write and double the workout.
// ponytail: one global lock, not a per-day/per-session keyed lock map — each
// guarded op is a short bounded delete+write. Upgrade to keyed locks only if
// profiling shows real contention (e.g. many sessions exporting at once).
class _AsyncMutex {
  Future<void>? _tail;

  Future<T> run<T>(Future<T> Function() op) {
    final previous = _tail ?? Future<void>.value();
    final completer = Completer<void>();
    _tail = completer.future;
    return previous.then((_) => op()).whenComplete(() {
      // An idle shared lock must not retain a completed caller's async zone.
      if (identical(_tail, completer.future)) _tail = null;
      completer.complete();
    });
  }
}

class HealthExporter {
  final _health = Health();
  final _workoutLock = _AsyncMutex();
  final _androidSleep = HealthConnectSleepSessionExporter(
    writer: MethodChannelHealthConnectSleepSessionWriter(),
  );
  static const _appleChannel = MethodChannel('openstrap/health_auth');
  final _rmssdWriter = HealthKitRmssdWriter();
  final HealthConnectHeartRateWriter _androidHeartRate;
  final HealthAuthReader _authReader;
  bool _configured = false;

  /// Upper bound on one plugin `delete()`. HealthKit's delete runs a sample
  /// query first, and when that query errors (the store is locked while the
  /// phone is, which is exactly when a background drain exports) the plugin
  /// returns without ever calling back. Every workout write and every
  /// exportAll runs under [_workoutLock], so one hung delete used to freeze
  /// all health export until the app was killed. A timed-out delete reads as
  /// "not cleared", so nothing is written beside a possible survivor and the
  /// next pass retries.
  final Duration _deleteTimeout;

  /// Set when a delete timed out during the current lock hold. A store that
  /// hangs one delete hangs every one after it (the locked-phone case), so
  /// the rest of the hold skips the native call instead of burning another
  /// [_deleteTimeout] per type per day, and exportAll stops walking days.
  /// Cleared at the start of every [_workoutLock] hold.
  bool _storeHung = false;

  /// Native deletes still running. [Future.timeout] doesn't cancel the
  /// plugin call, so a delete that timed out can still land after a later
  /// pass wrote into its range and take those samples with it.
  final _pendingDeletes =
      <({HealthDataType type, DateTime start, DateTime end, Stopwatch age})>[];

  // ponytail: a hung native call may never call back, so the hold is capped;
  // a delete landing after the cap can still remove a newer sample.
  static const _kPendingDeleteHold = Duration(minutes: 30);

  /// Age is a monotonic [Stopwatch], so wall-clock changes in either
  /// direction can't shorten or stretch the hold.
  @visibleForTesting
  static bool pendingDeleteExpired(Duration age) => age >= _kPendingDeleteHold;

  /// Every native delete goes through here. One that overlaps a delete of the
  /// same type still running reads as a busy store (a timeout): nothing gets
  /// written into that range and the pass ends without spending an attempt.
  Future<bool> _nativeDelete(
    HealthDataType type,
    DateTime start,
    DateTime end,
  ) {
    _pendingDeletes.removeWhere((d) => pendingDeleteExpired(d.age.elapsed));
    if (_pendingDeletes.any((d) =>
        d.type == type && d.start.isBefore(end) && start.isBefore(d.end))) {
      return Future.error(
          TimeoutException('an earlier ${type.name} delete is still running'));
    }
    final entry = (type: type, start: start, end: end, age: Stopwatch()..start());
    _pendingDeletes.add(entry);
    final f = _health.delete(type: type, startTime: start, endTime: end);
    f.whenComplete(() => _pendingDeletes.remove(entry)).ignore();
    return f.timeout(_deleteTimeout);
  }

  /// Set when the legacy steps prefix purge hasn't finished: step writes wait
  /// for it (see [purgeLegacyStepsBehindCursor]).
  bool _stepWritesHeld = false;

  /// Set by [_exportDay] when the day failed only because its steps were held
  /// behind the purge: exportAll keeps it pending without spending an attempt.
  bool _dayHeldForPurge = false;

  /// Set when saving a day's purge retry intent fails in the current pass so
  /// a later day's confirmed delete cannot advance `_stepsPurgedThrough` past
  /// the unrecorded day.
  bool _stepsPurgeCursorHeld = false;

  final bool? _isAppleOverride;
  final bool _checkLegacyWrites;
  final DateTime Function() _now;

  HealthExporter({
    HealthConnectHeartRateWriter? androidHeartRate,
    HealthAuthReader? authReader,
    @visibleForTesting Duration deleteTimeout = const Duration(seconds: 30),
    @visibleForTesting bool? isApple,
    @visibleForTesting bool checkLegacyWrites = false,
    @visibleForTesting DateTime Function()? now,
  }) : _isAppleOverride = isApple,
       _checkLegacyWrites = Platform.isIOS || checkLegacyWrites,
       _now = now ?? DateTime.now,
       _androidHeartRate =
           androidHeartRate ?? MethodChannelHealthConnectHeartRateWriter(),
       _authReader = authReader ?? MethodChannelHealthAuthReader(),
       _deleteTimeout = deleteTimeout;

  /// The process-wide exporter. `AppState` holds this one, and so does every
  /// seam that lands a session without a widget tree to read AppState from —
  /// the coach's `add_completed_workout` tool has only a [LocalRepository].
  /// Lazily built, so importing this file starts no platform channels.
  static final HealthExporter shared = HealthExporter();

  /// [exportWorkout] for a caller that holds the ID it just wrote rather than
  /// the row: `logManualWorkout` returns `workout_id`, not the session. This
  /// is the seam issue #130 is actually about — a workout logged from the
  /// coach (or any non-UI path) otherwise reaches the health store only if a
  /// full-day export happens to run afterwards, which needs a `day_result`
  /// row AND a derive pass, so a hand-logged session can sit unexported for
  /// hours.
  ///
  /// GATED ON [kHealthSyncPref], because unlike `AppState.stopWorkout` these
  /// callers have no `healthSyncEnabled` to check first — and writing to the
  /// platform store with the switch off is exactly the thing the switch is
  /// for. Best-effort: never throws, false when nothing was written.
  static Future<bool> exportWorkoutId(String? id) async {
    if (isApple || id == null || id.isEmpty) return false;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(kHealthSyncPref) != true) return false;
      // The row is read INSIDE the workout lock, not before queueing for it:
      // callers fire this without awaiting it, so a retime can land while it
      // waits. A snapshot taken before the wait would then write the old
      // window after the retime's own delete had cleared it, leaving a stale
      // workout beside the new one (#1174 review).
      return await shared._workoutLock.run(() async {
        final row = await LocalDb.session(id);
        if (row == null) return false;
        // Rule R6: a flag-off sensor's score is not exported either.
        return shared._exportWorkoutLocked(
            (await LocalDb.withoutFlagOffScores([row])).first);
      });
    } catch (e) {
      debugPrint('[health] exportWorkoutId $id: $e');
      return false;
    }
  }

  @visibleForTesting
  Future<T> debugRunLocked<T>(Future<T> Function() op) => _workoutLock.run(op);

  /// Rewind the export cursor so the next [exportAll] re-writes [date] and
  /// every day after it. Under the same lock as [exportAll], so a pass already
  /// running can't advance the cursor back over it. Never throws.
  static Future<void> reexportFrom(String date) async {
    try {
      await shared._workoutLock.run(() async {
        final cursor = await LocalDb.getCursor('health_export_through') ?? '';
        final next = healthExportCursorBefore(cursor, date);
        if (next != null) {
          await LocalDb.setCursor('health_export_through', next);
        }
        final retryState = await shared._loadRetryState();
        if (dropHealthExportStampsFrom(retryState, date)) {
          await LocalDb.setCursor(_kRetryCursor, jsonEncode(retryState));
        }
      });
    } catch (e) {
      debugPrint('[health] reexportFrom $date: $e');
    }
  }

  /// [deleteWorkoutWindow] then [write], under ONE hold of the workout lock.
  /// Releasing the lock between the two let a queued [exportWorkoutId] read the
  /// still-old row and write the old sample back after the delete, where
  /// nothing would ever clear it (#1174 review). [write] runs even when the
  /// Health sync is off or the store is unavailable, just without the lock.
  static Future<T> retimeWorkout<T>(
      int oldStart, int oldEnd, Future<T> Function() write) async {
    if (isApple) return write();
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(kHealthSyncPref) != true) return write();
      await shared._ensureConfigured();
      if (await shared._androidUnavailable() != null) return write();
    } catch (e) {
      debugPrint('[health] retimeWorkout: $e');
      return write();
    }
    return shared._workoutLock.run(() async {
      shared._storeHung = false;
      try {
        await shared._deleteOwnSamples(
          HealthDataType.WORKOUT,
          DateTime.fromMillisecondsSinceEpoch(oldStart * 1000),
          DateTime.fromMillisecondsSinceEpoch(oldEnd * 1000),
        );
      } catch (e) {
        debugPrint('[health] retimeWorkout delete: $e');
      }
      return write();
    });
  }

  /// Clear a stale workout's OLD window before the caller writes its retimed
  /// replacement. [exportWorkout] only ever deletes inside the row's CURRENT
  /// `[start,end]` — fine for a same-window re-export, but `setWorkoutWindow`
  /// narrowing or moving a session leaves its previous Health sample outside
  /// that window, so it survives untouched. Call this with the row's window
  /// as it stood BEFORE the retime, then let the normal exportWorkoutId path
  /// write the new one. Best-effort; never throws.
  static Future<void> deleteWorkoutWindow(int startTs, int endTs) async {
    if (isApple) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(kHealthSyncPref) != true) return;
      await shared._ensureConfigured();
      if (await shared._androidUnavailable() != null) return;
      await shared._workoutLock.run(() {
        shared._storeHung = false;
        return shared._deleteOwnSamples(
          HealthDataType.WORKOUT,
          DateTime.fromMillisecondsSinceEpoch(startTs * 1000),
          DateTime.fromMillisecondsSinceEpoch(endTs * 1000),
        );
      });
    } catch (e) {
      debugPrint('[health] deleteWorkoutWindow: $e');
    }
  }

  /// True on iOS/macOS (Apple Health); false on Android (Health Connect).
  static bool get isApple => Platform.isIOS || Platform.isMacOS;

  /// [isApple], or what a test pinned through the constructor. The host VM is
  /// macOS on a Mac and Linux in CI, so a test of one store's behaviour
  /// otherwise passes or fails depending on whose machine runs it.
  bool get _apple => _isAppleOverride ?? isApple;

  /// Display name of the platform health store.
  static String get storeName => isApple ? 'Apple Health' : 'Health Connect';

  /// The authorization scope, in request order — what the settings screen
  /// lists as permission rows.
  List<HealthDataType> get requestedHealthTypes => _types;

  /// Per-type WRITE authorization as the store reports it, keyed by
  /// [HealthPermType.key]. Apple: read over the native `openstrap/health_auth`
  /// channel, because HealthKit answers `authorizationStatus` for the share
  /// side (only read denial is withheld) and the plugin cannot see write auth.
  /// Android: all `unknown` — Health Connect's hasPermissions(WRITE) is
  /// unreliable (see the gate comment above), so the UI sends the user to
  /// Health Connect's own permission screen instead of showing a possibly
  /// wrong list. Never throws; unreadable stays `unknown`.
  Future<Map<String, HealthWriteAuth>> permissionStatuses() async {
    final keys = [for (final t in healthPermTypesFor(await _selectedTypes())) t.key];
    if (!_apple) {
      return {for (final k in keys) k: HealthWriteAuth.unknown};
    }

    keys.addAll(await _selectedMeasurements());
    final statuses = await _authReader.read(keys);
    return {
      for (final key in keys) key: statuses[key] ?? HealthWriteAuth.unknown,
    };
  }

  Future<HealthWriteAuth> oxygenStatus() async {
    final key = HealthPermType.oxygenSaturation.key;
    return (await _authReader.read([key]))[key] ?? HealthWriteAuth.unknown;
  }

  // A refused withdrawal can leave a timestamp without a live paired grant.
  Future<HealthWriteAuth> _selectedOxygenStatus(ExperimentalOxygen? oxygen) async {
    if (oxygen == null || !oxygen.sharing) return HealthWriteAuth.unknown;
    final from = (await Prefs.readStored([oxygenSharingKey]))[oxygenSharingKey];
    if (from is! int || from <= 0) return HealthWriteAuth.unknown;
    final status = await oxygenStatus();
    return oxygen.sharing ? status : HealthWriteAuth.unknown;
  }

  Future<List<String>> _selectedMeasurements() async {
    final choices = await Prefs.readStored(appleMeasurementPrefs.values);
    return [
      for (final e in appleMeasurementPrefs.entries)
        if (_selected(e.key, choices[e.value])) e.key.key,
    ];
  }

  /// SDNN on HealthKit, RMSSD on Health Connect.
  HealthDataType get _hrvType => _apple
      ? HealthDataType.HEART_RATE_VARIABILITY_SDNN
      : HealthDataType.HEART_RATE_VARIABILITY_RMSSD;

  Future<List<HealthDataType>> _selectedTypes() async {
    if (!_apple) return _types;
    final choices = await Prefs.readStored([Prefs.appleCoreTypes, ...appleEnergyPrefs.values]);
    final core = appleCoreSelection(choices[Prefs.appleCoreTypes]);
    return [
      for (final type in _types)
        if (core.contains(healthPermTypeOf(type))) type,
      if (choices[appleEnergyPrefs[HealthPermType.activeEnergy]] == true)
        HealthDataType.ACTIVE_ENERGY_BURNED,
      if (choices[appleEnergyPrefs[HealthPermType.basalEnergy]] == true)
        HealthDataType.BASAL_ENERGY_BURNED,
    ];
  }

  List<HealthDataType> get _types => [
    HealthDataType.RESTING_HEART_RATE,
    if (!_apple) _hrvType,
    HealthDataType.RESPIRATORY_RATE,
    HealthDataType.HEART_RATE,
    if (_apple) ...[
      // All Apple sleep stages share this one HealthKit category grant.
      HealthDataType.SLEEP_IN_BED,
      HealthDataType.STEPS,
    ] else ...[
      HealthDataType.ACTIVE_ENERGY_BURNED,
      HealthDataType.BASAL_ENERGY_BURNED,
      HealthDataType.STEPS,
      for (final t in _sleepHealthTypes)
        if (t != _foreignSleepEnvelope(_apple)) t,
      HealthDataType.WORKOUT,
      // Scale weighings use their own writer, never the day-wide cleanup.
      HealthDataType.WEIGHT,
    ],
  ];

  /// The types the per-day delete-then-write pass touches.
  ///
  /// STEPS is deliberately excluded. It is in [_types] only so `request()` asks
  /// for the scope the legacy purge needs; including it here would run a delete
  /// for a type nothing writes on every re-export of the recent (not-yet-
  /// finalized) tail, forever, and would let that delete's failure flip a day's
  /// export to unsuccessful.
  /// Composes both intents on this seam:
  ///   * `healthDeleteTypes` (platform-aware) drops sleep on both stores and
  ///     HEART_RATE on Android, because the native sleep replace writers and
  ///     the minute-HR batch own their own cleanup there.
  ///   * STEPS is then removed on top: only strap-counter days write steps,
  ///     and [_exportDay] clears those itself. Deleting a type we don't write would run on every re-export of the
  ///     not-yet-finalized tail forever, and — since a false `delete()` flips
  ///     `success` — could permanently stall a day's export cursor. The
  ///     historical fabricated samples are handled once by
  ///     [_purgeLegacyStepsIfNeeded] instead, outside the success accounting.
  ///   * HEART_RATE is removed on Apple too: the minute-HR block clears it
  ///     itself, only over the minutes it still has rows for.
  List<HealthDataType> get _rewriteTypes => [
    for (final t in healthDeleteTypes(isApplePlatform: _apple))
      if (t != HealthDataType.STEPS && t != HealthDataType.HEART_RATE) t,
  ];

  /// Cursor for the one-shot legacy-STEPS purge: the newest day CONFIRMED
  /// purged.
  ///
  /// A cursor written by an older release is taken at face value: that release
  /// advanced it even when the store refused the delete, but it kept no per-day
  /// evidence. Re-purging behind it would delete valid strap-counter samples
  /// for days this pass does not rewrite, so the safe choice is to leave those
  /// days alone rather than trade one data defect for a worse one.
  static const _kStepsPurgeCursor = 'health_steps_purged_through';
  String? _stepsPurgedThrough;

  /// Per-day retries for a legacy-STEPS delete the store did NOT confirm.
  ///
  /// `{day: (startMs, endMs)}`, captured when the delete was first refused.
  /// A MAP, not one earliest day: widening a later day's delete over an earlier
  /// one would remove that earlier day's valid strap steps, and only the day
  /// being exported has its steps rewritten afterwards. Each entry is its own
  /// day's absolute bounds, so a timezone change cannot move the retry range
  /// and leave a gap. Written BEFORE the delete is issued and removed only
  /// when that same day's delete is confirmed.
  static const _kStepsPurgePending = 'health_steps_purge_pending';
  Map<String, ({int startMs, int endMs})>? _stepsPurgePending;

  Future<Map<String, ({int startMs, int endMs})>> _loadPendingPurges() async {
    final raw = await LocalDb.getCursor(_kStepsPurgePending) ?? '';
    if (raw.isEmpty) return <String, ({int startMs, int endMs})>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return <String, ({int startMs, int endMs})>{};
      return {
        for (final entry in decoded.whereType<Map>())
          if (entry['day'] is String &&
              entry['start_ms'] is num &&
              entry['end_ms'] is num)
            entry['day'] as String: (
              startMs: (entry['start_ms'] as num).toInt(),
              endMs: (entry['end_ms'] as num).toInt(),
            ),
      };
    } catch (e) {
      debugPrint('[health] steps purge pending: $e');
      return <String, ({int startMs, int endMs})>{};
    }
  }

  Future<void> _savePendingPurges() async {
    final pending = _stepsPurgePending!;
    await LocalDb.setCursor(
      _kStepsPurgePending,
      pending.isEmpty
          ? ''
          : jsonEncode([
              for (final entry in pending.entries)
                {
                  'day': entry.key,
                  'start_ms': entry.value.startMs,
                  'end_ms': entry.value.endMs,
                },
            ]),
    );
  }

  /// Delete the fabricated STEPS samples earlier versions wrote for [date].
  ///
  /// Returns true when [date] is confirmed purged (or already behind the
  /// cursor with no pending retry) and false when the purge could not be
  /// confirmed. Callers treat false like a purge hold (`_dayHeldForPurge`)
  /// so `health_export_through` does not advance past [date] and an ordinary
  /// later pass retries it (delete-then-write) without spending an attempt.
  ///
  /// STRICTLY ONE DAY PER DELETE. A retry keeps that day's own absolute bounds
  /// and runs only while that day is being exported again, which rewrites its
  /// steps immediately afterwards. Widening a delete over earlier days would
  /// erase valid strap-counter samples that nothing rewrites.
  Future<bool> _purgeLegacyStepsIfNeeded(
    String date,
    DateTime dayStart,
    DateTime dayEnd,
  ) async {
    _stepsPurgedThrough ??= await LocalDb.getCursor(_kStepsPurgeCursor) ?? '';
    _stepsPurgePending ??= await _loadPendingPurges();
    final through = _stepsPurgedThrough!;
    final pending = _stepsPurgePending!;
    final retry = pending[date];
    // A day with a persisted retry is being written right now, so its purge
    // runs before its new steps. Days at or before the confirmed cursor
    // without a retry are done.
    if (retry == null && through.isNotEmpty && date.compareTo(through) <= 0) {
      return true;
    }
    if (_storeHung || _stepsPurgeCursorHeld) return false;
    // Steps are held while the prefix purge has not finished. A purge now would
    // delete the current day's valid samples and the held write would not put
    // them back, so leave both the marker and the day for a later pass.
    if (_stepWritesHeld) return false;
    final today = (
      startMs: dayStart.millisecondsSinceEpoch,
      endMs: dayEnd.millisecondsSinceEpoch,
    );
    // A retry keeps the range of the first attempt, but only the part of it
    // that is still THIS day. If the timezone has moved since, the stored range
    // can reach into a neighbouring day that is not being exported now, and
    // that day's valid strap steps would be deleted and never rewritten. A
    // clipped retry can leave a few fabricated samples behind; that is the
    // lesser defect.
    final stored = retry;
    final clipped = stored == null
        ? today
        : (
            startMs: stored.startMs > today.startMs ? stored.startMs : today.startMs,
            endMs: stored.endMs < today.endMs ? stored.endMs : today.endMs,
          );
    final range = clipped.endMs > clipped.startMs ? clipped : today;
    // Retry intent BEFORE the delete: a crash after a refused delete must
    // leave the day recoverable.
    try {
      if (retry == null) {
        pending[date] = range;
        try {
          await _savePendingPurges();
        } catch (_) {
          // The delete below is not issued, so an unrecorded attempt cannot be
          // lost to a crash: take the entry back out of memory and hold the
          // purge cursor so a later day in this pass cannot jump over this one.
          pending.remove(date);
          _stepsPurgeCursorHeld = true;
          rethrow;
        }
      }
      // A false from the store is a genuine failure on Health Connect — the
      // same rule every other delete here reads through this helper — so an
      // unconfirmed purge must not be recorded as done. On Apple a false means
      // "found nothing", which the helper translates back to cleared.
      final cleared = healthDeleteClearedRange(
        deleted: await _nativeDelete(
          HealthDataType.STEPS,
          DateTime.fromMillisecondsSinceEpoch(range.startMs),
          DateTime.fromMillisecondsSinceEpoch(range.endMs),
        ),
        ios: _apple,
      );
      if (!cleared) {
        debugPrint('[health] purge legacy steps $date: the store did not '
            'confirm the delete');
        return false;
      }
      // ONLY this day. This delete did not cover another pending day's range,
      // so that marker must survive for its own re-export.
      pending.remove(date);
      await _savePendingPurges();
      if (!_stepsPurgeCursorHeld &&
          (through.isEmpty || date.compareTo(through) > 0)) {
        _stepsPurgedThrough = date;
        await LocalDb.setCursor(_kStepsPurgeCursor, date);
      }
      return true;
    } catch (e) {
      if (e is TimeoutException) _storeHung = true;
      // Either the retry intent is on disk already, or no delete was issued.
      // Both leave the day retryable and the cursor aiming at it. The entry is
      // NOT taken out of memory here: a delete that threw after the intent was
      // saved must keep it, or the next save for another day would rewrite the
      // file from the map and drop it.
      debugPrint('[health] purge legacy steps $date: $e');
      return false;
    }
  }

  /// Delete OUR [type] samples in [start,end) and report whether the window is
  /// now safe to write into — see [healthDeleteClearedRange] for why the two
  /// stores' `false` cannot be read the same way.
  ///
  /// A THROW is a genuine failure on both stores (and on Apple the only signal
  /// there is), so it is the one case that reports "not cleared" everywhere.
  Future<bool> _deleteOwnSamples(
    HealthDataType type,
    DateTime start,
    DateTime end,
  ) async {
    if (_storeHung) return false;
    try {
      return healthDeleteClearedRange(
        deleted: await _nativeDelete(type, start, end),
        ios: _apple,
      );
    } catch (e) {
      if (e is TimeoutException) _storeHung = true;
      debugPrint('[health] delete ${type.name}: $e');
      return false;
    }
  }

  /// WEIGHT write permission, for the weight export only. Existing users were
  /// authorized before WEIGHT joined [_types] and are never re-prompted by
  /// [request], so a plain attempt would no-op forever. HealthKit hides write
  /// auth, so the one-time request runs there too (idempotent; shows the sheet
  /// only for undetermined types); asked for at most once per install. The per-day pass keeps its
  /// attempt-everything behaviour (see below).
  Future<bool> _weightWriteAllowed() async {
    final types = [HealthDataType.WEIGHT];
    const access = [HealthDataAccess.WRITE];
    final prefs = await SharedPreferences.getInstance();
    return weightWritePermitted(
      check: () async =>
          await _health
              .hasPermissions(types, permissions: access)
              .timeout(_deleteTimeout) ==
          true,
      request: () async {
        try {
          await _health
              .requestAuthorization(types, permissions: access)
              .timeout(_deleteTimeout);
        } catch (e) {
          if (e is TimeoutException) _storeHung = true;
          rethrow;
        }
      },
      asked: () async => prefs.getBool(kHealthWeightPermAskedPref) == true,
      markAsked: () => prefs.setBool(kHealthWeightPermAskedPref, true),
    );
  }

  /// Current WEIGHT grant for the cap-reset transition; null = unknown.
  Future<bool?> _weightGranted() async {
    try {
      return await _health
          .hasPermissions(
            [HealthDataType.WEIGHT],
            permissions: [HealthDataAccess.WRITE],
          )
          .timeout(_deleteTimeout);
    } catch (e) {
      debugPrint('[health] weight grant read: $e');
      return null;
    }
  }

  // We do NOT gate on a write-permission check: HealthKit hides write-auth by
  // design, and Health Connect's hasPermissions(WRITE) frequently returns
  // null/false even after the user grants everything — which would leave the UI
  // stuck on "Grant access" forever. Instead we ATTEMPT every write and let the
  // platform enforce (ungranted writes silently no-op). The only hard gate is
  // store AVAILABILITY (Health Connect installed/updated on Android).

  Future<void> _ensureConfigured() async {
    if (_configured) return;
    try {
      await _health.configure();
      _configured = true;
    } catch (e) {
      debugPrint('[health] configure: $e');
    }
  }

  Future<HealthLinkState?> _androidUnavailable() async {
    if (!Platform.isAndroid) return null;
    try {
      final s = await _health.getHealthConnectSdkStatus();
      if (s == HealthConnectSdkStatus.sdkUnavailable) {
        return HealthLinkState.notInstalled;
      }
      if (s == HealthConnectSdkStatus.sdkUnavailableProviderUpdateRequired) {
        return HealthLinkState.needsUpdate;
      }
    } catch (e) {
      debugPrint('[health] sdkStatus: $e');
    }
    return null;
  }

  Future<bool> _appleEnabled() async =>
      (await Prefs.readStored([kHealthSyncPref]))[kHealthSyncPref] == true;

  Future<bool> canShareAppleSleep() async {
    if (!_apple || !await _appleEnabled()) return false;
    final choices = await Prefs.readStored([Prefs.appleCoreTypes]);
    if (!appleCoreSelection(choices[Prefs.appleCoreTypes]).contains(HealthPermType.sleep)) {
      return false;
    }
    final key = HealthPermType.sleep.key;
    final statuses = await _authReader.read([key]).timeout(_deleteTimeout);
    return statuses[key] == HealthWriteAuth.authorized;
  }

  /// Sampled HRV never depends on legacy sleep verification.
  Future<bool> needsAppleNightUpgrade(String date) async {
    if (!await canShareAppleSleep()) return false;
    final receipt = await LocalDb.getCursor('health_apple_digest:sleep:$date');
    if (receipt != null && receipt.isNotEmpty) return false;
    return (await LocalDb.getCursor('health_apple_sleep_window:$date'))?.isNotEmpty != true;
  }

  Set<String> _appleGrants(Map<String, HealthWriteAuth> statuses) {
    return {
      for (final e in statuses.entries)
        if (e.value == HealthWriteAuth.authorized) e.key,
    };
  }

  /// The sheet finishing does not mean any particular type was granted.
  Future<HealthLinkState> check({ExperimentalOxygen? oxygen}) async {
    try {
      if (_apple) {
        if (!await _appleEnabled()) return HealthLinkState.needsPermission;
        if (_appleGrants(await permissionStatuses()).isNotEmpty) return HealthLinkState.ready;
        // Oxygen has a separate paired grant and isn't in permissionStatuses.
        return await _selectedOxygenStatus(oxygen) == HealthWriteAuth.authorized
            ? HealthLinkState.ready
            : HealthLinkState.needsPermission;
      }
      await _ensureConfigured();
      return await _androidUnavailable() ?? HealthLinkState.ready;
    } catch (e) {
      debugPrint('[health] check: $e');
      return HealthLinkState.unsupported;
    }
  }

  static bool get _canPresentHealthSheet =>
      SchedulerBinding.instance.lifecycleState == AppLifecycleState.resumed;

  /// Open the system grant flow (HealthKit sheet / Health Connect permission UI).
  /// Call from a user gesture.
  Future<HealthLinkState> request({
    HealthPermType? measurement,
    bool coreOnly = false,
    ExperimentalOxygen? oxygen,
  }) async {
    final combinedOxygen = !coreOnly && measurement == null ? oxygen : null;
    try {
      if (_apple) {
        if (!await _appleEnabled()) return HealthLinkState.needsPermission;
      } else {
        await _ensureConfigured();
        final un = await _androidUnavailable();
        if (un != null) return un;
      }
      final selected = await _selectedTypes();
      if (_apple && !await _appleEnabled()) return HealthLinkState.needsPermission;
      if (_apple) {
        final extra = coreOnly ? const <String>[] : await _selectedMeasurements();
        const saturation = HealthPermType.oxygenSaturation;
        final oxygenOnly = measurement == saturation ||
            (measurement == null && selected.isEmpty && extra.isEmpty && !coreOnly);
        if (!coreOnly && (measurement == null || measurement == saturation)) {
          final status = await _selectedOxygenStatus(oxygen);
          if (status == HealthWriteAuth.notDetermined) {
            extra.add(saturation.key);
          } else if (oxygenOnly && status == HealthWriteAuth.authorized) {
            return HealthLinkState.ready;
          }
        }
        if (!_canPresentHealthSheet) return HealthLinkState.needsPermission;
        if (measurement != null && !extra.contains(measurement.key)) {
          return HealthLinkState.needsPermission;
        }
        if (measurement == HealthPermType.rmssd) {
          await requestRmssdIfUndecided();
          return check();
        }
        if (coreOnly || extra.isNotEmpty || !selected.toSet().containsAll(_types)) {
          if (_requestingAppleMeasurement) return HealthLinkState.needsPermission;
          final keys = measurement != null ? [measurement.key] : [
            for (final type in healthPermTypesFor(selected))
              if (!coreOnly || appleCoreTypes.contains(type)) type.key,
            ...extra,
          ];
          if (keys.isEmpty) return HealthLinkState.needsPermission;
          _requestingAppleMeasurement = true;
          try {
            final completed = await _appleChannel.invokeMethod<bool>(
              'requestWrite', {'types': keys},
            );
            if (completed != true) return HealthLinkState.needsPermission;
          } finally {
            _requestingAppleMeasurement = false;
          }
          if (oxygenOnly) {
            return await _selectedOxygenStatus(oxygen) == HealthWriteAuth.authorized
                ? HealthLinkState.ready : HealthLinkState.needsPermission;
          }
          return check(oxygen: combinedOxygen);
        }
      }
      final completed = await _health.requestAuthorization(
        selected,
        permissions: selected.map((_) => HealthDataAccess.WRITE).toList(),
      );
      if (_apple) {
        if (!completed) return HealthLinkState.needsPermission;
        return check(oxygen: combinedOxygen);
      }
      // WEIGHT is in _types: the scale path need not ask a second time.
      await (await SharedPreferences.getInstance()).setBool(
        kHealthWeightPermAskedPref,
        true,
      );
    } catch (e) {
      debugPrint('[health] requestAuthorization: $e');
      if (_apple) return HealthLinkState.needsPermission;
    }
    return HealthLinkState.ready;
  }

  // Settings can include RMSSD in a combined sheet while resume checks it alone.
  bool _requestingAppleMeasurement = false;

  Future<bool> requestRmssdIfUndecided() async {
    if (!_apple || _requestingAppleMeasurement || !_canPresentHealthSheet) return false;
    _requestingAppleMeasurement = true;
    try {
      final pref = appleMeasurementPrefs[HealthPermType.rmssd]!;
      Future<bool> enabled() async {
        final choices = await Prefs.readStored([kHealthSyncPref, pref]);
        return choices[kHealthSyncPref] == true &&
            _selected(HealthPermType.rmssd, choices[pref]);
      }
      if (!await enabled() || await _rmssdWriter.status() != 'notDetermined' ||
          !await enabled() || !_canPresentHealthSheet) {
        return false;
      }
      return await _rmssdWriter.requestAuthorization() == 'authorized' &&
          await _rmssdWriter.status() == 'authorized' && await enabled();
    } finally {
      _requestingAppleMeasurement = false;
    }
  }

  /// Send the user to the Play Store to install Health Connect (Android only).
  Future<void> install() async {
    if (!Platform.isAndroid) return;
    try {
      await _health.installHealthConnect();
    } catch (e) {
      debugPrint('[health] installHealthConnect: $e');
    }
  }

  /// Open the Health Connect app / settings so the user can enable OpenStrap's
  /// access manually — the reliable path when the in-app request dialog is locked
  /// out. Android-only. API 34+ folds HC into system settings; older uses the HC
  /// app, so try the modern action first then fall back.
  Future<void> openSettings() async {
    if (!Platform.isAndroid) return;
    for (final action in const [
      'android.health.connect.action.HEALTH_HOME_SETTINGS',
      'androidx.health.ACTION_HEALTH_CONNECT_SETTINGS',
    ]) {
      try {
        await AndroidIntent(action: action).launch();
        return;
      } catch (e) {
        debugPrint('[health] open settings ($action): $e');
      }
    }
  }

  // ── export ────────────────────────────────────────────────────────────────

  /// Apple completion belongs to a specific day result, not just the date:
  /// a new calculation can recover steps after heart rate was already saved.
  /// Health Connect keeps its finalized prefix. [reset] replays the window.
  /// Returns the number of days written. Never throws.
  // Per-day export retry state, keyed by date, persisted as JSON in the same
  // sync_cursor key-value table exportAll() already uses for its cursor (no
  // schema migration needed): {date: {attempts, last_ms}}.
  //
  // Design rationale (why bounded retry-with-backoff, not indefinite block):
  // exportAll() runs on EVERY drain/derive pass (light + heavy — see
  // AppState), so a naive "retry every call until it succeeds" would hammer
  // HealthKit/Health Connect many times an hour. And blocking the cursor
  // indefinitely on one bad day would freeze every later day's export too,
  // forever, over one persistently-failing write. This codebase already has
  // precedent against indefinite blocking for exactly this class of problem:
  // derivation_engine.dart marks a pathological day with a skip marker
  // "so it isn't retried forever" and caps per-day compute so "the sweep
  // always makes progress"; the BLE layer's BondRefusalGiveUp does the same
  // (give up after N refusals rather than retry forever). We follow that
  // convention: back off with growing spacing, and after _kMaxExportAttempts
  // give up on that specific day (log it, let the cursor advance past it)
  // rather than wedge the pipeline. Note this only matters for genuine
  // thrown errors or false results from the health-store APIs. A returned
  // false is not success and must keep the day out of the exported prefix.
  static const _kRetryCursor = 'health_export_retry_state';
  static const _kMaxExportAttempts = 6;

  /// Health Connect floor for re-writing a NON-finalized day (the mutable recent
  /// tail). exportAll runs on every drain/derive pass — every ~10 min while
  /// connected — and each pass re-deletes and re-writes the whole current day
  /// (hourly buckets + minute HR) into the health store; almost all of it
  /// identical. New minutes reach Health Connect within this window;
  /// finalization and forceRetry bypass it entirely, so the finalized prefix
  /// and user-initiated exports are unaffected. Tracked per day as `ok_ms` in
  /// the same retry-state JSON.
  static const _kNonFinalizedRewriteInterval = Duration(minutes: 30);
  static const _kRetryBackoff = [
    Duration(minutes: 5),
    Duration(minutes: 30),
    Duration(hours: 2),
    Duration(hours: 6),
    Duration(hours: 24),
  ];
  // Entries start at attempts==1 (recorded right after the first failure), so
  // index by attempts-1: the first failure gets the first (shortest) tier.
  Duration _backoffFor(int attempts) =>
      _kRetryBackoff[(attempts - 1).clamp(0, _kRetryBackoff.length - 1)];

  Future<Map<String, dynamic>> _loadRetryState() async {
    final raw = await LocalDb.getCursor(_kRetryCursor);
    if (raw == null || raw.isEmpty) return {};
    try {
      return (jsonDecode(raw) as Map).cast<String, dynamic>();
    } catch (_) {
      return {};
    }
  }

  /// Apple energy requires an acknowledged [energyProfile]. A preferences
  /// reload can expose a draft even before the platform refuses its write.
  /// Without a committed source, leave energy pending and sync other readings.
  Future<int> exportAll({
    ExperimentalOxygen? oxygen,
    bool reset = false,
    bool forceRetry = false,
    Profile Function()? energyProfile,
    void Function(int days)? onProgress,
  }) => _exportAll(oxygen: oxygen, reset: reset, forceRetry: forceRetry,
      energyProfile: energyProfile, onProgress: onProgress);

  /// The same serialized pass as ordinary sync, without resetting other
  /// types' completion or reviving their failed writes on a new grant.
  Future<int> catchUpRmssd() =>
      _apple ? _exportAll(rmssdOnly: true) : Future.value(0);

  Future<int> _exportAll({
    ExperimentalOxygen? oxygen,
    bool reset = false,
    bool forceRetry = false,
    bool rmssdOnly = false,
    Profile Function()? energyProfile,
    void Function(int days)? onProgress,
  }) async {
    if (!_apple) await _ensureConfigured();
    if (await _androidUnavailable() != null) return 0; // HC missing/outdated
    return _workoutLock.run(() async {
    _storeHung = false;
    _stepsPurgeCursorHeld = false;
    var days = 0;
    final sampledDays = <String>{};
    try {
      var grants = const <String>{};
      if (_apple) {
        if (!await _appleEnabled()) {
          if (!rmssdOnly && oxygen != null) _logOxygen('sharing disabled');
          debugPrint('[health] sampled HRV: sharing disabled');
          return 0;
        }
        final store = await LocalDb.storeIdentity();
        final statuses = await permissionStatuses();
        if (rmssdOnly) statuses.removeWhere((key, _) => key != 'rmssd');
        await _AppleAttempt.denials(store, statuses, _now());
        if (await LocalDb.storeIdentity() != store) return 0;
        await AppleSyncHistory.reconcile(forExport: true);
        if (!rmssdOnly && oxygen != null) {
          if (oxygen.sharing) {
            await _deliverOxygen(oxygen, store, sampledDays);
          } else {
            _logOxygen(oxygen.value.failed ? 'unavailable' : 'no sharing grant');
          }
        }
        grants = _appleGrants(statuses);
        final sampled = rmssdOnly ? const {'rmssd'} : const {'hrv', 'rmssd'};
        final selected = sampled.where(statuses.containsKey).length;
        final allowed = grants.intersection(sampled);
        final counts = {
          'noConsent': sampled.length - selected,
          'noGrant': selected - allowed.length,
          'attempted': 0,
          'nativeWritten': 0,
          'acknowledged': 0,
        };
        if (allowed.isNotEmpty) {
          try {
            await _exportPeriodicHrv(
              grants: allowed,
              auth: _authReader,
              counts: counts,
              clock: _now,
              channel: _appleChannel,
              timeout: _deleteTimeout,
              checkLegacyWrites: _checkLegacyWrites,
              writtenDays: sampledDays,
            );
          } on DatabaseException {
            counts['dataError'] = 1;
          }
          grants = grants.difference(sampled);
        }
        debugPrint('[health] sampled HRV: $counts');
        if (grants.isEmpty) return sampledDays.length;
        if (energyProfile == null &&
            grants.every((key) => key == 'active_energy' || key == 'basal_energy')) {
          return sampledDays.length;
        }
        final scope = grants.join(',');
        final previous = await LocalDb.getCursor('health_apple_scope');
        if (previous != scope) {
          // Retiring the old day slots must not reset unrelated retries.
          if (previous?.split(',').where((k) => !sampled.contains(k)).join(',') != scope) {
            await LocalDb.setCursor('health_export_through', '');
            await LocalDb.setCursor(_kRetryCursor, '');
          }
          await LocalDb.setCursor('health_apple_scope', scope);
        }
      }
      if (reset) {
        await LocalDb.setCursor('health_export_through', '');
        await LocalDb.setCursor(_kRetryCursor, '');
      }
      final cursor = await LocalDb.getCursor('health_export_through') ?? '';
      _stepWritesHeld = !_apple && !await purgeLegacyStepsBehindCursor(
        cursor: cursor,
        getCursor: LocalDb.getCursor,
        setCursor: (name, value) => LocalDb.setCursor(name, value),
        // Bounded like every other delete: a locked store ends the pass
        // here instead of hanging it.
        deleteSteps: (start, end) async {
          if (_storeHung) return false;
          try {
            return healthDeleteClearedRange(
              deleted: await _nativeDelete(HealthDataType.STEPS, start, end),
              ios: _apple,
            );
          } on TimeoutException {
            _storeHung = true;
            rethrow;
          }
        },
      );
      final retryState = await _loadRetryState();
      var retryStateDirty = false;
      // METADATA ONLY — 400 days of payload is ~300 MB resident, measured, and
      // this runs on a first export or a settings reset, which are precisely
      // the moments the user is watching. The bundles are fetched one at a time
      // inside the loops below, so only one is ever live.
      final appleStore = _apple ? await LocalDb.storeIdentity() : null;
      final rows = await LocalDb.recentDayResultsMeta(400); // newest-first
      final now = DateTime.fromMillisecondsSinceEpoch(
        _now().millisecondsSinceEpoch,
      );
      final today = dayLabelOf(now);
      final resting = grants.contains('basal_energy');
      final energy = resting || grants.contains('active_energy');
      final profile = energy ? energyProfile?.call() : null;
      final profileStamp = profile != null
          ? sha256.convert(utf8.encode(jsonEncode(profile.toMap()))).toString()
          : '';
      // Resting energy needs no strap day. Remember days we started so a
      // locked phone or midnight never loses their last elapsed interval.
      final withoutResult = <String>{};
      if (resting && profile != null && profile.isComplete) {
        const restingDaysCursor = 'health_apple_rest_days';
        final previous = await LocalDb.getCursor(restingDaysCursor) ?? '';
        final oldest = dayLabelBefore(today, 399)!;
        final dates = {
          for (final d in previous.split(','))
            if (d.compareTo(oldest) >= 0 && d.compareTo(today) <= 0 &&
                localDayStartSec(d) != null) d,
          today,
        };
        if (dates.join(',') != previous) {
          await LocalDb.setCursor(restingDaysCursor, dates.join(','));
        }
        withoutResult.addAll(dates);
      }
      // A foreground return can precede the first light derive. A stored
      // primary minute needs no day result. Keep a refused write retryable
      // across midnight, without declaring a synthetic day complete.
      const pendingMinutesKey = 'health_apple_pending_minutes';
      final pendingMinutes = <String>{};
      final rawDays = <String>{};
      if (grants.contains('heart_rate')) {
        final oldest = dayLabelBefore(today, 399)!;
        final previous = await LocalDb.getCursor(pendingMinutesKey) ?? '';
        pendingMinutes.addAll(previous.split(',').where((d) =>
            d.compareTo(oldest) >= 0 && d.compareTo(today) <= 0 && localDayStartSec(d) != null));
        // A minute can arrive after yesterday's last successful pass or
        // before the first resume. Neither case has a pending-write marker.
        rawDays.addAll((await LocalDb.decodedRecTsMaxByDay()).keys.where(
            (d) => d.compareTo(oldest) >= 0 && d.compareTo(today) <= 0));
        withoutResult
          ..addAll(pendingMinutes)
          ..addAll(rawDays);
      }
      if (withoutResult.isNotEmpty) {
        for (final row in rows) {
          if (row['skipped'] != 1) withoutResult.remove(row['day_id']);
        }
        rows.removeWhere((r) => withoutResult.contains(r['day_id']));
        for (final date in withoutResult) {
          final mutable = date == today || pendingMinutes.contains(date) || rawDays.contains(date);
          rows.add({'day_id': date, 'finalized': mutable ? 0 : 1});
        }
        rows.sort((a, b) => (b['day_id'] as String).compareTo(a['day_id'] as String));
      }
      final imported = _apple ? await LocalDb.importedDates() : const <String>{};
      // Edits land before rederivation. A completed result may no longer
      // describe the saved choice, even if its own row ID hasn't changed.
      final sleepEdits = <String, String>{};
      if (grants.contains('sleep') || grants.contains('wrist_temperature')) {
        final db = await LocalDb.instance;
        for (final edit in await db.query('sleep_override')) {
          final choice = '${edit['source']}:${edit['onset_ts']}:${edit['offset_ts']}';
          sleepEdits[edit['day_id'] as String] = sha256.convert(utf8.encode(choice)).toString();
        }
      }
      final appleResults = <String, String>{};
      final partialDays = <String>{};
      final pendingDays = <({String date, bool finalized, bool skipped})>[];
      for (final row in rows) {
        final date = (row['day_id'] ?? row['date'])?.toString();
        if (date == null || date.isEmpty) continue;
        if (_apple) {
          // REPLACE changes rowid even for two writes in one millisecond.
          if (row['partial'] == 1) partialDays.add(date);
          // A same-second correction does not change the derived row or
          // the day's last timestamp. Read the inexpensive bucket counters
          // only for retained days that could otherwise be skipped.
          final minuteInputs = rawDays.contains(date) && !imported.contains(date) &&
                  row['finalized'] == 1
              ? await LocalDb.inputDayFingerprint(date)
              : null;
          final revision = '${row['algo_version']}:${row['computed_at']}:${row['result_id']}'
              '${minuteInputs == null ? '' : ':hr2:${minuteInputs.revisionSum}:${minuteInputs.revisionMax}'}'
              '${sleepEdits.containsKey(date) ? ':${sleepEdits[date]}' : ''}'
              '${energy ? ':$profileStamp:${localDayStartSec(date)}' : ''}'
              '${resting && date == today ? ':${now.millisecondsSinceEpoch}' : ''}';
          appleResults[date] = revision;
          final stamp = retryState[date];
          if (stamp is Map && (stamp['result'] != revision ||
              (stamp['finalized'] == true && (row['partial'] == 1 || row['finalized'] != 1)))) {
            retryState.remove(date);
            retryStateDirty = true;
          }
        } else if (cursor.isNotEmpty && date.compareTo(cursor) <= 0) {
          continue;
        }
        pendingDays.add((
          date: date,
          finalized: (row['finalized'] as num?)?.toInt() == 1 &&
              (!_apple || row['partial'] != 1),
          // The stored column, not a probe into the decoded payload.
          skipped: (row['skipped'] as num?)?.toInt() == 1,
        ));
      }

      /// One day's bundle, or null if it is missing or undecodable. Never hold
      /// two of these at once.
      Future<Map<String, dynamic>?> bundleFor(
        ({String date, bool finalized, bool skipped}) day,
      ) async {
        final date = day.date;
        if (withoutResult.contains(date)) return <String, dynamic>{};
        final row = await LocalDb.dayResult(date);
        // Another derive can replace the row after the metadata scan. Never
        // apply the older row's eligibility to a partial or reopened night.
        if (_apple && row != null &&
            (row['skipped'] == 1 ||
             (row['partial'] == 1) != partialDays.contains(date) ||
             (row['finalized'] == 1 && row['partial'] != 1) != day.finalized)) {
          return null;
        }
        return _decode(row?['payload_json']);
      }

      late final Future<int> Function(String? androidSleepAlreadyWritten)
      exportBulk;
      // The Android priority day's bundle, handed to bulk so the same day is
      // not decoded twice in one pass.
      MapEntry<String, Map<String, dynamic>>? priorityBundle;
      Future<int> exportPriorityOrBulk() async {
        if (Platform.isAndroid) {
          // The same gate bulk applies to each day, so a day that is due here
          // is due there too: when the sleep write fails, bulk retries the
          // whole day and its retry entry is the one accounting for it. A day
          // that is not due (backoff, cap, or exported cleanly moments ago) is
          // skipped without decoding it, and the other pending days still go
          // out: holding them behind one day's backoff is what kept every
          // metric out of Health Connect whenever the sleep write alone failed.
          bool due(({String date, bool finalized, bool skipped}) day) {
            final entry = (retryState[day.date] as Map?)
                ?.cast<String, dynamic>();
            var attempts = (entry?['attempts'] as num?)?.toInt() ?? 0;
            var lastAttemptMs = (entry?['last_ms'] as num?)?.toInt();
            final okMs = (entry?['ok_ms'] as num?)?.toInt();
            final wasFinalized = entry?['finalized'] as bool? ?? false;
            // A finalized day that already exported cleanly is done; picking
            // it here would rewrite it and could hold bulk behind its backoff.
            if (day.finalized && wasFinalized && okMs != null) return false;
            if (day.finalized && !wasFinalized && attempts > 0) {
              attempts = 0;
              lastAttemptMs = null;
            }
            return shouldAttemptHealthBulkExport(
              attempts: attempts,
              maxAttempts: _kMaxExportAttempts,
              now: DateTime.now(),
              lastAttempt: lastAttemptMs == null
                  ? null
                  : DateTime.fromMillisecondsSinceEpoch(lastAttemptMs),
              backoff: _backoffFor(attempts),
              prioritySleepAlreadyWritten: false,
              lastSuccess: okMs == null
                  ? null
                  : DateTime.fromMillisecondsSinceEpoch(okMs),
              minRewriteInterval: day.finalized
                  ? Duration.zero
                  : _kNonFinalizedRewriteInterval,
              force: forceRetry,
            );
          }

          // One bundle at a time, stopping at the first with a sleep session.
          final found = await findDuePrioritySleepDay(
            newestFirstDays: pendingDays.where((d) => !d.skipped),
            isDue: due,
            load: bundleFor,
          );
          if (found != null) {
            final priorityDay = MapEntry(found.key.date, found.value);
            priorityBundle = priorityDay;
            var bulkDone = 0;
            await exportPrioritySleepBeforeBulk(
              // `exportNewestPrioritySleep` returns the first day carrying a
              // sleep session, and the scan above already found exactly that
              // day — so one entry is equivalent to the whole list, without
              // holding 400 decoded bundles to re-derive the same answer.
              newestFirstDays: [priorityDay],
              write: (b) async => _androidSleep.replace(
                b,
                previousWake: await _previousWake(
                  _localMidnight(priorityDay.key) ?? DateTime.now(),
                ),
              ),
              exportBulk: (androidSleepAlreadyWritten) async {
                bulkDone = await exportBulk(androidSleepAlreadyWritten);
              },
            );
            return bulkDone;
          }
        }
        return exportBulk(null);
      }

      exportBulk = (String? androidSleepAlreadyWritten) async {
        var done = sampledDays.length;
        final timedOut = <HealthPermType>{};
        var newCursor = _apple ? '' : cursor;
        var prefixContiguous = true; // still extending the finalized prefix?
        for (final day in pendingDays.reversed) {
          // A hung store fails every later day too; stop before they burn an
          // attempt each. Unvisited days stay pending for the next pass.
          if (_storeHung) break;
          final date = day.date;
          final finalized = day.finalized;
          if (day.skipped) {
            if (!finalized) prefixContiguous = false;
            continue;
          }

          final entry = (retryState[date] as Map?)?.cast<String, dynamic>();
          var attempts = (entry?['attempts'] as num?)?.toInt() ?? 0;
          var lastAttemptMs = (entry?['last_ms'] as num?)?.toInt();
          final okMs = (entry?['ok_ms'] as num?)?.toInt();
          final wasFinalized = entry?['finalized'] as bool? ?? false;
          if (finalized && !wasFinalized && attempts > 0) {
            // The day just transitioned non-finalized -> finalized: a
            // materially different (complete, now-immutable) payload than
            // whatever was still re-deriving during the "recent tail" attempts
            // that accrued this cap/backoff. Give it a clean attempt budget so
            // a newly-finalized day is never skipped because of a cap earned
            // against the old mutable version.
            attempts = 0;
            lastAttemptMs = null;
          }
          final nowMs = DateTime.now().millisecondsSinceEpoch;

          var ok = false;
          var written = false;
          var giveUp = false;
          // A finalized import settles only the vendor snapshot.
          final liveBandMinutes = imported.contains(date) && rawDays.contains(date);
          final alreadyExported = finalized && wasFinalized && okMs != null &&
              !liveBandMinutes;
          final shouldAttempt = shouldAttemptHealthBulkExport(
            attempts: attempts,
            maxAttempts: _kMaxExportAttempts,
            now: DateTime.fromMillisecondsSinceEpoch(nowMs),
            lastAttempt: lastAttemptMs == null
                ? null
                : DateTime.fromMillisecondsSinceEpoch(lastAttemptMs),
            backoff: _backoffFor(attempts),
            prioritySleepAlreadyWritten: date == androidSleepAlreadyWritten,
            lastSuccess: okMs == null
                ? null
                : DateTime.fromMillisecondsSinceEpoch(okMs),
            minRewriteInterval: finalized ? Duration.zero : _kNonFinalizedRewriteInterval,
            // A completed transfer can unlock a night without changing the
            // derived row. Compare Apple receipts even during a bulk backoff.
            force: forceRetry || (_apple && !finalized),
          );
          if (alreadyExported) {
            giveUp = true; // counts toward the cursor, not toward `done`
          } else if (!shouldAttempt && attempts >= _kMaxExportAttempts) {
            giveUp = true;
          } else if (!shouldAttempt) {
            // Not due for retry yet — don't hammer the health store on every
            // drain/derive pass; counts as "not done" for the cursor below.
          } else {
            // Decoded only once the day is actually due: an already-exported
            // or backing-off day would otherwise be decoded on the main
            // isolate on every pass just to be thrown away.
            final held = priorityBundle;
            final bundle = held != null && held.key == date
                ? held.value
                : await bundleFor(day);
            if (held?.key == date) priorityBundle = null;
            if (bundle == null || bundle['skipped'] == true) {
              if (_apple || !finalized) prefixContiguous = false;
              continue;
            }
            _dayHeldForPurge = false;
            (ok, written) = await _exportDay(
              date,
              bundle,
              appleStore: appleStore,
              grants: grants,
              timedOut: timedOut,
              reset: reset,
              beforeMinuteSave: () async {
                if (withoutResult.contains(date) && pendingMinutes.add(date)) {
                  await LocalDb.setCursor(pendingMinutesKey, pendingMinutes.join(','));
                }
              },
              finalized: finalized,
              partial: partialDays.contains(date),
              profile: profile,
              now: now,
              imported: imported.contains(date) || bundle['imported'] == true,
              androidSleepAlreadyWritten: date == androidSleepAlreadyWritten,
            );
            if (ok) {
              if (pendingMinutes.remove(date)) {
                await LocalDb.setCursor(pendingMinutesKey, pendingMinutes.join(','));
              }
              if (finalized) {
                // Stamped so a pass that can't move the cursor past it yet
                // (an older day still retrying) doesn't rewrite it again; the
                // entry is dropped once the cursor passes it.
                retryState[date] = {
                  'ok_ms': nowMs,
                  'finalized': true,
                  if (_apple) 'result': appleResults[date],
                };
                retryStateDirty = true;
              } else {
                // Only Health Connect throttles a successful mutable day.
                retryState[date] = {
                  'ok_ms': nowMs,
                  if (_apple) 'result': appleResults[date],
                };
                retryStateDirty = true;
              }
            } else if (_apple || _storeHung || _dayHeldForPurge) {
              if (_apple && retryState.remove(date) != null) retryStateDirty = true;
              // Store timed out (locked phone), or the day's steps are waiting
              // on the legacy purge: transient, not a failed export. Leave the
              // day pending without spending an attempt, or the cap gives it
              // up and the cursor skips its steps for good.
              debugPrint('[health] day $date pending');
            } else {
              final nextAttempts = attempts + 1;
              retryState[date] = {
                'attempts': nextAttempts,
                'last_ms': nowMs,
                'finalized': finalized,
              };
              retryStateDirty = true;
              debugPrint(
                '[health] day $date export incomplete (attempt $nextAttempts/$_kMaxExportAttempts)',
              );
              // Only a finalized day is ever given up; the tail just retries.
              if (finalized && nextAttempts >= _kMaxExportAttempts) {
                debugPrint(
                  '[health] day $date exceeded $_kMaxExportAttempts export attempts — giving up, will stop blocking newer days',
                );
              }
            }
          }

          if (written && !sampledDays.contains(date)) {
            done++;
            onProgress?.call(done);
          }
          // Advance the cursor only while the finalized prefix stays unbroken —
          // a non-finalized day, a still-backing-off retry, or a day still
          // under the attempt cap all stop it (re-checked next pass); a
          // given-up day counts alongside a genuine success so it can't wedge
          // every later day's cursor forever.
          if (prefixContiguous && finalized && (ok || giveUp)) {
            newCursor = date;
          } else {
            prefixContiguous = false;
          }
        }
        if (newCursor != cursor) {
          await LocalDb.setCursor('health_export_through', newCursor);
        }
        if (_apple || newCursor != cursor) {
          final before = retryState.length;
          retryState.removeWhere((d, _) =>
              _apple ? !appleResults.containsKey(d) : d.compareTo(newCursor) <= 0);
          if (retryState.length != before) retryStateDirty = true;
        }
        if (retryStateDirty) {
          await LocalDb.setCursor(_kRetryCursor, jsonEncode(retryState));
        }
        debugPrint(
          '[health] exported $done day(s); finalized-cursor=$newCursor',
        );
        return done;
      };

      days = await exportPriorityOrBulk();
    } catch (e) {
      // Weighings do not depend on the day results: log and carry on.
      debugPrint('[health] exportAll: ${e.runtimeType}');
    }
    try {
      if (!_apple && !_storeHung) {
        await exportScaleWeighings(
          reset: reset,
          forceRetry: forceRetry,
          stopped: () => _storeHung,
          permitted: _weightWriteAllowed,
          weightGranted: _weightGranted,
          syncEnabled: () async =>
              (await SharedPreferences.getInstance()).getBool(kHealthSyncPref) ==
              true,
          deleteOwn: (a, b) => _deleteOwnSamples(HealthDataType.WEIGHT, a, b),
          write: (kg, at) async {
            if (_storeHung) return false;
            try {
              // A timeout is rethrown: the weighing export records the instant
              // as possibly written (persisted) and clears it, safely, before
              // the retry.
              return await _health
                  .writeHealthData(
                    value: kg,
                    type: HealthDataType.WEIGHT,
                    startTime: at,
                    endTime: at,
                    unit: HealthDataUnit.KILOGRAM,
                  )
                  .timeout(_deleteTimeout);
            } catch (e) {
              debugPrint('[health] write WEIGHT: $e');
              if (e is TimeoutException) {
                _storeHung = true;
                rethrow;
              }
              return false;
            }
          },
        );
      }
    } catch (e) {
      debugPrint('[health] exportAll weighings: $e');
    }
    return days;
    });
  }

  /// When the day before's night woke; null when unknown. Best-effort: a failed
  /// lookup must not block the sleep write it only clamps.
  Future<DateTime?> _previousWake(DateTime dayStart) async {
    try {
      final prev = DateTime(dayStart.year, dayStart.month, dayStart.day - 1);
      final pb = _decode(
        (await LocalDb.dayResult(dayLabelOf(prev)))?['payload_json'],
      );
      return pb == null ? null : normalizeHealthSleepSession(pb)?.end;
    } catch (e) {
      debugPrint('[health] previous wake lookup: $e');
      return null;
    }
  }

  HealthSleepSession? _appleNight(
    Map<String, dynamic> bundle,
    DateTime dayStart,
    DateTime dayEnd,
  ) {
    final window = _sub(bundle, 'sleep.window.value');
    final start = window?['onset_ms'];
    final end = window?['offset_ms'];
    final stages = _sub(bundle, 'series')?['hypnogram'];
    if (start is! num || end is! num || !start.isFinite || !end.isFinite ||
        start >= end ||
        end < dayStart.millisecondsSinceEpoch || end >= dayEnd.millisecondsSinceEpoch ||
        end - start > const Duration(days: 1).inMilliseconds ||
        stages is! List || stages.isEmpty) {
      return null;
    }
    try {
      // Only accept the measured segments Edge persists. Overlapping runs
      // are ambiguous; do not silently clip one into the other's place.
      // Edge rounds the first second and includes the offset second in
      // stages. Its normalizer clips those boundary fractions to the window.
      var previousEnd = (start / 1000).round() * 1000;
      final exclusiveEnd = ((end / 1000).round() + 1) * 1000;
      for (final row in stages) {
        if (row is! Map) return null;
        final label = row['stage'];
        final from = row['start'];
        final to = row['end'];
        if (label is! String ||
            (label != 'unobserved' && healthSleepStageOf(label) == null) ||
            from is! num || !from.isFinite || to is! num || !to.isFinite) {
          return null;
        }
        final a = healthInstantFromEpoch(from).millisecondsSinceEpoch;
        final b = healthInstantFromEpoch(to).millisecondsSinceEpoch;
        if (a < previousEnd || b <= a || b > exclusiveEnd) return null;
        previousEnd = b;
      }
      final session = normalizeHealthSleepSession(bundle);
      if (session == null ||
          !session.stages.any((s) => s.stage != HealthSleepStage.awake)) {
        return null;
      }
      return session;
    } on ArgumentError catch (e) {
      debugPrint('[health] invalid sleep interval: $e');
      return null;
    }
  }

  Future<bool> _appleSleepSupported(
    DatabaseExecutor db,
    String date,
    int version,
    Map<String, dynamic> bundle,
    int wake,
    int now, {
    required bool finalized,
  }) async {
    if (wake > now) return false;
    final selected = await LocalDb.sleepSessionCandidate(date, version, executor: db);
    if (selected != null && version != kAlgoVersion) return false;
    // A supplied finalized window has no staging inputs. A derived row
    // still has its data edge even if its candidate has gone missing.
    if (finalized && selected == null && !bundle.containsKey('data_edge_sec') &&
        !bundle.containsKey('health_sleep_proof')) {
      return true;
    }
    if (finalized && selected == null) return false;
    return await _verifiedSleepProof(db, date, bundle, wake, now,
        finalized: finalized, candidate: selected?['payload_json'] as String?) != null;
  }

  Future<String?> _verifiedSleepProof(
    DatabaseExecutor db, String date, Map<String, dynamic> bundle, int wake, int now, {
    required bool finalized,
    required String? candidate,
  }) async {
    if (wake > now || bundle['health_sleep_proof'] is! String) return null;
    if (finalized) {
      final cut = await LocalDb.getCursor(LocalDb.kDecodedPrunedBeforeCursor, txn: db);
      final cutoff = cut == null ? null : int.tryParse(cut);
      if ((cut != null && cutoff == null) ||
          DerivationEngine.windowTruncatedByPrune(date, cutoff)) {
        return null;
      }
    }
    final inputs = await LocalDb.healthSleepInputs(db, date);
    final proof = LocalDb.healthSleepProof(inputs, bundle, candidate: candidate);
    if (proof != bundle['health_sleep_proof']) return null;
    if (finalized) return proof;
    // A newer sync cannot settle a window cut off at the old row's edge.
    // Nor can elapsed wall time alone (the dashboard's eventual give-up).
    final derivedEdge = bundle['data_edge_sec'];
    if (derivedEdge is! int || derivedEdge < wake || derivedEdge > now) {
      return null;
    }
    // Never let live data advance the primary edge captured for this night.
    var bound = derivedEdge;
    if (bundle.containsKey('health_primary_edge_sec')) {
      final captured = bundle['health_primary_edge_sec'];
      if (captured is! int || captured < wake) return null;
      if (captured < bound) bound = captured;
    } else if (await LocalDb.healthEdgeHasOtherSource(db, derivedEdge)) {
      // An older row with an ambiguous cutoff needs a fresh calculation.
      return null;
    }
    final primary = await LocalDb.healthPrimaryEdge(db, bound);
    var edge = bound;
    if (primary != null && primary >= wake) {
      edge = primary;
    } else {
      // Keep a derived-only window usable after pruning, but never use
      // another device's retained readings as proof of a primary wake.
      final retained = await db.rawQuery(
        'SELECT 1 FROM decoded_onehz WHERE rec_ts BETWEEN ? AND ? LIMIT 1',
        [wake, derivedEdge],
      );
      if (retained.isNotEmpty) return null;
    }
    final threshold = wake + kWakeConfirmMarginSec;
    if (edge >= threshold) return proof;
    final drained = await LocalDb.drainedEmptyAtFor(edge,
        executor: db, requirePrimaryCommitBefore: threshold);
    if (drained == null || drained > now) return null;
    if (drained < threshold) {
      // A cut-off night can already have a valid staging proof. Only an
      // exact completed primary transfer can close it before the usual margin.
      final start = _sub(bundle, 'sleep.window.value')?['onset_ms'];
      if (primary != edge || bundle['health_primary_edge_sec'] != edge ||
          start is! num || !start.isFinite) {
        return null;
      }
      final onset = (start / 1000).round();
      final source = bundle['sleep_source'];
      if (source != 'manual' && source != 'confirmed' &&
          !_primaryCandidate(candidate, date, source, onset, wake)) {
        return null;
      }
      final coverage = _sub(bundle, 'series')?['coverage'];
      if (!await LocalDb.primaryNightOwner(db, coverage, InputSignal.hr1Hz, onset, wake) ||
          !await LocalDb.hasPrimarySleepRows(db, onset, wake)) {
        return null;
      }
      return proof;
    }
    final newerPrimary = await db.rawQuery(
      'SELECT 1 FROM decoded_onehz WHERE rec_ts > ? AND rec_ts <= ? '
      'AND $kPrimaryBandSourceSql AND device_id = ? LIMIT 1',
      [edge, now, LocalDb.kPrimaryDeviceId],
    );
    return newerPrimary.isEmpty ? proof : null;
  }

  bool _primaryCandidate(String? json, String date, Object? source, int onset, int wake) {
    final candidate = _decode(json);
    return candidate != null && candidate['day_id'] == date &&
        candidate['device_night'] != true &&
        (candidate['device_id'] == null || candidate['device_id'] == LocalDb.kPrimaryDeviceId) &&
        (source == 'auto' || source == 'auto_fallback') &&
        candidate['sleep_source'] == source &&
        // The candidate ends exclusively, the persisted window includes wake.
        candidate['sleep_onset_sec'] == onset && candidate['sleep_offset_sec'] == wake + 1;
  }

  // A sleep grant is not a requirement for an overnight quantity. A sleep
  // window alone (including a manually supplied one) is not proof that the
  // primary band recorded the measurement, either.
  Future<PrimaryMeasurements?> _verifiedPrimaryNight(
    DatabaseExecutor txn,
    String date,
    Map<String, dynamic> row,
    Map<String, dynamic> bundle,
    DateTime now, {
    required String metric,
  }) async {
    final version = row['algo_version'];
    final family = bundle['device_family'];
    final source = bundle['sleep_source'];
    if (version is! int || version != kAlgoVersion || (family != null && family is! String) ||
        row['partial'] != 0 || row['skipped'] != 0 ||
        bundle['date'] != date || bundle['imported'] == true ||
        bundle['import_snapshot'] == true || bundle['has_sleep'] == false ||
        bundle['health_sleep_disputed'] == true ||
        bundle['health_sleep_proof'] is! String ||
        (source != 'auto' && source != 'auto_fallback' &&
            source != 'confirmed' && source != 'manual')) {
      return null;
    }
    final dayStart = _localMidnight(date);
    if (dayStart == null) return null;
    final session = _appleNight(bundle, dayStart,
        DateTime(dayStart.year, dayStart.month, dayStart.day + 1));
    if (session == null || session.end.isAfter(now)) return null;
    final onset = (session.start.millisecondsSinceEpoch / 1000).round();
    final wake = (session.end.millisecondsSinceEpoch / 1000).round();
    if (onset < dayStart.millisecondsSinceEpoch ~/ 1000 - kNocturnalSearchLookbackSec) {
      return null;
    }
    final coverage = _sub(bundle, 'series')?['coverage'];
    final stamp = (await txn.query('metric_series_version',
        where: 'date = ? AND algo_version = ?', whereArgs: [date, version])).firstOrNull;
    if (stamp == null || stamp['source'] != 'band' ||
        stamp['device_family'] != family ||
        (coverage == null && stamp['coverage_devices'] != LocalDb.kPrimaryDeviceId)) {
      return null;
    }
    String? candidateJson;
    final edit = await LocalDb.getSleepOverride(date, executor: txn);
    if (source == 'manual' || source == 'confirmed') {
      if (edit?['source'] != source || edit?['onset_ts'] != onset ||
          edit?['offset_ts'] != wake) {
        return null;
      }
    } else {
      if (edit != null) return null;
      final selected = await LocalDb.sleepSessionCandidate(date, version, executor: txn);
      candidateJson = selected?['payload_json'] as String?;
      if (!_primaryCandidate(candidateJson, date, source, onset, wake)) return null;
    }
    final proof = await _verifiedSleepProof(txn, date, bundle, wake,
        now.millisecondsSinceEpoch ~/ 1000, finalized: row['finalized'] == 1,
        candidate: candidateJson);
    if (proof == null) return null;

    final owned = await LocalDb.primaryWristRows(txn, onset, wake, coverage);
    if (!await LocalDb.nightMetricMatches(
        txn, date, bundle, metric, owned.firstOrNull?['device_family'])) {
      return null;
    }
    final evidence = PrimaryNightEvidence(
      startMs: session.start.millisecondsSinceEpoch,
      endMs: session.end.millisecondsSinceEpoch,
      resultVersion: version,
      seriesVersion: stamp['algo_version'] as int,
      seriesSource: stamp['source'] as String,
      verifiedSleepProof: proof,
      temperatureContributors: owned,
    );
    return primaryMeasurements(bundle, wakeDay: date, now: now,
        imported: bundle['imported'] == true, partial: row['partial'] != 0,
        primaryNightVerified: true, evidence: evidence);
  }

  static Map<String, Object> _nightSample(
    HealthPermType type, String date, double value, int startMs, int endMs,
  ) => {
    'type': type.key, 'day': date, 'value': value,
    'startTime': startMs, 'endTime': endMs,
  };

  static String _nightDigest(Map<String, Object> sample) =>
      sha256.convert(utf8.encode(jsonEncode(sample))).toString();

  Future<_MeasurementWrite> _tryAppleNightQuantity(
    String store, String date, Map<String, dynamic> bundle, HealthPermType type, DateTime now,
    bool reset, Set<HealthPermType> timedOut, LegacyIntervals legacy,
  ) async {
    if (timedOut.contains(type)) return _MeasurementWrite.pending;
    try {
      return await _saveAppleNightQuantity(
          store: store, date: date, bundle: bundle, type: type, now: now, reset: reset, legacy: legacy);
    } on TimeoutException catch (e) {
      timedOut.add(type);
      debugPrint('[health] ${type.key} timed out: $e');
    } on PlatformException catch (e) {
      debugPrint('[health] ${type.key} failed: ${e.code}');
    } on MissingPluginException catch (e) {
      debugPrint('[health] ${type.key} unavailable: $e');
    }
    return _MeasurementWrite.pending;
  }

  /// Reserve only the changed slot and recheck its source after permission
  /// lookup. An interrupted correction must not leave a receipt for the old
  /// value: an undo may otherwise skip a write that actually needs restoring.
  Future<_MeasurementWrite> _saveAppleNightQuantity({
    required LegacyIntervals legacy,
    required String store,
    required String date,
    required Map<String, dynamic> bundle,
    required HealthPermType type,
    required DateTime now,
    required bool reset,
  }) async {
    final pref = appleMeasurementPrefs[type]!;
    const metric = 'skin_temp_adc';
    final key = 'health_apple_digest:${type.key}:$date';
    final choices = await Prefs.readStored([kHealthSyncPref, pref]);
    if (choices[kHealthSyncPref] != true || choices[pref] != true) {
      return _MeasurementWrite.pending;
    }
    final db = await LocalDb.instance;
    late final Map<String, Object> sample;
    late final String digest;
    final reservations = <String, String?>{};
    final skip = await db.transaction<_MeasurementWrite?>((txn) async {
      final row = await LocalDb.dayResult(date, executor: txn);
      final current = _decode(row?['payload_json']);
      final scalar = _sub(current, 'scalars')?[metric];
      if (row == null || current == null ||
          current['health_sleep_proof'] != bundle['health_sleep_proof'] ||
          LocalDb.healthSleepContents(current) != LocalDb.healthSleepContents(bundle) ||
          scalar != _sub(bundle, 'scalars')?[metric]) {
        return _MeasurementWrite.pending;
      }
      if (scalar is! num || !scalar.isFinite) return _MeasurementWrite.unavailable;
      final night = await _verifiedPrimaryNight(txn, date, row, current, now, metric: metric);
      if (night == null || legacy.overlaps(type.key, night.start!, night.end!)) {
        return _MeasurementWrite.unavailable;
      }
      final value = night.skinTemperatureC;
      if (value == null) return _MeasurementWrite.unavailable;
      sample = _nightSample(type, date, value, night.start!.millisecondsSinceEpoch,
          night.end!.millisecondsSinceEpoch);
      digest = _nightDigest(sample);
      final previous = await LocalDb.getCursor(key, txn: txn);
      if (!reset && previous == digest) return _MeasurementWrite.unchanged;
      if (previous != null) reservations[key] = '';
      return null;
    });
    if (skip != null) return skip;
    final attempt = await _AppleAttempt.quantity(store, date, '${type.key}:$date', sample);
    if (attempt == null || !await attempt.dispatch(reservations)) return _MeasurementWrite.pending;
    final outcome = await _appleChannel.invokeMethod<String>('saveMeasurement', sample)
        .timeout(_deleteTimeout);
    final reply = _now();
    if (outcome != 'written') {
      await attempt.finish(_AppleAttempt.unconfirmed(outcome), reply);
      debugPrint('[health] ${type.key} not acknowledged');
      return _MeasurementWrite.pending;
    }
    final confirmed = await attempt.confirm(reply, (txn) async {
      await LocalDb.setCursor(key, digest, txn: txn);
      return true;
    });
    return confirmed ? _MeasurementWrite.written : _MeasurementWrite.pending;
  }

  List<RelayStepSpan>? _appleCounterSpans(
    Map<String, dynamic> bundle,
    DateTime dayStart,
    DateTime dayEnd,
  ) {
    final steps = _sub(bundle, 'steps');
    final total = strapDaySteps(bundle);
    final raw = steps?['spans'];
    final sources = steps?['by_source'];
    // A scaled answer may have used the phone as its reference. Never
    // substitute the phone's total, or invent times for a daily counter.
    if (steps == null || total == null ||
        (sources != null && (sources is! Map || sources.length != 1 ||
            sources['strap_counter'] != total)) ||
        raw is! List) {
      return null;
    }
    if (total == 0) {
      final coverage = steps['counter_coverage'];
      if (coverage is! Map || raw.isNotEmpty) return null;
      final samples = coverage['samples'];
      final dropped = coverage['dropped_boundaries'];
      if (samples is! int || dropped is! int || dropped < 0 ||
          samples <= dropped + 1) {
        return null;
      }
      return const [];
    }
    var last = dayStart.millisecondsSinceEpoch ~/ 1000;
    var sum = 0;
    for (final span in raw) {
      if (span is! Map) return null;
      final start = span['start_ts'];
      final end = span['end_ts'];
      final count = span['steps'];
      if (start is! int || end is! int || count is! int || count <= 0 ||
          start < last || start >= end || end > dayEnd.millisecondsSinceEpoch ~/ 1000) {
        return null;
      }
      sum += count;
      last = end;
    }
    return sum == total ? healthStepSpans(bundle) : null;
  }

  // Reserve the largest possible tail before dispatch. A timeout can mean
  // HealthKit accepted the save but the acknowledgement never reached Dart.
  Future<int> _reserveSlots(String key, int count, {DatabaseExecutor? txn}) async {
    if (txn == null) {
      return (await LocalDb.instance).transaction((tx) => _reserveSlots(key, count, txn: tx));
    }
    final old = int.parse(await LocalDb.getCursor(key, txn: txn) ?? '0');
    if (old < 0 || old > 86401 || count > 86401) {
      throw StateError('Invalid Health slot count for $key');
    }
    if (count > old) await LocalDb.setCursor(key, '$count', txn: txn);
    return old;
  }

  /// Completion controls retry; a day may have saved some types while
  /// another is pending, or already match the snapshot without a write.
  Future<(bool complete, bool written)> _exportDay(
    String date,
    Map<String, dynamic> b, {
    required String? appleStore,
    required Set<String> grants,
    required Set<HealthPermType> timedOut,
    required bool reset,
    required Future<void> Function() beforeMinuteSave,
    required bool finalized,
    required bool imported,
    required bool partial,
    required Profile? profile,
    required DateTime now,
    bool androidSleepAlreadyWritten = false,
  }) async {
    final dayStart = _localMidnight(date);
    if (dayStart == null) return (false, false);
    if (_apple && dayStart.isAfter(now)) return (false, false);
    // DST-safe next local midnight (calendar-field construction, NOT +24h of
    // absolute Duration — the latter overshoots/undershoots by an hour on the
    // two DST-transition days/year, spilling hourly buckets into the wrong day).
    final dayEnd = DateTime(dayStart.year, dayStart.month, dayStart.day + 1);

    // Aggregate success across every write below: a day is only "exported" if
    // everything we attempted actually landed. Any per-write/per-query failure
    // flips this to false so exportAll()'s cursor won't mark the day done —
    // see the retry/backoff logic there. We still attempt every remaining
    // write on failure (best-effort, idempotent re-export corrects it later).
    // An import can mark today finalized. Its remaining primary minutes
    // are still arriving and must not be skipped on the next pass.
    var success = !(_apple && finalized && now.isBefore(dayEnd));

    // Sleep is the smallest, highest-value write. Native replace owns cleanup
    // on both stores (Health Connect SleepSessionRecord; HealthKit inBed+Core).
    // Both the clear on a no-night day and HealthKit's replace on a day with
    // a night must stop short of yesterday's night if that one woke after
    // noon. Health Connect passes it to the native replace too, which clamps
    // its own noon-to-noon window with it.
    Future<DateTime?> previousWake() => _previousWake(dayStart);

    if (Platform.isAndroid && !androidSleepAlreadyWritten) {
      try {
        if (!await _androidSleep.replace(
          b,
          dayStart: dayStart,
          previousWake: await previousWake(),
        )) {
          debugPrint('[health] write Android sleep session returned false');
          success = false;
        }
      } catch (e) {
        debugPrint('[health] write Android sleep session: $e');
        success = false;
      }
    }

    // One-shot cleanup of the fabricated step samples earlier versions wrote.
    // A refused purge holds the day out of the clean-export set (like a steps
    // hold) so the cursor does not skip it and an ordinary pass retries it.
    if (!_apple && !await _purgeLegacyStepsIfNeeded(date, dayStart, dayEnd)) {
      success = false;
      _dayHeldForPurge = true;
    }

    // Continuous Heart Rate (minute-by-minute average).
    List<Map<String, Object?>>? hrRows;
    try {
      final db = await LocalDb.instance;
      final startTs = dayStart.millisecondsSinceEpoch ~/ 1000;
      final endTs = dayEnd.millisecondsSinceEpoch ~/ 1000;
      // Group by minute to downsample
      hrRows = await db.rawQuery(
        'SELECT (rec_ts / 60) * 60 AS minute_ts, AVG(hr) as avg_hr '
        'FROM decoded_onehz '
        // THE BAND'S OWN SECONDS, AND DELIBERATELY NOT `derivableSourceSql()`.
        //
        // This is the one read in the app where a wider predicate would be
        // wrong even for a VERIFIED sensor, and it is the same argument the
        // steps block below makes: a sample that lands in Apple Health or
        // Health Connect carries no qualifier, no source seam and no way for
        // the user to unpick it later. Every other app on the device then
        // treats it as one continuous series measured one way.
        //
        // A chest strap's HR under the same identity as the wrist's is exactly
        // the systematic-difference blending this project refuses everywhere
        // else (ASSUMPTIONS D2) — except that here the blend happens inside a
        // system store we do not own and cannot correct. Deleting our prior
        // samples for the window (which this exporter already does on every
        // re-derive) is the only reversal available, and it is ours to run, not
        // the user's.
        //
        // So: no external sensor's HR is written to the OS health store, ever,
        // whatever its verification tier. If a sensor's readings should reach
        // HealthKit, that sensor's own app is the honest writer of them. A
        // separate per-source export identity is the only thing that would
        // change this call, and it needs a decision (F5-shaped) rather than a
        // predicate.
        'WHERE rec_ts >= ? AND rec_ts < ? AND hr > 0 AND $kPrimaryBandSourceSql '
        '${_apple ? 'AND device_id = ? AND rec_ts <= ? ' : ''}'
        'GROUP BY minute_ts',
        [
          startTs,
          endTs,
          if (_apple) ...[LocalDb.kPrimaryDeviceId, now.millisecondsSinceEpoch ~/ 1000],
        ],
      );
    } catch (e) {
      debugPrint('[health] query continuous hr: $e');
      success = false;
    }
    final scalars = _sub(b, 'scalars') ?? const <String, dynamic>{};
    num? sc(String k) => scalars[k] is num ? scalars[k] as num : null;
    final win = _sub(b, 'sleep.window.value');
    final onset = win?['onset_ms'];
    final offset = win?['offset_ms'];
    final mid = healthNightlyScalarTime(
      onsetMs: onset is num && onset.abs() <= 8640000000000000 ? onset : null,
      offsetMs: offset is num && offset.abs() <= 8640000000000000 ? offset : null,
      dayStart: dayStart,
      dayEnd: dayEnd,
    );

    if (_apple) {
      if (appleStore == null || await LocalDb.storeIdentity() != appleStore) return (false, false);
      // Exclude held metrics before building a mixed batch or changing any
      // digests. Other types can still send, but this day is not complete.
      final held = await AppleSyncHistory.recoveringMetrics(await LocalDb.instance, date);
      if (grants.any(held.contains)) {
        grants = grants.difference(held);
        success = false;
      }
      // HRV and oxygen check their own windows in their dedicated writers.
      // Filter the remaining samples before slot assignment and receipts.
      final legacy = _checkLegacyWrites
          ? await LegacyIntervals.read(_appleChannel, grants, dayStart, dayEnd).timeout(_deleteTimeout)
          : LegacyIntervals.empty;
      if (await LocalDb.storeIdentity() != appleStore) return (false, false);
      final samples = <Map<String, Object>>[];
      final retire = <String, Map<String, int>>{};
      final confirmed = <String, String>{};
      final reservations = <String, String?>{};
      var measured = false;
      var nightWritten = false;
      if (grants.contains('wrist_temperature') && !partial && !imported &&
          !legacy.overlaps('wrist_temperature', dayStart, dayEnd) &&
          b['sleep'] is Map && b['health_sleep_proof'] is String) {
        final result = await _tryAppleNightQuantity(
            appleStore, date, b, HealthPermType.wristTemperature, now, reset, timedOut, legacy);
        if (await LocalDb.storeIdentity() != appleStore) return (false, false);
        if (result == _MeasurementWrite.pending) success = false;
        nightWritten = result == _MeasurementWrite.written;
        measured = nightWritten || result == _MeasurementWrite.unchanged;
      }
      Future<void> reserve(String type, int count, {DatabaseExecutor? txn}) async {
        final key = type == 'steps'
            ? 'health_step_slots:$date'
            : 'health_${type}_slots:$date';
        final old = await _reserveSlots(key, count, txn: txn);
        if (count < old) {
          retire[type] = {'from': count, 'to': old};
          confirmed[key] = '$count';
        }
        measured = true;
      }

      String digest(Object payload) =>
          sha256.convert(utf8.encode(jsonEncode(payload))).toString();

      // Only invalidate at dispatch. A blocked correction must leave the last
      // confirmed digest intact, while a lost reply must still allow undo.
      Future<bool> changed(String type, Object payload, {DatabaseExecutor? txn}) async {
        final key = 'health_apple_digest:$type:$date';
        final next = digest(payload);
        final last = await LocalDb.getCursor(key, txn: txn);
        if (!reset && last == next) {
          measured = true;
          return false;
        }
        if (last != null) reservations[key] = '';
        confirmed[key] = next;
        return true;
      }

      // Without a night, noon is only a placement convention. Use the first
      // available export time before noon, not a future or moving sample.
      final vitalTime = mid.isAfter(now) ? now : mid;
      final startMs = dayStart.millisecondsSinceEpoch;
      final nightStart = onset is num && onset >= startMs - Duration.millisecondsPerDay &&
              onset < startMs && offset is num && offset >= startMs && offset < dayEnd.millisecondsSinceEpoch
          ? DateTime.fromMillisecondsSinceEpoch(onset.round())
          : dayStart;
      Future<void> addVital(String type, num? value) async {
        // One scalar per wake day, even when a corrected midpoint moves.
        if (!grants.contains(type) ||
            legacy.overlaps(type, nightStart, dayEnd) ||
            value == null ||
            !value.isFinite ||
            value <= 0 ||
            !await changed(type, [mid.millisecondsSinceEpoch, value])) {
          return;
        }
        samples.add({
          'type': type,
          'time': vitalTime.millisecondsSinceEpoch,
          'value': value,
        });
      }

      // A vendor snapshot can share a date with genuine local band minutes.
      if (!imported) {
        await addVital('resting_hr', sc('rhr'));
        await addVital('resp_rate', sc('resp_rate'));
      }
      if (grants.contains('heart_rate') && hrRows != null) {
        final minutes = normalizeHealthHeartRateSamples(hrRows, dayStart, dayEnd)
            .where((m) => !legacy.overlaps('heart_rate', m.time, m.time.add(const Duration(minutes: 1))))
            .toList();
        if (minutes.isNotEmpty) {
          // Finalization freezes the derived day, not the strap's minutes.
          // Older installs kept only the day digest. A match proves every
          // current minute was acknowledged, so restore receipts without I/O
          // to HealthKit before the first correction arrives.
          final minuteKey = 'health_apple_minutes:$date';
          final needsSave = await changed('heart_rate', [for (final m in minutes) m.toMap()]);
          final previous = await LocalDb.getCursor(minuteKey);
          if (needsSave || previous == null) {
            final receipts = previous == null
                ? <String, dynamic>{}
                : (jsonDecode(previous) as Map).cast<String, dynamic>();
            final updates = <String, String>{};
            for (final m in minutes) {
              final time = m.time.millisecondsSinceEpoch;
              final stamp = digest([time, m.beatsPerMinute]);
              if (!reset && receipts['$time'] == stamp) {
                measured = true;
                continue;
              }
              receipts.remove('$time');
              updates['$time'] = stamp;
              if (needsSave) {
                samples.add({'type': 'heart_rate', 'time': time, 'value': m.beatsPerMinute});
              }
            }
            if (updates.isNotEmpty) {
              if (previous != null) reservations[minuteKey] = jsonEncode(receipts);
              confirmed[minuteKey] = jsonEncode({...receipts, ...updates});
            }
          }
        }
      }
      HealthSleepSession? night;
      final shareSleep = !partial && !imported && grants.contains('sleep');
      final windowKey = 'health_apple_sleep_window:$date';
      // The editor stores the detected window rounded to epoch seconds.
      int sleepSecond(DateTime time) => (time.millisecondsSinceEpoch / 1000).round();
      final edited = b['sleep_source'] == 'manual' || b['sleep_source'] == 'confirmed';
      Future<bool> matchesEdit(HealthSleepSession? session, {DatabaseExecutor? txn}) async {
        final override = await LocalDb.getSleepOverride(date, executor: txn);
        if (!edited) return override == null;
        return session != null && override != null &&
            override['source'] == b['sleep_source'] &&
            override['onset_ts'] == sleepSecond(session.start) &&
            override['offset_ts'] == sleepSecond(session.end);
      }
      Future<bool> rejectedLocally() async {
        final exported = await LocalDb.getCursor(windowKey);
        final override = await LocalDb.getSleepOverride(date);
        final from = override?['onset_ts'];
        final to = override?['offset_ts'];
        // A one-second placeholder names no detected night.
        return override?['source'] == 'rejected' && from is int && to is int &&
            to - from > 1 && to - from <= Duration.secondsPerDay &&
            to >= dayStart.millisecondsSinceEpoch ~/ 1000 &&
            to < dayEnd.millisecondsSinceEpoch ~/ 1000 &&
            exported == '$from:$to';
      }
      if (shareSleep && b['sleep_source'] == 'rejected') {
        // has_sleep is a presentation field, absent in raw day results.
        // A missing night alone is never an instruction to erase a sample.
        if (win == null && (b['has_sleep'] == null || b['has_sleep'] == false) &&
            _sub(b, 'sleep.accounting.value')?['tst_sec'] == null &&
            sc('tst_min') == null && await rejectedLocally()) {
          if (await changed('sleep', 'rejected')) await reserve('sleep', 0);
        } else {
          success = false;
        }
      } else if (shareSleep) {
        final hasWindow = b['has_sleep'] != false && win != null;
        final session = hasWindow ? _appleNight(b, dayStart, dayEnd) : null;
        if (session != null && !session.end.isAfter(now)) {
          if (!legacy.overlaps('sleep', session.start, session.end)) night = session;
        } else if (hasWindow || !await matchesEdit(session)) {
          success = false;
        }
      }
      final active = grants.contains('active_energy');
      final resting = grants.contains('basal_energy');
      final counter = !imported && !partial &&
          _sub(b, 'steps')?['source'] == 'strap_counter';
      final spans = counter && (active || grants.contains('steps'))
          ? _appleCounterSpans(b, dayStart, dayEnd)
          : null;
      if (counter && grants.contains('steps')) {
        final eligible = spans?.where((s) => !legacy.overlaps('steps', s.start, s.end)).toList();
        if (spans == null || eligible == null || (spans.isNotEmpty && spans.last.end.isAfter(now))) {
          success = false;
        } else if ((spans.isEmpty || eligible.isNotEmpty) && await changed('steps', [
          for (final s in eligible)
            [s.start.millisecondsSinceEpoch, s.end.millisecondsSinceEpoch, s.steps],
        ])) {
          await reserve('steps', eligible.length);
          for (final s in eligible) {
            samples.add({
              'type': 'steps',
              'time': s.start.millisecondsSinceEpoch,
              'end': s.end.millisecondsSinceEpoch,
              'value': s.steps,
            });
          }
        }
      }
      if (active || resting) {
        final energy = profile == null ? null : relayEnergyForDay(
          dayId: date,
          now: now,
          profile: profile,
          strapSteps: spans == null ? null : strapDaySteps(b),
          spans: spans,
        );
        Future<void> addEnergy(String type, List<RelayEnergyBucket>? buckets) async {
          if (buckets == null) {
            success = false;
            return;
          }
          final rows = [
            for (final bucket in buckets)
              if (!legacy.overlaps(type, bucket.start, bucket.end))
                {
                  'type': type,
                  'time': bucket.start.millisecondsSinceEpoch,
                  'end': bucket.end.millisecondsSinceEpoch,
                  'value': bucket.kcal,
                },
          ];
          if (rows.isEmpty && buckets.isNotEmpty) return;
          if (!await changed(type, rows)) return;
          await reserve(type, rows.length);
          samples.addAll(rows);
        }
        if (active && !imported && b.isNotEmpty) {
          await addEnergy('active_energy', energy?.activeBuckets);
        }
        if (resting) await addEnergy('basal_energy', energy?.restingBuckets);
      }
      Future<bool> persist(DatabaseExecutor txn) async {
        for (final e in confirmed.entries) {
          await LocalDb.setCursor(e.key, e.value, txn: txn);
        }
        return true;
      }
      Future<void> confirm() async {
        if (confirmed.isNotEmpty) {
          await (await LocalDb.instance).transaction((txn) async {
            if (await LocalDb.storeIdentity(executor: txn) == appleStore) await persist(txn);
          });
        }
      }
      if (samples.isEmpty && night == null && retire.isEmpty) {
        await confirm();
        return (measured && success, nightWritten);
      }
      final choices = await Prefs.readStored([kHealthSyncPref, ...appleEnergyPrefs.values]);
      if (choices[kHealthSyncPref] != true) {
        _storeHung = true;
        return (false, nightWritten);
      }
      for (final e in appleEnergyPrefs.entries) {
        if (grants.contains(e.key.key) && choices[e.value] != true) {
          return (false, nightWritten);
        }
      }
      final rejectSleep = retire['sleep']?['from'] == 0;
      if (samples.any((s) => s['type'] == 'heart_rate')) await beforeMinuteSave();
      // Undo can race the asynchronous preparation of the other readings.
      if (rejectSleep && !await rejectedLocally()) return (false, nightWritten);
      final session = night;
      if (session != null) {
        // Validate and reserve together, after preparing every other metric.
        // Never invalidate an acknowledged night just to discover a dispute.
        night = await (await LocalDb.instance).transaction((txn) async {
          final row = await LocalDb.dayResult(date, executor: txn);
          final current = _decode(row?['payload_json']);
          if (row == null || row['partial'] == 1 || row['skipped'] == 1 ||
              (row['finalized'] == 1) != finalized || current == null ||
              current['imported'] == true || current['has_sleep'] == false ||
              current['health_sleep_proof'] != b['health_sleep_proof'] ||
              LocalDb.healthSleepContents(current) != LocalDb.healthSleepContents(b) ||
              !await matchesEdit(session, txn: txn) ||
              (!edited && current['health_sleep_disputed'] == true) ||
              (!edited && !await _appleSleepSupported(
                txn, date, row['algo_version'] as int, b, sleepSecond(session.end),
                now.millisecondsSinceEpoch ~/ 1000, finalized: finalized,
              ))) {
            debugPrint('[health] sleep pending for $date: check next derivation or confirmed edit');
            success = false;
            return null;
          }
          if (!await changed('sleep', session.toMap(), txn: txn)) return null;
          await reserve('sleep', session.stages.length + 1, txn: txn);
          final window = '${sleepSecond(session.start)}:${sleepSecond(session.end)}';
          final previous = await LocalDb.getCursor(windowKey, txn: txn);
          // A lost acknowledgement can leave either window in Health.
          if (previous != null && previous != window) {
            reservations[windowKey] = null;
          }
          confirmed[windowKey] = window;
          return session;
        });
        if (samples.isEmpty && night == null && retire.isEmpty) {
          await confirm();
          return (measured && success, nightWritten);
        }
      }
      final attempt = await _AppleAttempt.vitals(appleStore, date, samples, night, retire);
      if (attempt == null || !await attempt.dispatch(reservations)) return (false, nightWritten);
      final saved = await _appleChannel.invokeMethod<bool>('saveVitals', {
        'day': date,
        'samples': samples,
        if (night != null) 'sleep': night.toMap(),
        if (rejectSleep) 'sleepRejected': true,
        if (retire.isNotEmpty) 'retire': retire,
      }).timeout(_deleteTimeout);
      final reply = _now();
      if (saved != true) {
        // The bridge can save samples before a later tail deletion fails.
        final ambiguous = retire.length > 1 ||
            (retire.isNotEmpty && (night != null || samples.isNotEmpty));
        if (!ambiguous && saved == false) await attempt.finish(AppleSyncStatus.failed, reply);
        return (false, nightWritten);
      }
      if (!await attempt.confirm(reply, persist)) return (false, nightWritten);
      if (rejectSleep) await LocalDb.deleteCursor(windowKey);
      return (success, true);
    }

    // Minute HR is rebuilt from decoded_onehz, which is pruned
    // rawRetentionDays behind the data edge, mid-day. Only the span it still
    // covers may be cleared, or re-exporting an older day deletes HR it can
    // never write back.
    final hrFrom = healthHeartRateRewriteFrom(
      normalizeHealthHeartRateSamples(hrRows ?? const [], dayStart, dayEnd),
    );

    // Idempotency: remove OUR previously-written samples for this day (HealthKit /
    // Health Connect only let an app delete its own data), then re-write fresh.
    // Sleep is not in this list — native replace already deleted it.
    //
    // A type whose delete did NOT clear the window must not be re-written on
    // top of the survivor — that is how a retry turns one stale sample into
    // two, then three, or how a delete still running from an earlier pass
    // lands after the write and takes the new sample with it. Every type that
    // didn't clear skips its write this pass and the day stays pending.
    //
    // This day-wide WORKOUT delete runs before the per-session loop below
    // skips any end_ts_fabricated row (see _writeOneWorkout) — that is safe
    // ONLY because a fabricated row can never have a prior Health entry to
    // lose: the flag is set exclusively by _reconcileOrphanedLiveWorkout on a
    // row that was status=='live' up to that point, and every export path
    // (this one and exportWorkout) already skips 'live' rows outright. If a
    // second end_ts_fabricated writer is ever added on an already-exported
    // row, that invariant breaks and this delete would need to become
    // per-session instead of day-wide.
    var workoutCleared = true;
    final uncleared = <HealthDataType>{};
    for (final t in _rewriteTypes) {
      final from = t == HealthDataType.HEART_RATE ? hrFrom : dayStart;
      if (from == null) continue;
      if (await _deleteOwnSamples(t, from, dayEnd)) continue;
      debugPrint('[health] delete ${t.name} did not clear the day');
      success = false;
      uncleared.add(t);
      if (t == HealthDataType.WORKOUT) workoutCleared = false;
    }

    Future<void> writeAt(
      HealthDataType type,
      num? v,
      HealthDataUnit unit,
      DateTime t,
    ) async {
      if (v == null || v <= 0) return; // absent input, not a failure
      if (uncleared.contains(type)) return; // day already failed above
      try {
        final wrote = await _health.writeHealthData(
          value: v.toDouble(),
          type: type,
          startTime: t,
          endTime: t,
          unit: unit,
        );
        if (!wrote) {
          debugPrint('[health] write ${type.name} returned false');
          success = false;
        }
      } catch (e) {
        debugPrint('[health] write ${type.name}: $e');
        success = false;
      }
    }

    // Nightly cardiac/respiratory scalars (single sample at the sleep midpoint).
    await writeAt(
      HealthDataType.RESTING_HEART_RATE,
      sc('rhr'),
      HealthDataUnit.BEATS_PER_MINUTE,
      mid,
    );
    await writeAt(
      _hrvType,
      healthHrvExportValue(b, apple: _apple),
      HealthDataUnit.MILLISECOND,
      mid,
    );
    await writeAt(
      HealthDataType.RESPIRATORY_RATE,
      sc('resp_rate'),
      HealthDataUnit.RESPIRATIONS_PER_MINUTE,
      mid,
    );

    final bucketBounds = healthEnergyBucketBounds(
      dayStart,
      dayEnd,
      DateTime.now(),
    );
    final bucketCount = bucketBounds.length - 1;

    // Active energy: chunked into hourly buckets over the day, workouts
    // included. The WORKOUT sample's totalEnergyBurned is not counted by
    // HealthKit's Active Energy total or the Move ring (those sum
    // activeEnergyBurned samples only, and the plugin saves a bare HKWorkout
    // with none attached), so taking workout kcal out of these buckets made
    // them vanish from the day instead of preventing a double count.
    final cal = sc('calories')?.toDouble() ?? 0.0;

    if (cal > 0 &&
        bucketCount > 0 &&
        !uncleared.contains(HealthDataType.ACTIVE_ENERGY_BURNED)) {
      final calPerHour = cal / bucketCount;
      for (int i = 0; i < bucketCount; i++) {
        try {
          final wrote = await _health.writeHealthData(
            value: calPerHour,
            type: HealthDataType.ACTIVE_ENERGY_BURNED,
            startTime: bucketBounds[i],
            endTime: bucketBounds[i + 1],
            unit: HealthDataUnit.KILOCALORIE,
          );
          if (!wrote) {
            debugPrint('[health] write active energy bucket $i returned false');
            success = false;
          }
        } catch (e) {
          debugPrint('[health] write energy bucket $i: $e');
          success = false;
        }
      }
    }

    // Basal energy = total daily energy (TDEE) − active, chunked hourly.
    final calTotal = sc('calories_total');
    final rawCal = sc('calories');
    if (calTotal != null &&
        rawCal != null &&
        calTotal > rawCal &&
        bucketCount > 0 &&
        !uncleared.contains(HealthDataType.BASAL_ENERGY_BURNED)) {
      final basal = (calTotal - rawCal).toDouble();
      final basalPerHour = basal / bucketCount;
      for (int i = 0; i < bucketCount; i++) {
        try {
          final wrote = await _health.writeHealthData(
            value: basalPerHour,
            type: HealthDataType.BASAL_ENERGY_BURNED,
            startTime: bucketBounds[i],
            endTime: bucketBounds[i + 1],
            unit: HealthDataUnit.KILOCALORIE,
          );
          if (!wrote) {
            debugPrint('[health] write basal energy bucket $i returned false');
            success = false;
          }
        } catch (e) {
          debugPrint('[health] write basal energy bucket $i: $e');
          success = false;
        }
      }
    }

    if (hrRows != null) {
      final wroteHeartRate = await exportContinuousHeartRateDay(
        rows: hrRows,
        start: dayStart,
        end: dayEnd,
        useAndroidBatch: Platform.isAndroid,
        androidWriter: _androidHeartRate,
        writeGeneric: (sample, sampleEnd) => _health.writeHealthData(
          value: sample.beatsPerMinute.toDouble(),
          type: HealthDataType.HEART_RATE,
          startTime: sample.time,
          endTime: sampleEnd,
          unit: HealthDataUnit.BEATS_PER_MINUTE,
        ),
        clearGeneric: (from, to) =>
            _deleteOwnSamples(HealthDataType.HEART_RATE, from, to),
      );
      if (!wroteHeartRate) {
        debugPrint('[health] write continuous heart rate returned false');
        success = false;
      }
    }

    // Steps: only the strap's on-chip counter spans (see [healthStepSpans]).
    // Delete-then-write over our own samples, and only on days we write, so a
    // phone-counted day never runs a delete for a type nothing writes.
    final stepSpans = healthStepSpans(b);
    final stepsMap = b['steps'];
    if (stepSpans.isEmpty &&
        stepsMap is Map &&
        stepsMap['band_measured'] != null) {
      // A counter day the counter lost (a not-yet-final day it won on an
      // earlier pass) must not keep the samples written then. A failed clear
      // fails the day, so the next pass tries again.
      if (!await _deleteOwnSamples(HealthDataType.STEPS, dayStart, dayEnd)) {
        success = false;
      }
    }
    if (stepSpans.isNotEmpty) {
      if (_stepWritesHeld) {
        success = false;
        _dayHeldForPurge = true;
      } else if (!await _deleteOwnSamples(
          HealthDataType.STEPS, dayStart, dayEnd)) {
        success = false;
      } else {
        for (final s in stepSpans) {
          try {
            final wrote = await _health.writeHealthData(
              value: s.steps.toDouble(),
              type: HealthDataType.STEPS,
              startTime: s.start,
              endTime: s.end,
              unit: HealthDataUnit.COUNT,
            );
            if (!wrote) success = false;
          } catch (e) {
            debugPrint('[health] write steps: $e');
            success = false;
          }
        }
      }
    }

    // NO OTHER STEPS ARE EXPORTED.
    //
    // We used to write `scalars.steps` here as a plain HealthDataType.STEPS
    // sample. Two reasons that had to stop:
    //
    //   1. The value was a 1 Hz fabrication (active minutes x an assumed
    //      cadence) — measured at 2,645 against a true count under 400.
    //   2. Even now that `steps` is real-pedometer-only, exporting it is
    //      wrong: on iOS the phone ALREADY writes its own pedometer steps to
    //      HealthKit, and we now READ those (see PhonePedometer). Writing our
    //      derived copy back would double-count into the system store and
    //      then feed our own number back to us on the next read.
    //
    // The "estimate" qualifier every in-app surface carries is also lost the
    // moment a sample lands in Apple Health as a bare STEPS count, so a wrong
    // number here contaminates every other app on the device.
    //
    // Sleep is written natively at the top of this method (Health Connect
    // SleepSessionRecord on Android; HealthKit inBed + asleepCore/Deep/REM
    // on Apple). The plugin per-stage writer is not used: on HealthKit it
    // dropped Core, skipped in-bed, and left 11pm fragments outside the
    // detected window (#225/#239/#249).

    // Workouts (manual/live/detected) finalized in this calendar day. Upper
    // bound is exclusive (dayEnd - 1s) for the same midnight-boundary reason
    // as the active-energy query above — otherwise a workout starting exactly
    // at midnight gets written into both this day and the next.
    {
      List<Map<String, Object?>>? rows;
      try {
        rows = await LocalDb.sessionsInRange(
          dayStart.millisecondsSinceEpoch ~/ 1000,
          (dayEnd.millisecondsSinceEpoch ~/ 1000) - 1,
        );
      } catch (e) {
        debugPrint('[health] query workouts: $e');
        success = false;
      }
      // `workoutCleared` is false only when the day's WORKOUT delete genuinely
      // failed (see the rewrite loop above), in which case every row here would
      // land beside a survivor. `success` is already false, so the day retries
      // and re-attempts the delete first; skipping only this block keeps that
      // failure from touching the day's unrelated exports.
      if (rows != null && workoutCleared) {
        for (final r in rows) {
          if (await _writeOneWorkout(r) == false) {
            debugPrint('[health] write workout returned false');
            success = false;
          }
        }
      }
    }
    return (success, success);
  }

  /// The actual `writeWorkoutData` call, shared by [_exportDay]'s per-day loop
  /// and [exportWorkout] below — one source of truth for "what counts as a
  /// writable session row". Returns null (no-op, NOT a failure — a still-live
  /// or malformed row) / true (wrote) / false (a genuine write error). CodeRabbit
  /// caught this as a real bug: this used to collapse "skip" and "failed" onto
  /// the same `false`, so an in-progress workout could repeatedly trip
  /// `_exportDay`'s attempts/backoff/give-up machinery (reserved for genuine
  /// thrown errors per the `_kRetryCursor` doc) on every drain/derive pass,
  /// eventually "giving up" on — and silently pausing — that WHOLE day's real
  /// health export (RHR/HRV/steps/sleep), not just the still-live workout.
  Future<bool?> _writeOneWorkout(Map<String, Object?> r) async {
    if ((r['status']?.toString() ?? '') == 'live') {
      return null; // skip, not a failure
    }
    // Set by `_reconcileOrphanedLiveWorkout` on a crash-orphaned session it
    // finalized without ever seeing the real finish — `end_ts` there is
    // reconcile-time, not a measurement, so this must never reach Health.
    if ((r['end_ts_fabricated'] as num?)?.toInt() == 1) {
      return null; // skip, not a failure
    }
    // "Private session" is hidden from exports, and Health is one.
    if ((r['private'] as num?)?.toInt() == 1) {
      return null; // skip, not a failure
    }
    if (r['source'] == kScoredImportSessionSource) {
      return null; // skip, not a failure
    }
    final st = (r['start_ts'] as num?)?.toInt();
    final en = (r['end_ts'] as num?)?.toInt();
    if (st == null || en == null || en <= st) {
      return null; // skip, not a failure
    }
    try {
      return await _health.writeWorkoutData(
        activityType: _activity(r['type']?.toString()),
        start: DateTime.fromMillisecondsSinceEpoch(st * 1000),
        end: DateTime.fromMillisecondsSinceEpoch(en * 1000),
        totalEnergyBurned: healthWorkoutEnergyKcal(r, isApplePlatform: _apple),
        title: healthWorkoutTitleForType(r['type']?.toString()),
      );
    } catch (e) {
      debugPrint('[health] write workout @$st: $e');
      return false;
    }
  }

  /// Write ONE just-finished workout to the platform health store immediately,
  /// independent of day_result/derive timing (issue #130: previously a
  /// workout only reached Apple Health/Health Connect as a side effect of
  /// [_exportDay] running for that calendar day via [exportAll], which
  /// requires a `day_result` row to already exist for today AND a BLE-derive
  /// pass to have run afterward — a manual/live workout finished with the
  /// band disconnected, or between derive passes, could sit unexported in
  /// `sessions` for hours, or indefinitely if no further sync happened that
  /// day). Call this directly from wherever a session's final row lands
  /// (stopWorkout, an auto-detected-workout confirm, …) instead of waiting on
  /// the next full-day export.
  ///
  /// Idempotent, but SCOPED: only deletes-then-rewrites WORKOUT-type samples
  /// inside this workout's own [start,end] window, so it can't clobber a
  /// same-day sibling workout or the rest of that day's health data (unlike
  /// [_exportDay], which owns the whole-day delete). Best-effort — never
  /// throws; no-op if the health store isn't configured/available/permitted
  /// (mirrors [_exportDay]'s silent-no-op-on-missing-permission contract).
  ///
  /// The idempotency is only as good as the delete, so the write is GATED on
  /// it: a delete that did not clear the window returns false without writing,
  /// because writing beside a survivor is what turns a retry into a duplicate.
  /// See [healthDeleteClearedRange] for what "did not clear" means per store.
  Future<bool> exportWorkout(Map<String, Object?> session) =>
      _workoutLock.run(() => _exportWorkoutLocked(session));

  /// [exportWorkout]'s body; the caller holds [_workoutLock].
  Future<bool> _exportWorkoutLocked(Map<String, Object?> session) async {
    if (_apple) return false;
    if ((session['status']?.toString() ?? '') == 'live') return false;
    // Same fabricated-end_ts skip as _writeOneWorkout, but checked BEFORE any
    // delete: this session's window may still hold a real, previously
    // exported workout, and deleting it here — only to have _writeOneWorkout
    // refuse to write the replacement — would erase it for nothing.
    if ((session['end_ts_fabricated'] as num?)?.toInt() == 1) return false;
    if (session['source'] == kScoredImportSessionSource) return false;
    final st = (session['start_ts'] as num?)?.toInt();
    final en = (session['end_ts'] as num?)?.toInt();
    if (st == null || en == null || en <= st) return false;
    _storeHung = false;
    try {
      await _ensureConfigured();
      if (await _androidUnavailable() != null) return false;
      final start = DateTime.fromMillisecondsSinceEpoch(st * 1000);
      final end = DateTime.fromMillisecondsSinceEpoch(en * 1000);
      if (!await _deleteOwnSamples(HealthDataType.WORKOUT, start, end)) {
        // The window still holds a copy we could not remove, so writing now
        // would leave TWO of this workout in the store — and returning false
        // hands the caller a retry, which would write a third. Bail instead:
        // the same false still asks for a retry, but the retry re-attempts the
        // delete FIRST and only writes once it actually clears.
        debugPrint('[health] delete workout @$st did not clear the window');
        return false;
      }
      return (await _writeOneWorkout(session)) ?? false;
    } catch (e) {
      debugPrint('[health] exportWorkout: $e');
      return false;
    }
  }

  // `isApple`, not `Platform.isIOS`: every other platform decision in this file
  // (the HRV type, the delete list, the store name) keys off the same getter,
  // and a divergence here would hand macOS the Health Connect spellings.
  HealthWorkoutActivityType _activity(String? type) =>
      healthActivityForType(type, ios: _apple);

  /// Decode a stored day bundle WITHOUT expanding its compact curves. The
  /// export reads only scalars, sleep.window, series.hypnogram (never
  /// encoded), steps and clinical, and expanding every curve into ~10k {t,v}
  /// maps per day stalled the UI isolate across a 400-day replay. A future
  /// reader of a curve must run it through SeriesCodec.decodeCurve.
  static Map<String, dynamic>? _decode(Object? json) {
    if (json is! String || json.isEmpty) return null;
    try {
      final decoded = jsonDecode(json);
      return decoded is Map ? decoded.cast<String, dynamic>() : null;
    } catch (_) {
      return null;
    }
  }

  static Map<String, dynamic>? _sub(Map<String, dynamic>? b, String path) {
    var cur = b;
    for (final p in path.split('.')) {
      final n = cur?[p];
      cur = n is Map ? n.cast<String, dynamic>() : null;
      if (cur == null) return null;
    }
    return cur;
  }

  static DateTime? _localMidnight(String ymd) {
    final p = ymd.split('-');
    if (p.length != 3) return null;
    final y = int.tryParse(p[0]),
        m = int.tryParse(p[1]),
        d = int.tryParse(p[2]);
    if (y == null || m == null || d == null) return null;
    return DateTime(y, m, d);
  }
}

/// The Health Connect record title for a stored `sessions.type`.
///
/// Health Connect titles the record with the ACTIVITY TYPE NAME when the write
/// carries no title of its own — `HealthPlugin.kt` does
/// `call.argument("title") ?: type` — so every session landing on `OTHER`
/// appeared in the user's health app named "OTHER". That is most of the
/// catalogue, and NOT because the store lacks the types: Health Connect
/// accepts `TABLE_TENNIS`, `CRICKET`, `VOLLEYBALL` and more that
/// [healthActivityForType] below simply does not map yet. `OTHER` is this
/// app's fallback, not a platform limit, and widening the map is its own
/// audit — the title is what stops the gap from being user-visible meanwhile.
///
/// iOS ignores the field: `HKWorkout` has no title, and the activity type IS
/// the label there. One unconditional argument rather than a platform branch,
/// because a value the other store discards is not a platform difference.
///
/// FUTURE WRITES ONLY. `exportAll` skips dates at or before
/// `health_export_through`, so sessions already finalized on Android keep the
/// label they were written with. Relabelling them would need a bounded replay
/// of the finalized prefix; a wrong name on old rows is not worth that.
///
/// ponytail: this de-slugs the type key instead of reading the catalogue's
/// display name, so the three acronym-cased entries come back title-cased —
/// "Crossfit", "Hiit", "Diy". The upgrade is one import, and it is not worth
/// taking: `lib/health` reaching into `lib/ui2` to spell three words is the
/// wrong dependency, and every one of them already beats "OTHER".
@visibleForTesting
String? healthWorkoutTitleForType(String? type) {
  // Underscores BEFORE the trim, or a type of `_` survives as a one-space
  // title — non-null, so it suppresses the platform default and writes a
  // blank name where "OTHER" at least said something.
  final t = (type ?? '')
      .replaceAll('_', ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (t.isEmpty) return null;
  return t
      .split(' ')
      .map((w) => w[0].toUpperCase() + w.substring(1))
      .join(' ');
}

/// `sessions.source` of a session scored from an imported workout's window.
/// The import came from the health store and the original is still there, so
/// writing this one as well would list the same workout twice.
const String kScoredImportSessionSource = 'scored_import';

/// Parameterised by [ios] rather than reading `Platform` directly so a unit
/// test can exercise BOTH platform branches on a host VM (where `Platform.isIOS`
/// and `Platform.isAndroid` are both false) — see
/// `test/workout_health_mapping_test.dart`.
///
/// Why the platform branches exist at all: `health`'s `writeWorkoutData` rejects
/// (throws `HealthException`, before the platform channel) any activity type
/// absent from that platform's own supported set, and the two platforms spell
/// the strength and swim families differently:
///
/// | app key    | iOS                            | Android          |
/// |------------|--------------------------------|------------------|
/// | `strength` | TRADITIONAL_STRENGTH_TRAINING  | STRENGTH_TRAINING|
/// | `swim`     | SWIMMING                       | SWIMMING_POOL    |
///
/// iOS has no bare `STRENGTH_TRAINING`; Android has neither `TRADITIONAL_`/
/// `FUNCTIONAL_STRENGTH_TRAINING` nor bare `SWIMMING`. Using one spelling for
/// both platforms silently drops every workout of that type on the other one —
/// that is issue #184 (no strength workout ever reached Apple Health) and the
/// same latent bug existed for swims on Android.
///
/// Anything unmapped falls back to `OTHER`, which both platforms accept, so an
/// unrecognised or autodetected type still lands in the health store.
@visibleForTesting
HealthWorkoutActivityType healthActivityForType(
  String? type, {
  required bool ios,
}) {
  // Spaces as underscores: rows imported from a WHOOP export before the
  // importer normalised its activity names are stored as 'mountain biking',
  // and the importer never rewrites a row it already holds.
  switch ((type ?? '').trim().toLowerCase().replaceAll(RegExp(r'\s+'), '_')) {
    case 'run':
    case 'running':
    case 'treadmill':
    case 'sprinting':
      return HealthWorkoutActivityType.RUNNING;
    case 'cycle':
    case 'cycling':
    case 'bike':
    case 'biking':
    case 'indoor_bike':
    case 'mountain_biking':
    case 'spin': // WHOOP's name, on rows imported before the alias existed
      return HealthWorkoutActivityType.BIKING;
    case 'walk':
    case 'walking':
    case 'dog_walking':
    case 'nordic_walking':
    // Not a hike: there is no trail. A loaded walk on a belt.
    case 'treadmill_ruck':
      return HealthWorkoutActivityType.WALKING;
    case 'swim':
    case 'swimming':
      return ios
          ? HealthWorkoutActivityType.SWIMMING
          : HealthWorkoutActivityType.SWIMMING_POOL;
    case 'strength':
    case 'weights':
    case 'lifting':
    // The catalogue's stored keys (`Activity.typeKey`). Without them a
    // 'Weight training' session landed in Apple Health as Other, #184 again.
    case 'weight_training':
    case 'powerlifting':
    case 'kettlebell':
    // WHOOP's names, on rows imported before the importer mapped them.
    case 'weightlifting':
    case 'strength_trainer':
      return ios
          ? HealthWorkoutActivityType.TRADITIONAL_STRENGTH_TRAINING
          : HealthWorkoutActivityType.STRENGTH_TRAINING;
    case 'yoga':
      return HealthWorkoutActivityType.YOGA;
    case 'hiit':
      return HealthWorkoutActivityType.HIGH_INTENSITY_INTERVAL_TRAINING;
    case 'boxing':
      return HealthWorkoutActivityType.BOXING;
    case 'rowing':
    case 'row':
      return HealthWorkoutActivityType.ROWING;
    case 'hike':
    case 'hiking':
    case 'hiking/rucking':
    // Neither store has a rucking type; a ruck is a hike with a load.
    case 'rucking':
      return HealthWorkoutActivityType.HIKING;
    case 'climb':
    case 'climbing':
    case 'rock_climbing':
      // Bare `CLIMBING` is iOS-only; `ROCK_CLIMBING` is the one spelling both
      // stores accept, which is the #184 lesson applied ahead of the bug.
      return HealthWorkoutActivityType.ROCK_CLIMBING;
    case 'ski':
    case 'skiing':
      // `SKIING` is Android-only; `DOWNHILL_SKIING` exists on both.
      return HealthWorkoutActivityType.DOWNHILL_SKIING;
    case 'snowboard':
    case 'snowboarding':
      return HealthWorkoutActivityType.SNOWBOARDING;
    case 'skating':
    case 'skateboarding':
      // `SKATING` is on both stores (iOS `.skatingSports`).
      return HealthWorkoutActivityType.SKATING;
    case 'stairs':
    case 'stair':
      // `STAIRS` is iOS-only; `STAIR_CLIMBING` exists on both.
      return HealthWorkoutActivityType.STAIR_CLIMBING;
    case 'pilates':
      return HealthWorkoutActivityType.PILATES;
    case 'tennis':
    case 'racquet':
    case 'squash':
    case 'padel':
    case 'badminton':
      return HealthWorkoutActivityType.TENNIS;
    case 'pickleball':
      // iOS has its own type; Health Connect has none, so it files with the
      // other racquet sports.
      return ios
          ? HealthWorkoutActivityType.PICKLEBALL
          : HealthWorkoutActivityType.TENNIS;
    case 'basketball':
      return HealthWorkoutActivityType.BASKETBALL;
    case 'soccer':
    case 'football':
      // `SOCCER` passes the plugin's Dart-side guard but is COMMENTED OUT of
      // Health Connect's Kotlin write map (HealthPlugin.kt, "TODO: add
      // soccer"), so the call reaches the channel and comes back
      // `success(false)` rather than throwing. This file treats a false as a
      // genuine write failure and counts it toward the day's give-up budget —
      // so one soccer workout would silently pause that day's ENTIRE export,
      // resting HR and sleep included. Worse than #184, which at least failed
      // only itself. OTHER is accepted on Android, so the workout lands
      // unlabelled instead of taking the day down with it.
      return ios
          ? HealthWorkoutActivityType.SOCCER
          : HealthWorkoutActivityType.OTHER;
    case 'golf':
      return HealthWorkoutActivityType.GOLF;
    case 'bowling':
      // Android has no bowling: Health Connect's exercise types stop at the
      // sports it knows, and `BOWLING` is absent from the plugin's Android
      // set, so the call throws `HealthException` before the channel and the
      // session never lands. iOS maps it to a real `HKWorkoutActivityType
      // .bowling`. Same #184 shape as strength and swim, caught before the
      // bug rather than after it.
      return ios
          ? HealthWorkoutActivityType.BOWLING
          : HealthWorkoutActivityType.OTHER;
    default:
      return HealthWorkoutActivityType.OTHER;
  }
}
