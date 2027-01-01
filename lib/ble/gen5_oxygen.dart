part of 'ble_engine.dart';

// Session evidence, not a condition for saving a choice. Only revision 1
// has a known identity layout.
final class OxygenSource {
  OxygenSource._(Gen5HelloInfo? hello)
    : identity = hello?.helloRevision == 1 ? hello : null;

  final Gen5HelloInfo? identity;
}

abstract interface class OxygenReceiver {
  int? get backgroundFrom;
  void linkChanged();
  String? permit(OxygenSource source);
  Future<void> accepted(
    String permit,
    List<OxygenSecond> seconds,
    PrimaryHistoryProof proof,
    int? backgroundFrom,
  );
}

final class OxygenSecond {
  OxygenSecond._(RawRecord raw, Sample sample, OxygenSecond? earlier)
    : unix = sample.tsEpoch,
      index = sample.counter,
      ticks = sample.tsSubsec!,
      // SQLite retains the latest record's identity. A second still
      // contributes only its first percentage, never a later status byte.
      candidate =
          earlier != null &&
              (sample.spo2CandidateRaw == 0 ||
                  (earlier.candidate >= 70 && earlier.candidate <= 100))
          ? earlier.candidate
          : sample.spo2CandidateRaw!,
      _packet = earlier == null || earlier.index == sample.counter
          ? raw.hex
          : '${earlier._packet}:${raw.hex}';

  final int unix, index, ticks, candidate;
  final String _packet;

  static String fingerprint(Iterable<OxygenSecond> rows) => sha256
      .convert(ascii.encode(rows.map((r) => r._packet).join()))
      .toString();
}

extension OxygenLink on BleEngine {
  // An unsolicited repeat cannot grant identity or cancel an owned transfer.
  // Quarantine conflicting evidence until a correlated reply or a new session.
  void _observeOxygenHello(Gen5HelloInfo incoming) {
    final session = _session;
    if (session == null || !isConnected) return;
    final known = session.oxygenSource?.identity;
    if (incoming.helloRevision != 1) return;
    if (known != null &&
        known.serial == incoming.serial &&
        known.cpuHex == incoming.cpuHex &&
        known.opticalDiscriminator == incoming.opticalDiscriminator) {
      return;
    }
    session.oxygenSource = null;
    stopOxygenTransfer();
  }

  OxygenSource? oxygenSource(String remote) {
    final session = _session;
    if (session == null ||
        !session.connected ||
        session.closing ||
        !session.band.isGen5 ||
        remote.trim().isEmpty ||
        session.device.remoteId.str.toLowerCase() != remote.toLowerCase()) {
      return null;
    }
    return session.oxygenSource;
  }

  void stopOxygenTransfer() {
    _session?.oxygen?.discard();
    _session?.oxygen = null;
  }

  int _oxygenLosses(_Session s) => s.asm.values.fold(
    _frameRevRejectsTotal,
    (n, a) => n + a.lostFrames + a.resyncs,
  );

  void _startOxygenTransfer(_Session s) {
    if (!_relayHistoryChecks ||
        _drain?.supportsSafeTrim != true ||
        linkDeviceFamily != kWhoopGen5.id ||
        s.partialFrame) {
      return;
    }
    final receiver = oxygenReceiver;
    final source = s.oxygenSource;
    if (!identical(s, _session) || receiver == null || source == null) return;
    final background = _backgrounded || isBackgroundDrainer;
    if (background && receiver.backgroundFrom == null) return;
    final grant = receiver.permit(source);
    if (grant != null) {
      s.oxygen = _OxygenTransfer(
        receiver,
        grant,
        _oxygenLosses(s),
        background ? receiver.backgroundFrom : null,
      );
    }
  }
}

// No additional radio work. Only an owned, fully acknowledged
// transfer can contribute. The packet bytes never leave the reduction step.
final class _OxygenTransfer {
  _OxygenTransfer(this.receiver, this.grant, this.losses, this.backgroundFrom) {
    proof = PrimaryHistoryProof(kMinPlausibleUnix, end, onInvalidated: discard);
    expiry = Timer(const Duration(minutes: 15), discard);
  }
  final OxygenReceiver receiver;
  final String grant;
  final int losses;
  int? backgroundFrom;
  final end = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 900;
  final rows = <int, OxygenSecond>{};
  final indices = <int, String>{};
  late final PrimaryHistoryProof proof;
  late final Timer expiry;
  int expected = 0;
  bool open = false;

  void discard() {
    expiry.cancel();
    proof.close();
    rows.clear();
    indices.clear();
  }

  void begin() {
    if (open) discard();
    open = true;
  }

  void observe(
    Frame frame,
    RawRecord raw,
    Sample sample, {
    required bool owned,
  }) {
    if (!proof.current) return;
    final sec = sample.tsEpoch;
    final ticks = sample.tsSubsec;
    if (!open ||
        !owned ||
        !frame.decodable ||
        frame.truncated ||
        frame.inner.length != kGen5V18InnerLen ||
        frame.inner[1] != 18 ||
        sample.spo2CandidateRaw == null ||
        raw.counter != sample.counter ||
        ticks == null ||
        ticks < 0 ||
        ticks >= 32768 ||
        sec < kMinPlausibleUnix ||
        sec >= end ||
        (indices[sample.counter] ?? raw.hex) != raw.hex) {
      discard();
      return;
    }
    proof.expectRow(raw, sample);
    expected++;
    rows[sec] = OxygenSecond._(raw, sample, rows[sec]);
    indices[sample.counter] = raw.hex;
  }

  void acknowledged(bool exact) {
    if (!open || !exact) discard();
    open = false;
  }

  Future<void> finish(bool durable, int currentLosses) async {
    if (!proof.current ||
        !durable ||
        open ||
        expected != proof.confirmed ||
        rows.isEmpty ||
        losses != currentLosses) {
      discard();
      return;
    }
    expiry.cancel();
    final from = backgroundFrom;
    final eligible = rows.values
        .where((r) => from == null || r.unix * 1000 >= from)
        .toList();
    if (eligible.isEmpty || (from != null && receiver.backgroundFrom != from)) {
      discard();
      return;
    }
    await receiver.accepted(grant, eligible, proof, from);
  }
}
