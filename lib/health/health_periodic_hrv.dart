part of 'health_export.dart';

// A positive epoch is both the explicit choice and its lower bound. Only an
// explicit backfill can move the default forward-only boundary into the past.
// Neither the old overnight switch nor an OS grant can supply that boundary.
const appleHrvPrefs = {
  HealthPermType.rmssd: 'health_rmssd_from_ms',
  HealthPermType.hrv: 'health_hrv_from_ms',
};

const _blockMs = AppleSyncHistory.hrvBlockMs;
// input_rev tracks both decoded tables in 15-minute pages.
const _pageSec = 900;
// Both primary decoders pack up to four beats against the last beat's clock.
const _maxBeatLagMs = 3 * kMaxPlausibleRrMs;
const _parentLookaheadSec = (_maxBeatLagMs + 999) ~/ 1000;

const _hrvEdgeSql = '''
    SELECT rec_ts FROM decoded_onehz
    WHERE device_id = ? AND $kPrimaryBandSourceSql AND device_family IN ('gen4','gen5')
      AND rec_ts BETWEEN ? AND ? AND ts_ms = rec_ts * 1000
    ORDER BY rec_ts DESC LIMIT 1
  ''';

enum HrvBackfillOutcome { synced, accessChanged, saveFailed }

class HrvBackfillOffer {
  HrvBackfillOffer._(this._floor, this._previous);

  final int _floor;
  final Map<HealthPermType, int> _previous;
  Iterable<HealthPermType> get types => _previous.keys;
}

// Keep repair's compare-and-restore together with respect to ordinary toggles.
// Never hold this lock for the scan or for a HealthKit call.
final _hrvChoiceLock = _AsyncMutex();

Future<bool> setAppleHrvBoundary(String key, int value) =>
    _hrvChoiceLock.run(() => Prefs.setIntAcked(key, value));

// A refusal may arrive after a committed write, and the same outage may
// prevent compensation. Until repair succeeds, no exporter may use the draft.
Future<bool> _recoverHrvChoice() async {
  final raw = await LocalDb.getCursor(LocalDb.kPendingHrvBackfill);
  if (raw == null) return true;
  final journal = jsonDecode(raw);
  if (journal is! Map<String, dynamic> || journal['floor'] is! int ||
      !appleHrvPrefs.values.any(journal.containsKey)) {
    debugPrint('[health] invalid pending HRV choice');
    return false;
  }
  final floor = journal['floor'] as int;
  final stored = await Prefs.readStored(appleHrvPrefs.values);
  await Prefs.ensureLoaded();
  for (final key in appleHrvPrefs.values) {
    final prior = journal[key];
    // A later opt-out or fresh forward-only grant supersedes the draft.
    if (prior == null || stored[key] != floor) continue;
    if (prior is! int || prior <= floor || !await Prefs.setIntAcked(key, prior)) {
      debugPrint('[health] HRV rollback pending');
      return false;
    }
  }
  await LocalDb.deleteCursor(LocalDb.kPendingHrvBackfill);
  return true;
}

Future<Map<String, Object>?> _confirmedHrvChoices() => _hrvChoiceLock.run(() async {
  if (!await _recoverHrvChoice()) return null;
  return Prefs.readStored([kHealthSyncPref, ...appleHrvPrefs.values]);
});

extension AppleHrvBackfill on HealthExporter {
  Future<HrvBackfillOffer?> pastHrvOffer(Set<HealthPermType> types) async {
    if (!_apple || types.isEmpty) return null;
    final stored = await _confirmedHrvChoices();
    if (stored == null) return null;
    return _eligiblePastHrv(types, stored);
  }

  Future<HrvBackfillOffer?> _eligiblePastHrv(
      Set<HealthPermType> types, Map<String, Object> stored) async {
    if (stored[kHealthSyncPref] != true) return null;
    final starts = {
      for (final e in appleHrvPrefs.entries)
        if (stored[e.value] case final int start when start > 0 && types.contains(e.key))
          e.key: start,
    };
    if (starts.isEmpty) return null;
    final db = await LocalDb.instance;
    final cut = await LocalDb.getCursorInt(LocalDb.kDecodedPrunedBeforeCursor) ?? 0;
    final now = _now().millisecondsSinceEpoch;
    final edge = await db.rawQuery(_hrvEdgeSql, [LocalDb.kPrimaryDeviceId, cut, now ~/ 1000]);
    if (edge.isEmpty) return null;
    final through = math.min(now, ((edge.single['rec_ts'] as int) + 1) * 1000);
    final limit = math.min(through ~/ _blockMs * _blockMs, starts.values.reduce(math.max));
    final first = (cut * 1000 + _blockMs - 1) ~/ _blockMs * _blockMs;
    if (first >= limit) return null;
    // A prune marker alone isn't evidence of retained readings. Require a
    // timed interval and its matching primary frame in a closed block.
    final rows = await db.rawQuery('''
      SELECT r.ts_ms, r.beat_ts_ms FROM decoded_rr r
      JOIN decoded_onehz f ON f.device_id = r.device_id AND f.ts_ms = r.ts_ms
        AND f.rec_ts = r.rec_ts AND f.device_family = r.device_family
      WHERE r.device_id = ? AND r.ts_ms >= ? AND r.ts_ms < ?
        AND r.ts_ms = r.rec_ts * 1000 AND r.device_family IN ('gen4','gen5')
        AND r.source IS NULL AND f.source IS NULL
        AND r.beat_ts_ms >= ? AND r.beat_ts_ms < ?
        AND r.beat_ts_ms BETWEEN r.ts_ms - $_maxBeatLagMs AND r.ts_ms + 999
      ORDER BY r.ts_ms, r.beat_index LIMIT 1
    ''', [LocalDb.kPrimaryDeviceId, first, limit, first, limit]);
    if (rows.isEmpty) return null;
    final beat = rows.single['beat_ts_ms'] as int;
    final block = beat ~/ _blockMs * _blockMs;
    final recorded = math.max(beat, rows.single['ts_ms'] as int);
    starts.removeWhere((_, start) => start <= recorded);
    // The first retained beat may end just inside the block but start before it.
    final floor = math.max(1, block - kMaxPlausibleRrMs);
    return starts.isEmpty ? null : HrvBackfillOffer._(floor, starts);
  }

