part of 'experimental_oxygen.dart';

/// Use the served Edge night, its exact staged seconds and current input
/// proof. In particular, neither a CSV nor the live strap state selects sleep.
Future<OxygenNight> _readNight(
  DatabaseExecutor db,
  String date,
  DatabaseExecutor archive,
) async {
  const stale = OxygenNight();
  const waiting = OxygenNight(pending: true);
  final row = await LocalDb.dayResult(date, executor: db);
  if (row == null) return waiting;
  if (row['algo_version'] != kAlgoVersion ||
      row['partial'] != 0 ||
      row['skipped'] != 0 ||
      row['payload_json'] is! String) {
    return stale;
  }
  final bundle = jsonDecode(row['payload_json'] as String);
  if (bundle is! Map<String, dynamic> ||
      bundle['date'] != date ||
      bundle['device_family'] != 'gen5' ||
      bundle['device_night'] == true ||
      bundle['imported'] == true ||
      bundle['import_snapshot'] == true ||
      bundle['health_sleep_disputed'] == true ||
      bundle['synthetic'] == true ||
      bundle['partial'] == true ||
      bundle['skipped'] == true ||
      (bundle['source'] != null && bundle['source'] != 'band') ||
      (bundle['device_id'] != null &&
          bundle['device_id'] != LocalDb.kPrimaryDeviceId)) {
    return stale;
  }
  final flags = bundle['flags'];
  if (flags is List &&
      (flags.contains('SLEEP_REJECTED') ||
          flags.contains('NO_SLEEP_DETECTED'))) {
    return stale;
  }
  final edit = await LocalDb.getSleepOverride(date, executor: db);
  if (edit?['source'] == 'rejected') return stale;
  final sleep = bundle['sleep'];
  final window = sleep is Map ? sleep['window'] : null;
  final bounds = window is Map ? window['value'] : null;
  if (bounds is! Map || bundle['has_sleep'] == false) return waiting;
  final start = bounds['onset_ms'];
  final end = bounds['offset_ms'];
  if (start is! num || end is! num || !start.isFinite || !end.isFinite) {
    return stale;
  }
  final onset = (start / 1000).round();
  final wake = (end / 1000).round();
  if (onset < localDayStartSec(date)! - kNocturnalSearchLookbackSec ||
      wake < localDayStartSec(date)! ||
      wake >= localDayEndSec(date)! ||
      onset >= wake ||
      wake - onset > 86400) {
    return stale;
  }
  final source = bundle['sleep_source'];
  String? candidate;
  if (source == 'manual' || source == 'confirmed') {
    if (edit?['source'] != source ||
        edit?['onset_ts'] != onset ||
        edit?['offset_ts'] != wake) {
      return stale;
    }
  } else {
    if (edit != null || (source != 'auto' && source != 'auto_fallback')) {
      return stale;
    }
    final selected = await LocalDb.sleepSessionCandidate(
      date,
      kAlgoVersion,
      executor: db,
    );
    final text = selected?['payload_json'];
    if (text is! String) return stale;
    candidate = text;
    final selectedSleep = jsonDecode(text);
    if (selectedSleep is! Map ||
        selectedSleep['day_id'] != date ||
        selectedSleep['device_night'] == true ||
        (selectedSleep['device_id'] != null &&
            selectedSleep['device_id'] != LocalDb.kPrimaryDeviceId) ||
        selectedSleep['sleep_source'] != source ||
        selectedSleep['sleep_onset_sec'] != onset ||
        selectedSleep['sleep_offset_sec'] != wake + 1) {
      return stale;
    }
  }
  final series = bundle['series'];
  final stages = series is Map ? series['hypnogram'] : null;
  if (stages is! List || stages.isEmpty) return waiting;
  final stamp = (await db.query(
    'metric_series_version',
    where: 'date = ? AND algo_version = ?',
    whereArgs: [date, kAlgoVersion],
  )).singleOrNull;
  final coverage = series['coverage'];
  if (stamp?['source'] != 'band' ||
      stamp?['device_family'] != 'gen5' ||
      (coverage == null &&
          (stamp?['coverage_devices'] != LocalDb.kPrimaryDeviceId ||
              !await LocalDb.primaryNightOwner(
                db,
                null,
                InputSignal.hr1Hz,
                onset,
                wake,
              )))) {
    return stale;
  }
  final rawOwners = coverage is Map ? coverage[InputSignal.hr1Hz.name] : null;
  final owners = coverageFromJson(rawOwners);
  if (coverage != null) {
    if (rawOwners is! List || rawOwners.length != owners.length) return stale;
    for (final (i, span) in owners.indexed) {
      if (i > 0 && span.start < owners[i - 1].end) return stale;
    }
  }

  final now = clock.now().millisecondsSinceEpoch ~/ 1000;
  if (wake > now) return waiting;
  Future<bool> primaryReached(int second) async {
    final rows = await db.rawQuery(
      '''SELECT 1 FROM decoded_onehz WHERE device_id = ? AND source IS NULL
         AND device_family = 'gen5' AND ts_ms BETWEEN ? AND ?
         AND ts_ms = rec_ts * 1000 LIMIT 1''',
      [LocalDb.kPrimaryDeviceId, second * 1000, now * 1000],
    );
    return rows.isNotEmpty;
  }

  Future<bool> complete() async {
    final capture = await LocalDb.syncLedgerEntry('capture', db);
    final edge = bundle['data_edge_sec'];
    if (capture?['status'] != 'complete' ||
        edge is! int ||
        edge > now ||
        await LocalDb.lastHistoryBatchFailed(executor: db)) {
      return false;
    }
    final raw = capture?['meta_json'];
    if (raw == null || raw == '') return true;
    if (raw is! String) return false;
    final Object? meta;
    try {
      meta = jsonDecode(raw);
    } on FormatException {
      return false;
    }
    if (meta is! Map) return false;
    final newest = meta['strap_history_newest_ts'];
    if (newest == null) return true;
    if (newest is! int || !await primaryReached(newest)) {
      return false;
    }
    // Match overnightSettled's data-edge margin, not its wall-clock timeout.
    final settled =
        row['finalized'] == 1 ||
        source == 'confirmed' ||
        edge >= wake + const Duration(hours: 1).inSeconds;
    return settled || newest <= edge;
  }

  if (!await complete()) return waiting;
  final elapsedWake = wake + const Duration(hours: 2).inSeconds;
  if (now < elapsedWake && !await primaryReached(wake + 1)) {
    // End Sleep can confirm the last recorded second, but a manual edit or
    // a stale confirmation cannot stand in for a completed primary transfer.
    if (source != 'confirmed' ||
        bundle['data_edge_sec'] != wake ||
        !await LocalDb.matchesConfirmedMorning(db, date, bundle, wake) ||
        !await LocalDb.sleepCaptureComplete(db, date, wake)) {
      return OxygenNight(pending: true, retryUnix: elapsedWake);
    }
  }
  final seconds = <int>{};
  var cursor = onset;
  for (final span in stages) {
    if (span is! Map) return stale;
    final a = span['start'];
    final b = span['end'];
    final label = span['stage'];
    if (a is! int ||
        b is! int ||
        label is! String ||
        a < cursor ||
        b <= a ||
        b > wake + 1) {
      return stale;
    }
    cursor = b;
    if (label == 'unobserved') continue;
    final stage = healthSleepStageOf(label);
    if (stage == null) return stale;
    if (stage == HealthSleepStage.awake) continue;
    for (var t = a; t < b; t++) {
      if (coverage == null ||
          spanAt(owners, t)?.deviceId == LocalDb.kPrimaryDeviceId) {
        seconds.add(t);
      }
    }
  }
  if (seconds.isEmpty) return waiting;
  final proof = LocalDb.healthSleepProof(
    await LocalDb.healthSleepInputs(db, date),
    bundle,
    candidate: candidate,
  );
  // A same-day burst changes the full-day proof before the next derive.
  // Only an already verified lock can instead prove the inputs through wake.
  if (bundle['health_sleep_proof'] != proof &&
      (source != 'confirmed' ||
          !await LocalDb.matchesConfirmedMorning(db, date, bundle, wake))) {
    return stale;
  }
  const id = LocalDb.kPrimaryDeviceId;
  for (final range in [
    ...await LocalDb.wristOffSpans(onset, wake + 1, deviceId: id, txn: db),
    ...await LocalDb.chargingSpans(onset, wake + 1, deviceId: id, txn: db),
  ]) {
    for (var t = range.first; t < range.last; t++) {
      seconds.remove(t);
    }
  }
  final spans = await archive.query(
    'receipt',
    where: 'start <= ? AND end >= ?',
    whereArgs: [wake, onset],
    orderBy: 'start',
  );
  final points = <int, int>{};
  final legacy = <List<dynamic>>[];
  final legacyDigestGrants = <int>{};
  var shareable = true;
  for (final span in spans) {
    final a = (span['start'] as int).clamp(onset, wake);
    final b = (span['end'] as int).clamp(onset, wake);
    // Check each original row, not just the high water mark. Replacement
    // or compaction must not silently lend a different row its evidence.
    final runs = [
      [span['start'] as int, span['first_row'] as int],
      for (final run in jsonDecode(span['row_breaks'] as String) as List)
        [run[0] as int, run[1] as int],
    ];
    for (final (i, run) in runs.indexed) {
      final lo = run.first < a ? a : run.first;
      final hi = i + 1 < runs.length && runs[i + 1].first <= b
          ? runs[i + 1].first - 1
          : b;
      if (lo > hi) continue;
      final counts = (await db.rawQuery(
        '''
        SELECT COUNT(*) AS n FROM decoded_onehz
        WHERE device_id = ? AND source IS NULL AND device_family = 'gen5'
          AND ts_ms BETWEEN ? AND ? AND ts_ms = rec_ts * 1000
          AND rowid = ? + (rec_ts - ?)
      ''',
        [LocalDb.kPrimaryDeviceId, lo * 1000, hi * 1000, run.last, run.first],
      )).single;
      if (counts['n'] != hi - lo + 1) return stale;
    }
    final data = jsonDecode(span['bursts'] as String);
    if (data is List) {
      legacy.addAll(data.cast<List>());
      continue;
    }
    if (data is! Map || data['points'] is! List) return stale;
    final oldGrant = data['from'];
    final grantEnd = data['fromThrough'] ?? b;
    if (grantEnd is! int) return stale;
    for (final point in data['points'] as List) {
      if (point is! List ||
          point.length != 2 ||
          point.first is! int ||
          point.last is! int) {
        return stale;
      }
      final t = point.first as int;
      if (t < a || t > b || !seconds.contains(t)) continue;
      if (points.containsKey(t)) return stale;
      points[t] = point.last as int;
      if (oldGrant is int && oldGrant > 0 && t <= grantEnd) {
        legacyDigestGrants.add(oldGrant);
      }
    }
  }
  // Filter before grouping so a stage edit can split a burst and two
  // acknowledged transfers can contribute to the very same median.
  final groups = <OxygenBurst>[];
  final fragments = <int, OxygenFragment>{};
  for (final item in legacy) {
    final first = item[0] as int, last = item[1] as int;
    if (last < onset || first > wake) continue;
    var asleep = 0;
    for (var t = first; t <= last; t++) {
      if (seconds.contains(t)) asleep++;
    }
    if (asleep == 0) continue;
    // Old aggregate-only records cannot be sliced or promoted from local use.
    if (asleep != last - first + 1) return stale;
    shareable &= item.length == 5 && item[4] is List;
    if (item.length == 5 && item[4] is List) {
      final bins = item[4] as List;
      if (bins.length != 31 || fragments.containsKey(first)) return stale;
      final values = <double>[];
      for (final (i, count) in bins.indexed) {
        if (count is! int || count < 0 || count > asleep - values.length) {
          return stale;
        }
        values.addAll(List.filled(count, 70.0 + i));
      }
      if (values.length != item[2]) return stale;
      fragments[first] = (lastUnix: last, values: values);
    } else if (item[3] != null) {
      groups.add((
        firstUnix: first,
        lastUnix: last,
        inRangeSeconds: item[2] as int,
        medianRaw: (item[3] as num).toDouble(),
      ));
    }
  }
  groups.addAll(
    summarizeBursts(points, missing: 0, fragments: fragments).bursts,
  );
  final score = oxygenEstimate(groups);
  if (score == null || !score.isFinite || score < 70 || score > 100) {
    return stale;
  }
  if (candidate != null &&
      (await LocalDb.sleepSessionCandidate(
            date,
            kAlgoVersion,
            executor: db,
          ))?['payload_json'] !=
          candidate) {
    return stale;
  }
  if (proof !=
          LocalDb.healthSleepProof(
            await LocalDb.healthSleepInputs(db, date),
            bundle,
            candidate: candidate,
          ) ||
      (await LocalDb.dayResult(date, executor: db))?['payload_json'] !=
          row['payload_json']) {
    return stale;
  }
  // The read spans two stores; a new drain may have begun meanwhile.
  if (!await complete()) return waiting;
  return OxygenNight(
    value: score,
    onset: onset,
    wake: wake,
    shareable: shareable,
    legacyDigestGrants: Set.unmodifiable(legacyDigestGrants),
  );
}

