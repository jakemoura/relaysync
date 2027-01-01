import 'dart:async';

import 'package:flutter/services.dart';

/// Only ranges from this app's 1.x writer, never other Health sources.
/// The native query must answer for every requested type, even on a new
/// install: the local 1.x files can be gone while Health still has its data.
class LegacyIntervals {
  const LegacyIntervals._(this._ranges);
  static const empty = LegacyIntervals._({});
  final Map<String, List<(int, int)>> _ranges;

  /// An unavailable query is not evidence that the interval is empty.
  static Future<LegacyIntervals?> forMeasurement(
    MethodChannel channel, String type, DateTime start, DateTime end, Duration timeout,
  ) async {
    try {
      return await read(channel, {type}, start, end).timeout(timeout);
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    } on TimeoutException {
      return null;
    } on FormatException {
      return null;
    }
  }

  static Future<LegacyIntervals> read(
    MethodChannel channel,
    Set<String> types,
    DateTime start,
    DateTime end,
  ) async {
    if (types.isEmpty) return empty;
    final reply = await channel.invokeMapMethod<String, dynamic>('legacyIntervals', {
      'types': types.toList(),
      'start': start.millisecondsSinceEpoch,
      'end': end.millisecondsSinceEpoch,
    });
    final ranges = <String, List<(int, int)>>{};
    for (final type in types) {
      final rows = reply?[type];
      if (rows is! List) throw const FormatException('Missing prior writes');
      final sorted = <(int, int)>[];
      for (final row in rows) {
        if (row case [int from, int to] when to >= from) {
          // A point sample covers its timestamp, not the adjacent interval.
          sorted.add((from, to == from ? from + 1 : to));
        } else {
          throw const FormatException('Invalid prior write');
        }
      }
      sorted.sort((a, b) => a.$1.compareTo(b.$1));
      final merged = ranges[type] = <(int, int)>[];
      for (final interval in sorted) {
        if (merged.isEmpty || merged.last.$2 < interval.$1) {
          merged.add(interval);
        } else if (merged.last.$2 < interval.$2) {
          merged.last = (merged.last.$1, interval.$2);
        }
      }
    }
    return LegacyIntervals._(ranges);
  }

  bool overlaps(String type, DateTime start, DateTime end) {
    final spans = _ranges[type];
    if (spans == null || spans.isEmpty) return false;
    var low = 0;
    var high = spans.length;
    while (low < high) {
      final i = (low + high) ~/ 2;
      if (spans[i].$2 <= start.millisecondsSinceEpoch) {
        low = i + 1;
      } else {
        high = i;
      }
    }
    return low < spans.length && spans[low].$1 < end.millisecondsSinceEpoch;
  }
}
