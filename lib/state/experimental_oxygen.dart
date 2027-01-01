import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:clock/clock.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart' show Gen5HelloInfo;
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../ble/adapters/signals.dart' show InputSignal;
import '../ble/ble_engine.dart';
import '../compute/derivation_engine.dart' show kAlgoVersion;
import '../compute/substrate.dart' show kNocturnalSearchLookbackSec;
import '../data/coverage_resolver.dart' show coverageFromJson, spanAt;
import '../data/day_label.dart';
import '../data/db.dart';
import '../health/health_sleep_session.dart'
    show HealthSleepStage, healthSleepStageOf;
import '../sync/paired_device.dart';
import '../sync/reset_gate.dart';
import 'prefs.dart';
import 'spo2_bursts.dart';

part 'oxygen_evidence.dart';

const oxygenSharingKey = 'health_oxygen_saturation_from_ms';

class OxygenNight {
  const OxygenNight({
    this.value,
    this.shareable = false,
    this.pending = false,
    this.retryUnix,
    this.onset,
    this.wake,
    this.legacyDigestGrants = const {},
  });
  final double? value;
  final bool shareable;
  final bool pending;
  final int? retryUnix, onset, wake;
  final Set<int> legacyDigestGrants;
}

class OxygenState {
  const OxygenState({
    this.enabled = false,
    this.busy = false,
    this.failed = false,
    this.pairingIssue = false,
    this.nights = const {},
  });
  final bool enabled, busy, failed, pairingIssue;
  final Map<String, OxygenNight> nights;
}

String _digest(List<Object> fields) =>
    sha256.convert(utf8.encode(jsonEncode(fields))).toString();
String _hardware(Gen5HelloInfo hello) =>
    _digest([hello.cpuHex, hello.opticalDiscriminator]);

// Only used to prove ownership of an existing, pre-upgrade permission.
String _legacyHardware(Gen5HelloInfo hello) => _digest([
  hello.cpuHex,
  hello.opticalDiscriminator,
  hello.firmwareVersion,
  hello.signalProcessorVersion,
  hello.commitHex,
]);

Future<String> _oxygenPath() async {
  final dir = await const MethodChannel(
    'openstrap/storage',
  ).invokeMethod<String>('oxygenMeasurementsDirectory');
  if (dir == null || !p.isAbsolute(dir)) {
    throw const FileSystemException('Private storage unavailable');
  }
  return p.join(dir, 'local-readings.db');
}