Future<List<Map<String, Object?>>> _committedRows(
  PrimaryHistoryProof proof,
  List<OxygenSecond> rows,
) async {
  try {
    final db = await LocalDb.instance;
    rows.sort((a, b) => a.unix.compareTo(b.unix));
    final lo = rows.first.unix, hi = rows.last.unix;
    if (!proof.current || hi > DateTime.now().millisecondsSinceEpoch ~/ 1000) {
      return [];
    }
    final stored = await db.rawQuery(
      '''SELECT rowid, rec_ts, counter, ts_subsec, on_wrist FROM decoded_onehz
           WHERE device_id = ? AND source IS NULL AND device_family = 'gen5'
           AND ts_ms BETWEEN ? AND ? AND ts_ms = rec_ts * 1000''',
      [LocalDb.kPrimaryDeviceId, lo * 1000, hi * 1000],
    );
    return proof.current ? stored : [];
  } on DatabaseException {
    return [];
  } finally {
    proof.close();
  }
}

typedef _Receipt = Map<String, Object>;

List<_Receipt> _reduce(
  List<OxygenSecond> rows,
  List<Map<String, Object?>> stored,
) {
  final verified = {for (final row in stored) row['rec_ts']: row};
  final receipts = <_Receipt>[];
  for (var i = 0; i < rows.length;) {
    final first = rows[i].unix;
    final points = <List<int>>[];
    final firstRow = verified[first]?['rowid'];
    if (firstRow is! int) return [];
    final breaks = <List<int>>[];
    var nextRow = firstRow;
    final startIndex = i;
    do {
      final point = rows[i++];
      final row = verified[point.unix];
      if (row == null ||
          row['counter'] != point.index ||
          row['ts_subsec'] != point.ticks) {
        return [];
      }
      // Replacing a repeated page boundary can skip a SQLite row ID.
      // Preserve the exact row proof without splitting a continuous burst.
      final id = row['rowid'] as int;
      if (id != nextRow) breaks.add([point.unix, id]);
      nextRow = id + 1;
      final raw = point.candidate;
      if (raw != 0 && row['on_wrist'] != 0) {
        points.add([point.unix, raw >= 70 && raw <= 100 ? raw : 1]);
      }
    } while (i < rows.length && rows[i].unix == rows[i - 1].unix + 1);

    receipts.add({
      'start': first,
      'end': rows[i - 1].unix,
      'first_row': firstRow,
      'row_breaks': jsonEncode(breaks),
      'signature': OxygenSecond.fingerprint(rows.getRange(startIndex, i)),
      'bursts': jsonEncode({'points': points}),
    });
  }
  return receipts;
}

