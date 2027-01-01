part of 'health_export.dart';

typedef _HistoryRow = ({String metric, String scope, int? start, int? end, num? value});

// A batch can update only some minutes, but replaces the entire set of
// numbered steps/energy slots for a day. Keep the last acknowledged set until
// its replacement (including any tail retirement) is confirmed.
class _AppleAttempt {
  const _AppleAttempt(this.db, this.store, this.token, this._quantity, this._priorSlot);
  final Database db;
  final String store;
  final String? token;
  final _HistoryRow? _quantity;
  final Map<String, Object?>? _priorSlot;
  static const _table = 'apple_sync_history';

  static AppleSyncStatus unconfirmed(String? reply) => switch (reply) {
    'denied' || 'sharingDenied' => AppleSyncStatus.denied,
    'failed' || 'invalid' || 'unsupported' || 'disabled' => AppleSyncStatus.failed,
    _ => AppleSyncStatus.pending,
  };

  static Future<_AppleAttempt?> quantity(
    String store,
    String day,
    String scope,
    Map<String, Object> sample,
  ) {
    final _HistoryRow row = (
      metric: sample['type'] as String,
      scope: scope,
      start: sample['startTime'] as int,
      end: sample['endTime'] as int,
      value: sample['value'] as num,
    );
    // The quantity channel can still deny a previously granted type. Keep
    // its details in memory until the reply, even if cleanup cannot run.
    return _begin(store, day, [
      (metric: row.metric, scope: scope, start: null, end: null, value: null),
    ], quantity: row);
  }

  static Future<_AppleAttempt?> vitals(
    String store,
    String day,
    List<Map<String, Object>> samples,
    HealthSleepSession? night,
    Map<String, Map<String, int>> retire,
  ) {
    final rows = <_HistoryRow>[];
    for (final sample in samples) {
      final metric = sample['type'] as String;
      final start = sample['time'] as int;
      final minute = metric == 'heart_rate';
      rows.add((
        metric: metric,
        scope: '$metric:${minute ? start : day}',
        start: start,
        end: sample['end'] as int? ?? (minute ? start + 60000 : start),
        value: sample['value'] as num,
      ));
    }
    if (night != null) {
      final asleep = night.stages.where((s) => s.stage != HealthSleepStage.awake)
          .fold<int>(0, (total, s) => total + s.duration.inMilliseconds);
      rows.add((
        metric: 'sleep', scope: 'sleep:$day',
        start: night.start.millisecondsSinceEpoch, end: night.end.millisecondsSinceEpoch,
        value: asleep / 60000,
      ));
    }
    for (final e in retire.entries) {
      if (e.value['from'] == 0) {
        rows.add((metric: e.key, scope: '${e.key}:$day', start: null, end: null, value: null));
      }
    }
    return _begin(store, day, rows);
  }

  static Future<void> denials(String store, Map<String, HealthWriteAuth> statuses, DateTime now) async {
    final denied = statuses.entries.where((e) => e.value == HealthWriteAuth.denied);
    if (denied.isEmpty) return;
    final day = dayLabelOf(now);
    await _record(() async {
      await (await LocalDb.instance).transaction((txn) async {
        if (await LocalDb.storeIdentity(executor: txn) != store) return;
        final batch = txn.batch();
        for (final e in denied) {
          batch.rawInsert('INSERT OR REPLACE INTO $_table '
              '(scope,slot,confirmed,metric,day_id,updated_ms,status) VALUES (?,0,0,?,?,?,?)',
              ['denied:${e.key}:$day', e.key, day, now.millisecondsSinceEpoch, AppleSyncStatus.denied.name]);
        }
        await batch.commit(noResult: true);
      });
    });
  }

  static Future<_AppleAttempt?> _begin(String store, String day, List<_HistoryRow> rows,
      {_HistoryRow? quantity}) async {
    final db = await LocalDb.instance;
    String? active;
    Map<String, Object?>? priorSlot;
    var checked = false;
    await _record(() async {
      active = await db.transaction<String?>((txn) async {
        if (await LocalDb.storeIdentity(executor: txn) != store) return null;
        final protected = await AppleSyncHistory.recoveringScopes(txn);
        if (rows.any((row) => protected.contains(row.scope))) return null;
        if (quantity != null && quantity.metric == HealthPermType.oxygenSaturation.key) {
          priorSlot = (await txn.query(_table,
              where: 'scope = ? AND day_id = ? AND metric = ? AND slot = 0 AND confirmed = 0',
              whereArgs: [quantity.scope, day, quantity.metric])).singleOrNull;
        }
        checked = true;
        final token = (await txn.rawQuery('SELECT hex(randomblob(16)) AS id')).single['id'] as String;
        final now = DateTime.now().millisecondsSinceEpoch;
        final slots = <String, int>{};
        final batch = txn.batch();
        for (final row in rows) {
          final slot = slots[row.scope] ?? 0;
          if (slot == 0 && row.metric != 'heart_rate') {
            batch.delete(_table, where: 'scope = ? AND confirmed = 0', whereArgs: [row.scope]);
          }
          slots[row.scope] = slot + 1;
          batch.rawInsert('INSERT OR REPLACE INTO $_table '
              '(scope,slot,confirmed,metric,day_id,start_ms,end_ms,value,updated_ms,status,attempt) '
              'VALUES (?,?,0,?,?,?,?,?,?,?,?)', [
            row.scope, slot, row.metric, day, row.start, row.end, row.value, now,
            AppleSyncStatus.pending.name, token,
          ]);
        }
        await batch.commit(noResult: true);
        return token;
      });
    });
    if (!checked || !db.isOpen) return null;
    final attempt = _AppleAttempt(db, store, active, quantity, priorSlot);
    if (await LocalDb.storeIdentity(executor: db) != store) {
      if (quantity?.metric == HealthPermType.oxygenSaturation.key) {
        await attempt.cancelUnsentQuantity(null, reserved: null);
      }
      return null;
    }
    if (active == null && (await db.query('apple_sync_history', limit: 1)).isNotEmpty) {
      return null;
    }
    return attempt;
  }