  // Serialize publication and rollback with ordinary export. No pass can
  // observe a draft boundary while the second preference is being saved.
  Future<HrvBackfillOutcome> confirmPastHrv(
      HrvBackfillOffer offer, Set<HealthPermType> Function() selected) =>
      _workoutLock.run(() async {
    final types = offer.types.toSet().intersection(selected());
    if (!_apple || types.isEmpty) return HrvBackfillOutcome.accessChanged;
    final choices = await _confirmedHrvChoices();
    if (choices == null) return HrvBackfillOutcome.saveFailed;
    final current = await _eligiblePastHrv(types, choices);
    if (current == null) return HrvBackfillOutcome.accessChanged;
    final statuses = await _authReader.read([for (final type in current.types) type.key]);
    final previous = <HealthPermType, int>{};
    final floor = math.max(offer._floor, current._floor);
    final outcome = await _hrvChoiceLock.run(() async {
      if (!await _recoverHrvChoice()) return HrvBackfillOutcome.saveFailed;
      final stored = await Prefs.readStored([kHealthSyncPref, ...appleHrvPrefs.values]);
      if (stored[kHealthSyncPref] != true) return HrvBackfillOutcome.accessChanged;
      final enabled = selected();
      for (final type in current.types) {
        final key = appleHrvPrefs[type]!;
        final old = current._previous[type]!;
        if (!enabled.contains(type) || statuses[type.key] != HealthWriteAuth.authorized ||
            old != offer._previous[type] || old != stored[key] || old <= floor) {
          continue;
        }
        previous[type] = old;
      }
      if (previous.isEmpty) return HrvBackfillOutcome.accessChanged;
      await LocalDb.setCursor(LocalDb.kPendingHrvBackfill, jsonEncode({
        'floor': floor,
        for (final e in previous.entries) appleHrvPrefs[e.key]!: e.value,
      }));
      for (final type in previous.keys) {
        if (!await Prefs.setIntAcked(appleHrvPrefs[type]!, floor)) {
          await _recoverHrvChoice();
          return HrvBackfillOutcome.saveFailed;
        }
      }
      await LocalDb.deleteCursor(LocalDb.kPendingHrvBackfill);
      return HrvBackfillOutcome.synced;
    });
    if (outcome != HrvBackfillOutcome.synced) return outcome;
    // Release settings immediately; a long history scan must not block opt-out.
    unawaited(_workoutLock.run(() => _exportPastHrv(previous)));
    return outcome;
  });

  Future<void> _exportPastHrv(Map<HealthPermType, int> previous) async {
    final counts = <String, int>{};
    try {
      await _exportPeriodicHrv(
        grants: previous.keys.map((type) => type.key).toSet(),
        auth: _authReader,
        counts: counts,
        clock: _now,
        channel: HealthExporter._appleChannel,
        timeout: _deleteTimeout,
        checkLegacyWrites: _checkLegacyWrites,
        writtenDays: {},
        backfillBefore: previous,
      );
      debugPrint('[health] past HRV: $counts');
    } on Exception catch (e) {
      debugPrint('[health] past HRV deferred: ${e.runtimeType}');
    }
  }
}

@visibleForTesting
Future<List<Map<String, Object?>>> primaryHrvIntervals(
  DatabaseExecutor db, {
  required int loSec,
  required int hiSec,
  required int parentLimitSec,
}) => db.rawQuery(
  '''
  SELECT device_id, source, device_family, rec_ts, ts_ms, beat_index, beat_ts_ms, rr_ms
  FROM decoded_rr
  WHERE device_id = ? AND rec_ts >= ? AND rec_ts < ?
    AND ((beat_ts_ms >= ? AND beat_ts_ms <= ?)
      OR (beat_ts_ms IS NULL AND rec_ts < ?))
  ORDER BY beat_ts_ms, rec_ts, beat_index
''',
  [
    LocalDb.kPrimaryDeviceId,
    loSec,
    math.min(parentLimitSec, hiSec + _parentLookaheadSec),
    loSec * 1000,
    hiSec * 1000,
    hiSec,
  ],
);

typedef _HrvPage = ({
  List<Map<String, Object?>> frames,
  List<Map<String, Object?>> intervals,
  List<List<int>> off,
  Map<int, int> pins,
  Map<int, _Reservation> reservations,
  _HrvDay? day,
  int? sdnnFromMs,
  int? rmssdFromMs,
  int throughMs,
  int page,
});

String _windowKey(HealthPermType type, int block) =>
    'health_apple_hrv_window:${type.key}:$block';

// A lost callback can mean saved. Only minutes share a pin. Each type
// independently keeps its reserved shape across edits and restarts.
typedef _Reservation = ({int? minute, Map<HealthPermType, bool> bins});

Future<_Reservation> _reservation(DatabaseExecutor txn, int block) async {
  int? pinned;
  final bins = <HealthPermType, bool>{};
  for (final type in appleHrvPrefs.keys) {
    final receipt = await LocalDb.getCursor(_windowKey(type, block), txn: txn);
    if (receipt == null) continue;
    final parts = receipt.split(':');
    final bin =
        parts.length == 5 &&
        parts[3] == '$block' &&
        parts[4] == '$_blockMs';
    final start = parts.length == 3 ? block + 120000 : int.tryParse(parts.last);
    if ((!bin && parts.length != 3 && parts.length != 4) ||
        (parts.first != 'saved' && parts.first != 'pending') ||
        (int.tryParse(parts[1]) ?? 0) <= 0 ||
        (!bin &&
            (start == null ||
                start < block ||
                start % 1000 != 0 ||
                start + 60000 > block + _blockMs ||
                (pinned != null && pinned != start)))) {
      debugPrint('[health] invalid or conflicting HRV receipt');
      return (minute: -1, bins: bins);
    }
    bins[type] = bin;
    if (!bin) pinned = start;
  }
  return (minute: pinned, bins: bins);
}

typedef _HrvPoint = ({int n, double value, String proof});
typedef _HrvDay = ({
  int start,
  int end,
  int onset,
  int offset,
  int tonight,
  bool hasDayResult,
  bool pendingEdit,
  List<List<int>> sleepMasks,
  String? family,
  Map<int, _HrvPoint> points,
});

