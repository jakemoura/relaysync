import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../data/db.dart';
import '../state/prefs.dart';
import '../sync/reset_gate.dart';
import 'health_import_state.dart';
import 'health_profile_import.dart';

const _enabledKey = 'apple_profile_sync_enabled';
const _lastKey = 'apple_profile_sync_last_at_ms';
const _labels = {
  'weight_kg': 'weight',
  'height_cm': 'height',
  'age': 'age',
  'sex': 'sex',
};

enum AppleProfileImportStatus {
  updated,
  unchanged,
  empty,
  permissionDenied,
  saveFailed,
  unsupported,
  error,
}

@immutable
class AppleProfileImportResult {
  const AppleProfileImportResult(
    this.status, {
    this.changed = const {},
    this.snapshot,
    this.error,
  });

  final AppleProfileImportStatus status;

  /// Only fields already committed to the local profile, even on a later
  /// failure to save the automatic refresh preference.
  final Map<String, dynamic> changed;
  final HealthProfileSnapshot? snapshot;
  final String? error;
  List<String> get changedFields => [
    for (final key in changed.keys) _labels[key]!,
  ];
  List<String> get foundFields => snapshot?.found ?? const [];
}

/// Read consent is independent of the Apple Health export switch. Only an
/// explicit import can open the permission sheet.
class AppleProfileSync {
  AppleProfileSync({
    required this.importer,
    required this.available,
    required this.profile,
    required this.save,
    required this.onChanged,
  });

  final HealthProfileImporter importer;
  final bool Function() available;
  final Map<String, dynamic>? Function() profile;
  final Future<void> Function(Map<String, dynamic>, int) save;
  final VoidCallback onChanged;

  bool _enabled = false;
  bool _withdrawn = false;
  bool get enabled => _enabled;
  int _epoch = 0;
  Future<bool>? _refresh;
  Future<AppleProfileImportResult>? _manual;
  Future<void> _writes = Future.value();

  Future<bool> _confirmed() async {
    try {
      return await LocalDb.getCursor(LocalDb.kProfileSyncConfirmed) == '1';
    } catch (e) {
      debugPrint('[apple_profile] confirmation unavailable: ${e.runtimeType}');
      return false;
    }
  }

  Future<void> restore(SharedPreferences prefs) async {
    final epoch = _epoch;
    final confirmed = prefs.get(_enabledKey) == true && await _confirmed();
    if (!_withdrawn && epoch == _epoch && available()) _enabled = confirmed;
  }

  void _stopReads() {
    _epoch++;
    _withdrawn = true;
    _refresh = null;
    _manual = null;
  }

  // Never wait for a HealthKit response during a wipe. Invalidate it now,
  // then drain only platform writes that could otherwise outlive prefs.clear.
  Future<void> reset() {
    _stopReads();
    _enabled = false;
    return _writes;
  }