  Map<String, Object?> get _details => {
    if (_quantity case final row?) ...{
      'start_ms': row.start, 'end_ms': row.end, 'value': row.value,
    },
  };

  Future<bool> _current(DatabaseExecutor txn) async {
    // Day deletion removes its own reservations, but rotates the global
    // identity even when the in-flight write belongs to an unrelated day.
    if (token == null) return await LocalDb.storeIdentity(executor: txn) == store;
    return (await txn.query(_table, columns: ['slot'], where: 'attempt = ?',
        whereArgs: [token], limit: 1)).isNotEmpty;
  }

  Future<bool> dispatch(Map<String, String?> reservations) async {
    if (!db.isOpen) return false;
    return db.transaction((txn) async {
      if (!await _current(txn)) return false;
      for (final e in reservations.entries) {
        final value = e.value;
        if (value == null) {
          await txn.delete('sync_cursor', where: 'name = ?', whereArgs: [e.key]);
        } else {
          await LocalDb.setCursor(e.key, value, txn: txn);
        }
      }
      return true;
    });
  }

  // Roll back only our own undispatched slot. Never touch a newer correction,
  // a confirmed sample or a genuinely uncertain write.
  Future<void> cancelUnsentQuantity(String? previous, {required String? reserved}) async {
    if (token == null || _quantity == null || !db.isOpen) return;
    await db.transaction((txn) async {
      final removed = await txn.delete(_table,
          where: 'attempt = ? AND scope = ? AND slot = 0 AND confirmed = 0 AND status = ?',
          whereArgs: [token, _quantity.scope, AppleSyncStatus.pending.name]);
      // Like _current, use the exact surviving reservation. Deleting another
      // day rotates store identity; deleting this day or resetting removes it.
      if (removed != 1) return;
      // A cancelled retry must leave the earlier outcome visible, but no
      // callback from either obsolete attempt may own the restored slot.
      if (_priorSlot != null) {
        await txn.insert(_table, {..._priorSlot, 'attempt': null});
      }
      if (reserved == null) return;
      final key = 'health_apple_digest:${_quantity.scope}';
      if (previous == null) {
        await txn.delete('sync_cursor', where: 'name = ? AND value = ?', whereArgs: [key, reserved]);
      } else {
        await txn.rawUpdate('UPDATE sync_cursor SET value = ? WHERE name = ? AND value = ?',
            [previous, key, reserved]);
      }
    });
    LocalDb.appleSyncRevision.value++;
  }

  Future<bool> confirm(DateTime reply, Future<bool> Function(DatabaseExecutor) persist) async {
    if (!db.isOpen) return false;
    final id = token;
    final at = reply.millisecondsSinceEpoch;
    final accepted = await db.transaction((txn) async {
      if (!await _current(txn) || !await persist(txn)) return false;
      if (id == null) return true;
      // Capture quantity details only after acceptance. A failed history
      // update can then retry from this journal without another native call.
      try {
        await txn.insert('apple_sync_ack', {'attempt': id, 'updated_ms': at, ..._details});
      } on DatabaseException {
        debugPrint('[health] confirmation journal unavailable; using reserved row');
        final marker = {'status': 'acknowledged', 'updated_ms': at};
        try {
          await txn.update(_table, {...marker, ..._details}, where: 'attempt = ?', whereArgs: [id]);
        } on DatabaseException {
          debugPrint('[health] detail unavailable; keeping confirmation only');
          await txn.update(_table, marker, where: 'attempt = ?', whereArgs: [id]);
        }
      }
      return true;
    });
    if (accepted && id != null) {
      await _record(() => AppleSyncHistory.reconcile(forExport: true, onlyAttempt: id));
    }
    return accepted;
  }

  Future<void> finish(AppleSyncStatus status, DateTime reply) async {
    if (status == AppleSyncStatus.pending || token == null || !db.isOpen) return;
    await _record(() async {
      if (status == AppleSyncStatus.denied) {
        final day = dayLabelOf(reply);
        await db.transaction((txn) async {
          if (await LocalDb.storeIdentity(executor: txn) != store) {
            await txn.delete(_table, where: 'attempt = ?', whereArgs: [token]);
            return;
          }
          await txn.rawUpdate("UPDATE OR REPLACE $_table SET scope = 'denied:' || metric || ':' || ?, "
              "day_id = ?, updated_ms = ?, status = ?, attempt = NULL, "
              "start_ms = NULL, end_ms = NULL, value = NULL WHERE attempt = ?",
              [day, day, reply.millisecondsSinceEpoch, status.name, token]);
        });
        return;
      }
      await db.update(_table, {
        ..._details,
        'status': status.name, 'updated_ms': reply.millisecondsSinceEpoch, 'attempt': null,
      }, where: 'attempt = ?', whereArgs: [token]);
    });
  }

  // History is observational. A storage failure must never retry a Health
  // write, suppress an acknowledgment, or log a payload or SQL arguments.
  static Future<void> _record(Future<void> Function() write) async {
    try {
      await write();
      LocalDb.appleSyncRevision.value++;
    } on DatabaseException {
      debugPrint('[health] local sync history unavailable');
    }
  }
}
