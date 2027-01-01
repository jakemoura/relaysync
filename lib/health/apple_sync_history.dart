import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart' show DatabaseException, DatabaseExecutor;

import '../data/day_label.dart';
import '../data/db.dart';
import 'health_permission_status.dart';

enum AppleSyncStatus { sent, pending, failed, denied }

String _unit(HealthPermType type) => switch (type) {
  HealthPermType.hrv || HealthPermType.rmssd => 'ms',
  HealthPermType.steps => 'count',
  HealthPermType.activeEnergy || HealthPermType.basalEnergy => 'kcal',
  HealthPermType.heartRate || HealthPermType.restingHr => 'bpm',
  HealthPermType.respRate => 'breaths/min',
  HealthPermType.wristTemperature => '°C',
  HealthPermType.oxygenSaturation => '%',
  HealthPermType.sleep => 'min',
  _ => throw FormatException('Unsupported Apple sync metric'),
};

@immutable
class AppleSyncEntry {
  const AppleSyncEntry({
    required this.type,
    required this.start,
    required this.end,
    required this.updatedAt,
    required this.value,
    required this.status,
  });

  final HealthPermType type;
  final DateTime? start, end;
  final DateTime updatedAt;
  final double? value;
  final AppleSyncStatus status;
  String get unit => _unit(type);
}

@immutable
class AppleSyncSummary {
  const AppleSyncSummary({
    required this.type,
    required this.sentCount,
    required this.pendingCount,
    required this.failedCount,
    required this.deniedCount,
    required this.total,
  });

  final HealthPermType type;
  final int sentCount, pendingCount, failedCount, deniedCount;
  final double? total;
  String get unit => _unit(type);
}

@immutable
class AppleSyncDay {
  const AppleSyncDay({
    required this.day,
    required this.entries,
    required this.summaries,
  });

  final String day;
  final List<AppleSyncEntry> entries;
  final List<AppleSyncSummary> summaries;
}

/// This install's outbound acknowledgments, never a query of the Health store.
abstract final class AppleSyncHistory {
  static ValueListenable<int> get revision => LocalDb.appleSyncRevision;

  // A rejected journal insert leaves the acknowledgment on the reservation
  // itself. Neither recovery path needs another Apple Health write.
  static const _unprojected = "attempt IS NOT NULL AND status = 'acknowledged'";

  static const hrvBlockMs = 300000;

  // Do not trust a reservation's key to identify the window it protects.
  // A quantity can still have its original timestamp only in the journal.
  static Future<List<({String token, String metric, String day, String scope})>>
      _reservations(DatabaseExecutor db, {String? onlyAttempt}) async {
    final rows = await db.rawQuery('''
      SELECT pending.attempt, h.metric, h.day_id, h.scope, h.confirmed, h.slot,
             h.start_ms, a.start_ms AS ack_start
      FROM (
        SELECT attempt FROM apple_sync_ack
        UNION SELECT attempt FROM apple_sync_history WHERE $_unprojected
      ) pending
      LEFT JOIN apple_sync_history h ON h.attempt = pending.attempt
      LEFT JOIN apple_sync_ack a ON a.attempt = pending.attempt
      ${onlyAttempt == null ? '' : 'WHERE pending.attempt = ?'}
    ''', [?onlyAttempt]);
    return rows.map((row) {
      final token = row['attempt'];
      final metric = row['metric'];
      final day = row['day_id'];
      final slot = row['slot'];
      if (token is! String || token.trim().isEmpty || metric is! String ||
          day is! String || dayLabelBefore(day, 0) != day || row['confirmed'] != 0 ||
          slot is! int || slot < 0) {
        throw StateError('Missing or invalid Apple sync reservation');
      }
      final start = row['ack_start'] ?? row['start_ms'];
      final suffix = switch (metric) {
        'hrv' || 'rmssd' when slot == 0 && start is int && start > 0 =>
          start ~/ hrvBlockMs * hrvBlockMs,
        'heart_rate' when slot == 0 && start is int => start,
        'steps' || 'active_energy' || 'basal_energy' => day,
        'resting_hr' || 'resp_rate' || 'wrist_temperature' || 'oxygen_saturation' ||
        'sleep' when slot == 0 => day,
        _ => throw StateError('Unidentified Apple sync reservation'),
      };
      final scope = '$metric:$suffix';
      if (row['scope'] != scope) {
        throw StateError('Mismatched Apple sync reservation');
      }
      return (token: token, metric: metric, day: day, scope: scope);
    }).toList();
  }

  static Future<Set<String>> recoveringScopes(DatabaseExecutor db) async => {
    for (final row in await _reservations(db)) row.scope,
  };

  static Future<Set<String>> recoveringMetrics(DatabaseExecutor db, String day) async => {
    for (final row in await _reservations(db)) if (row.day == day) row.metric,
  };

