import 'package:openstrap_edge/data/db.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<void> recordHrvBlock(
  int from, {
  String id = '',
  String? source,
  bool timed = true,
  bool motion = true,
  int meanRrMs = 1000,
  int spread = 40,
  List<int>? intervals,
}) async {
  const block = 300000;
  final batch = (await LocalDb.instance).batch();
  for (var i = 0; i < 300; i++) {
    final sec = from ~/ 1000 + i;
    batch.insert('decoded_onehz', {
      'device_id': id,
      'source': source,
      'device_family': 'gen5',
      'ts_ms': sec * 1000,
      'rec_ts': sec,
      'counter': i,
      'hr': 60000 ~/ meanRrMs,
      if (motion) ...{'ax': 0.01, 'ay': 0.02, 'az': 1.0},
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }
  final wave = intervals ?? [
    meanRrMs - spread,
    meanRrMs - spread,
    meanRrMs,
    meanRrMs + spread,
    meanRrMs + spread,
    meanRrMs,
  ];
  var end = from;
  var parent = -1;
  var index = 0;
  for (var i = 0; end < from + block; i++) {
    final rr = wave[i % wave.length];
    end += rr;
    if (end >= from + block) break;
    final sec = end ~/ 1000;
    index = sec == parent ? index + 1 : 0;
    parent = sec;
    batch.insert('decoded_rr', {
      'device_id': id,
      'source': source,
      'device_family': 'gen5',
      'ts_ms': sec * 1000,
      'rec_ts': sec,
      'beat_index': index,
      'rr_ts_ms': sec * 1000,
      'rr_ms': rr,
      'beat_ts_ms': timed ? end : null,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }
  await batch.commit(noResult: true);
}
