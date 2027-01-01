import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_analytics/onehz.dart' as ana;
import 'package:openstrap_edge/compute/periodic_hrv.dart';
import 'package:openstrap_edge/compute/relay_recovery_hrv.dart';

final _noon = DateTime.utc(2026, 7, 1, 12).millisecondsSinceEpoch;
const _block = 300000;
const _minute = 60000;
const _wave = [960, 960, 1000, 1040, 1040, 1000];
const _high = [700, 700, 1000, 1300, 1300, 1000];

HrvBeat _beat(
  int end,
  int rr, {
  String family = 'gen5',
  String id = '',
  String? source,
}) => (endMs: end, rrMs: rr, deviceId: id, source: source, family: family);

List<HrvBeat> _run(
  int from, {
  List<int> wave = _wave,
  int count = 60,
  String family = 'gen5',
}) {
  var t = from;
  return [
    for (var i = 0; i < count; i++)
      _beat(t += wave[i % wave.length], wave[i % wave.length], family: family),
  ];
}

HrvMotion _vector(
  int sec, {
  String family = 'gen5',
  String id = '',
  String? source,
  bool worn = true,
  double x = 0,
  double z = 1.03,
}) => (
  sec: sec,
  ax: x,
  ay: 0.0,
  az: z,
  worn: worn,
  deviceId: id,
  source: source,
  family: family,
);

List<HrvMotion> _quiet(int block, {String family = 'gen5'}) => [
  for (var s = 106; s < 180; s++) _vector(block ~/ 1000 + s, family: family),
];

List<PeriodicHrvSample> _samples(
  List<HrvBeat> beats, {
  List<HrvMotion>? motion,
  int? edge,
}) => periodicHrv(
  beats: beats,
  motion: motion ?? _quiet(_noon),
  closedThroughMs: edge ?? _noon + _block,
);