  Future<T> _serialize<T>(Future<T> Function() action) {
    final result = _writes.then((_) => action());
    _writes = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  Future<bool> setEnabled(bool on) {
    if (!available()) return Future.value(false);
    // Block reads immediately, even if the preference write is refused.
    if (!on) _stopReads();
    final epoch = _epoch;
    return _serialize(() => _setChoice(on, epoch));
  }

  Future<bool> _revokeConfirmation() async {
    try {
      await LocalDb.deleteCursor(LocalDb.kProfileSyncConfirmed);
      return true;
    } catch (e) {
      debugPrint(
        '[apple_profile] could not revoke confirmation: ${e.runtimeType}',
      );
      return false;
    }
  }

  Future<bool> _setChoice(bool on, int epoch) async {
    // A failed preference write can leave a stale true on disk. Revoke the
    // independent confirmation first and publish it last, only on success.
    // A wipe also removes it even if clearing preferences subsequently fails.
    bool current() => available() && epoch == _epoch;
    if (on && !current()) return false;
    // Finish a queued withdrawal even on disposal or database failure.
    if (!await _revokeConfirmation() && on) return false;
    await Prefs.ensureLoaded();
    if (on && !current()) return false;
    var saved = await Prefs.setBoolAcked(_enabledKey, on);
    if (!saved) {
      debugPrint('[apple_profile] preference write refused');
    } else if (on && current()) {
      try {
        await LocalDb.setCursor(LocalDb.kProfileSyncConfirmed, '1');
      } catch (e) {
        debugPrint(
          '[apple_profile] confirmation write failed: ${e.runtimeType}',
        );
        saved = false;
      }
      if (!saved || !current()) await _revokeConfirmation();
    }
    if (!saved || !current()) {
      if (on && !await Prefs.setBoolAcked(_enabledKey, false)) {
        debugPrint('[apple_profile] could not confirm opt-in rollback');
      }
      return false;
    }
    _enabled = on;
    _withdrawn = !on;
    onChanged();
    return true;
  }

  Future<AppleProfileImportResult> importNow() {
    if (!available()) {
      return Future.value(
        const AppleProfileImportResult(AppleProfileImportStatus.unsupported),
      );
    }
    final active = _manual;
    if (active != null) return active;
    final epoch = _epoch;
    final pending = _refresh;
    late final Future<AppleProfileImportResult> task;
    task =
        Future.sync(() async {
          if (pending != null) await pending;
          return _run(epoch, clock.now(), explicit: true);
        }).whenComplete(() {
          if (identical(_manual, task)) _manual = null;
        });
    return _manual = task;
  }

  Future<bool> refreshIfDue({DateTime? now, bool force = false}) {
    if (!available() || !_enabled || _withdrawn || _manual != null) {
      return Future.value(false);
    }
    final active = _refresh;
    if (active != null) return active;
    late final Future<bool> task;
    task = _run(_epoch, now ?? clock.now(), explicit: false, force: force)
        .then(
          (result) =>
              result.status == AppleProfileImportStatus.updated ||
              result.status == AppleProfileImportStatus.unchanged,
        )
        .whenComplete(() {
          if (identical(_refresh, task)) _refresh = null;
        });
    return _refresh = task;
  }

  Future<AppleProfileImportResult> _run(
    int epoch,
    DateTime now, {
    required bool explicit,
    bool force = false,
  }) async {
    final generation = ResetGate.generation;
    bool current() =>
        available() &&
        epoch == _epoch &&
        !ResetGate.changedSince(generation) &&
        (explicit || (_enabled && !_withdrawn));
    const stopped = AppleProfileImportResult(
      AppleProfileImportStatus.error,
      error: 'cancelled',
    );
    if (!current()) return stopped;
    final stamp = now.millisecondsSinceEpoch;
    late final HealthProfileSnapshot snapshot;
    try {
      if (explicit) {
        if (!await importer.requestPermission()) {
          return const AppleProfileImportResult(
            AppleProfileImportStatus.permissionDenied,
          );
        }
      } else {
        final stored = await Prefs.readStored([_enabledKey, _lastKey]);
        if (stored[_enabledKey] != true) return stopped;
        final last = stored[_lastKey];
        if (!force &&
            last is int &&
            stamp >= last &&
            stamp - last < const Duration(hours: 6).inMilliseconds) {
          return stopped;
        }
        if (!await _confirmed()) return stopped;
      }
      if (!current()) return stopped;
      snapshot = (await importer.read(now: now)).validated;
    } catch (e) {
      debugPrint('[apple_profile] read failed: ${e.runtimeType}');
      return AppleProfileImportResult(
        AppleProfileImportStatus.error,
        error: '${e.runtimeType}',
      );
    }
    if (!current()) return stopped;
    if (snapshot.isEmpty) {
      return AppleProfileImportResult(
        AppleProfileImportStatus.empty,
        snapshot: snapshot,
      );
    }

    return _serialize(() async {
      if (!current()) return stopped;
      final before = profile();
      final values = {
        'weight_kg': snapshot.weightKg,
        'height_cm': snapshot.heightCm,
        'age': snapshot.ageYears,
        'sex': snapshot.sex,
      };
      final changes = Map<String, dynamic>.unmodifiable({
        for (final e in values.entries)
          if (e.value != null && before?[e.key] != e.value) e.key: e.value,
      });
      var committed = false;
      try {
        if (changes.isNotEmpty) await save(changes, generation);
        committed = true;
        if (!current()) return stopped;
        await Prefs.ensureLoaded();
        final previous = (await Prefs.readStored([_lastKey]))[_lastKey];
        if (!current()) return stopped;
        final stamped = await Prefs.setIntAcked(_lastKey, stamp);
        if (!current()) return stopped;
        if (!stamped ||
            (explicit &&
                (!_enabled || _withdrawn) &&
                !await _setChoice(true, epoch))) {
          final restored = previous is int
              ? await Prefs.setIntAcked(_lastKey, previous)
              : await (await SharedPreferences.getInstance()).remove(_lastKey);
          if (!restored) {
            debugPrint('[apple_profile] timestamp rollback refused');
          }
          throw StateError(stamped ? 'opt-in' : 'timestamp');
        }
        if (!current()) return stopped;
        await markImported(HealthImport.profile, now: now);
        if (!current()) return stopped;
        return AppleProfileImportResult(
          changes.isEmpty
              ? AppleProfileImportStatus.unchanged
              : AppleProfileImportStatus.updated,
          changed: changes,
          snapshot: snapshot,
        );
      } catch (e) {
        debugPrint('[apple_profile] save failed: ${e.runtimeType}');
        return AppleProfileImportResult(
          AppleProfileImportStatus.saveFailed,
          changed: committed ? changes : const {},
          snapshot: snapshot,
          error: '${e.runtimeType}',
        );
      }
    });
  }
}
