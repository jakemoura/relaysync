import 'dart:convert';
import 'dart:typed_data';

import 'package:openstrap_protocol/openstrap_protocol.dart' as proto;

import '../compute/substrate.dart' show beatTimesMs;
import 'models.dart';

// Scoped by primary device, Gen5 V18 and the parent second in decoded_onehz.
// Store the record index, original ticks and declared slots in order. A null
// slot was rejected by the protocol. Never copy raw data or undeclared padding.
String v18HrvObservation(RawRecord raw, Sample sample, int sec) {
  final Uint8List bytes;
  try {
    bytes = proto.hexToBytes(raw.hex);
  } on FormatException {
    return '!';
  }
  if (!const proto.Gen5V18Decoder().matches(bytes)) return '!';
  final packet = proto.Gen5HistoricalHeader.tryParse(bytes);
  if (packet == null ||
      raw.packetType != proto.PacketType.historicalData ||
      bytes.first != raw.packetType ||
      sec != packet.unix ||
      sample.tsEpoch != sec ||
      raw.counter != packet.recordIndex ||
      sample.counter != packet.recordIndex ||
      sample.tsSubsec != packet.tsSubsec ||
      bytes[15] > 4) {
    return '!';
  }
  final data = ByteData.sublistView(bytes);
  final slots = <int?>[packet.recordIndex, packet.tsSubsec];
  var accepted = 0;
  for (var i = 0; i < bytes[15]; i++) {
    final rr = data.getInt16(16 + 2 * i, Endian.little);
    if (accepted < sample.rrIntervalsMs.length &&
        sample.rrIntervalsMs[accepted] == rr) {
      slots.add(rr);
      accepted++;
    } else {
      slots.add(null);
    }
  }
  return accepted == sample.rrIntervalsMs.length ? jsonEncode(slots) : '!';
}

typedef V18Beat = ({int rr, int anchor, bool pairStart, bool timed});
typedef V18Evidence = ({Map<int, V18Beat> beats, bool filtered});

/// Malformed or conflicting evidence is not a recoverable filtered slot.
/// A filtered parent still disqualifies the continuous minute.
V18Evidence? v18HrvBeats(
  String evidence,
  int sec,
  Object? counter,
  Object? ticks,
) {
  final beats = <int, V18Beat>{};
  final identities = <(int, int)>{};
  var filtered = false;
  for (final line in evidence.split('\n')) {
    if (line == '!') return null;
    final Object? observation;
    try {
      observation = jsonDecode(line);
    } on FormatException {
      return null;
    }
    if (observation is! List ||
        observation.length < 2 ||
        observation.length > 6 ||
        !observation.skip(2).every((v) => v == null || v is int)) {
      return null;
    }
    final index = observation[0], tick = observation[1];
    // Exact repeats were deduplicated at ingestion. A second version of
    // this identity is disputed even if its beat endpoints did not change.
    if (index is! int || tick is! int ||
        index < 0 ||
        index > 0xffffffff ||
        tick < 0 ||
        tick >= 32768 ||
        !identities.add((index, tick))) {
      return null;
    }
    // Match the decoder's compacted rows, but only the uninterrupted suffix
    // after the last rejected slot can be placed from the packet's end tick.
    final slots = observation.sublist(2);
    final rejected = slots.lastIndexOf(null);
    if (rejected >= 0) filtered = true;
    final rr = slots.whereType<int>().toList();
    final timedCount = slots.length - rejected - 1;
    final ends = beatTimesMs(sec, tick, rr);
    for (var i = 0; i < rr.length; i++) {
      final end = ends[i];
      if (end == null || beats.containsKey(end)) return null;
      beats[end] = (
        rr: rr[i],
        anchor: ends.last!,
        pairStart: rr.length == 2 && i == 0,
        timed: i >= rr.length - timedCount,
      );
    }
  }
  if (counter is! int ||
      ticks is! int ||
      !identities.contains((counter, ticks))) {
    return null;
  }
  return (beats: beats, filtered: filtered);
}