// Keep the transaction's live pairing check and its app state out of the
// worker closure. Only transfer data can cross the isolate boundary.
Future<List<_Receipt>> _reduceOffThread(
  List<OxygenSecond> rows,
  List<Map<String, Object?>> stored,
) => Isolate.run(() => _reduce(rows, stored));

// An acknowledged drain can replace the previous drain's final second.
// Keep its first percentage, but use the new drain's row proof and signature.
bool _supersedeBoundary(
  Map<String, Object?> old,
  _Receipt receipt,
  List<_Receipt> prefixes,
) {
  final t = receipt['start'] as int;
  final start = old['start'] as int;
  if (old['end'] != t || start > t || (receipt['end'] as int) <= t) {
    return false;
  }
  final data = jsonDecode(old['bursts'] as String);
  if (data is! Map || data['points'] is! List) return false;
  final points = data['points'] as List;
  var previous = start - 1;
  for (final point in points) {
    if (point case [int second, int raw]) {
      if (second <= previous || second > t) return false;
      if (raw != 1 && (raw < 70 || raw > 100)) return false;
      previous = second;
    } else {
      return false;
    }
  }
  if (previous == t) {
    final boundary = points.removeLast() as List;
    final fresh = jsonDecode(receipt['bursts'] as String) as Map;
    final tail = fresh['points'] as List;
    if (tail.isEmpty || tail.first[0] != t) {
      tail.insert(0, boundary);
    } else if (boundary.last != 1) {
      tail.first = boundary;
    }
    // A Build 37 digest grant belongs to this second, not the new tail.
    final grantEnd = data['fromThrough'] ?? t;
    if (grantEnd is! int) return false;
    if (data['from'] != null && t <= grantEnd) {
      fresh['from'] = data['from'];
      fresh['fromThrough'] = t;
    }
    receipt['bursts'] = jsonEncode(fresh);
  }
  if (start < t) {
    final breaks = jsonDecode(old['row_breaks'] as String);
    if (breaks is! List) return false;
    var lastBreak = start;
    for (final run in breaks) {
      if (run case [int second, int _]) {
        if (second <= lastBreak || second > t) return false;
        lastBreak = second;
      } else {
        return false;
      }
    }
    if (lastBreak == t) breaks.removeLast();
    prefixes.add({
      ...old.cast<String, Object>(),
      'end': t - 1,
      'row_breaks': jsonEncode(breaks),
      'bursts': jsonEncode(data),
    });
  }
  return true;
}