// Only RMSSD needs a stored daytime point. Both types use the sleep masks,
// including tomorrow's pre-midnight onset.
Future<_HrvDay?> _hrvDay(DatabaseExecutor db, String label) async {
  // Don't transfer an entire day's curves to the main isolate for every
  // reservation. Older SQLite installations use the normal bundle reader.
  final json = await LocalDb.hasJson1(db);
  final projection = json
      ? r'''
    CASE WHEN json_valid(payload_json) THEN json_object(
      'daytime_hrv', json_extract(payload_json, '$.daytime_hrv'),
      'imported', json_extract(payload_json, '$.imported'),
      'import_snapshot', json_extract(payload_json, '$.import_snapshot'))
    END'''
      : 'payload_json';
  final rows = await db.rawQuery(
    '''
    SELECT r.window_json, r.skipped, r.partial, v.device_family, $projection AS payload
    FROM day_result r LEFT JOIN metric_series_version v
      ON v.date = r.day_id AND v.algo_version = r.algo_version
      AND v.source = 'band' AND v.coverage_devices = ?
    WHERE r.day_id = ? AND r.algo_version <= ?
    ORDER BY r.algo_version DESC LIMIT 1
  ''',
    [LocalDb.kPrimaryDeviceId, label, kAlgoVersion],
  );
  final start = localDayStartSec(label)!, end = localDayEndSec(label)!;
  final next = dayLabelOf(DateTime.fromMillisecondsSinceEpoch(end * 1000));
  final edits = await db.query(
    'sleep_override',
    where: 'day_id IN (?, ?) AND source IN (?, ?)',
    whereArgs: [label, next, 'manual', 'confirmed'],
  );
  final row = rows.singleOrNull;
  if (row == null && edits.isEmpty) return null;
  final bundle = HealthExporter._decode(row?['payload']);
  final night = DerivationEngine.storedWindowSpan(row?['window_json']);
  final nextRows = await db.query(
    'day_result',
    columns: ['skipped', 'window_json'],
    where: 'day_id = ? AND algo_version <= ?',
    whereArgs: [next, kAlgoVersion],
    orderBy: 'algo_version DESC',
    limit: 1,
  );
  final nextNight = DerivationEngine.storedWindowSpan(
    nextRows.isNotEmpty && nextRows.single['skipped'] == 0
        ? nextRows.single['window_json']
        : null,
  );
  var onset = night?.startSec ?? 0;
  var offset = night == null ? 0 : night.endSec + 1;
  var tonight = DerivationEngine.tonightSleep(
    nextNight,
    dayStartSec: start,
    dayEndSec: end,
    sleepOffsetSec: offset,
  )?.startSec ?? 0;
  // A sleep block needs the intersection; daytime SDNN must be outside
  // both the stored and edited spans, not blocked for the whole day.
  final sleepMasks = [
    if (offset > onset) [onset, offset],
    if (tonight > 0) [tonight, end],
  ];
  var pendingEdit = false;
  for (final edit in edits) {
    final today = edit['day_id'] == label;
    final span = today ? night : nextNight;
    final from = edit['onset_ts'] as int, to = edit['offset_ts'] as int;
    if (span?.startSec == from && span?.endSec == to) continue;
    pendingEdit = true;
    sleepMasks.add([from, to + 1]);
    if (today) {
      onset = math.max(onset, from);
      offset = math.min(offset, to + 1);
    } else if (tonight != 0) {
      tonight = math.max(tonight, from);
    }
  }
  final points = <int, _HrvPoint>{};
  if (!pendingEdit &&
      row != null &&
      row['partial'] == 0 &&
      row['skipped'] == 0 &&
      bundle != null &&
      row['device_family'] != null &&
      ![true, 1].contains(bundle['imported']) &&
      ![true, 1].contains(bundle['import_snapshot'])) {
    final daytime = HealthExporter._sub(bundle, 'daytime_hrv');
    final timeline = daytime?['timeline'];
    final proofs = daytime?['pair_proofs'];
    if (timeline is List && proofs is Map) {
      for (final p in timeline) {
        if (p case {'t': int t, 'n': int n, 'rmssd': num v}) {
          final proof = proofs['$t'];
          if (proof is String) {
            points[t * 1000] = (n: n, value: v.toDouble(), proof: proof);
          }
        }
      }
    }
  }
  return (
    start: start,
    end: end,
    onset: onset,
    offset: offset,
    tonight: tonight,
    hasDayResult: row != null,
    pendingEdit: pendingEdit,
    sleepMasks: sleepMasks,
    family: row?['device_family'] as String?,
    points: points,
  );
}

typedef _Support = ({int count, int first, int last});

int _recordOrder(Map<String, Object?> a, Map<String, Object?> b) {
  final cmp = (a['rec_ts'] as int).compareTo(b['rec_ts'] as int);
  return cmp != 0
      ? cmp
      : (a['beat_index'] as int).compareTo(b['beat_index'] as int);
}

// Feed the same accumulator in record/slot order, not the minute writer's
// beat-time order. Each pair is attributed to its later beat, even at a cut.
Map<int, _Support> _aggregateSupport(_HrvPage data, _HrvDay day, int consent) {
  if (day.points.isEmpty || (day.family != 'gen4' && day.family != 'gen5')) {
    return {};
  }
  final lo = math.max(day.start, (consent + 999) ~/ 1000);
  final hi = math.min(day.end, (data.page + 1) * _pageSec);
  final frames = <Map<String, Object?>>[];
  final parents = <int>{};
  bool owned(Map<String, Object?> r) =>
      r['device_id'] == LocalDb.kPrimaryDeviceId &&
      r['source'] == null &&
      r['device_family'] == day.family &&
      r['ts_ms'] == (r['rec_ts'] as int) * 1000;
  for (final r in data.frames) {
    final sec = r['rec_ts'] as int;
    if (sec < lo ||
        !owned(r) ||
        r['hrv_motion_conflict'] == 1 ||
        data.off.any((s) => sec >= s.first && sec < s.last)) {
      continue;
    }
    parents.add(sec);
    if (sec < hi) frames.add(r);
  }
  final rows =
      [
        for (final r in data.intervals)
          if (r['rr_ms'] is int &&
              plausibleRrOrNull(r['rr_ms'] as int) != null &&
              (r['rec_ts'] as int) >= lo &&
              (r['beat_ts_ms'] == null ||
                  (r['beat_ts_ms'] as int) >= lo * 1000))
            r,
      ]..sort(_recordOrder);
  final sub = substrateFromDecodedPage(frames, rows);
  final support = <int, _Support>{};
  final invalid = <int>{};
  final stock = DerivationEngine.daytimeHrv(
    sub,
    day.onset,
    day.offset,
    tonightSleepOnsetSec: day.tonight,
    onPair: (k) {
      final block = sub.rrTsMs[k] ~/ _blockMs * _blockMs;
      final prior = support[block];
      var first = prior?.first ?? block + _blockMs;
      var last = prior?.last ?? 0;
      for (var i = k - 1; i <= k; i++) {
        final r = rows[i];
        final sec = r['rec_ts'] as int;
        // Stock clamps overlapping beat times without reordering rows.
        // Only binning and the pair proof use that adjusted axis. Placement,
        // permission, wear and reported bounds use the original interval.
        final end = r['beat_ts_ms'];
        if (!owned(r) ||
            !parents.contains(sec) ||
            end is! int ||
            end < sec * 1000 - _maxBeatLagMs ||
            end > sec * 1000 + 999) {
          invalid.add(block);
          continue;
        }
        final begin = end - (r['rr_ms'] as int);
        first = math.min(first, begin);
        last = math.max(last, end);
        if (begin < consent ||
            data.off.any(
              (s) => begin < s.last * 1000 && end >= s.first * 1000,
            )) {
          invalid.add(block);
        }
      }
      support[block] = (
        count: (prior?.count ?? 0) + 1,
        first: first,
        last: last,
      );
    },
  );
  final accepted = <int, _Support>{};
  final proofs = stock['pair_proofs'] as Map<String, String>?;
  if (proofs == null) return accepted;
  for (final p in stock['timeline'] as List) {
    final block = (p['t'] as int) * 1000;
    final expected = day.points[block];
    if (block >= data.page * _pageSec * 1000 &&
        block >= consent &&
        block + _blockMs <= math.min(data.throughMs, hi * 1000) &&
        !invalid.contains(block) &&
        expected != null &&
        expected.n == p['n'] &&
        expected.proof == proofs['${p['t']}'] &&
        expected.value == p['rmssd']) {
      accepted[block] = support[block]!;
    }
  }
  return accepted;
}

