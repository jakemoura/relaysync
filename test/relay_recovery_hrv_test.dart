import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/night_rr_state.dart';
import 'package:openstrap_edge/compute/onehz_pipeline.dart';
import 'package:openstrap_edge/compute/relay_recovery_hrv.dart';
import 'package:openstrap_edge/health/health_export.dart';

const onset = 1786700100;

void main() {
  final beats = <double>[
    for (var i = 0; i < 900; i++)
      1000 + (i < 300 ? 20 : 60) * math.sin(i * math.pi / 3),
  ];
  final times = [for (var i = 0; i < beats.length; i++) (onset + i) * 1000.0];
  final light = List.filled(300, 'light');
  final deep = List.filled(300, 'deep');
  final wake = List.filled(300, 'wake');

  double? estimate(List<String> stages) => recoveryRmssd(
    beats,
    times,
    startSec: onset,
    endSec: onset + stages.length,
    stages: stages,
  ).value?.rmssd;

  test('overlap steps every 30 seconds, never including a partial window', () {
    final result = recoveryRmssd(
      beats,
      times,
      startSec: onset,
      endSec: onset + 389,
      stages: List.filled(389, 'light'),
    );
    expect(result.value?.windows, 3);
  });

  test('wake and unobserved gaps never join the two sleep periods', () {
    final low = estimate([...light, ...wake, ...wake])!;
    final high = estimate([...wake, ...wake, ...light])!;
    final both = estimate([...light, ...wake, ...light])!;
    expect(high, greaterThan(low));
    expect(both, greaterThan((low + high) / 2));
    expect(estimate([...deep, ...wake, ...light]), lessThan(both));
    expect(estimate([...light, ...wake, ...deep]), greaterThan(both));
    expect(
      estimate([...light, ...List.filled(300, 'unobserved'), ...light]),
      both,
    );
    expect(estimate([...wake, ...wake, ...wake]), isNull);
  });

  test('an overcounted stream cannot gain a recovery reading by weighting', () {
    final result = recoveryRmssd(
      [
        for (final v in beats) ...[v, v],
      ],
      [
        for (final t in times) ...[t, t],
      ],
      startSec: onset,
      endSec: onset + 900,
      stages: List.filled(900, 'deep'),
    );
    expect(result.present, isFalse);
  });

  test('one short burst cannot supply overlapping five-minute windows', () {
    final rr = beats.sublist(270, 291);
    final ts = times.sublist(270, 291);
    expect(
      recoveryRmssd(
        rr,
        ts,
        startSec: onset,
        endSec: onset + 600,
        stages: [...light, ...light],
      ).present,
      isFalse,
    );
    expect(sleepSdnnIndex(rr, ts), isNull);
  });

  test('local copies cannot turn missing beat time into a full window', () {
    for (final seconds in [60, 300]) {
      final indices = [
        for (var i = 0; i < seconds; i++)
          if (i == 0 || i > (seconds ~/ 10 + 1) * 6 || i % 6 != 0) ...[
            i,
            if (i >= seconds - 10 && i < seconds - 5) i,
          ],
      ];
      final rr = List.filled(indices.length, 1000.0);
      final ts = [for (final i in indices) times[i]];
      expect(
        supportedBeatWindow(rr, ts, 0, rr.length, seconds * 1000),
        isFalse,
      );
    }
  });

  test(
    'a burst spanning a boundary invalidates both sides but not neighbors',
    () {
      for (final seconds in [60, 300]) {
        final indices = [
          for (var i = 0; i < 4 * seconds; i++) ...[
            i,
            if (i == 2 * seconds - 1 || i == 2 * seconds) i,
          ],
        ];
        final rr = List.filled(indices.length, 1000.0);
        final ts = [for (final i in indices) i * 1000.0];
        final edges = [0, seconds, 2 * seconds + 1, 3 * seconds + 2, rr.length];
        expect(
          [
            for (var i = 0; i < 4; i++)
              supportedBeatWindow(
                rr,
                ts,
                edges[i],
                edges[i + 1],
                seconds * 1000,
              ),
          ],
          [true, false, false, true],
        );
      }
    },
  );

  test(
    'rounded beats next to a burst keep the same support as precise beats',
    () {
      for (final phase in [1, 250, 500, 779]) {
        for (final first in [298, 299, 300]) {
          final rr = <double>[], exact = <double>[];
          var t = -phase;
          for (var i = 0; i < 750; i++) {
            final interval = const [780, 780, 800, 820, 820][i % 5];
            t += interval;
            final copy = t ~/ 1000 == first || t ~/ 1000 == first + 1;
            rr.add(interval.toDouble());
            exact.add(t.toDouble());
            if (copy) {
              rr.add(rr.last);
              exact.add(exact.last);
            }
          }
          for (final ts in [
            exact,
            [for (final t in exact) t ~/ 1000 * 1000.0],
          ]) {
            final mask = overcountedBeats(rr, ts);
            final flagged = {
              for (var i = 0; i < mask.length; i++)
                if (mask[i] != 0) ts[i] ~/ 300000,
            };
            expect(flagged, {first ~/ 300, (first + 1) ~/ 300});
          }
        }
      }
    },
  );

  test('legitimate beats can share both a second and an interval', () {
    final rr = [
      for (var i = 0; i < 75; i++) ...[780.0, 780.0, 800.0, 820.0, 820.0],
    ];
    var t = -1.0;
    final ts = [for (final v in rr) ((t += v) ~/ 1000) * 1000.0];
    expect(sleepSdnnIndex(rr, ts), isPositive);
    expect(
      recoveryRmssd(
        rr,
        [for (final stamp in ts) onset * 1000.0 + stamp],
        startSec: onset,
        endSec: onset + 300,
        stages: deep,
      ).value?.windows,
      1,
    );
  });

  test('dropouts and locally doubled beats cannot produce Apple SDNN', () {
    final stages = List.filled(1200, 'deep');
    final split = <double>[
      for (var i = 0; i < 1200; i++)
        if (i % 60 < 12 || i % 60 >= 48) i * 1000.0,
    ];
    final doubled = <double>[
      for (var i = 0; i < 600; i++) ...[i * 1000.0, i * 1000.0],
      1200000,
    ];
    for (final ts in [split, doubled]) {
      final rr = [for (final t in ts) t % 60000 < 30000 ? 960.0 : 1040.0];
      expect(
        quietSleepSdnn(
          rr,
          ts,
          originMs: onset * 1000.0,
          startSec: onset,
          endSec: onset + 1200,
          stages: stages,
        ),
        isNull,
      );
      expect(sleepSdnnIndex(rr, ts), isNull);
    }
  });

  test(
    'both strap generations keep wake out of deep sleep on a drifting clock',
    () {
      const duration = 1500;
      final seconds = List.generate(duration, (i) => onset + i);
      final hr = List.filled(duration, 63);
      final clock = [for (final t in seconds) t * 1000.0];
      final stages = [...List.filled(1200, 'deep'), ...wake];
      for (final family in ['gen4', 'gen5']) {
        Map scalars(int wakeAmplitude) {
          final rr = [
            for (var i = 0; i < duration; i++)
              950 + (i < 1200 ? 8 : wakeAmplitude) * math.sin(i * math.pi / 3),
          ];
          final input = DayBundleInput(
            date: '2026-08-14',
            dayTsSec: seconds,
            dayHr: hr,
            sleepTsSec: seconds,
            sleepHr: hr,
            sleepRrMs: rr,
            sleepRrTsMs: clock,
            sleepSkinTemp: List.filled(duration, 0),
            sleepJson: const {'tst_sec': 1200},
            hypnoStages: stages,
            sleepOnsetSec: onset,
            sleepOffsetSec: onset + duration,
            profile: const {},
            deviceFamily: family,
          );
          return deriveDayBundle(input.toJson())['scalars'] as Map;
        }

        final low = scalars(8), high = scalars(80);
        expect(low['sdnn_quiet'], closeTo(8 * math.sqrt(30 / 59), 1e-8));
        expect(high['sdnn_quiet'], low['sdnn_quiet']);
        expect(low['rmssd'], isPositive);
        expect(high['rmssd'], low['rmssd']);
      }
    },
  );

  test(
    'batch and retained corrections preserve source times after dropped beats',
    () {
      final rr = [...beats]..fillRange(300, 335, 3000);
      final batch = nightRrBatch(rr, times);
      final state = NightRrState();
      state.correct(
        rr.sublist(0, 400),
        times.sublist(0, 400),
        day: '2026-08-14',
        onsetSec: onset,
      );
      final streamed = state.correct(
        rr,
        times,
        day: '2026-08-14',
        onsetSec: onset,
      );
      expect(batch.droppedCount, greaterThanOrEqualTo(35));
      final stamps = nightBeatTimes(batch, rr, times);
      expect(stamps, hasLength(batch.nn.length));
      expect(stamps, isNot(contains(times[315])));
      expect(stamps.last, times.last);
      expect(nightBeatTimes(streamed, rr, times), stamps);
    },
  );

  test('quiet SDNN resists baseline drift and does not replace RMSSD', () {
    const seconds = 1500;
    final intervals = [
      for (var i = 0; i < seconds; i++)
        900.0 + (i ~/ 60 % 5) * 40 + (i.isOdd ? 30 : -30),
    ];
    final clock = [for (var i = 0; i < seconds; i++) i * 1000.0];
    final stages = List.filled(seconds, 'deep')
      ..fillRange(1200, seconds, 'rem');
    double? quiet() => quietSleepSdnn(
      intervals,
      clock,
      originMs: onset * 1000.0,
      startSec: onset,
      endSec: onset + seconds,
      stages: stages,
    );
    final index = sleepSdnnIndex(intervals, clock);
    final scalars = {
      'sdnn_window': index,
      'sdnn_quiet': quiet(),
      'rmssd': 42.0,
    };
    final bundle = {'scalars': scalars};
    expect(index, greaterThan(60));
    expect(
      healthHrvExportValue(bundle, apple: true),
      closeTo(30 * math.sqrt(60 / 59), 1e-8),
    );
    expect(healthHrvExportValue(bundle, apple: false), 42);
    scalars['sdnn_quiet'] = 0.0;
    expect(healthHrvExportValue(bundle, apple: true), isNull);
    scalars['sdnn_quiet'] = quiet();
    scalars['sdnn_window'] = null;
    expect(healthHrvExportValue(bundle, apple: true), isNull);
    stages[20] = 'unobserved';
    expect(quiet(), isNull);
  });
}