  static Future<void> reconcile({bool forExport = false, String? onlyAttempt}) async {
    final db = await LocalDb.instance;
    // One native reply can cover several metrics. Commit each separately,
    // keeping all replacement slots of a given metric together.
    final groups = {
      for (final row in await _reservations(db, onlyAttempt: onlyAttempt)) (row.token, row.metric),
    };
    for (final (token, metric) in groups) {
      try {
        await db.transaction((txn) async {
          // Re-read under the write lock: another reader or a deletion may
          // already have finished this group.
          final current = await _reservations(txn, onlyAttempt: token);
          if (!current.any((row) => row.metric == metric)) return;
          final rows = await txn.rawQuery('SELECT updated_ms, start_ms, end_ms, value '
              'FROM apple_sync_ack WHERE attempt = ? UNION '
              'SELECT updated_ms, NULL, NULL, NULL FROM apple_sync_history '
              'WHERE attempt = ? AND $_unprojected', [token, token]);
          if (rows.isEmpty) return;
          final ack = rows.single;
          await _projectConfirmation(txn, token, metric, ack);
          await txn.rawDelete('DELETE FROM apple_sync_ack WHERE attempt = ? AND NOT EXISTS '
              '(SELECT 1 FROM apple_sync_history WHERE attempt = ?)', [token, token]);
        });
      } on DatabaseException {
        if (!forExport) rethrow;
        // Continue only when the outstanding reservation can still be
        // identified. Dispatch rechecks the protected scopes transactionally.
        final held = await _reservations(db, onlyAttempt: token);
        if (!held.any((row) => row.metric == metric)) rethrow;
        debugPrint('[health] scoped history confirmation pending');
      }
    }
  }

  static Future<void> _projectConfirmation(DatabaseExecutor txn, String token,
      String metric, Map<String, Object?> ack) async {
    const group = 'attempt = ? AND metric = ?';
    final args = [token, metric];
    final at = ack['updated_ms'] as int;
    final day = dayLabelOf(DateTime.fromMillisecondsSinceEpoch(at));
    if (ack['value'] != null) {
      await txn.update('apple_sync_history', {
        'start_ms': ack['start_ms'], 'end_ms': ack['end_ms'], 'value': ack['value'],
      }, where: group, whereArgs: args);
    }
    await txn.rawDelete('DELETE FROM apple_sync_history WHERE confirmed = 1 AND scope IN '
        '(SELECT scope FROM apple_sync_history WHERE $group)', args);
    await txn.rawDelete('DELETE FROM apple_sync_history WHERE status = ? AND day_id = ? '
        'AND updated_ms <= ? AND metric IN '
        '(SELECT metric FROM apple_sync_history WHERE $group)',
        [AppleSyncStatus.denied.name, day, at, ...args]);
    await txn.delete('apple_sync_history',
        where: "$group AND value IS NULL AND metric IN ('steps','active_energy','basal_energy','sleep')",
        whereArgs: args);
    await txn.update('apple_sync_history', {
      'status': AppleSyncStatus.sent.name, 'confirmed': 1,
      'updated_ms': at, 'attempt': null,
    }, where: group, whereArgs: args);
  }

  /// A backfill can be acknowledged today for a much earlier measurement.
  static Future<DateTime?> lastConfirmedAt() async {
    await reconcile();
    final rows = await LocalDb.withReadExecutor((db) => db.rawQuery(
      'SELECT MAX(updated_ms) AS latest FROM apple_sync_history '
      'WHERE confirmed = 1 AND status = ?',
      [AppleSyncStatus.sent.name],
    ));
    return _time(rows.single['latest'] as int?);
  }

  static DateTime? _time(int? ms) =>
      ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms);

  static Future<AppleSyncDay> load(String day) async {
    if (dayLabelBefore(day, 0) != day) {
      throw ArgumentError.value(day, 'day', 'Expected a local YYYY-MM-DD');
    }
    await reconcile();
    final rows = await LocalDb.withReadExecutor((db) => db.query(
      'apple_sync_history',
      columns: ['metric', 'start_ms', 'end_ms', 'updated_ms', 'value', 'status'],
      where: 'day_id = ?',
      whereArgs: [day],
      orderBy: 'start_ms DESC, updated_ms DESC, metric, slot',
    ));
    final entries = <AppleSyncEntry>[];
    final counts = <HealthPermType, Map<AppleSyncStatus, int>>{};
    final totals = <HealthPermType, double>{};
    final incomplete = <HealthPermType>{};
    for (final row in rows) {
      final type = HealthPermType.values.firstWhere((t) => t.key == row['metric']);
      final status = AppleSyncStatus.values.byName(row['status'] as String);
      final group = counts[type] ??= {};
      group[status] = (group[status] ?? 0) + 1;
      // Permission checks and empty reservations are not measurements.
      if (status == AppleSyncStatus.denied ||
          (status == AppleSyncStatus.pending && row['value'] == null)) {
        continue;
      }
      final value = (row['value'] as num?)?.toDouble();
      entries.add(AppleSyncEntry(
        type: type,
        start: _time(row['start_ms'] as int?),
        end: _time(row['end_ms'] as int?),
        updatedAt: DateTime.fromMillisecondsSinceEpoch(row['updated_ms'] as int),
        value: value,
        status: status,
      ));
      if (status == AppleSyncStatus.sent && const {
        HealthPermType.steps, HealthPermType.activeEnergy,
        HealthPermType.basalEnergy, HealthPermType.sleep,
      }.contains(type)) {
        if (value == null) {
          incomplete.add(type);
        } else {
          totals[type] = (totals[type] ?? 0) + value;
        }
      }
    }
    return AppleSyncDay(
      day: day,
      entries: List.unmodifiable(entries),
      summaries: List.unmodifiable([
        for (final group in counts.entries)
          AppleSyncSummary(
            type: group.key,
            sentCount: group.value[AppleSyncStatus.sent] ?? 0,
            pendingCount: group.value[AppleSyncStatus.pending] ?? 0,
            failedCount: group.value[AppleSyncStatus.failed] ?? 0,
            deniedCount: group.value[AppleSyncStatus.denied] ?? 0,
            total: incomplete.contains(group.key) ? null : totals[group.key],
          ),
      ]),
    );
  }
}