// Keep conversion, attribution checks and beat screening off the UI isolate.
({
  List<PeriodicHrvSample> samples,
  Map<int, String> held,
  Map<int, _Support> support,
  Map<int, _Support> sdnnSupport,
})
_measurePage(_HrvPage data) {
  final motion = <HrvMotion>[];
  final beats = <HrvBeat>[];
  final uncertain = <int>{};
  final held = <int, String>{};
  final parents = <int, V18Evidence>{};
  final owners = <int, String>{};
  final groups = <int, List<(Map<String, Object?>, HrvBeat)>>{};
  final invalid = <int>{};
  final packetEnds = <int, int>{};
  final packedStarts = <int>{};
  void dispute(int sec) {
    // A rejected slot can reach back across a page cut even if no interval
    // survived decoding. Do not veto other minutes in the block.
    for (var s = sec - _parentLookaheadSec; s <= sec; s++) {
      uncertain.add(s);
    }
  }

  bool primary(Map<String, Object?> row, int sec) {
    final family = row['device_family'];
    return row['device_id'] == LocalDb.kPrimaryDeviceId &&
        row['source'] == null &&
        row['ts_ms'] == sec * 1000 &&
        (family == 'gen4' || family == 'gen5');
  }

  for (final row in data.frames) {
    final sec = row['rec_ts'] as int;
    if (!primary(row, sec)) continue;
    owners[sec] = row['device_family'] as String;
    final evidence = row['hrv_v18'];
    if (row['device_family'] == 'gen5' && evidence != null) {
      final expected = evidence is String
          ? v18HrvBeats(evidence, sec, row['counter'], row['ts_subsec'])
          : null;
      if (expected == null) {
        owners.remove(sec);
        dispute(sec);
      } else {
        if (expected.filtered) dispute(sec);
        parents[sec] = expected;
      }
    }
    // Break the continuous gravity history, not the separate beat clock.
    if (row['hrv_motion_conflict'] == 1) continue;
    if (row case {'ax': num x, 'ay': num y, 'az': num z}) {
      motion.add((
        sec: sec,
        ax: x.toDouble(),
        ay: y.toDouble(),
        az: z.toDouble(),
        worn: !data.off.any((span) => sec >= span.first && sec < span.last),
        deviceId: LocalDb.kPrimaryDeviceId,
        source: null,
        family: row['device_family'] as String,
      ));
    }
  }
  for (final (index, row) in data.intervals.indexed) {
    final sec = row['rec_ts'] as int;
    final end = row['beat_ts_ms'];
    final rr = row['rr_ms'];
    if (!primary(row, sec) ||
        end is! int ||
        rr is! int ||
        end > sec * 1000 + 999 ||
        end < sec * 1000 - _maxBeatLagMs) {
      dispute(sec);
      if (end is int) {
        uncertain.add(end ~/ 1000);
        invalid.add(end ~/ _blockMs * _blockMs);
      }
      continue;
    }
    final expected = parents[sec];
    final observed = expected?.beats.remove(end);
    if (expected != null &&
        (observed == null || observed.rr != rr || row['device_family'] != 'gen5')) {
      dispute(sec);
      uncertain.add(end ~/ 1000);
      invalid.add(end ~/ _blockMs * _blockMs);
    }
    // Legacy rows can still qualify on their own timing. Only a witnessed
    // pair, never adjacent storage indices, can justify a compressed gap.
    final owner = expected?.filtered == true ? null : observed;
    if (owner != null && owner.anchor == end) packetEnds[sec] = end;
    if (owner != null &&
        owner.pairStart &&
        index > 0 &&
        index + 1 < data.intervals.length) {
      final previous = data.intervals[index - 1];
      final next = data.intervals[index + 1];
      final anchor = owner.anchor, prior = packetEnds[sec - 1];
      if (prior != null &&
          previous['rec_ts'] == sec - 1 &&
          previous['beat_ts_ms'] == prior &&
          next['rec_ts'] == sec &&
          next['beat_ts_ms'] == anchor &&
          anchor - end == next['rr_ms'] &&
          (anchor - prior - 1000).abs() <= 100) {
        packedStarts.add(end);
      }
    }
    beats.add((
      endMs: end,
      rrMs: rr,
      deviceId: LocalDb.kPrimaryDeviceId,
      source: null,
      family: row['device_family'] as String,
    ));
    if (observed?.timed == false || plausibleRrOrNull(rr) == null) {
      continue;
    }
    final block = end ~/ _blockMs * _blockMs;
    final begin = end - rr;
    final group = groups[block] ??= [];
    if (owners[sec] != beats.last.family ||
        (group.isNotEmpty && group.first.$2.family != beats.last.family) ||
        data.off.any((s) =>
            (sec >= s.first && sec < s.last) ||
            (begin < s.last * 1000 && end >= s.first * 1000))) {
      invalid.add(block);
    }
    group.add((row, beats.last));
  }
  final from = data.page * _pageSec * 1000;
  final firstMs = from - hrvPacketContextSec * 1000;
  final lastMs =
      math.min(from + _pageSec * 1000, data.throughMs ~/ _blockMs * _blockMs) +
      hrvPacketContextSec * 1000;
  for (final parent in parents.entries) {
    for (final end in parent.value.beats.keys) {
      if (end < firstMs || end > lastMs) continue;
      dispute(parent.key);
      invalid.add(end ~/ _blockMs * _blockMs);
    }
  }
  final day = data.day;
  final consent = data.rmssdFromMs;
  final support = day == null || consent == null
      ? <int, _Support>{}
      : _aggregateSupport(data, day, consent);
  final samples = <PeriodicHrvSample>[];
  // Only a reservation for this metric can select the legacy minute path.
  // Never fall back to a minute or a sleep estimate on a refused daytime bin.
  final minuteBlocks = <int>{}, sdnnMinutes = <int>{};
  final sdnnSupport = <int, _Support>{};
  for (final entry in data.reservations.entries) {
    final b = entry.key, bins = entry.value.bins;
    if (data.pins[b] == -1 || b + _blockMs > data.throughMs) continue;
    if (bins[HealthPermType.rmssd] == false) minuteBlocks.add(b);
    if (bins[HealthPermType.hrv] == false) sdnnMinutes.add(b);
    final sleepOrRaw = day == null ||
        (b >= day.onset * 1000 && b + _blockMs <= day.offset * 1000) ||
        (day.tonight > 0 && b >= day.tonight * 1000);
    if (!sleepOrRaw && consent != null && !minuteBlocks.contains(b)) {
      if (support.containsKey(b)) {
        samples.add((
          startMs: b, endMs: b + _blockMs, sdnnMs: null, rmssdMs: day.points[b]!.value,
        ));
      } else {
        held[b] = day.points.containsKey(b) ? 'aggregateInputHeld' : 'noDaytimeBin';
      }
    }
    final group = groups[b];
    if (group == null || invalid.contains(b)) continue;
    group.sort((a, b) => _recordOrder(a.$1, b.$1));
    final window = [for (final pair in group) pair.$2];
    bool permitted(int? since) => since != null && b >= since &&
        window.every((beat) => beat.endMs - beat.rrMs >= since);
    if (sleepOrRaw && !minuteBlocks.contains(b) && permitted(consent)) {
      final rmssd = sleepBlockRmssd(window, b);
      if (rmssd != null) {
        support[b] = (count: rmssd.count, first: rmssd.first, last: rmssd.last);
        samples.add((
          startMs: b, endMs: b + _blockMs, sdnnMs: null, rmssdMs: rmssd.value,
        ));
      } else {
        held[b] = 'rmssdSupportHeld';
      }
    }
    if (sdnnMinutes.contains(b) || !permitted(data.sdnnFromMs) ||
        (!sleepOrRaw && day.sleepMasks.any((s) =>
            b < s.last * 1000 && b + _blockMs > s.first * 1000))) {
      continue;
    }
    final sdnn = daytimeSdnn(window, b);
    if (sdnn == null) {
      held[b] = 'sdnnSupportHeld';
      continue;
    }
    sdnnSupport[b] = (count: sdnn.count, first: sdnn.first, last: sdnn.last);
    samples.add((
      startMs: b, endMs: b + _blockMs, sdnnMs: sdnn.value, rmssdMs: null,
    ));
  }
  if ((data.sdnnFromMs != null && sdnnMinutes.isNotEmpty) ||
      (consent != null && minuteBlocks.isNotEmpty)) {
    for (final sample in periodicHrv(
      beats: beats,
      motion: motion,
      closedThroughMs: data.throughMs,
      pinnedStarts: data.pins,
      sdnnFromMs: data.sdnnFromMs,
      sdnnMinuteBlocks: sdnnMinutes,
      rmssdFromMs: consent,
      rmssdMinuteBlocks: minuteBlocks,
      packedStarts: packedStarts,
      packetEnds: packetEnds,
      uncertainSeconds: uncertain,
      heldReasons: held,
    )) {
      final block = sample.startMs ~/ _blockMs * _blockMs;
      if (sample.startMs >= from &&
          sample.startMs < from + _pageSec * 1000 &&
          sample.startMs % 1000 == 0 &&
          sample.startMs % _blockMs <= _blockMs - 60000 &&
          sample.endMs - sample.startMs == 60000 &&
          block + _blockMs <= data.throughMs) {
        final rmssd = minuteBlocks.contains(block) ? sample.rmssdMs : null;
        final sdnn = sdnnMinutes.contains(block) ? sample.sdnnMs : null;
        if ((data.sdnnFromMs != null && sdnn != null) ||
            (consent != null && rmssd != null)) {
          samples.add((
            startMs: sample.startMs,
            endMs: sample.endMs,
            sdnnMs: sdnn,
            rmssdMs: rmssd,
          ));
        }
      }
    }
    // Preserve page order when retries and new bins share a page.
    samples.sort((a, b) => a.startMs.compareTo(b.startMs));
  }
  return (samples: samples, held: held, support: support, sdnnSupport: sdnnSupport);
}