/// A passive observer of the paired primary. The archive scope identifies
/// its owner; only a separate Apple Health choice authorizes export.
final class ExperimentalOxygen extends ValueNotifier<OxygenState>
    implements OxygenReceiver {
  ExperimentalOxygen(this._engine, this._pair, this._revision, this._onReady)
    : super(const OxygenState()) {
    _revision.addListener(invalidate);
  }

  final BleEngine _engine;
  final PairedDevice? Function() _pair;
  final Listenable _revision;
  final VoidCallback _onReady;
  Map<String, OxygenReading> _scheduled = const {};
  static Future<void>? _queue;
  Future<void>? _pendingRead;
  String? _grant;
  String? _binding;
  String? _serialHash;
  int? _sharingFrom;
  bool _stoppingShare = false;
  bool _stopPending = false;
  bool get stoppingShare => _stoppingShare;
  bool get stopPending => _stopPending;
  bool get _shareBlocked => _stoppingShare || _stopPending;
  bool get sharing => _sharingFrom != null;
  OxygenReading? reading(String date) {
    final from = _sharingFrom;
    final source = _source;
    final night = value.nights[date];
    final start = night?.onset, end = night?.wake, percent = night?.value;
    if (_disposed ||
        ResetGate.active ||
        _grant == null ||
        (_engine.isConnected && (source == null || !_matches(source))) ||
        from == null ||
        night?.shareable != true ||
        start == null ||
        end == null ||
        percent == null ||
        value.busy ||
        value.failed) {
      return null;
    }
    return (
      startMs: start * 1000,
      endMs: end * 1000,
      percent: percent,
      consentFrom: from,
    );
  }

  // Choices follow the saved pairing across disconnects, not a BLE session.
  PairedDevice? get setupPair {
    final pair = _pair();
    if (pair == null ||
        pair.generation != 'gen5' ||
        pair.remoteId.trim().isEmpty ||
        ResetGate.active ||
        _engine.isBackgroundDrainer) {
      return null;
    }
    return pair;
  }

  bool stillPaired(PairedDevice pair) {
    final current = setupPair;
    return current != null &&
        pair.matchesPrimary(current.remoteId, current.serial);
  }

  bool _matches(OxygenSource source) {
    final hello = source.identity;
    final serial = bandSerial(hello?.serial) ?? bandSerial(_pair()?.serial);
    if (serial != null &&
        _serialHash != null &&
        _digest([serial]) != _serialHash) {
      return false;
    }
    if (_binding != null) return hello == null || _binding == _hardware(hello);
    return _grant?.startsWith('paired:') == true ||
        (hello != null &&
            _grant?.endsWith(':${_legacyHardware(hello)}') == true);
  }

  Future<bool> setSharing(bool on) async {
    if (_stoppingShare || (on && stopPending)) return false;
    final pair = setupPair;
    if (on && pair != null && (_grant == null || value.busy)) {
      await refresh();
      if (!stillPaired(pair)) return false;
    }
    if (on &&
        (pair == null ||
            _grant == null ||
            _shareBlocked ||
            value.busy ||
            sharing)) {
      return false;
    }
    if (!on) {
      _stoppingShare = true;
      _sharingFrom = null;
      try {
        // Never let a rejected platform preference keep the independent
        // installation grant alive. Preserve the local measurement records.
        final needsArchive = _grant != null || _stopPending || pair != null;
        if (needsArchive) {
          _stopPending = true;
          if (!_disposed) notifyListeners();
          try {
            await LocalDb.setCursor(LocalDb.kOxygenShareDenied, '1');
          } on DatabaseException {
            debugPrint('[oxygen] could not persist fallback sharing denial');
          }
        }
        final stopped = await Prefs.setIntAcked(oxygenSharingKey, 0);
        if (needsArchive || !stopped) {
          await _run(share: false);
        }
        if (!stopped ||
            _disposed ||
            value.failed ||
            sharing ||
            (await Prefs.readStored([oxygenSharingKey]))[oxygenSharingKey] !=
                0) {
          return false;
        }
        if (_stopPending) {
          await LocalDb.deleteCursor(LocalDb.kOxygenShareDenied);
          _stopPending = false;
        }
        return true;
      } on DatabaseException {
        debugPrint('[oxygen] sharing withdrawal not confirmed');
        return false;
      } on PlatformException {
        debugPrint('[oxygen] sharing preference unavailable');
        return false;
      } on MissingPluginException {
        debugPrint('[oxygen] sharing preference store unavailable');
        return false;
      } finally {
        _stoppingShare = false;
        if (!_disposed) notifyListeners();
      }
    }
    await _run(share: on);
    return !_disposed &&
        !value.failed &&
        sharing == on &&
        (!on || (pair != null && stillPaired(pair)));
  }

  int _epoch = 0;
  int _read = 0;
  bool _disposed = false;
  Timer? _wake;

  OxygenSource? get _source {
    final pair = _pair();
    final device = _engine.state;
    if (pair == null ||
        pair.generation != 'gen5' ||
        !pair.matchesPrimary(device.address, device.serial)) {
      return null;
    }
    final source = _engine.oxygenSource(pair.remoteId);
    return pair.matchesPrimary(null, source?.identity?.serial) ? source : null;
  }

  Future<void> restoreForSync() => refresh();

  void disconnectPrimary() {
    _detach();
    value = const OxygenState();
  }

  Future<void> clearForReset() async {
    if (!ResetGate.active) throw StateError('Oxygen reset outside data wipe');
    disconnectPrimary();
    await _queue;
    final path = await _oxygenPath();
    await deleteDatabase(path);
    if (await databaseExists(path)) {
      throw const FileSystemException('Oxygen archive not cleared');
    }
    _stopPending = false;
  }

  void _detach() {
    _epoch++;
    _grant = null;
    _binding = null;
    _serialHash = null;
    _sharingFrom = null;
    _scheduled = const {};
    _wake?.cancel();
    if (identical(_engine.oxygenReceiver, this)) {
      _engine.oxygenReceiver = null;
      _engine.stopOxygenTransfer();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _detach();
    _revision.removeListener(invalidate);
    super.dispose();
  }

  @override
  String? permit(OxygenSource source) {
    final grant = _grant;
    if (grant == null ||
        ResetGate.active ||
        !_engine.isConnected ||
        !identical(_source, source) ||
        !_matches(source)) {
      return null;
    }
    return grant;
  }

  @override
  void linkChanged() {
    if (!_engine.isBackgroundDrainer) invalidate();
  }

  void invalidate() {
    if (_disposed || _grant == null) return;
    value = OxygenState(enabled: true, busy: true);
    unawaited(refresh());
  }

  Future<void> refresh() {
    if (_disposed || ResetGate.active) return Future.value();
    if (_grant == null && !value.enabled && _pair()?.generation != 'gen5') {
      return Future.value();
    }
    return _run();
  }

  Future<bool> refreshForExport({String? day}) async {
    final epoch = _epoch, reset = ResetGate.generation, from = _sharingFrom;
    if (from == null || ResetGate.active) return false;
    await _run(verifyDay: value.busy || _pendingRead != null ? null : day);
    // A newer request supersedes the read before it publishes. Follow this
    // observer's queue tail, not unrelated headless work on the shared queue.
    while (_epoch == epoch &&
        _sharingFrom == from &&
        !ResetGate.changedSince(reset)) {
      final pending = _pendingRead;
      if (pending == null) return !value.busy && !value.failed;
      await pending;
    }
    return false;
  }

  @override
  Future<void> accepted(
    String permit,
    List<OxygenSecond> seconds,
    PrimaryHistoryProof proof,
  ) async {
    if (_disposed || _grant != permit || ResetGate.active) {
      proof.close();
      return;
    }
    await _run(
      permit: permit,
      rows: seconds,
      snapshot: _committedRows(proof, seconds),
    );
  }

  Future<void> _run({
    String? verifyDay,
    bool? share,
    String? permit,
    List<OxygenSecond>? rows,
    Future<List<Map<String, Object?>>>? snapshot,
  }) {
    final epoch = _epoch, request = ++_read, reset = ResetGate.generation;
    final pair = _pair();
    final sharingGrant = _grant;
    bool live() {
      final current = _pair();
      return !_disposed &&
          epoch == _epoch &&
          !ResetGate.changedSince(reset) &&
          current?.remoteId.toLowerCase() == pair?.remoteId.toLowerCase() &&
          (pair == null || pair.matchesPrimary(null, current?.serial)) &&
          current?.generation == pair?.generation &&
          (permit == null || permit == _grant);
    }

    void failed({bool pairingIssue = false}) {
      if (!live()) return;
      final wasEnabled = _grant != null;
      _detach();
      value = OxygenState(
        failed: true,
        enabled: wasEnabled,
        pairingIssue: pairingIssue,
      );
    }

    if (share != null) {
      value = OxygenState(
        busy: true,
        enabled: _grant != null,
        nights: value.nights,
      );
    }
    final previous = _queue;
    final done = Completer<void>.sync();
    _queue = done.future;
    _pendingRead = done.future;
    Future<void> run() async {
      try {
        if (previous != null) await previous;
        if (!live()) return;
        if (!_shareBlocked) {
          final denied = await LocalDb.getCursor(LocalDb.kOxygenShareDenied);
          if (!live()) return;
          // A read started before withdrawal can return an empty cursor
          // after it starts. Only a confirmed stop may clear the denial.
          if (denied != null) {
            _stopPending = true;
            _sharingFrom = null;
          }
        }
        if (pair == null ||
            pair.generation != 'gen5' ||
            pair.remoteId.trim().isEmpty) {
          if (_grant != null || share == true) failed(pairingIssue: true);
          return;
        }
        final primary = await LocalDb.deviceRow();
        final store = await LocalDb.storeIdentity();
        final address = primary?['remote_id'] as String?;
        final label = bandSerial(primary?['label'] as String?);
        if (!live()) return;
        if (address == null ||
            !pair.matchesPrimary(address, label) ||
            primary?['role'] != 'primary' ||
            primary?['adapter_id'] != 'gen5') {
          failed(pairingIssue: true);
          return;
        }
        // The saved primary owns the archive. Only corroborating link evidence
        // can strengthen it; a different session cannot supply an identity.
        final serial = bandSerial(pair.serial) ?? label;
        final source = _source;
        final observed = bandSerial(source?.identity?.serial);
        final conflict =
            serial != null && observed != null && serial != observed;
        if (permit != null &&
            (conflict || (_engine.isConnected && source == null))) {
          return;
        }
        final hello = conflict ? null : source?.identity;
        final remote = pair.remoteId.toLowerCase();
        final scope = 'paired:${_digest([store, remote])}:';
        // Earlier grants included the exact spelling of the remote ID and
        // a mandatory serial. Never infer those grants from a remote alone.
        bool owned(String grant) =>
            grant.startsWith(scope) ||
            (serial != null &&
                {address, pair.remoteId, remote, remote.toUpperCase()}.any(
                  (id) => grant.startsWith('${_digest([store, id, serial])}:'),
                ));
        final hardware = hello == null ? null : _hardware(hello);
        final verifiedSerial = serial ?? observed;
        final serialHash = verifiedSerial == null
            ? null
            : _digest([verifiedSerial]);
        final path = await _oxygenPath();
        if (!live()) return;
        final archive = await openDatabase(
          path,
          singleInstance: false,
          version: 5,
          onUpgrade: (db, old, _) async {
            if (old < 2) {
              await db.execute(
                'ALTER TABLE permission ADD COLUMN health_from INTEGER',
              );
            }
            if (old < 3) {
              await db.execute(
                'ALTER TABLE permission ADD COLUMN background_from INTEGER',
              );
            }
            if (old < 4) {
              await db.execute(
                'ALTER TABLE permission ADD COLUMN hardware TEXT',
              );
            }
            await db.execute(
              'ALTER TABLE permission ADD COLUMN serial_hash TEXT',
            );
          },
          onCreate: (db, _) async {
            await db.execute(
              'CREATE TABLE permission (scope TEXT PRIMARY KEY, health_from INTEGER, background_from INTEGER, hardware TEXT, serial_hash TEXT)',
            );
            await db.execute(
              'CREATE TABLE receipt (start INTEGER PRIMARY KEY, end INTEGER NOT NULL, '
              'first_row INTEGER NOT NULL, row_breaks TEXT NOT NULL, signature TEXT NOT NULL, bursts TEXT NOT NULL)',
            );
          },
        );
        try {
          if (!live()) return;
          // Recover ownership from the archive itself, even if the obsolete
          // local preference is missing. Never adopt an unbound receipt.
          final permission = await archive.transaction((tx) async {
            final owners = await tx.query('permission');
            if (!live() || owners.length > 1) return null;
            final old = owners.singleOrNull;
            final id = old?['scope'] as String?;
            if (permit != null && permit != id) return null;
            if (old == null &&
                (await tx.query('receipt', limit: 1)).isNotEmpty) {
              return null;
            }
            if (id != null && !id.startsWith('paired:') && serial == null) {
              return null;
            }
            final replaced =
                id != null &&
                (!owned(id) ||
                    (hardware != null &&
                        old?['hardware'] != null &&
                        old?['hardware'] != hardware) ||
                    (serialHash != null &&
                        old?['serial_hash'] != null &&
                        old?['serial_hash'] != serialHash));
            if (old != null && !replaced) return old;
            if (!live() || permit != null || share != null) return null;
            if (replaced) {
              await tx.delete('receipt');
              await tx.delete('permission');
            }
            final owner = {
              'scope': '$scope${const Uuid().v4()}',
              'hardware': hardware,
              'serial_hash': serialHash,
            };
            await tx.insert('permission', owner);
            return owner;
          });
          if (!live()) return;
          if (permission == null) {
            failed(pairingIssue: true);
            return;
          }
          final grant = permission['scope'] as String;
          final binding = permission['hardware'] as String?;
          final boundSerial = permission['serial_hash'] as String?;
          if (!grant.startsWith(scope) &&
              binding == null &&
              source != null &&
              (hello == null ||
                  !grant.endsWith(':${_legacyHardware(hello)}'))) {
            failed(pairingIssue: true);
            return;
          }
          // Strengthen a pairing when metadata first becomes available.
          // Missing metadata must never erase a previously observed identity.
          if ((binding == null && hardware != null) ||
              (boundSerial == null && serialHash != null)) {
            if (await archive.rawUpdate(
                  'UPDATE permission SET hardware = COALESCE(hardware, ?), '
                  'serial_hash = COALESCE(serial_hash, ?) WHERE scope = ? '
                  'AND hardware IS ? AND serial_hash IS ?',
                  [hardware, serialHash, grant, binding, boundSerial],
                ) !=
                1) {
              failed();
              return;
            }
            if (!live()) return;
          }
          _binding = binding ?? hardware;
          _serialHash = boundSerial ?? serialHash;
          _grant = grant;
          _engine.oxygenReceiver = this;
          final settings = await Prefs.readStored([
            oxygenSharingKey,
            'health_sync',
            'local_oxygen_v1',
          ]);
          if (!live()) return;
          final saved = settings[oxygenSharingKey];
          // An interrupted legacy clear was also a withdrawal. Keep its
          // receipts, but never restore the old Apple Health grant.
          final legacyStop =
              settings['local_oxygen_v1'] == 'clear-pending' ||
              await LocalDb.getCursor(LocalDb.kOxygenClearPending) != null;
          if (!live()) return;
          _sharingFrom =
              !_shareBlocked &&
                  !legacyStop &&
                  settings['health_sync'] == true &&
                  saved is int &&
                  saved > 0 &&
                  saved == permission['health_from']
              ? saved
              : null;
          if (!live()) return;
          // If this read discovered a denial, finish loading local nights
          // without creating a grant or leaving the choice busy.
          if (share != null && (!share || !_shareBlocked)) {
            if (share &&
                (settings['health_sync'] != true ||
                    grant != sharingGrant ||
                    !stillPaired(pair))) {
              failed();
              return;
            }
            final from = share ? clock.now().millisecondsSinceEpoch : null;
            final updated = await archive.update(
              'permission',
              {'health_from': from, 'background_from': null},
              where: 'scope = ?',
              whereArgs: [grant],
            );
            final confirmed = (await archive.query('permission')).singleOrNull;
            if (updated != 1 ||
                confirmed?['scope'] != grant ||
                confirmed?['health_from'] != from) {
              failed();
              return;
            }
            if (share && legacyStop) {
              // Retire the old denial only after replacing the old grant.
              if (settings['local_oxygen_v1'] == 'clear-pending' &&
                  !await Prefs.setStringUncached('local_oxygen_v1', '')) {
                failed();
                return;
              }
              await LocalDb.deleteCursor(LocalDb.kOxygenClearPending);
            }
            if (from != null &&
                (!live() ||
                    _shareBlocked ||
                    !stillPaired(pair) ||
                    !await Prefs.setIntAcked(oxygenSharingKey, from))) {
              await archive.update(
                'permission',
                {'health_from': null, 'background_from': null},
                where: 'scope = ?',
                whereArgs: [grant],
              );
              failed();
              return;
            }
            if (!live()) return;
            _sharingFrom = _shareBlocked ? null : from;
          }
          if (rows != null) {
            final committed = await snapshot!;
            if (!live()) return;
            if (committed.isEmpty ||
                !await _bankReceipts(archive, rows, committed, live, grant)) {
              if (live()) {
                value = const OxygenState(enabled: true, failed: true);
              }
              return;
            }
          }
          if (_engine.isBackgroundDrainer || !live() || request != _read) {
            return;
          }
          // Recheck the pending write against fresh evidence without scanning
          // every other night again for each day in a historical backfill.
          if (verifyDay != null) {
            final night = await LocalDb.withReadExecutor(
              (db) => _readNight(db, verifyDay, archive),
            );
            if (!live() || request != _read) return;
            final prior = value.nights[verifyDay];
            if (prior == null ||
                !night.shareable ||
                prior.onset != night.onset ||
                prior.wake != night.wake ||
                prior.value != night.value ||
                (await archive.query('permission')).singleOrNull?['scope'] !=
                    grant) {
              invalidate();
            }
            return;
          }
          final spans = await archive.query(
            'receipt',
            columns: ['start', 'end'],
          );
          final dates = <String>{};
          for (final span in spans) {
            final last = dayLabelOf(
              DateTime.fromMillisecondsSinceEpoch(
                ((span['end'] as int) + kNocturnalSearchLookbackSec) * 1000,
              ),
            );
            for (
              var date = dayLabelOf(
                DateTime.fromMillisecondsSinceEpoch(
                  (span['start'] as int) * 1000,
                ),
              );
              date.compareTo(last) <= 0 && date.compareTo(todayLabel()) <= 0;
              date = dayLabelBefore(date, -1)!
            ) {
              dates.add(date);
            }
          }
          final nights = <String, OxygenNight>{};
          final available = (await LocalDb.availableDayIds()).toSet();
          int? retry;
          for (final date in dates.toList()..sort((a, b) => b.compareTo(a))) {
            if (!live() || request != _read) return;
            if (!available.contains(date)) continue;
            final night = await LocalDb.withReadExecutor(
              (db) => _readNight(db, date, archive),
            );
            nights[date] = night;
            final due = night.retryUnix;
            if (due != null && (retry == null || due < retry)) retry = due;
          }
          if (!live() || request != _read) return;
          if (await LocalDb.storeIdentity() != store ||
              (await archive.query('permission')).singleOrNull?['scope'] !=
                  grant) {
            failed();
            return;
          }
          if (!live() || request != _read) return;
          _wake?.cancel();
          if (retry != null) {
            _wake = Timer(
              DateTime.fromMillisecondsSinceEpoch(
                retry * 1000,
              ).difference(clock.now()),
              invalidate,
            );
          }
          value = OxygenState(enabled: true, nights: Map.unmodifiable(nights));
          final ready = {for (final day in nights.keys) day: ?reading(day)};
          final changed = !mapEquals(_scheduled, ready);
          _scheduled = ready;
          if (changed && ready.isNotEmpty) _onReady();
        } finally {
          await archive.close();
        }
      } on DatabaseException {
        failed();
      } on FileSystemException {
        failed();
      } on FormatException {
        failed();
      } on PlatformException {
        failed();
      } on MissingPluginException {
        failed();
      } finally {
        if (identical(_pendingRead, done.future)) _pendingRead = null;
        if (identical(_queue, done.future)) _queue = null;
        done.complete();
      }
    }

    return run();
  }
}

typedef OxygenReading = ({
  int startMs,
  int endMs,
  double percent,
  int consentFrom,
});
