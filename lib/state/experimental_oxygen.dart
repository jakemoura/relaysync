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
  });
  final double? value;
  final bool shareable;
  final bool pending;
  final int? retryUnix, onset, wake;
}

class OxygenState {
  const OxygenState({
    this.enabled = false,
    this.busy = false,
    this.failed = false,
    this.pairingIssue = false,
    this.clearing = false,
    this.nights = const {},
  });
  final bool enabled, busy, failed, clearing, pairingIssue;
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

/// One installation, one paired primary, and one fresh local grant. This
/// observer never requests a radio transfer. Background collection also
/// requires the explicit sharing choice that disclosed background sync.
final class ExperimentalOxygen extends ValueNotifier<OxygenState>
    implements OxygenReceiver {
  ExperimentalOxygen(this._engine, this._pair, this._revision, this._onReady)
    : super(const OxygenState()) {
    _revision.addListener(invalidate);
  }

  static const _choice = 'local_oxygen_v1';
  static const _pendingErase = 'clear-pending';
  Future<void> restoreForSync() async {
    if (_disposed || _pair()?.generation != 'gen5') return;
    try {
      final prefs = await Prefs.readStored([
        _choice,
        oxygenSharingKey,
        'health_sync',
      ]);
      final from = prefs[oxygenSharingKey];
      if (prefs['health_sync'] == true &&
          from is int &&
          from > 0 &&
          prefs[_choice] is String &&
          prefs[_choice] != '' &&
          !_disposed) {
        await _run(restoreOnly: true);
      }
    } on PlatformException {
      debugPrint('[oxygen] sharing status unavailable');
    } on MissingPluginException {
      debugPrint('[oxygen] preference store unavailable');
    }
  }

  final BleEngine _engine;
  final PairedDevice? Function() _pair;
  final Listenable _revision;
  final VoidCallback _onReady;
  Map<String, OxygenReading> _scheduled = const {};
  static Future<void>? _queue;
  String? _grant;
  String? _binding;
  String? _serialHash;
  int? _sharingFrom;
  int? _backgroundFrom;
  bool _stoppingShare = false;
  bool _stopPending = false;
  bool get stopPending => _stopPending && !value.clearing;
  @override
  int? get backgroundFrom =>
      _sharingFrom == _backgroundFrom ? _backgroundFrom : null;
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
        start * 1000 < from ||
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
        value.clearing ||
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
    final pair = setupPair;
    if (_stoppingShare ||
        (on &&
            (pair == null ||
                _grant == null ||
                stopPending ||
                value.busy ||
                sharing))) {
      return false;
    }
    if (!on) {
      _stoppingShare = true;
      _sharingFrom = null;
      _backgroundFrom = null;
      _engine.stopOxygenTransfer();
      try {
        // Never let a rejected platform preference keep the independent
        // installation grant alive. Preserve the local measurement records.
        final needsArchive = _grant != null || _stopPending;
        if (needsArchive) {
          _stopPending = true;
          try {
            await LocalDb.setCursor(LocalDb.kOxygenShareDenied, '1');
          } on DatabaseException {
            debugPrint('[oxygen] could not persist fallback sharing denial');
          }
        }
        final stopped = await Prefs.setIntAcked(oxygenSharingKey, 0);
        if (!value.clearing && (needsArchive || !stopped)) {
          await _run(share: false);
        }
        if (!stopped ||
            _disposed ||
            value.failed ||
            value.clearing ||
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

  bool get canEnable => setupPair != null;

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
    if (_disposed || value.clearing) return Future.value();
    if (_grant == null && !value.enabled && _pair()?.generation != 'gen5') {
      return Future.value();
    }
    return _run();
  }

  Future<void> enable() async {
    if (!value.busy && !value.enabled && canEnable) await _run(enroll: true);
  }

  Future<void> disable() {
    _detach();
    value = const OxygenState(busy: true, clearing: true);
    return _run(clear: true);
  }

  @override
  Future<void> accepted(
    String permit,
    List<OxygenSecond> seconds,
    PrimaryHistoryProof proof,
    int? backgroundFrom,
  ) async {
    if (_disposed || _grant != permit || ResetGate.active) {
      proof.close();
      return;
    }
    await _run(
      permit: permit,
      requiredBackground: backgroundFrom,
      rows: seconds,
      snapshot: _committedRows(proof, seconds),
    );
  }

  Future<void> _run({
    bool enroll = false,
    bool restoreOnly = false,
    bool clear = false,
    bool? share,
    int? requiredBackground,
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

    void pendingClear() {
      if (_disposed || epoch != _epoch) return;
      _detach();
      value = const OxygenState(failed: true, clearing: true);
    }

    void failed({bool pairingIssue = false}) {
      if (clear) return pendingClear();
      if (!live()) return;
      final wasEnabled = _grant != null;
      _detach();
      value = OxygenState(
        failed: true,
        enabled: wasEnabled,
        pairingIssue: pairingIssue,
      );
    }

    if (enroll || share != null) {
      value = OxygenState(busy: true, enabled: !enroll);
    }
    final previous = _queue;
    final done = Completer<void>.sync();
    _queue = done.future;
    Future<void> run() async {
      try {
        if (previous != null) await previous;
        if (clear) {
          // Persist the denial independently of both stores being cleared.
          // A failed preference write must not re-arm capture after restart.
          var marked = false;
          try {
            await LocalDb.setCursor(LocalDb.kOxygenClearPending, '1');
            marked = true;
          } on DatabaseException {
            debugPrint('[oxygen] using preference fallback for pending clear');
          }
          final bool revoked, deleted;
          try {
            await Prefs.ensureLoaded();
            final stopped = await Prefs.setIntAcked(oxygenSharingKey, 0);
            final denial = marked ? '' : _pendingErase;
            final withdrawn = await Prefs.setStringUncached(_choice, denial);
            final choices = await Prefs.readStored([_choice, oxygenSharingKey]);
            revoked =
                stopped &&
                withdrawn &&
                choices[_choice] == denial &&
                choices[oxygenSharingKey] == 0;
          } finally {
            // Even a refused or interrupted grant write must not skip erasure.
            final path = await _oxygenPath();
            await deleteDatabase(path);
            deleted = !await databaseExists(path);
          }
          if (!revoked ||
              !deleted ||
              (!marked &&
                  (!await Prefs.setStringUncached(_choice, '') ||
                      (await Prefs.readStored([_choice]))[_choice] != ''))) {
            pendingClear();
            return;
          }
          await LocalDb.deleteCursor(LocalDb.kOxygenShareDenied);
          _stopPending = false;
          await LocalDb.deleteCursor(LocalDb.kOxygenClearPending);
          if (!_disposed && epoch == _epoch) value = const OxygenState();
          return;
        }
        if (!live()) return;
        final stored = (await Prefs.readStored([_choice]))[_choice];
        if (stored == _pendingErase ||
            ((stored != null || enroll) &&
                await LocalDb.getCursor(LocalDb.kOxygenClearPending) != null)) {
          pendingClear();
          return;
        }
        if (!enroll && (stored is! String || stored.isEmpty)) {
          if (live() && (_grant != null || value.busy || value.failed)) {
            _detach();
            value = const OxygenState();
          }
          return;
        }
        if (!_stoppingShare) {
          _stopPending =
              await LocalDb.getCursor(LocalDb.kOxygenShareDenied) != null;
          if (!live()) return;
        }
        if (pair == null ||
            pair.generation != 'gen5' ||
            pair.remoteId.trim().isEmpty) {
          if (enroll || _grant != null) failed(pairingIssue: true);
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
            primary?['adapter_id'] != 'gen5' ||
            (enroll && !stillPaired(pair))) {
          failed(pairingIssue: true);
          return;
        }
        // The saved primary owns the choice. Only corroborating link evidence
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
        // A headless drain may outlive withdrawal and a new local opt-in.
        final grant = enroll ? '$scope${const Uuid().v4()}' : stored as String;
        if (!owned(grant) || (permit != null && permit != grant)) {
          _detach();
          value = const OxygenState();
          return;
        }
        final hardware = hello == null ? null : _hardware(hello);
        final verifiedSerial = serial ?? observed;
        final serialHash = verifiedSerial == null
            ? null
            : _digest([verifiedSerial]);
        final path = await _oxygenPath();
        if (!live()) return;
        if (!enroll && !await databaseExists(path)) {
          failed();
          return;
        }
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
          if (enroll) {
            if (!stillPaired(pair)) {
              failed(pairingIssue: true);
              return;
            }
            await archive.transaction((tx) async {
              final old = (await tx.query('permission')).singleOrNull;
              final preserve =
                  old != null &&
                  old['scope'] == stored &&
                  stored is String &&
                  owned(stored) &&
                  (old['hardware'] == null ||
                      hardware == null ||
                      old['hardware'] == hardware) &&
                  (old['serial_hash'] == null ||
                      serialHash == null ||
                      old['serial_hash'] == serialHash);
              if (!preserve) {
                await tx.delete('receipt');
              }
              await tx.delete('permission');
              await tx.insert('permission', {
                'scope': grant,
                'hardware': hardware ?? (preserve ? old['hardware'] : null),
                'serial_hash':
                    serialHash ?? (preserve ? old['serial_hash'] : null),
              });
            });
            if (!live() ||
                !stillPaired(pair) ||
                !await Prefs.setStringUncached(_choice, grant)) {
              failed();
              return;
            }
          }
          final permission = (await archive.query('permission')).singleOrNull;
          if (permission?['scope'] != grant ||
              (await Prefs.readStored([_choice]))[_choice] != grant) {
            failed();
            return;
          }
          if (!live()) return;
          final binding = permission?['hardware'] as String?;
          final boundSerial = permission?['serial_hash'] as String?;
          if ((binding != null && hardware != null && binding != hardware) ||
              (boundSerial != null &&
                  serialHash != null &&
                  boundSerial != serialHash) ||
              (!grant.startsWith(scope) &&
                  binding == null &&
                  source != null &&
                  (hello == null ||
                      !grant.endsWith(':${_legacyHardware(hello)}')))) {
            _detach();
            value = const OxygenState();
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
          ]);
          if (!live()) return;
          final saved = settings[oxygenSharingKey];
          _sharingFrom =
              !_stoppingShare &&
                  !_stopPending &&
                  settings['health_sync'] == true &&
                  saved is int &&
                  saved > 0 &&
                  saved == permission?['health_from']
              ? saved
              : null;
          if (!live()) return;
          _backgroundFrom = permission?['background_from'] == _sharingFrom
              ? _sharingFrom
              : null;
          if (share != null) {
            if (share &&
                (settings['health_sync'] != true ||
                    grant != sharingGrant ||
                    !stillPaired(pair))) {
              failed();
              return;
            }
            final from = share ? clock.now().millisecondsSinceEpoch : null;
            final updated = await archive.update('permission', {
              'health_from': from,
              'background_from': from,
            });
            final confirmed = (await archive.query('permission')).singleOrNull;
            if (updated != 1 ||
                confirmed?['scope'] != grant ||
                confirmed?['health_from'] != from ||
                confirmed?['background_from'] != from) {
              failed();
              return;
            }
            if (from != null &&
                (!live() ||
                    !stillPaired(pair) ||
                    !await Prefs.setIntAcked(oxygenSharingKey, from))) {
              await archive.update('permission', {
                'health_from': null,
                'background_from': null,
              });
              failed();
              return;
            }
            if (!live()) return;
            _sharingFrom = from;
            _backgroundFrom = from;
          }
          if (rows != null) {
            final committed = await snapshot!;
            if (!live()) return;
            if (requiredBackground != null &&
                requiredBackground != backgroundFrom) {
              return;
            }
            if (committed.isEmpty ||
                !await _bankReceipts(
                  archive,
                  rows,
                  committed,
                  () =>
                      live() &&
                      (requiredBackground == null ||
                          requiredBackground == backgroundFrom),
                  _sharingFrom,
                  requiredBackground,
                )) {
              if (live()) {
                value = const OxygenState(enabled: true, failed: true);
              }
              return;
            }
          }
          if (_engine.isBackgroundDrainer || !live() || request != _read) {
            return;
          }
          if (restoreOnly) {
            // A replacement can arrive before Home first loads the nights.
            if (!value.enabled) value = const OxygenState(enabled: true);
            return;
          }
          final cut = await LocalDb.getCursorInt(
            LocalDb.kDecodedPrunedBeforeCursor,
          );
          if (cut != null) {
            await archive.delete('receipt', where: 'end < ?', whereArgs: [cut]);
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
              (db) => _readNight(db, date, archive, _sharingFrom),
            );
            nights[date] = night;
            final due = night.retryUnix;
            if (due != null && (retry == null || due < retry)) retry = due;
          }
          if (!live() || request != _read) return;
          if (await LocalDb.storeIdentity() != store ||
              (await Prefs.readStored([_choice]))[_choice] != grant) {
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