Future<List<List<int>>> _hrvWearExclusions(
  DatabaseExecutor txn,
  int lo,
  int hi,
) async => [
  ...await LocalDb.wristOffSpans(
    lo,
    hi,
    deviceId: LocalDb.kPrimaryDeviceId,
    txn: txn,
  ),
  ...await LocalDb.chargingSpans(
    lo,
    hi,
    deviceId: LocalDb.kPrimaryDeviceId,
    txn: txn,
  ),
];

Future<({List<Map<String, Object?>> frames, List<Map<String, Object?>> intervals})>
_primaryPageInputs(DatabaseExecutor db, int lo, int hi, int parentLimit) async {
  final frames = await db.rawQuery(
    'SELECT device_id, source, device_family, rec_ts, ts_ms, ax, ay, az, '
    'counter, ts_subsec, hrv_v18, hrv_motion_conflict FROM decoded_onehz '
    'WHERE device_id = ? AND rec_ts >= ? AND rec_ts < ? ORDER BY rec_ts',
    [LocalDb.kPrimaryDeviceId, lo - hrvPacketContextSec, parentLimit],
  );
  final intervals = await primaryHrvIntervals(
    db,
    loSec: lo - hrvPacketContextSec,
    hiSec: hi + hrvPacketContextSec,
    parentLimitSec: parentLimit,
  );
  return (frames: frames, intervals: intervals);
}

/// Read-only counterpart of the overnight block writer. No Health grants,
/// exported receipts, pinned retries or daytime aggregates enter this view.
class EntireSleepRmssd {
  final _cache = <String, ({String stamp, double? mean})>{};

  @visibleForTesting
  static int pageReads = 0;