void main() {
  final start = _noon + 120000;
  final valid = _run(start);
  final motion = _quiet(_noon);

  test(
    'every second-aligned start including both block edges is reachable',
    () {
      for (var s = 0; s <= 240; s++) {
        final from = _noon + s * 1000;
        final vectors = _quiet(from - 120000);
        final beats = _run(from);
        final sample = _samples(beats, motion: vectors).single;
        expect((sample.startMs, sample.endMs), (from, from + _minute));
        expect(_samples(beats, motion: vectors.skip(1).toList()), isEmpty);
      }
    },
  );

  test('equal time ties use earlier support, never the larger statistic', () {
    final earlier = start - 80000, later = start + 80000;
    final vectors = [..._quiet(earlier - 120000), ..._quiet(later - 120000)];
    for (final wave in [_wave, _high]) {
      final other = wave == _wave ? _high : _wave;
      final beats = [..._run(earlier, wave: wave), ..._run(later, wave: other)];
      expect(_samples(beats, motion: vectors).single.startMs, earlier);
      expect(
        periodicHrv(
          beats: beats,
          motion: vectors,
          closedThroughMs: _noon + _block,
          pinnedStarts: {_noon: later},
        ).single.startMs,
        later,
      );
    }
  });

  test('rapid clean beats qualify at rest but not in motion or with a gap', () {
    final fast = _run(start, wave: [380, 380, 400, 420, 420, 400], count: 150);
    final sample = _samples(fast).single;
    expect(sample.sdnnMs, closeTo(math.sqrt(100 * 400 / 149), 1e-10));
    expect(sample.rmssdMs, closeTo(math.sqrt(99 * 400 / 149), 1e-10));
    final active = [
      for (final row in motion) _vector(row.sec, x: row.sec.isEven ? 0.3 : 0),
    ];
    expect(_samples(fast, motion: active), isEmpty);
    expect(_samples([...fast]..removeAt(75)), isEmpty);
  });

  test(
    'prefer complete stillness, then isolated motion without moving a pin',
    () {
      final alternative = start + 90000;
      final beats = [...valid, ..._run(alternative, wave: _high)];
      for (final amplitude in [.025, .032, .04]) {
        final mild = [...motion]..[40] = _vector(motion[40].sec, x: amplitude);
        final both = [...mild, ..._quiet(alternative - 120000)];
        expect(_samples(beats, motion: both).single.startMs, alternative);
        expect(_samples(valid, motion: mild), _samples(valid));
        expect(
          periodicHrv(
            beats: beats,
            motion: both,
            closedThroughMs: _noon + _block,
            pinnedStarts: {_noon: start},
          ),
          _samples(valid),
        );
        expect(_samples([...valid]..removeAt(25), motion: mild), isEmpty);
        final shifted = [...valid]
          ..[25] = _beat(valid[25].endMs + 1, valid[25].rrMs);
        expect(_samples(shifted), isNotEmpty);
        expect(_samples(shifted, motion: mild), isEmpty);
        final badEdge = [_beat(start, 1000), ...valid]
          ..[1] = _beat(valid.first.endMs, valid.first.rrMs - 1);
        expect(_samples(badEdge), isNotEmpty);
        expect(_samples(badEdge, motion: mild), isEmpty);
        expect(_samples(valid, motion: [...mild]..removeAt(41)), isEmpty);
        expect(
          _samples(
            valid,
            motion: [...mild]
              ..[40] = _vector(motion[40].sec, x: amplitude, worn: false),
          ),
          isEmpty,
        );
      }
      for (final indices in const [
        [40, 41],
        [40, 44],
        [40, 54],
        [14],
        [73],
      ]) {
        final repeated = [...motion];
        for (final i in indices) {
          repeated[i] = _vector(motion[i].sec, x: .035);
        }
        expect(_samples(valid, motion: repeated), isEmpty);
      }
      expect(
        _samples(
          valid,
          motion: [...motion]..[40] = _vector(motion[40].sec, x: .08),
        ),
        isEmpty,
      );
    },
  );

  bool supportsFiveMinutes(List<HrvBeat> beats) => supportedBeatWindow(
    [for (final b in beats) b.rrMs.toDouble()],
    [for (final b in beats) b.endMs.toDouble()],
    0,
    beats.length,
    _block,
  );

  test(
    'one quiet minute supports two distinct unrounded statistics, not five minutes',
    () {
      for (final family in ['gen4', 'gen5']) {
        final beats = _run(start, family: family);
        final sample = _samples(
          beats,
          motion: _quiet(_noon, family: family),
        ).single;
        expect((sample.startMs, sample.endMs), (start, start + _minute));
        // Ten cycles: 40 deviations of +/-40 from 1000, but only 39
        // nonzero differences (the first cycle has no predecessor).
        expect(sample.rmssdMs, closeTo(math.sqrt(39 * 1600 / 59), 1e-10));
        expect(sample.sdnnMs, closeTo(math.sqrt(40 * 1600 / 59), 1e-10));
        expect(supportsFiveMinutes(beats), isFalse);
      }
    },
  );

  test('high clean variability is not capped or clipped to chart limits', () {
    final sample = _samples(_run(start, wave: _high)).single;
    expect(sample.rmssdMs, closeTo(math.sqrt(39 * 90000 / 59), 1e-10));
    expect(sample.sdnnMs, closeTo(math.sqrt(40 * 90000 / 59), 1e-10));
    // A similarly large waveform that Edge flags is not a clean control.
    final flagged = _run(start, wave: [1000, 1260, 1000, 740]);
    final cleaned = ana.correctRr([for (final b in flagged) b.rrMs.toDouble()]);
    expect(cleaned.correctedCount + cleaned.droppedCount, isPositive);
    expect(_samples(flagged), isEmpty);
  });

  test('closed once, replay stable; no reselection on late or louder data', () {
    final loud = _run(_noon, wave: _high, count: 120);
    final tail = _run(start + _minute, count: 119);
    final complete = [...loud, ...valid, ...tail];
    expect(supportsFiveMinutes(complete), isTrue);
    expect(_samples(complete, edge: _noon + _block - 1), isEmpty);
    expect(_samples([...loud, ...tail]), isEmpty);
    final expected = _samples(valid);
    expect(expected, hasLength(1));
    expect(_samples(complete), expected);
    expect(_samples(complete, edge: _noon + 3 * _block), expected);
    final revised = [...loud, ..._run(start, wave: _high), ...tail];
    final sample = _samples(revised).single;
    expect(sample.startMs, expected.single.startMs);
    expect(sample.endMs, expected.single.endMs);
    expect(sample.rmssdMs, greaterThan(expected.single.rmssdMs!));
  });

  test(
    'whole intervals only, on the original clock despite small placement drift',
    () {
      final shifted = _run(start - 10, count: 61);
      final interior = shifted.sublist(1, 60);
      expect(_samples(interior), isEmpty);
      final sample = _samples(shifted).single;
      final whole = ana.hrvTime([
        for (final b in interior) b.rrMs.toDouble(),
      ]).value!;
      expect(sample.sdnnMs, whole.sdnn);
      expect(sample.rmssdMs, whole.rmssd);
      final placed = [
        for (var i = 0; i < valid.length; i++)
          _beat(start + (i + 1) * 1000, valid[i].rrMs),
      ];
      expect(_samples(placed).single, _samples(valid).single);
      // Multiple distinct endpoints in one second are not replays.
      final faster = _run(
        start,
        wave: [480, 480, 500, 520, 520, 500],
        count: 120,
      );
      expect(
        _samples(faster).single.rmssdMs,
        closeTo(math.sqrt(79 * 400 / 119), 1e-10),
      );
    },
  );

  test(
    'longer measured partials prove coverage without entering the sample',
    () {
      for (final left in [true, false]) {
        final wave = left
            ? [1000, 960, 960, 1000, 1040, 1040]
            : [1000, 1040, 1040, 1000, 960, 960];
        List<HrvBeat> phased(int overlap) => _run(
          start - (left ? 1000 - overlap : overlap),
          wave: wave,
          count: 61,
        );
        // The same 59 whole intervals, regardless of the phase of the two
        // 1000 ms edge intervals relative to the shorter 960 ms neighbour.
        final reference = _samples(phased(959)).single;
        for (final overlap in [960, 961, 999]) {
          final beats = phased(overlap);
          expect(_samples(beats).single, reference);
          expect(_samples([...beats]..removeAt(left ? 0 : 60)), isEmpty);
        }
      }
    },
  );

  test('an exposed edge can hide a shorter first or last interval', () {
    for (final wave in [
      [920, 960, 1040, 1080, 1040, 960],
      [960, 1040, 1080, 1040, 960, 920],
    ]) {
      final complete = _run(start, wave: wave);
      expect(_samples(complete), hasLength(1));
      expect(_samples(complete.sublist(1)), isEmpty);
      expect(_samples(complete.sublist(0, 59)), isEmpty);
    }
  });

  test(
    'outside anchors expose missing edge intervals and a replay across start',
    () {
      const wave = [920, 960, 1040, 1080, 1040, 960];
      final measured = _run(start, wave: wave);
      final anchored = [
        _beat(start, 960),
        ...measured,
        _beat(start + _minute + 920, 920),
      ];
      expect(_samples(anchored).single, _samples(measured).single);
      // Both 1880 ms gaps leave less than one neighbouring RR uncovered.
      for (final i in [1, measured.length]) {
        expect(_samples([...anchored]..removeAt(i)), isEmpty);
      }
      expect(
        _samples([...anchored]..insert(1, _beat(start + 1, 960))),
        isEmpty,
      );
      // A gap wholly outside a complete minute is not a dropout in it.
      expect(
        _samples([
          _beat(start - 10000, 960),
          ...measured,
          _beat(start + _minute + 10000, 920),
        ]).single,
        _samples(measured).single,
      );
    },
  );

  test(
    'day, midnight and both DST seams use absolute non-overlapping blocks',
    () {
      for (final boundary in [
        '2026-07-01T12:00:00Z',
        '2026-07-02T00:00:00-07:00',
        '2026-03-08T03:00:00-07:00',
        '2026-11-01T01:00:00-08:00',
      ]) {
        final t = DateTime.parse(boundary).millisecondsSinceEpoch;
        final blocks = [t - _block, t, t + _block];
        final beats = [for (final b in blocks) ..._run(b + 120000)];
        final vectors = [for (final b in blocks) ..._quiet(b)];
        final samples = _samples(beats, motion: vectors, edge: t + 2 * _block);
        expect(samples.map((p) => (p.startMs, p.endMs)), [
          for (final b in blocks) (b + 120000, b + 180000),
        ]);
        expect(_samples(beats, motion: vectors, edge: t), [samples.first]);
        expect(
          _samples(
            beats.sublist(60),
            motion: vectors.sublist(74),
            edge: t + 2 * _block,
          ),
          samples.skip(1),
        );
      }
    },
  );

  test('every second needs actual motion and wear, including warm-up', () {
    expect(_samples(valid, motion: []), isEmpty);
    for (final index in [0, 13, 14, 33, 73]) {
      final sec = motion[index].sec;
      for (final change in [
        <HrvMotion>[],
        [motion[index], motion[index]],
        [_vector(sec, worn: false)],
        [_vector(sec, z: 0)],
        [_vector(sec, z: double.nan)],
        [_vector(sec, x: double.infinity)],
        [_vector(sec, z: 5)],
      ]) {
        final altered = [...motion]..replaceRange(index, index + 1, change);
        expect(_samples(valid, motion: altered), isEmpty);
      }
    }
    for (final i in [14, 48, 73]) {
      // A rotation at constant magnitude is still motion.
      final moving = [...motion]..[i] = _vector(motion[i].sec, x: 1.03, z: 0);
      expect(_samples(valid, motion: moving), isEmpty);
    }
    expect(_samples(valid, motion: _quiet(_noon + 1000)), isEmpty);
    expect(_samples(valid, motion: motion.reversed.toList()), isEmpty);
  });

  test('unrelated conflicts cannot erase a supported minute', () {
    final before = _beat(start - 30000, 960);
    final after = _beat(start + 90000, 960, family: 'gen4');
    final complete = [...valid];
    expect(_samples([before, before, ...complete, after]), _samples(valid));
    for (final duplicate in [
      _beat(start, 960),
      _beat(start + _minute + 960, 960),
    ]) {
      final rows = duplicate.endMs == start
          ? [duplicate, duplicate, ...complete]
          : [...complete, duplicate, duplicate];
      expect(_samples(rows), isEmpty);
    }
  });

  test('unknown, mixed, imported and secondary sources never contribute', () {
    final b = valid[20], s = motion[30].sec;
    for (final bad in [
      _beat(b.endMs, b.rrMs, family: 'gen4'),
      _beat(b.endMs, b.rrMs, id: 'secondary'),
      _beat(b.endMs, b.rrMs, source: 'import'),
    ]) {
      expect(_samples([...valid]..[20] = bad), isEmpty);
    }
    for (final bad in [
      _vector(s, family: 'gen4'),
      _vector(s, id: 'secondary'),
      _vector(s, source: 'import'),
    ]) {
      expect(_samples(valid, motion: [...motion]..[30] = bad), isEmpty);
    }
    expect(
      _samples(
        _run(start, family: 'unknown'),
        motion: _quiet(_noon, family: 'unknown'),
      ),
      isEmpty,
    );
  });

  test(
    'dropouts, clock resets, repeated and over-banked beats fail closed',
    () {
      final t = valid[25].endMs;
      for (final bad in [
        <HrvBeat>[],
        valid.take(30).toList(),
        valid.take(55).toList(),
        valid.skip(3).toList(),
        [...valid]..removeAt(30),
        [...valid]..insert(26, valid[25]),
        [...valid]..insert(26, _beat(t + 1, 1000)),
        [_beat(valid.first.endMs - 1, 1000), ...valid],
        [...valid, _beat(valid.last.endMs + 1, 1000)],
        [...valid]..[25] = _beat(t - 1200, 960),
        [
          for (final b in valid) ...[b, b],
        ],
        [
          for (var i = 0; i < 64; i++)
            _beat(start + (i + 1) * 930, _wave[i % 6]),
        ],
      ]) {
        expect(_samples(bad), isEmpty);
      }
      // Invalid evidence in one closed block must not erase a clean neighbour.
      final next = _noon + _block;
      final samples = _samples(
        [...valid, valid.last, ..._run(start + _block)],
        edge: next + _block,
        motion: [...motion, ..._quiet(next)],
      );
      expect(samples.single.startMs, start + _block);
    },
  );

  test('a missing interval breaks both measures before metric selection', () {
    // Sixty otherwise paired intervals span 59.7 s. Keep the recorded
    // endpoints after a missing 300 ms beat, including split clock error.
    final body = _run(start, wave: [for (final rr in _wave) rr - 5]);
    for (final offsets in [
      [30],
      [20, 40],
      [0, 1],
      [59, 60],
      [0, 60],
    ]) {
      final missing = [
        for (final (i, b) in body.indexed)
          _beat(
            b.endMs +
                offsets.where((at) => i >= at).length * (300 ~/ offsets.length),
            b.rrMs,
          ),
      ];
      expect(_samples(missing), isEmpty);
      expect(
        _samples([
          _beat(start, 995),
          ...missing,
          _beat(start + _minute + 955, 955),
        ]),
        isEmpty,
      );
    }
  });

  test('a trailing sliver counts unless a measured beat covers it', () {
    final body = _run(start, wave: [for (final rr in _wave) rr - 5]);
    for (final gap in [249, 250, 251]) {
      for (final split in [false, true]) {
        final rows = <HrvBeat>[];
        for (final (i, b) in body.indexed) {
          final offset = i < 20
              ? 0
              : split && i < 40
              ? gap ~/ 2
              : gap;
          rows.add(_beat(b.endMs + offset, b.rrMs));
        }
        expect(start + _minute - rows.last.endMs, 300 - gap);
        expect(_samples(rows), isEmpty);
        rows.add(_beat(rows.last.endMs + 1000, 1000));
        expect(_samples(rows), hasLength(gap < 250 ? 1 : 0));
      }
    }
  });

  test('both crossings and the interior share one missing-time limit', () {
    final body = _run(start + 350, count: 59);
    for (final left in [true, false]) {
      for (final gap in [0, 249, 250, 251, 300]) {
        final rows = [
          _beat(start + 350, 1000),
          for (final (i, b) in body.indexed)
            _beat(
              b.endMs +
                  (left ? (i == 0 ? gap ~/ 2 : gap) : (i == 58 ? gap ~/ 2 : 0)),
              b.rrMs,
            ),
          _beat(start + 60350 + gap, 1000),
        ];
        final sample = _samples(rows);
        if (gap < 250) {
          final whole = ana.hrvTime([
            for (final b in body) b.rrMs.toDouble(),
          ]).value!;
          expect(sample.single.sdnnMs, whole.sdnn);
          expect(sample.single.rmssdMs, whole.rmssd);
        } else {
          expect(sample, isEmpty);
        }
      }
    }
  });

  test('overlap cannot cancel two shorter holes on the beat clock', () {
    for (final shift in [-150, 150]) {
      final rows = [...valid];
      for (final i in [10, 40]) {
        rows[i] = _beat(valid[i].endMs + shift, valid[i].rrMs);
      }
      expect(_samples(rows), isEmpty);
    }
    // A regular timestamp grid alone cannot justify a missing interval
    // or large clock excursions that happen to balance at the end.
    for (final rows in [
      [for (final b in valid) b.rrMs - 5],
      [for (var i = 0; i < 60; i++) valid[i].rrMs + (i < 30 ? -10 : 10)],
    ]) {
      expect(
        _samples([
          for (final (i, rr) in rows.indexed) _beat(start + (i + 1) * 1000, rr),
        ]),
        isEmpty,
      );
    }
  });

  test('a missing difference verdict does not reject supported SDNN', () {
    final slow = _run(start, wave: [1990, 2000, 2000], count: 30);
    final sample = _samples(slow).single;
    expect(sample.sdnnMs, closeTo(math.sqrt(2000 / 87), 1e-10));
    expect(sample.rmssdMs, isNull);
    expect(_samples(slow.sublist(1)), isEmpty);
  });

  test('a partial centre cannot displace a supported pair or move a pin', () {
    final later = start + 80000;
    final beats = [
      ..._run(start, wave: [970, 1030]),
      ..._run(later),
    ];
    final vectors = [...motion, ..._quiet(later - 120000)];
    List<PeriodicHrvSample> select({
      bool pinned = false,
      bool sdnn = true,
      bool rmssd = true,
    }) => periodicHrv(
      beats: beats,
      motion: vectors,
      closedThroughMs: _noon + _block,
      sdnnFromMs: sdnn ? 0 : null,
      rmssdFromMs: rmssd ? 0 : null,
      pinnedStarts: pinned ? {_noon: start} : {},
    );
    expect(select().single.startMs, later);
    expect(select(sdnn: false).single.startMs, later);
    expect(select(rmssd: false).single.startMs, start);
    expect(select(pinned: true, sdnn: false), isEmpty);
    final fixed = select(pinned: true).single;
    expect(fixed.startMs, start);
    expect(fixed.sdnnMs, closeTo(math.sqrt(60 * 900 / 59), 1e-10));
    expect(fixed.rmssdMs, isNull);
  });

  test(
    'a spline repair, rejected run or flat signal cannot become an export',
    () {
      for (final bad in [
        _run(start, wave: [1000]),
        _run(start, wave: [1940, 1980, 2000, 1980], count: 30),
        for (final n in [1, 2])
          _run(
            start,
            wave: [
              for (var i = 0; i < 60; i++)
                if (i >= 22 && i < 22 + n) 600 else _wave[i % 6],
            ],
          ),
      ]) {
        expect(_samples(bad), isEmpty);
      }
    },
  );
}
