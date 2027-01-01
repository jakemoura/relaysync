import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/adapters/_registry.dart';
import 'package:openstrap_edge/ble/adapters/host.dart';
import 'package:openstrap_edge/ble/adapters/whoop_gen4.dart';
import 'package:openstrap_edge/ble/ble_engine.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart';

const _base = 1780916150;
const _device = 'AA:BB:CC:DD:EE:01';

Uint8List _wire(List<int> inner) =>
    buildFrame(inner, profile: BandProfile.gen5);

class Gen5HistoryLink {
  Gen5HistoryLink({BleEngine? engine})
    : engine =
          engine ??
          BleEngine(
            relayHistoryChecks: true,
            onRecord: (_, _) async => fail('unbuffered record'),
            onState: (_) {},
          );
  final BleEngine engine;
  final commits = <String>[];
  final commands = <int>[];
  final acknowledgements = <(String, String?)>[];
  int page = 0;

  static Uint8List helloBody() => Uint8List(Gen5HelloInfo.semanticBodyLen)
    ..[0] = 1
    ..setAll(1, [0x34, 0x03, 0, 0])
    ..setAll(14, 'SYNTH5'.codeUnits)
    ..[49] = 1
    ..[87] = 82
    ..setAll(91, [50, 40, 1])
    ..setAll(98, [11, 1, 2]);

  // The revision-1 offsets deliberately look like another strap.
  static Uint8List shiftedHello() => helloBody()
    ..[0] = 3
    ..setAll(14, 'DECOY9'.codeUnits)
    ..[49] = 7
    ..[87] = 0
    ..setAll(91, [0, 0, 0]);

  Future<void> connect({
    String id = _device,
    bool hello = true,
    Uint8List? identity,
    String owner = LocalDb.kPrimaryDeviceId,
  }) async {
    final host = BandHost(
      adapter: WhoopFramedAdapter(engine, kWhoopGen5),
      deviceId: owner,
    );
    final commit = engine.onCommitBatch ?? host.commitNativeBatch;
    engine.debugInstallFakeLink(
      remoteId: id,
      band: BandProfile.gen5,
      listening: true,
      onCommit:
          (
            raws,
            samples,
            token, {
            archives,
            ecgRawPackets,
            deviceFamily,
          }) async {
            // debugInstallFakeLink bypasses the live _commitSinkFor wrapper.
            await commit(
              raws,
              samples,
              token,
              archives: archives,
              ecgRawPackets: ecgRawPackets,
              deviceFamily: deviceFamily ?? engine.linkDeviceFamily,
            );
            if (token != null) commits.add(token);
          },
      onWrite: (bytes) async {
        final cmd = parseFrame(bytes, profile: BandProfile.gen5)!;
        commands.add(cmd.opcode);
        final header = [PacketType.commandResponse, 1, cmd.opcode, cmd.seq, 1];
        if (cmd.opcode == Cmd.getHello) {
          engine.debugReceiveChunk(
            _wire([...header, ...(identity ?? helloBody())]),
            role: 'cmd_from',
          );
        } else if (cmd.opcode == Cmd.getBatteryLevel) {
          engine.debugReceiveChunk(_wire([...header, 80, 0]), role: 'cmd_from');
        } else if (cmd.opcode == Cmd.getClock) {
          final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
          final clock = Uint8List(12)..setAll(0, [...header, 1]);
          ByteData.sublistView(clock).setUint32(6, now, Endian.little);
          engine.debugReceiveChunk(_wire(clock), role: 'cmd_from');
        } else if (cmd.opcode == Cmd.historicalDataResult &&
            cmd.inner[3] == 1) {
          final echo = cmd.inner
              .skip(4)
              .map((b) => b.toRadixString(16).padLeft(2, '0'))
              .join();
          acknowledgements.add((echo, await LocalDb.getCursor('strap_trim')));
        }
        return true;
      },
    );
    engine.state.generation = 'gen5';
    if (hello) expect(await engine.debugReadGen5Hello(), isTrue);
  }

  void replayHello(Uint8List body) => engine.debugReceiveChunk(
    _wire([PacketType.commandResponse, 1, Cmd.getHello, 0, 1, ...body]),
    role: 'cmd_from',
  );

  void start() => engine.debugReceiveChunk(
    _wire([PacketType.metadata, 1, SyncMeta.historyStart]),
  );

  void end(int count) {
    final end = Uint8List(24)
      ..setAll(0, [PacketType.metadata, 2, SyncMeta.historyEnd]);
    ByteData.sublistView(end)
      ..setUint32(3, _base + 10000, Endian.little)
      ..setUint32(9, count, Endian.little)
      ..setUint32(13, ++page, Endian.little)
      ..setUint32(17, 24, Endian.little);
    engine.debugReceiveChunk(_wire(end));
  }

  void burst(List<Uint8List> rows, {int? expected}) {
    start();
    for (final row in rows) {
      final frame = _wire(row);
      engine.debugReceiveChunk(frame.sublist(0, 17));
      engine.debugReceiveChunk(frame.sublist(17));
    }
    end(expected ?? rows.length);
  }

  Future<void> settle() async {
    final watch = Stopwatch()..start();
    while (engine.offloadSnapshot['queue_draining'] == true) {
      if (watch.elapsed > const Duration(seconds: 8)) fail('drain stalled');
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
  }

  Future<void> complete() async {
    final complete = _wire([PacketType.metadata, 3, SyncMeta.historyComplete]);
    final before = commands.length;
    engine.debugReceiveChunk(complete);
    await settle();
    // A productive drain prompts Edge to poll again. Answer that request
    // with an empty backlog before the next sync.
    if (commands.skip(before).contains(Cmd.sendHistoricalData)) {
      engine.debugReceiveChunk(complete);
      await settle();
    }
    expect(
      engine.offloadActive,
      isFalse,
      reason:
          'requests=$commands owned=${engine.offloadSnapshot['history_task_owned']} '
          'ACKs=${acknowledgements.length} queue=${engine.offloadSnapshot['queued_frames']}',
    );
  }

  Future<void> sync(List<Uint8List> rows) async {
    engine.debugClaimHistoryTask();
    burst(rows);
    await complete();
  }
}