  Future<double?> read(String day, Map<String, dynamic> bundle, DateTime asOf) async {
    if (bundle['date'] != day ||
        bundle['imported'] == true ||
        bundle['import_snapshot'] == true ||
        bundle['device_night'] == true ||
        bundle['health_sleep_disputed'] == true ||
        bundle['skipped'] == true ||
        bundle['has_sleep'] == false ||
        !const [null, 'band'].contains(bundle['source']) ||
        !const [null, LocalDb.kPrimaryDeviceId].contains(bundle['device_id']) ||
        !const [null, 'gen4', 'gen5'].contains(bundle['device_family'])) {
      return null;
    }
    final source = bundle['sleep_source'];
    final flags = bundle['flags'];
    if (flags is List && (flags.contains('SLEEP_REJECTED') || flags.contains('NO_SLEEP_DETECTED'))) {
      return null;
    }
    if (!const [null, 'auto', 'auto_fallback', 'manual', 'confirmed'].contains(source)) {
      return null;
    }
    final window = HealthExporter._sub(bundle, 'sleep.window.value');
    final start = window?['onset_ms'], end = window?['offset_ms'];
    if (start is! num || end is! num || !start.isFinite || !end.isFinite ||
        start % 1 != 0 || end % 1 != 0 ||
        start <= 0 || end <= start || end - start > Duration.millisecondsPerDay ||
        end > 8640000000000000 ||
        dayLabelOf(DateTime.fromMillisecondsSinceEpoch(end.toInt())) != day) {
      return null;
    }
    final night = normalizeHealthSleepSession(bundle);
    if (night == null) return null;
    final staged = HealthExporter._sub(bundle, 'series')?['hypnogram'];
    final ranges = <({int start, int end})>[];
    final excluded = <({int start, int end})>[];
    if (staged == null || (staged is List && staged.isEmpty)) {
      ranges.add((start: start.toInt(), end: end.toInt()));
    } else {
      // Export normalizes overlapping segments first. A nested wake or
      // unwatched interval must still disqualify that block on screen.
      if (staged is List) {
        for (final row in staged) {
          if (row case {'stage': 'wake' || 'awake' || 'unobserved', 'start': num a, 'end': num b}) {
            final from = healthInstantFromEpoch(a).millisecondsSinceEpoch;
            final to = healthInstantFromEpoch(b).millisecondsSinceEpoch;
            if (from < to) excluded.add((start: from, end: to));
          }
        }
      }
      for (final stage in night.stages) {
        if (stage.stage == HealthSleepStage.awake) continue;
        final a = stage.start.millisecondsSinceEpoch;
        final b = stage.end.millisecondsSinceEpoch;
        final from = ranges.isNotEmpty && ranges.last.end == a ? ranges.removeLast().start : a;
        ranges.add((start: from, end: b));
      }
    }
    if (ranges.isEmpty) return null;
    return LocalDb.withReadExecutor((db) async {
      final first = start ~/ 1000 ~/ _pageSec;
      final last = (end.toInt() - 1) ~/ 1000 ~/ _pageSec;
      final now = asOf.millisecondsSinceEpoch;
      final stop = (last + 1) * _pageSec;
      final limit = math.min(now ~/ 1000, stop + hrvPacketContextSec + _parentLookaheadSec);
      final from = first * _pageSec - hrvPacketContextSec;
      Future<({String stamp, List<List<int>> off, int through})?> snapshot() async {
        final edit = await LocalDb.getSleepOverride(day, executor: db);
        if (source == 'manual' || source == 'confirmed') {
          if (edit?['source'] != source || edit?['onset_ts'] != start ~/ 1000 ||
              edit?['offset_ts'] != end ~/ 1000) {
            return null;
          }
        } else if (edit != null) {
          return null;
        }
        final revisions = await db.rawQuery(
          'SELECT bucket, rev FROM input_rev WHERE bucket BETWEEN ? AND ? ORDER BY bucket',
          [first - 1, last + 1],
        );
        final edge = await db.rawQuery(
          'SELECT MAX(rec_ts) AS edge FROM decoded_onehz WHERE device_id = ? '
          "AND $kPrimaryBandSourceSql AND device_family IN ('gen4','gen5') "
          'AND rec_ts BETWEEN ? AND ? AND ts_ms = rec_ts * 1000',
          [LocalDb.kPrimaryDeviceId, from, now ~/ 1000],
        );
        final sec = edge.single['edge'];
        if (sec is! int) return null;
        final through = math.min(math.min(now, (sec + 1) * 1000), stop * 1000);
        final off = await _hrvWearExclusions(db, from, stop + _parentLookaheadSec);
        final stamp = jsonEncode([
          await LocalDb.storeIdentity(executor: db), LocalDb.healthSleepContents(bundle),
          edit, revisions, limit, through, off,
        ]);
        return (stamp: stamp, off: off, through: through);
      }

      final before = await snapshot();
      if (before == null) return null;
      final cached = _cache[day];
      if (cached != null && cached.stamp == before.stamp) return cached.mean;
      final through = before.through;
      var sum = 0.0, count = 0;
      for (var page = first; page <= last; page++) {
        final lo = page * _pageSec;
        final hi = math.min(lo + _pageSec, through ~/ _blockMs * (_blockMs ~/ 1000));
        if (hi <= lo) break;
        assert(() {
          pageReads++;
          return true;
        }());
        final inputs = await _primaryPageInputs(
          db, lo, hi, math.min(limit, hi + hrvPacketContextSec + _parentLookaheadSec),
        );
        if (inputs.intervals.isEmpty) continue;
        final measured = await compute(_measurePage, (
          frames: inputs.frames, intervals: inputs.intervals, off: before.off,
          pins: const <int, int>{},
          // Enumerate the closed blocks without importing any writer pins.
          reservations: <int, _Reservation>{
            for (var b = lo * 1000; b < hi * 1000; b += _blockMs)
              b: (minute: null, bins: const <HealthPermType, bool>{}),
          },
          day: null, sdnnFromMs: null, rmssdFromMs: 0, throughMs: through, page: page,
        ));
        for (final sample in measured.samples) {
          final ms = sample.rmssdMs;
          if (ms != null && ms.isFinite && ms >= 0 &&
              ranges.any((r) => sample.startMs >= r.start && sample.endMs <= r.end) &&
              !excluded.any((r) => sample.startMs < r.end && sample.endMs > r.start)) {
            sum += ms;
            count++;
          }
        }
      }
      if ((await snapshot())?.stamp != before.stamp) return null;
      final mean = count == 0 ? null : sum / count;
      if (_cache.length >= 31) _cache.remove(_cache.keys.first);
      _cache[day] = (stamp: before.stamp, mean: mean);
      return mean;
    });
  }
}