Future<bool> _bankReceipts(
  Database archive,
  List<OxygenSecond> rows,
  List<Map<String, Object?>> stored,
  bool Function() live,
  String scope,
) async {
  final receipts = await _reduceOffThread(rows, stored);
  if (receipts.isEmpty || !live()) return false;
  return archive.transaction((tx) async {
    final owner = (await tx.query('permission')).singleOrNull;
    if (owner?['scope'] != scope) return false;
    final prefixes = <_Receipt>[];
    for (final receipt in receipts) {
      final overlap = await tx.query(
        'receipt',
        where: 'start <= ? AND end >= ?',
        whereArgs: [receipt['end'], receipt['start']],
      );
      if (overlap.isNotEmpty) {
        final old = overlap.singleOrNull;
        if (old == null) return false;
        if (old['start'] == receipt['start'] &&
            old['end'] == receipt['end'] &&
            old['signature'] == receipt['signature']) {
          // Replay may refresh row IDs, never the original evidence.
          receipt['bursts'] = old['bursts'] as String;
        } else if (!_supersedeBoundary(old, receipt, prefixes)) {
          return false;
        }
      }
    }
    if (!live()) return false;
    for (final receipt in [...prefixes, ...receipts]) {
      await tx.insert(
        'receipt',
        receipt,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
    return true;
  });
}