Future<void> _exportPeriodicHrv({
  required Set<String> grants,
  required HealthAuthReader auth,
  required Map<String, int> counts,
  required DateTime Function() clock,
  required MethodChannel channel,
  required Duration timeout,
  required bool checkLegacyWrites,
  required Set<String> writtenDays,
  Map<HealthPermType, int>? backfillBefore,
}) async {
  final choices = await _confirmedHrvChoices();
  if (choices == null || choices[kHealthSyncPref] != true) return;
  final starts = <HealthPermType, int>{};
  for (final e in appleHrvPrefs.entries) {
    final start = choices[e.value];
    if (grants.contains(e.key.key) && start is int && start > 0) {
      starts[e.key] = start;
    }
  }
  if (starts.isEmpty) return;
  final db = await LocalDb.instance;
  final store = await LocalDb.storeIdentity(executor: db);
  final nowMs = clock().millisecondsSinceEpoch;
  final first = math.max(
    starts.values.reduce(math.min) ~/ 1000,
    await LocalDb.getCursorInt(LocalDb.kDecodedPrunedBeforeCursor) ?? 0,
  );
  final edge = await db.rawQuery(_hrvEdgeSql, [
    LocalDb.kPrimaryDeviceId,
    first,
    nowMs ~/ 1000,
  ]);
  if (edge.isEmpty) {
    counts['noInput'] = 1;
    return;
  }
  final through = math.min(nowMs, ((edge.single['rec_ts'] as int) + 1) * 1000);
  final last = through ~/ _blockMs * (_blockMs ~/ 1000);
  if (through > last * 1000) counts['notClosed'] = 1;
  if (last - first < _blockMs ~/ 1000) {
    counts['notClosed'] = 1;
    return;
  }
  final off = await db.transaction(
    (txn) => _hrvWearExclusions(
      txn,
      first ~/ _pageSec * _pageSec - hrvPacketContextSec,
      last + _parentLookaheadSec,
    ),
  );
  // Include adjacent beat anchors as well as gravity history and late parents.
  final rows = await db.rawQuery(
    '''
    SELECT r.bucket, p.rev AS prev, r.rev, n.rev AS next,
           a.value AS rmssd, b.value AS hrv
    FROM input_rev r
    LEFT JOIN input_rev p ON p.bucket = r.bucket - 1
    LEFT JOIN input_rev n ON n.bucket = r.bucket + 1
    LEFT JOIN sync_cursor a ON a.name = 'health_apple_hrv_page:rmssd:' || r.bucket
    LEFT JOIN sync_cursor b ON b.name = 'health_apple_hrv_page:hrv:' || r.bucket
    WHERE r.bucket BETWEEN ? AND ? ORDER BY r.bucket DESC
  ''',
    [first ~/ _pageSec, (last - 1) ~/ _pageSec],
  );
  final held = <HealthPermType>{};
  final priorWrites = <HealthPermType, LegacyIntervals>{};
  String? cachedLabel;
  _HrvDay? cachedDay;
  for (final row in rows) {
    if (held.length == starts.length) break;
    final page = row['bucket'] as int;
    final lo = page * _pageSec;
    final contextLo = lo - hrvPacketContextSec;
    final hi = math.min(last, (page + 1) * _pageSec);
    final contextHi = hi + _parentLookaheadSec;
    final masks = [
      for (final span in off)
        if (span.first < contextHi && span.last > contextLo)
          [math.max(span.first, contextLo), math.min(span.last, contextHi)],
    ];
    final revisions = [row['prev'], row['rev'], row['next']];
    final parentLimit = math.min(
      nowMs ~/ 1000,
      hi + hrvPacketContextSec + _parentLookaheadSec,
    );
    final label = dayLabelOf(DateTime.fromMillisecondsSinceEpoch(lo * 1000));
    if (cachedLabel != label) {
      cachedLabel = label;
      priorWrites.clear();
      cachedDay = await db.transaction((txn) => _hrvDay(txn, label));
    }
    final day = cachedDay;
    String dayStamp(_HrvDay? d) => d == null
        ? 'raw'
        : sha256
              .convert(
                utf8.encode(
                  jsonEncode([
                    d.start,
                    d.end,
                    d.onset,
                    d.offset,
                    d.tonight,
                    if (d.pendingEdit) 'pendingEdit',
                    d.family,
                    // Revisit pages previously held for adjusted beat times.
                    if (d.points.isNotEmpty) 'stockAxis',
                    for (var b = lo * 1000; b < hi * 1000; b += _blockMs)
                      [d.points[b]?.n, d.points[b]?.value, d.points[b]?.proof],
                  ]),
                ),
              )
              .toString();
    String sdnnStamp(_HrvDay? d) => d == null
        ? 'raw'
        : sha256.convert(utf8.encode(
            jsonEncode(['timedGroups', d.hasDayResult, d.onset, d.offset, d.tonight, d.sleepMasks]),
          )).toString();
    final stockStamp = dayStamp(day);
    final sleepStamp = sdnnStamp(day);
    final stamp = jsonEncode(['adaptive9', revisions, hi, parentLimit, masks]);
    String pageStamp(HealthPermType type) => type == HealthPermType.rmssd
        ? '$stamp:$stockStamp:${starts[type]}'
        : 'sdnn6:$stamp:$sleepStamp:${starts[type]}';
    final due = {
      for (final e in starts.entries)
        if (!held.contains(e.key) &&
            (backfillBefore == null || lo * 1000 < backfillBefore[e.key]!) &&
            (page + 1) * _pageSec * 1000 > e.value &&
            row[e.key.key] != pageStamp(e.key))
          e.key,
    };
    if (due.isEmpty) {
      counts['skippedPages'] = (counts['skippedPages'] ?? 0) + 1;
      continue;
    }
    final pageData = await db.transaction((txn) async {
      final (:frames, :intervals) = await _primaryPageInputs(txn, lo, hi, parentLimit);
      final pins = <int, int>{};
      final reservations = <int, _Reservation>{};
      for (var block = lo * 1000; block < hi * 1000; block += _blockMs) {
        final reservation = await _reservation(txn, block);
        final pin = reservation.minute;
        if (pin != null) pins[block] = pin;
        reservations[block] = reservation;
      }
      return (
        frames: frames,
        intervals: intervals,
        off: masks,
        pins: pins,
        reservations: reservations,
        day: day,
        sdnnFromMs: due.contains(HealthPermType.hrv)
            ? starts[HealthPermType.hrv]
            : null,
        rmssdFromMs: due.contains(HealthPermType.rmssd)
            ? starts[HealthPermType.rmssd]
            : null,
        throughMs: through,
        page: page,
      );
    });
    final measured = await compute(_measurePage, pageData);
    final samples = measured.samples;
    final eligibleFrom = due.map((type) => starts[type]!).reduce(math.min);
    for (var block = lo * 1000; block < hi * 1000; block += _blockMs) {
      if (block < eligibleFrom) continue;
      final key = samples.any((s) => s.startMs ~/ _blockMs * _blockMs == block)
          ? 'qualified'
          : 'qualityHeld';
      counts[key] = (counts[key] ?? 0) + 1;
      if (key == 'qualityHeld') {
        final reason = measured.held[block] ?? 'noTimedBeats';
        counts[reason] = (counts[reason] ?? 0) + 1;
      }
    }
    // Wear events are not tracked by input_rev. Recheck them in the same
    // snapshot as the edge and revisions before reserving each write.
    Future<bool> current(DatabaseExecutor txn, HealthPermType type) async {
      final check = await txn.rawQuery(
        'SELECT bucket, rev FROM input_rev WHERE bucket BETWEEN ? AND ?',
        [page - 1, page + 1],
      );
      final rev = {for (final r in check) r['bucket']: r['rev']};
      if (!listEquals(revisions, [rev[page - 1], rev[page], rev[page + 1]])) {
        return false;
      }
      final witness = await txn.rawQuery(_hrvEdgeSql, [
        LocalDb.kPrimaryDeviceId,
        hi - 1,
        nowMs ~/ 1000,
      ]);
      final latest = await _hrvDay(txn, label);
      return witness.isNotEmpty &&
          (type == HealthPermType.hrv
              ? sdnnStamp(latest) == sleepStamp
              : dayStamp(latest) == stockStamp) &&
          jsonEncode(await _hrvWearExclusions(txn, contextLo, contextHi)) ==
              jsonEncode(masks);
    }

    for (final type in due) {
      final consent = starts[type]!;
      final bins = type == HealthPermType.hrv ? measured.sdnnSupport : measured.support;
      var complete = !pageData.pins.containsValue(-1);
      for (final sample in samples) {
        final block = sample.startMs ~/ _blockMs * _blockMs;
        final value = type == HealthPermType.hrv
            ? sample.sdnnMs
            : sample.rmssdMs;
        final support = sample.endMs - sample.startMs == _blockMs ? bins[block] : null;
        if (backfillBefore != null && (block >= backfillBefore[type]! || support == null)) {
          continue;
        }
        if (block < consent ||
            value == null ||
            !value.isFinite ||
            value < 0 ||
            (value == 0 && support == null)) {
          continue;
        }
        if (checkLegacyWrites) {
          // A failed check holds only this type, without marking its page done.
          final prior = priorWrites[type] ?? await LegacyIntervals.forMeasurement(
            channel, type.key,
            DateTime.fromMillisecondsSinceEpoch(localDayStartSec(label)! * 1000),
            DateTime.fromMillisecondsSinceEpoch(localDayEndSec(label)! * 1000),
            timeout,
          );
          if (prior == null) {
            counts['legacyUnavailable'] = (counts['legacyUnavailable'] ?? 0) + 1;
            held.add(type);
            complete = false;
            break;
          }
          priorWrites[type] = prior;
          if (prior.overlaps(type.key, DateTime.fromMillisecondsSinceEpoch(sample.startMs),
              DateTime.fromMillisecondsSinceEpoch(sample.endMs))) {
            counts['legacyOverlap'] = (counts['legacyOverlap'] ?? 0) + 1;
            continue;
          }
        }
        final latest = await auth.read([type.key]);
        if (latest[type.key] != HealthWriteAuth.authorized) {
          counts['grantLost'] = (counts['grantLost'] ?? 0) + 1;
          held.add(type);
          complete = false;
          break;
        }
        final pref = appleHrvPrefs[type]!;
        final stored = await Prefs.readStored([kHealthSyncPref, pref]);
        if (stored[kHealthSyncPref] != true || stored[pref] != consent) {
          counts['consentChanged'] = (counts['consentChanged'] ?? 0) + 1;
          held.add(type);
          complete = false;
          break;
        }
        final result = await _saveHrvWindow(
          db,
          channel,
          timeout,
          type,
          block,
          sample,
          support,
          consent,
          value,
          nowMs,
          store,
          clock,
          (txn) => current(txn, type),
          counts,
          preserveSaved: backfillBefore != null,
        );
        if (result == _MeasurementWrite.unavailable) {
          complete = false;
          continue;
        }
        if (result == _MeasurementWrite.pending) {
          complete = false;
          held.add(type);
          break;
        }
        if (result == _MeasurementWrite.written) {
          writtenDays.add(
            dayLabelOf(DateTime.fromMillisecondsSinceEpoch(sample.startMs)),
          );
        }
      }
      // A scoped pass deliberately skips newer windows and corrections;
      // it must not mark those pages complete for the normal exporter.
      if (complete && backfillBefore == null) {
        await db.transaction((txn) async {
          if (!await current(txn, type)) return;
          await LocalDb.setCursor(
            'health_apple_hrv_page:${type.key}:$page',
            pageStamp(type),
            txn: txn,
          );
        });
      }
    }
  }
}

Future<_MeasurementWrite> _saveHrvWindow(
  Database db,
  MethodChannel channel,
  Duration timeout,
  HealthPermType type,
  int block,
  PeriodicHrvSample sample,
  _Support? support,
  int consent,
  double value,
  int nowMs,
  String store,
  DateTime Function() clock,
  Future<bool> Function(DatabaseExecutor) current,
  Map<String, int> counts, {
  required bool preserveSaved,
}) async {
  final key = _windowKey(type, block);
  void count(String outcome) {
    final metric = type == HealthPermType.hrv ? 'Sdnn' : 'Rmssd';
    final perType = '$outcome$metric';
    counts[outcome] = (counts[outcome] ?? 0) + 1;
    counts[perType] = (counts[perType] ?? 0) + 1;
  }

  final payload = <String, Object>{
    'type': type.key,
    'startTime': sample.startMs,
    'endTime': sample.endMs,
    'value': value,
    if (support != null) ...{
      if (type == HealthPermType.hrv) 'nnCount': support.count
      else 'pairCount': support.count,
      'firstIntervalStart': support.first,
      'lastBeatEnd': support.last,
    },
  };
  final window = support == null ? '${sample.startMs}' : '$block:$_blockMs';
  final digest = sha256.convert(utf8.encode(jsonEncode(payload))).toString();
  // Reserve before dispatch. A lost callback retries the same HealthKit
  // version; a correction or undo gets a strictly newer one even after travel.
  final version = await db.transaction<int?>((txn) async {
    if (!await current(txn)) return 0;
    final pin = await _reservation(txn, block);
    if (pin.minute == -1 ||
        (pin.bins.containsKey(type) && pin.bins[type] != (support != null)) ||
        (support == null &&
            pin.minute != null &&
            pin.minute != sample.startMs)) {
      return 0;
    }
    final previous = await LocalDb.getCursor(key, txn: txn);
    if (preserveSaved && previous?.startsWith('saved:') == true) return null;
    final parts = previous?.split(':');
    if (parts != null && parts[2] == digest) {
      if (parts.first == 'saved') return null;
      if (parts.length == 3) {
        await LocalDb.setCursor(key, '$previous:${sample.startMs}', txn: txn);
      }
      return int.parse(parts[1]);
    }
    final recovering = await AppleSyncHistory.recoveringScopes(txn);
    if (recovering.contains('${type.key}:$block')) return 0;
    final next = parts == null
        ? nowMs
        : math.max(nowMs, int.parse(parts[1]) + 1);
    await LocalDb.setCursor(key, 'pending:$next:$digest:$window', txn: txn);
    return next;
  });
  if (version == null) {
    count('unchanged');
    return _MeasurementWrite.unchanged;
  }
  if (version == 0) {
    count('stale');
    return _MeasurementWrite.unavailable;
  }
  final attempt = await _AppleAttempt.quantity(
    store,
    dayLabelOf(DateTime.fromMillisecondsSinceEpoch(sample.startMs)),
    '${type.key}:$block',
    payload,
  );
  if (attempt == null) {
    count('pending');
    return _MeasurementWrite.pending;
  }
  try {
    count('attempted');
    final reply = await channel
        .invokeMethod<String>('saveHrvWindow', {
          ...payload,
          'version': version,
          if (support != null) 'consentFrom': consent,
        })
        .timeout(timeout);
    final at = clock();
    if (reply == 'written') {
      count('nativeWritten');
      final receipt = '$version:$digest:$window';
      final acknowledged = await attempt.confirm(at, (txn) async {
        final changed = await txn.rawUpdate(
          'UPDATE sync_cursor SET value = ? WHERE name = ? AND value = ?',
          ['saved:$receipt', key, 'pending:$receipt'],
        );
        return changed == 1;
      });
      if (!acknowledged) {
        count('pending');
        return _MeasurementWrite.pending;
      }
      count('acknowledged');
      return _MeasurementWrite.written;
    }
    final outcome = switch (reply) {
      'denied' || 'unsupported' || 'notDetermined' || 'disabled' => 'grantLost',
      'failed' || 'invalid' => 'refused',
      'durationRestricted' => 'durationRestricted',
      _ => 'pending',
    };
    count(outcome);
    await attempt.finish(
      reply == 'durationRestricted'
          ? AppleSyncStatus.failed
          : _AppleAttempt.unconfirmed(reply),
      at,
    );
    if (reply == 'failed' || reply == 'durationRestricted') {
      return _MeasurementWrite.unavailable;
    }
  } on DatabaseException {
    count('pending');
    rethrow;
  } on TimeoutException {
    count('timeout');
  } on PlatformException {
    count('platformError');
  } on MissingPluginException {
    count('unavailable');
  }
  return _MeasurementWrite.pending;
}
