import 'dart:math' as math;

import 'package:flutter/cupertino.dart' show CupertinoActivityIndicator, CupertinoButton;
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:intl/intl.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../data/day_label.dart';
import '../../l10n/app_localizations.dart';
import '../../state/app_state.dart' show AppState;
import '../../state/clock_format.dart';
import '../../state/units_controller.dart';
import '../ui2.dart';
import 'day_steps.dart';
import 'metric_detail.dart' show DayNav;
import 'signal.dart';
import 'sleep_detail.dart' show SleepData;

typedef BevelPulse = ({int at, int bpm});

class BevelPoint {
  const BevelPoint({required this.date, required this.value, this.pending = false});

  final DateTime date;
  final num? value;
  final bool pending;
}

enum SyncPhase { connecting, working, syncing, unavailable }

enum BevelMetric {
  heartRate,
  sleepMinutes,
  hrvMs,
  sleepSdnn,
  restingBpm,
  breathsPerMinute,
  experimentalOxygen,
  skinTempC,
  steps,
  activeKcal,
  restingKcal;

  String _label(AppLocalizations l) => switch (this) {
    heartRate => l.healthRowHeartRate,
    sleepMinutes => l.healthRowSleep,
    hrvMs || sleepSdnn => l.healthRowHrv,
    restingBpm => l.healthRowRestingHr,
    breathsPerMinute => l.healthRowRespRate,
    experimentalOxygen => l.strapOxygenTitle,
    skinTempC => l.healthRowSkinTemp,
    steps => l.bevelSteps,
    activeKcal => l.homeActiveEnergy,
    restingKcal => l.bevelResting,
  };

  bool get _estimated => this == activeKcal || this == restingKcal;
  bool get _hrv => this == hrvMs || this == sleepSdnn;

  static String? formatOxygen(AppLocalizations l, num value) =>
      !value.isFinite || value < 70 || value > 100
      ? null
      : NumberFormat('0.0%', l.localeName).format(value / 100);

  Color? get _signal => switch (this) {
    hrvMs || sleepSdnn || breathsPerMinute => RelayInk.teal,
    restingBpm => RelayInk.green,
    sleepMinutes => RelayInk.blue,
    experimentalOxygen => RelayInk.violet,
    skinTempC => RelayInk.amber,
    _ => null,
  };

  String? _format(AppLocalizations l, UnitsController units, num? value) {
    if (value == null || !value.isFinite || value < 0) return null;
    if (value == 0 &&
        (this == heartRate ||
            this == restingBpm ||
            this == breathsPerMinute ||
            this == experimentalOxygen)) {
      return null;
    }
    final whole = NumberFormat.decimalPattern(l.localeName)..maximumFractionDigits = 0;
    final decimal = NumberFormat('0.0', l.localeName);
    return switch (this) {
      heartRate || restingBpm => '${whole.format(value)} ${l.wearableUnitBpm}',
      sleepMinutes => l.supplementHoursMinutesValue(
        whole.format(value.round() ~/ 60),
        whole.format(value.round() % 60),
      ),
      hrvMs || sleepSdnn => '${whole.format(value)} ${l.wearableUnitMs}',
      breathsPerMinute => '${decimal.format(value)} ${l.wearableUnitBrMin}',
      experimentalOxygen => formatOxygen(l, value),
      skinTempC => '${decimal.format(units.tempValue(value.toDouble()))} ${units.tempUnit}',
      steps => whole.format(value),
      activeKcal || restingKcal => '${whole.format(value)} ${l.wearableUnitKcal}',
    };
  }
}

/// The shell supplies the current local day's strap data, source freshness,
/// and the original safety/permission controls. No score or sensor reads here.
class BevelDashboard extends StatelessWidget {
  const BevelDashboard({
    super.key,
    this.now = DateTime.now,
    required this.connected,
    required this.units,
    this.onSettings,
    this.onSync,
    this.syncPhase,
    this.alarmEntry,
    this.onAlarm,
    this.onShowAlarms,
    required this.loadHistory,
    this.onSleepHistory,
    this.onOxygenHistory,
    this.appleHistoryEntry,
    required this.warnings,
    this.bandWarning,
    required this.readings,
    this.trace = const [],
    this.lastSync,
    this.batteryPct,
    this.batteryStale = false,
    this.supportsOxygen,
    this.stale = const {},
    this.staleAt = const {},
    this.sleepWindow,
    this.stages = const [],
    this.latestSdnn,
    this.wakeDay,
    this.isPrior = false,
    this.nightUpdating = false,
    this.hasPreliminaryReadings = false,
    this.onEndSleep,
    this.endingSleep = false,
    this.endSleepNotice,
    this.endSleepNoticeKey,
    this.alarmStatus,
    this.connectionAction,
    this.missingReasons = const {},
    this.profileActions = const {},
  }) : assert(syncPhase == null || onSync == null),
       assert(alarmEntry == null ? onAlarm != null : onAlarm == null && alarmStatus == null);

  final DateTime Function() now;
  final bool connected, batteryStale;

  /// The paired shell can show the local opt-in row without a result.
  final bool? supportsOxygen;
  final UnitsController units;
  /// Only standalone dashboard hosts provide their own tab actions.
  final VoidCallback? onSettings;

  /// Omit both while unpaired. Progress occupies the action's space.
  final VoidCallback? onSync;
  final SyncPhase? syncPhase;
  final ({String label, VoidCallback run})? connectionAction;
  final VoidCallback? onAlarm;
  final VoidCallback? onShowAlarms;
  final Widget? alarmEntry;
  final Future<List<BevelPoint>> Function(BevelMetric) loadHistory;
  final VoidCallback? onSleepHistory;
  final VoidCallback? onOxygenHistory;
  final Widget? appleHistoryEntry;
  final List<Widget> warnings;
  final Widget? bandWarning;
  final Map<BevelMetric, num?> readings;
  final List<BevelPulse> trace;
  final DateTime? lastSync;
  final int? batteryPct;
  final Set<BevelMetric> stale;
  final Map<BevelMetric, DateTime> staleAt;
  final ({DateTime start, DateTime end})? sleepWindow;
  final List<SleepStage?> stages;
  final ({DateTime at, double value})? latestSdnn;
  final String? wakeDay;
  final bool isPrior;
  final bool nightUpdating;
  final bool hasPreliminaryReadings;
  final VoidCallback? onEndSleep;
  final bool endingSleep;
  final String? endSleepNotice;
  final Key? endSleepNoticeKey;
  final String? alarmStatus;
  final Map<BevelMetric, String> missingReasons;

  /// Supply only for metrics blocked by missing profile fields. A reading,
  /// including a measured zero, always opens its history.
  final Map<BevelMetric, VoidCallback> profileActions;

  @override
  Widget build(BuildContext context) => RelayGlass.page(
    context,
    (_) => ListenableBuilder(
      listenable: units,
      builder: (c, _) {
        final l = AppLocalizations.of(c)!;
        final p = RelayGlass.of(c);
        final day = wakeDay;
        final wake = day == null ? null : DateTime.tryParse(day);
        final date = wake != null && dayLabelOf(wake) == day
            ? DateFormat.yMMMd(l.localeName).format(wake)
            : null;
        final currentNight = nightUpdating || (!isPrior && date != null);
        String heading(String? status) => [
          isPrior || status != null ? l.healthSubOvernight : l.healthSubLastNight,
          ?date,
          if (isPrior) l.bevelStale,
          ?status,
        ].join(' · ');
        final night = heading(
          !nightUpdating
              ? null
              : hasPreliminaryReadings
              ? l.relayNightPreliminary
              : l.relayNightPending,
        );
        final sync = lastSync?.toLocal();
        String time(DateTime t) => formatClock(t.toLocal().hour, t.toLocal().minute);
        String timestamp(DateTime t) =>
            '${DateFormat.yMMMd(l.localeName).format(t.toLocal())} · ${time(t)}';
        final stamp = sync == null ? l.devicesWornUnknown : timestamp(sync);
        final pct = batteryPct;
        final validBattery = pct != null && pct >= 0 && pct <= 100;
        final battery = !validBattery
            ? l.devicesWornUnknown
            : '$pct%${batteryStale || !connected ? ' · ${l.bevelStale}' : ''}';
        _Reading reading(
          BevelMetric metric, {
          bool cell = false,
          Size? slot,
          double detailHeight = 0,
          bool breakUnit = false,
        }) {
          final updating = nightUpdating && slot != null;
          final hr = metric == BevelMetric.heartRate;
          final recorded = staleAt[metric];
          final old = stale.contains(metric) || recorded != null || (hr && !connected);
          final value = metric._format(l, units, readings[metric]);
          final edit = value == null ? profileActions[metric] : null;
          final steps = metric == BevelMetric.steps;
          final label = steps
              ? l.dayStepsTitle
              : metric._hrv
              ? '${l.healthRowHrv} · ${metric == BevelMetric.hrvMs ? l.investigateRmssd : l.investigateSdnn}'
              : hr && !old && value != null
              ? l.bevelLive
              : metric._label(l);
          final window = sleepWindow;
          final details = [
            if (metric == BevelMetric.sleepMinutes &&
                window != null &&
                window.end.isAfter(window.start))
              '${time(window.start)} – ${time(window.end)}',
            if (recorded != null && value != null) timestamp(recorded),
          ];
          void history() => Navigator.of(
            c,
          ).push(MaterialPageRoute<void>(builder: (_) => BevelHistory(metric, units, loadHistory)));
          void todaySteps() {
            final day = dayLabelOf(now());
            Navigator.of(c).push<void>(
              MaterialPageRoute(
                builder: (c) =>
                    RelayGlass.page(c, (_) => DayStepsDetail.history(day, onHistory: history)),
              ),
            );
          }

          return _Reading(
            key: ValueKey(metric),
            icon: switch (metric) {
              BevelMetric.sleepMinutes => LucideIcons.moon,
              BevelMetric.hrvMs => LucideIcons.activity,
              BevelMetric.sleepSdnn => LucideIcons.chartNoAxesColumn,
              BevelMetric.restingBpm => LucideIcons.heartPulse,
              BevelMetric.breathsPerMinute => LucideIcons.wind,
              BevelMetric.skinTempC => LucideIcons.thermometer,
              BevelMetric.experimentalOxygen => LucideIcons.droplet,
              BevelMetric.steps => LucideIcons.footprints,
              BevelMetric.activeKcal => LucideIcons.flame,
              BevelMetric.restingKcal => LucideIcons.leaf,
              _ => null,
            },
            disclosure: steps,
            signal: metric._signal,
            cell: cell,
            slot: slot,
            breakUnit: breakUnit && value != null,
            label: label,
            contextLabel: updating ? night : null,
            detail: details.join(' · '),
            detailHeight: detailHeight,
            value:
                value ??
                (updating && metric != BevelMetric.experimentalOxygen
                    ? l.relayNightPending
                    : missingReasons[metric]) ??
                (edit == null ? l.workoutNoReadingValue : l.settingsEditProfileNavTitle),
            missing: value == null,
            hero: hr,
            samples:
                hr &&
                    !old &&
                    value != null &&
                    trace.length >= 2 &&
                    trace.last.bpm == readings[metric] &&
                    trace.every((v) => v.bpm > 0)
                ? trace
                : const [],
            stale: old && value != null,
            estimated: metric._estimated,
            actionLabel: steps
                ? l.relayStepsTimeline
                : edit == null
                ? l.readinessDetailHistoryTitle
                : l.settingsEditProfileNavTitle,
            onTap:
                edit ??
                (metric == BevelMetric.sleepMinutes ? onSleepHistory : null) ??
                (metric == BevelMetric.experimentalOxygen ? onOxygenHistory : null) ??
                (steps ? todaySteps : history),
          );
        }

        Widget overnight(BuildContext c, BoxConstraints box) {
          final width = box.maxWidth - 2 * S.x4;
          final painter = TextPainter(
            textDirection: Directionality.of(c),
            textScaler: MediaQuery.textScalerOf(c),
            locale: Localizations.localeOf(c),
          );
          Size measure(String text, TextStyle style, {double? maxWidth}) {
            painter.text = TextSpan(
              text: text,
              style: style.copyWith(
                fontFeatures: style == F.body || style == F.t2 ? F.n24.fontFeatures : null,
                fontWeight: MediaQuery.boldTextOf(c) ? FontWeight.bold : style.fontWeight,
              ),
            );
            painter.layout(maxWidth: maxWidth ?? width);
            return Size(painter.maxIntrinsicWidth.ceilToDouble(), painter.height);
          }

          // Keep the reading targets stationary as the verified window appears or settles.
          final showAction = !isPrior && nightUpdating && hasPreliminaryReadings &&
              (onEndSleep != null || endingSleep);
          final actionStyle = F.body.copyWith(color: p.ink, fontWeight: FontWeight.w600);
          final actionSize = measure(l.relayEndSleep, actionStyle, maxWidth: box.maxWidth - S.x6);
          final actionWidth = math.max(S.tap, actionSize.width + S.x6);
          final stacked = bigText(c) || box.maxWidth < 300 || actionWidth > box.maxWidth / 2;
          final titleWidth = stacked ? box.maxWidth : box.maxWidth - actionWidth - S.x2;
          final actionHeight = math.max(S.tap, actionSize.height + S.x4);
          final titleHeight = currentNight
              ? math.max(
                  measure(heading(null), F.head).height,
                  math.max(
                    measure(heading(l.relayNightPreliminary), F.head, maxWidth: titleWidth).height,
                    measure(heading(l.relayNightPending), F.head).height,
                  ),
                )
              : 0.0;
          final clock = currentNight
              ? measure('${formatClock(22, 58)} – ${formatClock(10, 58)}', F.cap)
              : Size.zero;
          final missing = currentNight ? measure(l.relayNightPending, F.body) : Size.zero;
          final reasons = <String, Size>{};
          Size slot(BevelMetric metric, num sample) {
            if (!currentNight && metric != BevelMetric.breathsPerMinute) return Size.zero;
            final size = measure(
              metric._format(l, units, sample)!,
              metric == BevelMetric.sleepMinutes ? F.n34 : F.t2,
            );
            final reason = missingReasons[metric];
            final absent = currentNight && reason != null && metric != BevelMetric.sleepMinutes
                ? reasons.putIfAbsent(reason, () => measure(reason, F.body))
                : Size.zero;
            return Size(
              math.max(size.width, math.max(missing.width, absent.width)),
              math.max(size.height, math.max(missing.height, absent.height)),
            );
          }

          final rate = slot(BevelMetric.breathsPerMinute, 88.8);
          final rest = slot(BevelMetric.restingBpm, 888);
          final sleep = slot(BevelMetric.sleepMinutes, 23 * 60 + 59);
          final hrv = slot(BevelMetric.hrvMs, 888);
          final sdnn = slot(BevelMetric.sleepSdnn, 888);
          final oxygenSize = slot(BevelMetric.experimentalOxygen, 100);
          final temperature = slot(BevelMetric.skinTempC, 38.8);
          painter.dispose();
          final half = (width - S.x6) / 2;
          bool split(Size a, Size b) => !bigText(c) && math.max(a.width, b.width) <= half;
          _Reading item(BevelMetric metric, Size size, {bool cell = false}) => reading(
            metric,
            cell: cell,
            slot: currentNight ? size : null,
            detailHeight: metric == BevelMetric.sleepMinutes ? clock.height : 0,
            breakUnit: metric == BevelMetric.breathsPerMinute && rate.width > width,
          );
          final summary = item(BevelMetric.sleepMinutes, sleep, cell: true);
          final hasOxygen =
              supportsOxygen ??
              (BevelMetric.formatOxygen(l, readings[BevelMetric.experimentalOxygen] ?? 0) != null ||
                  missingReasons.containsKey(BevelMetric.experimentalOxygen));
          Widget pair(BevelMetric a, Size left, BevelMetric b, Size right) {
            final cells = split(left, right);
            return _Pair(item(a, left, cell: cells), item(b, right, cell: cells));
          }
          final line = Divider(height: 1, color: RelayInk.ivory.withValues(alpha: .16));
          final title = Semantics(
            header: true,
            child: Text(night, style: F.head.copyWith(color: p.ink)),
          );
          final endSleep = endingSleep ? null : onEndSleep;
          final action = Semantics(
            container: true,
            excludeSemantics: true,
            button: true,
            enabled: endSleep != null,
            label: l.relayEndSleep,
            liveRegion: endingSleep,
            value: endingSleep ? l.activitySummarySaving : null,
            onTap: endSleep,
            child: CupertinoButton(
              minimumSize: const Size.square(S.tap),
              padding: const EdgeInsets.symmetric(horizontal: S.x3, vertical: S.x2),
              color: p.card2,
              disabledColor: p.card2,
              borderRadius: R.rPill,
              onPressed: endSleep,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  Opacity(
                    opacity: endingSleep ? 0 : 1,
                    child: Text(l.relayEndSleep, textAlign: TextAlign.center, style: actionStyle),
                  ),
                  if (endingSleep) CupertinoActivityIndicator(color: p.ink),
                ],
              ),
            ),
          );
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SizedBox(height: S.x4),
              ConstrainedBox(
                constraints: BoxConstraints(
                  minHeight: !currentNight
                      ? 0
                      : stacked
                      ? titleHeight + S.x1 + actionHeight
                      : math.max(titleHeight, actionHeight),
                ),
                child: !showAction
                    ? Align(alignment: AlignmentDirectional.centerStart, child: title)
                    : stacked
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [title, const SizedBox(height: S.x1), action],
                      )
                    : Row(
                        children: [Expanded(child: title), const SizedBox(width: S.x2), action],
                      ),
              ),
              if (nightUpdating && endSleepNotice != null)
                Padding(
                  key: endSleepNoticeKey,
                  padding: const EdgeInsets.only(top: S.x2),
                  child: Semantics(
                    liveRegion: true,
                    child: Text(endSleepNotice!, style: F.body.copyWith(color: p.ink)),
                  ),
                ),
              const SizedBox(height: S.x2),
              SignalSky(
                landscape: !summary.missing,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    summary,
                    if (stages.any((stage) => stage != null)) ...[
                      Builder(builder: (context) {
                        final ink = P.of(context);
                        final caption = '${l.sleepDetailStagesSection} · ${l.homeCaloriesEstimated}';
                        return Semantics(
                          image: true,
                          excludeSemantics: true,
                          label: [
                            caption,
                            for (final stage in SleepStage.values)
                              if (stages.contains(stage)) stage.label(l),
                            if (stages.contains(null)) l.relaySleepGaps,
                          ].join(', '),
                          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Text(caption, style: F.cap.copyWith(color: ink.ink2)),
                            const SizedBox(height: S.x1),
                            SizedBox(height: 50, child: SleepData.stagePlot(stages, ink)),
                          ]),
                        );
                      }),
                      const SizedBox(height: S.x3),
                    ],
                    line,
                    pair(BevelMetric.hrvMs, hrv, BevelMetric.sleepSdnn, sdnn),
                    line,
                    pair(BevelMetric.restingBpm, rest, BevelMetric.breathsPerMinute, rate),
                    line,
                    if (hasOxygen)
                      pair(BevelMetric.experimentalOxygen, oxygenSize, BevelMetric.skinTempC, temperature)
                    else
                      item(BevelMetric.skinTempC, temperature),
                  ],
                ),
              ),
              if (nightUpdating) Text(l.relayNightNote, style: F.cap.copyWith(color: p.ink2)),
            ],
          );
        }

        final pulse = reading(BevelMetric.heartRate);
        final hasSync = onSync != null || syncPhase != null;
        final ready = p.on(connected ? RelayInk.green : RelayInk.amber);
        final syncRow = _SyncRow(stamp, onSync, syncPhase);
        final compact = bigText(c) || MediaQuery.sizeOf(c).height < 680;
        final body = SafeArea(
          bottom: false,
          child: Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 640),
              child: SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(S.x5, S.x2, S.x5, S.x8 + MediaQuery.paddingOf(c).bottom),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (compact && hasSync) syncRow,
                    Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: S.x2,
                      children: [
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            CustomPaint(size: const Size(34, 25), painter: SignalMark(p.coral)),
                            const SizedBox(width: S.x2),
                            Flexible(
                              child: Text(l.appTitle, style: F.t2.copyWith(color: p.ink)),
                            ),
                          ],
                        ),
                        Pressable(
                          semanticLabel: connectionAction?.label,
                          onTap: connectionAction?.run,
                          child: Semantics(
                            label: '${l.devicesBattery} · $battery',
                            excludeSemantics: true,
                            child: _Capsule(
                              compact: compact,
                              leading: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const CustomPaint(size: Size.square(34), painter: SignalStrap()),
                                  Icon(
                                    !validBattery
                                        ? LucideIcons.battery
                                        : pct < 20
                                        ? LucideIcons.batteryLow
                                        : pct < 75
                                        ? LucideIcons.batteryMedium
                                        : LucideIcons.batteryFull,
                                    size: 19,
                                    color: !validBattery || batteryStale || !connected
                                        ? p.ink2
                                        : p.on(pct < 20 ? RelayInk.amber : RelayInk.green),
                                  ),
                                ],
                              ),
                              text: battery,
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (!compact) pulse,
                    Row(
                      children: [
                        Flexible(
                          child: Pressable(
                            semanticLabel: [
                              ?connectionAction?.label,
                              '${l.devicesBattery} · $battery',
                            ].join(', '),
                            onTap: connectionAction?.run,
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                _Dot(ready),
                                const SizedBox(width: S.x2),
                                Flexible(
                                  child: Text(
                                    connected ? l.devicesConnected : l.devicesNotConnected,
                                    style: F.cap.copyWith(color: p.ink2),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (!compact || !hasSync) syncRow,
                    for (final warning in [...warnings, ?bandWarning])
                      Padding(
                        padding: const EdgeInsets.only(top: S.x2),
                        child: warning,
                      ),
                    if (compact) pulse,
                    LayoutBuilder(builder: overnight),
                    const SizedBox(height: S.x5),
                    Semantics(header: true, child: Text(l.tabToday, style: F.head.copyWith(color: p.ink))),
                    const SizedBox(height: S.x2),
                    Surface(
                      pad: const EdgeInsets.symmetric(horizontal: S.x4),
                      child: _group(p, [
                        if (latestSdnn case final sample?)
                          _Reading(
                            icon: LucideIcons.activity,
                            signal: RelayInk.teal,
                            label: '${l.investigateLatest} ${l.investigateSdnn}',
                            value: BevelMetric.sleepSdnn._format(l, units, sample.value)!,
                            detail: '${l.activityLengthMinutes(5)} · ${time(sample.at)}',
                          ),
                        reading(BevelMetric.steps),
                        reading(BevelMetric.activeKcal),
                        reading(BevelMetric.restingKcal),
                      ]),
                    ),
                    ?appleHistoryEntry,
                    _group(p, [
                      alarmEntry ??
                          _Reading(
                            label: l.alarmNavTitle,
                            value: alarmStatus ?? l.devicesWornUnknown,
                            onTap: onAlarm,
                            icon: LucideIcons.alarmClock,
                          ),
                    ], inset: S.x3),
                  ],
                ),
              ),
            ),
          ),
        );
        final settings = onSettings;
        if (settings == null) return body;
        return Scaffold(
          backgroundColor: p.bg,
          body: body,
          bottomNavigationBar: SignalBar(SignalTab.today, (tab) {
            switch (tab) {
              case SignalTab.today:
                return;
              case SignalTab.settings:
                settings();
              case SignalTab.history:
                if (onSleepHistory != null) {
                  onSleepHistory!();
                } else {
                  Navigator.of(c).push(
                    MaterialPageRoute<void>(
                      builder: (_) => BevelHistory(BevelMetric.sleepMinutes, units, loadHistory),
                    ),
                  );
                }
              case SignalTab.alarms:
                (onShowAlarms ?? onAlarm)?.call();
            }
          }),
        );
      },
    ),
  );

  Widget _group(RelayInk p, List<Widget> rows, {double inset = 0}) => Padding(
    padding: EdgeInsets.symmetric(horizontal: inset, vertical: S.x2),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (index, row) in rows.indexed) ...[
          if (index != 0) Divider(height: 1, color: p.line),
          row,
        ],
      ],
    ),
  );
}

class _Dot extends StatelessWidget {
  const _Dot(this.color);
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
    width: 6,
    height: 6,
    decoration: BoxDecoration(shape: BoxShape.circle, color: color),
  );
}

class _Capsule extends StatelessWidget {
  const _Capsule({required this.leading, required this.text, required this.compact});
  final Widget leading;
  final String text;
  final bool compact;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final color = p.ink;
    final solid = MediaQuery.highContrastOf(c);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: compact ? 6 : 10, vertical: S.x1),
      decoration: BoxDecoration(
        borderRadius: bigText(c) ? R.rLg : R.rPill,
        color: p.card,
        border: Border.all(color: solid ? color : p.line),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          leading,
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              text,
              style: F.cap.copyWith(color: color, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }
}

class _SyncRow extends StatelessWidget {
  const _SyncRow(this.stamp, this.sync, this.phase);
  final String stamp;
  final VoidCallback? sync;
  final SyncPhase? phase;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c)!;
    final title = Text(l.bevelLastSync, style: F.body.copyWith(color: p.ink));
    final time = Text(
      stamp,
      semanticsLabel: stamp,
      style: F.cap.copyWith(color: p.ink3),
    );
    if (sync == null && phase == null) {
      return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [title, time]);
    }
    final labels = {
      SyncPhase.connecting: l.bandStatusConnectingTitle,
      SyncPhase.working: l.supplementWorking13b7bf,
      SyncPhase.syncing: l.devicesSyncing,
    };
    final label = labels[phase] ?? l.devicesSyncNow;
    return LayoutBuilder(
      builder: (_, box) {
        // Reserve the widest and tallest translation, including wrapped lines.
        TextStyle measured(TextStyle style) =>
            MediaQuery.boldTextOf(c) ? style.copyWith(fontWeight: FontWeight.bold) : style;
        final style = measured(F.head);
        final painter = TextPainter(
          textDirection: Directionality.of(c),
          textScaler: MediaQuery.textScalerOf(c),
          locale: Localizations.localeOf(c),
        );
        var width = 0.0;
        var height = 0.0;
        for (final caption in [l.devicesSyncNow, ...labels.values]) {
          painter.text = TextSpan(text: caption, style: style);
          painter.layout(maxWidth: box.maxWidth);
          width = math.max(width, painter.maxIntrinsicWidth);
          height = math.max(height, painter.height);
        }
        painter.text = TextSpan(text: l.bevelLastSync, style: measured(F.body));
        painter.layout(maxWidth: box.maxWidth);
        final available = box.maxWidth;
        final fullTitle = painter.minIntrinsicWidth > available;
        final buttonWidth = width.ceilToDouble() + S.x8;
        final inlineWidth = available - buttonWidth - S.x2;
        final stacked = bigText(c) || inlineWidth < math.max(120, painter.maxIntrinsicWidth);
        painter.text = TextSpan(
          text: stamp,
          style: DefaultTextStyle.of(c).style.merge(measured(F.cap)),
        );
        painter.layout();
        final savedTime = painter.maxIntrinsicWidth > (stacked ? available : inlineWidth)
            ? Text(stamp.replaceFirst(' · ', '\n'), style: time.style, semanticsLabel: stamp)
            : time;
        painter.dispose();
        final action = Semantics(
          container: true,
          liveRegion: labels.containsKey(phase),
          enabled: sync != null,
          hint: switch (phase) {
            SyncPhase.connecting => l.homeConnectingBody,
            SyncPhase.syncing => l.homeSyncingBody,
            _ => null,
          },
          child: Pressable(
            onTap: sync,
            child: SizedBox(
              width: stacked ? double.infinity : buttonWidth,
              height: math.max(S.tap, height + S.x4),
              child: AnimatedContainer(
                duration: motion(c, Motion.base),
                curve: Curves.easeOut,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: phase == null ? RelayGlass.of(c).coral.withValues(alpha: .1) : p.card2,
                  borderRadius: bigText(c) ? R.rXl : R.rPill,
                ),
                child: Text(
                  label,
                  textAlign: TextAlign.center,
                  style: F.head.copyWith(color: phase == null ? p.on(RelayGlass.of(c).coral) : p.ink2),
                ),
              ),
            ),
          ),
        );
        // A new receipt can wrap to any height. Neither target may be
        // centered on that height or placed below the changing text.
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (stacked) ...[action, const SizedBox(height: S.x3)],
            if (fullTitle) title,
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: fullTitle
                      ? savedTime
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [title, savedTime],
                        ),
                ),
                if (!stacked) ...[const SizedBox(width: S.x2), action],
              ],
            ),
          ],
        );
      },
    );
  }
}

class _Pair extends StatelessWidget {
  const _Pair(this.first, this.second);
  final _Reading first, second;

  @override
  Widget build(BuildContext c) {
    final line = P.of(c).line;
    if (!first.cell ||
        first.stale ||
        second.stale ||
        (first.slot == null && (first.missing || second.missing))) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          first,
          Divider(height: 1, color: line),
          second,
        ],
      );
    }
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: first),
          VerticalDivider(width: S.x6, indent: S.x3, endIndent: S.x3, color: line),
          Expanded(child: second),
        ],
      ),
    );
  }
}

class _LiveTrace extends StatefulWidget {
  const _LiveTrace(this.samples);
  final List<BevelPulse> samples;

  @override
  State<_LiveTrace> createState() => _LiveTraceState();
}

// Only screen coordinates are interpolated. Labels and range always use the
// current observations, never a transition or a departing edge.
typedef _Knot = ({double x, double y, double thread});

class _LiveTraceState extends State<_LiveTrace>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final Ticker _ticker = createTicker(_tick);
  final _clock = ValueNotifier<Duration>(Duration.zero);
  late List<_Knot> _from, _to;
  Duration _start = Duration.zero;
  double _phase = 0;
  double _travelMs = 1;
  int _deadlineMs = 0;
  bool _enabled = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final samples = widget.samples;
    _to = _layout(samples, 0);
    final previous = _layout(samples.sublist(0, samples.length - 1), 0);
    _from = [...previous, previous.last];
    _travelMs = (samples.last.at - samples[samples.length - 2].at).toDouble();
  }

  List<_Knot> _layout(List<BevelPulse> samples, double firstThread) {
    final values = samples.map((s) => s.bpm);
    final low = values.reduce(math.min);
    final high = values.reduce(math.max);
    final mid = (low + high) / 2;
    final scale = math.max(high - low + 4, 12);
    final span = samples.last.at - samples.first.at;
    return [
      for (final (i, s) in samples.indexed)
        (x: span == 0 ? 1.0 : (s.at - samples.first.at) / span,
          y: .5 - (s.bpm - mid) / scale, thread: firstThread + i),
    ];
  }

  double get _progress {
    final t = (_clock.value - _start).inMicroseconds / (1000 * _travelMs);
    // Coast into a late packet without extrapolating past the last observation.
    return t <= .8 ? t : 1 - .2 * math.exp(-5 * (t - .8));
  }

  List<_Knot> _pose() {
    if (identical(_from, _to)) return _to;
    final u = _progress;
    if (u >= .999) return _to;
    // Slide outgoing geometry into the left edge instead of cutting off a
    // strip. The surviving knots line up by timestamp, even across two drops.
    final outgoing = _from.length - _to.length;
    return List.generate(_from.length, (i) {
      final start = _from[i];
      final end = _to[math.max(0, i - outgoing)];
      return (
        x: start.x + (end.x - start.x) * u,
        y: start.y + (end.y - start.y) * u,
        thread: start.thread + (end.thread - start.thread) * u,
      );
    }, growable: false);
  }

  @override
  void didUpdateWidget(_LiveTrace old) {
    super.didUpdateWidget(old);
    final next = widget.samples;
    if (listEquals(old.samples, next)) return;
    final offset = old.samples.indexOf(next.first);
    final overlap = offset >= 0 && old.samples.last == next.elementAtOrNull(old.samples.length - offset - 1);
    if (overlap && _ticker.isActive) {
      final current = _pose();
      final retained = old.samples.length - offset;
      final outgoing = current.length - retained;
      // Drop already collapsed vertices. Keep at most one prior frame of
      // coordinates even when packets arrive faster than the display.
      var skip = math.max(0, outgoing - AppState.liveHrTraceMax);
      while (skip < outgoing && current[skip + 1].x < .0001) {
        skip++;
      }
      _from = [...current.skip(skip), for (var i = retained; i < next.length; i++) current.last];
      _to = _layout(next, _to[offset].thread);
      _start = _clock.value;
      final interval = next.last.at - old.samples.last.at;
      if (interval > 0) {
        _travelMs = interval.toDouble();
        _budget(_start);
      }
    } else {
      _from = _to = _layout(next, 0);
      _phase = 0;
      _ticker.stop();
      _sync();
    }
  }

  // Bound the display clock even if the next sample never arrives. RelayHome
  // remains the only owner of expiry, clearing and the observations themselves.
  void _budget(Duration elapsed) {
    final age = DateTime.now().millisecondsSinceEpoch - widget.samples.last.at;
    _deadlineMs = elapsed.inMilliseconds + AppState.liveHrMaxAge.inMilliseconds - age;
  }

  void _tick(Duration elapsed) {
    final delta = elapsed - _clock.value;
    if (elapsed.inMilliseconds >= _deadlineMs) {
      _ticker.stop();
      return;
    }
    // Integrate the displayed rate without resetting the beat on packet arrival.
    _phase = (_phase + delta.inMicroseconds * widget.samples.last.bpm / Duration.microsecondsPerMinute) % 1;
    _clock.value = elapsed;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _enabled = Motion.enabled(context) && TickerMode.valuesOf(context).enabled;
    _sync();
  }

  @override
  void didChangeAccessibilityFeatures() => _sync();

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => _sync();

  void _sync() {
    final binding = WidgetsBinding.instance;
    final active = _enabled && !binding.platformDispatcher.accessibilityFeatures.reduceMotion &&
        (binding.lifecycleState == null || binding.lifecycleState == AppLifecycleState.resumed);
    if (!active) {
      _ticker.stop();
      _from = _to;
      _phase = 0;
      _clock.value = Duration.zero;
    } else if (!_ticker.isActive) {
      _budget(Duration.zero);
      if (_deadlineMs <= 0) return;
      _start = Duration.zero;
      _clock.value = Duration.zero;
      _ticker.start();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _ticker.dispose();
    _clock.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => CustomPaint(
    key: const ValueKey('relay-live-trace'),
    size: const Size(double.infinity, 122),
    painter: _Trace(this, RelayGlass.of(context)),
  );
}

class _Trace extends CustomPainter {
  _Trace(this.flow, this.ink) : origin = flow._from, super(repaint: flow._clock);
  final _LiveTraceState flow;
  final RelayInk ink;
  final List<_Knot> origin;

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = (Offset.zero & size).deflate(11);
    final points = flow._pose();
    final contrast = ink.contrastMode;
    final grid = Paint()..color = ink.line;
    for (var i = 0; i <= 5; i++) {
      final x = bounds.left + bounds.width * i / 5;
      for (var y = bounds.top; y < bounds.bottom; y += 7) {
        canvas.drawLine(Offset(x, y), Offset(x, y + 2), grid);
      }
    }
    Path weave(double t) {
      final path = Path();
      var previous = 0.0;
      var lastX = 0.0;
      final wave = math.sin(t * math.pi);
      for (final (i, point) in points.indexed) {
        final x = bounds.left + point.x * bounds.width;
        final height = bounds.top + point.y * bounds.height;
        final y = height + (bounds.bottom - height) * t +
            (8 + 7 * math.sin(point.thread * .32 + t * 6)) * wave;
        if (i == 0) {
          path.moveTo(x, y);
        } else {
          final step = x - lastX;
          path.cubicTo(x - step * .62, previous, x - step * .38, y, x, y);
        }
        lastX = x;
        previous = y;
      }
      return path;
    }

    final path = weave(0);
    final stroke = Paint()
      ..shader = LinearGradient(
        colors: [ink.silk, ink.coral, ink.glint],
        stops: const [0, .53, 1],
      ).createShader(bounds)
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = contrast ? 3 : 2.6;
    if (!contrast) {
      final area = Path.from(path)
        ..lineTo(bounds.right, bounds.bottom)
        ..lineTo(bounds.left + points.first.x * bounds.width, bounds.bottom)
        ..close();
      canvas.drawPath(
        area,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [ink.coral.withValues(alpha: .32), ink.silk.withValues(alpha: 0)],
          ).createShader(bounds),
      );
      canvas.save();
      canvas.clipRect(Offset.zero & size);
      for (var i = 1; i <= 26; i++) {
        final t = i / 27;
        canvas.drawPath(
          weave(t),
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = .8
            ..shader = stroke.shader
            ..color = ink.ink.withValues(alpha: .78 * (1 - t)),
        );
      }
      canvas.restore();
    }
    canvas.drawPath(path, stroke);
    final end = Offset(bounds.right, bounds.top + points.last.y * bounds.height);
    final pulse = .5 - .5 * math.cos(2 * math.pi * flow._phase);
    canvas.drawLine(end, bounds.bottomRight, Paint()..color = ink.glint);
    canvas.drawCircle(end, 8 + 2 * pulse, Paint()..color = ink.glint.withValues(alpha: .25 + .14 * pulse));
    canvas.drawCircle(end, 5.75, Paint()..color = ink.bg);
    canvas.drawCircle(end, 4.25 + .55 * pulse, Paint()..color = ink.glint);
  }

  @override
  bool shouldRepaint(_Trace old) => old.origin != origin ||
      old.ink.dark != ink.dark || old.ink.contrastMode != ink.contrastMode;
}

class _Reading extends StatelessWidget {
  const _Reading({
    super.key,
    required this.label,
    required this.value,
    this.onTap,
    this.icon,
    this.detail = '',
    this.detailHeight = 0,
    this.contextLabel,
    this.slot,
    this.breakUnit = false,
    this.missing = false,
    this.hero = false,
    this.stale = false,
    this.estimated = false,
    this.actionLabel,
    this.disclosure = false,
    this.samples = const [],
    this.signal,
    this.cell = false,
  });

  final String label, value, detail;
  final double detailHeight;
  final String? contextLabel;
  final Size? slot;
  final bool breakUnit;
  final String? actionLabel;
  final bool disclosure;
  final VoidCallback? onTap;
  final IconData? icon;
  final bool missing, hero, stale, estimated;
  final List<BevelPulse> samples;
  final Color? signal;
  final bool cell;

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c)!;
    final p = RelayGlass.of(c);
    final sleep = icon == LucideIcons.moon;
    final name = estimated ? '$label · ${l.homeCaloriesEstimated}' : label;
    final text = stale ? '$value · ${l.bevelStale}' : value;
    final bpms = samples.map((sample) => sample.bpm);
    final range = samples.isEmpty
        ? null
        : '${bpms.reduce(math.min)}–${bpms.reduce(math.max)} ${l.wearableUnitBpm}';
    final live = hero && !missing && !stale;
    final numeral = live ? text.split(' ').first : '';
    Widget formattedValue() {
      final style = missing || stale
          ? F.body
          : sleep
          ? F.n34
          : signal == null
          ? F.head
          : F.t2;
      final number = Text(
        breakUnit ? text.replaceFirst(' ', '\n') : text,
        style: style.copyWith(
          color: stale
              ? p.on(RelayInk.amber)
              : missing
              ? p.ink2
              : p.ink,
          fontFeatures: F.n24.fontFeatures,
        ),
      );
      final size = slot;
      if (disclosure) {
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(child: number),
            const SizedBox(width: S.x2),
            Icon(LucideIcons.chevronRight, size: 16, color: p.ink2),
          ],
        );
      }
      if (size == null) return number;
      return ConstrainedBox(
        constraints: BoxConstraints(minWidth: size.width, minHeight: size.height),
        child: Align(
          widthFactor: 1,
          heightFactor: 1,
          alignment: cell ? AlignmentDirectional.centerStart : AlignmentDirectional.centerEnd,
          child: number,
        ),
      );
    }

    final parts = [
      Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (hero || signal != null || icon != null) ...[
            if (hero || icon != null)
              Icon(
                icon ?? Icons.favorite,
                size: 17,
                color: hero ? (live ? p.coral : p.ink3) : p.on(signal ?? p.hot),
              )
            else
              _Dot(missing || stale ? p.ink3 : signal!),
            const SizedBox(width: S.x2),
          ],
          Flexible(
            child: Text(
              name,
              style: (hero ? F.body : F.cap).copyWith(color: p.ink, fontWeight: FontWeight.w600),
            ),
          ),
          if ((hero || sleep) && onTap != null) ...[
            const SizedBox(width: S.x1),
            Icon(LucideIcons.chevronRight, size: 16, color: p.ink2),
          ],
        ],
      ),
      if (live)
        Text.rich(
          TextSpan(
            children: [
              TextSpan(
                text: numeral,
                style: (bigText(c) && numeral.length > 2 ? F.n48 : RelayInk.pulse).copyWith(
                  color: p.ink,
                ),
              ),
              TextSpan(
                text: text.substring(numeral.length),
                style: F.body.copyWith(color: p.ink2),
              ),
            ],
          ),
        )
      else
        formattedValue(),
    ];
    return Pressable(
      onTap: onTap,
      semanticLabel: [
        name,
        text,
        ?contextLabel,
        ?range,
        if (detail.isNotEmpty) detail,
        if (actionLabel != null && !text.contains(actionLabel!)) actionLabel!,
      ].join(', '),
      child: ExcludeSemantics(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: S.x3),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (hero && range != null) ...[
                parts.first,
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    parts.last,
                    Text(range, style: F.body.copyWith(color: p.ink)),
                  ],
                ),
              ] else if (hero || (cell && (!missing || slot != null)))
                ...parts
              else
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: S.x2,
                  runSpacing: S.x1,
                  children: parts,
                ),
              if (detail.isNotEmpty || detailHeight > 0)
                ConstrainedBox(
                  constraints: BoxConstraints(minHeight: detailHeight),
                  child: detail.isEmpty ? null : Text(detail, style: F.cap.copyWith(color: p.ink2)),
                ),
              if (range != null) ...[
                RepaintBoundary(child: _LiveTrace(samples)),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class HistoryWindow {
  const HistoryWindow({
    required this.metric,
    required this.today,
    required this.days,
    required this.day,
    required this.onMetric,
    required this.onDays,
    required this.onDay,
  });

  final BevelMetric metric;
  final String today, day;
  final int days;
  final ValueChanged<BevelMetric> onMetric;
  final ValueChanged<int> onDays;
  final ValueChanged<String> onDay;

  String get first => dayLabelBefore(today, days - 1)!;
  bool contains(String date) => date.compareTo(first) >= 0 && date.compareTo(today) <= 0;

  Color accent(RelayInk p) => p.on(switch (metric) {
    BevelMetric.heartRate => p.coral,
    BevelMetric.sleepMinutes => RelayInk.violet,
    BevelMetric.hrvMs || BevelMetric.sleepSdnn => RelayInk.teal,
    BevelMetric.breathsPerMinute => C.sky,
    BevelMetric.experimentalOxygen => C.indigo,
    BevelMetric.restingBpm => RelayInk.green,
    BevelMetric.steps => p.hot,
    BevelMetric.activeKcal => RelayInk.amber,
    BevelMetric.restingKcal => C.pink,
    BevelMetric.skinTempC => RelayInk.amber,
  });

  Widget picker(BuildContext c) {
    final l = AppLocalizations.of(c)!;
    final p = RelayGlass.of(c);
    final selected = switch (metric) {
      BevelMetric.restingKcal => BevelMetric.activeKcal,
      BevelMetric.sleepSdnn => BevelMetric.hrvMs,
      _ => metric,
    };
    final items = {
      BevelMetric.sleepMinutes: (l.healthRowSleep, LucideIcons.moon),
      BevelMetric.heartRate: (l.healthRowHeartRate, LucideIcons.heart),
      BevelMetric.hrvMs: (l.healthRowHrv, LucideIcons.activity),
      BevelMetric.breathsPerMinute: (l.healthRowRespRate, LucideIcons.wind),
      BevelMetric.experimentalOxygen: (l.appleOxygenTitle, LucideIcons.droplet),
      BevelMetric.restingBpm: (l.healthRowRestingHr, LucideIcons.heartPulse),
      BevelMetric.steps: (l.dayStepsTitle, LucideIcons.footprints),
      BevelMetric.activeKcal: (l.wearableRowCalories, LucideIcons.flame),
    };
    return Semantics(
      key: const Key('history-picker'),
      button: true,
      child: PopupMenuButton<BevelMetric>(
        color: p.card,
        shadowColor: p.shadow.withValues(alpha: .22),
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: R.rXl,
          side: BorderSide(color: p.line),
        ),
        constraints: const BoxConstraints(minWidth: 260, maxWidth: 360),
        position: PopupMenuPosition.under,
        popUpAnimationStyle: sheetMotion(c),
        onSelected: (value) {
          if (value != selected) onMetric(value);
        },
        itemBuilder: (_) => [
          for (final entry in items.entries)
            PopupMenuItem(
              key: ValueKey('pick-${entry.key.name}'),
              value: entry.key,
              child: Semantics(
                selected: entry.key == selected,
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: S.x2),
                  child: Row(
                    children: [
                      Icon(entry.value.$2, size: 19, color: entry.key == selected ? accent(p) : p.ink2),
                      const SizedBox(width: S.x3),
                      Expanded(
                        child: Text(entry.value.$1, style: F.body.copyWith(color: p.ink)),
                      ),
                      if (entry.key == selected) ...[
                        const SizedBox(width: S.x2),
                        Icon(LucideIcons.check, color: accent(p), size: 20),
                      ],
                    ],
                  ),
                ),
              ),
            ),
        ],
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: S.tap),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  items[selected]!.$1,
                  style: (bigText(c) ? F.t2 : F.t1).copyWith(color: p.ink),
                ),
              ),
              const SizedBox(width: S.x2),
              Icon(LucideIcons.chevronDown, size: 22, color: accent(p)),
            ],
          ),
        ),
      ),
    );
  }

  Widget ranges(BuildContext c, {VoidCallback? collapse}) {
    final l = AppLocalizations.of(c)!;
    final p = RelayGlass.of(c);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (metric._hrv) ...[
          _hrvSwitch(l, metric, accent(p), onMetric),
          const SizedBox(height: S.x2),
        ],
        if (metric._estimated) ...[
          _Segments(
            [l.homeActiveEnergy, l.bevelResting],
            metric == BevelMetric.activeKcal ? 0 : 1,
            accent(p),
            (index) => onMetric(index == 0 ? BevelMetric.activeKcal : BevelMetric.restingKcal),
          ),
          const SizedBox(height: S.x2),
        ],
        _Segments(
          [l.metricDetailRange7Days, l.metricDetailRange30Days, l.customChartRangeDays(90)],
          collapse == null ? const [7, 30, 90].indexOf(days) : -1,
          accent(p),
          (i) {
            final length = const [7, 30, 90][i];
            if (length == days && collapse != null) {
              collapse();
            }
            onDays(length);
          },
        ),
      ],
    );
  }
}

Widget _hrvSwitch(AppLocalizations l, BevelMetric metric, Color accent, ValueChanged<BevelMetric> onChange) =>
    _Segments(
      [l.investigateRmssd, l.investigateSdnn],
      metric == BevelMetric.hrvMs ? 0 : 1,
      accent,
      (index) => onChange(index == 0 ? BevelMetric.hrvMs : BevelMetric.sleepSdnn),
    );

class _Segments extends StatelessWidget {
  const _Segments(this.names, this.selected, this.accent, this.onSelect);
  final List<String> names;
  final int selected;
  final Color accent;
  final ValueChanged<int> onSelect;

  @override
  Widget build(BuildContext c) {
    final p = RelayGlass.of(c);
    final choices = [
      for (final (i, name) in names.indexed)
        Semantics(
          selected: i == selected,
          child: Pressable(
            onTap: () => onSelect(i),
            child: Container(
              margin: const EdgeInsets.all(S.x1),
              padding: const EdgeInsets.symmetric(vertical: S.x2),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: i == selected ? p.card : null,
                border: Border.all(color: i == selected ? accent : Colors.transparent, width: 2),
                borderRadius: R.rMd,
              ),
              child: Text(
                name,
                textAlign: TextAlign.center,
                style: (bigText(c) ? F.cap : F.body).copyWith(color: p.ink),
              ),
            ),
          ),
        ),
    ];
    return DecoratedBox(
      decoration: BoxDecoration(color: p.card2, borderRadius: R.rLg),
      child: bigText(c) && names.length == 2
          ? Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: choices)
          : Row(children: [for (final choice in choices) Expanded(child: choice)]),
    );
  }
}

class BevelHistory extends StatefulWidget {
  const BevelHistory(this.metric, this.units, this.load, {super.key, this.window});
  final HistoryWindow? window;
  final BevelMetric metric;
  final UnitsController units;
  final Future<List<BevelPoint>> Function(BevelMetric) load;

  @override
  State<BevelHistory> createState() => _HistoryState();
}

class _HistoryState extends State<BevelHistory>
    with RevisionReload<BevelHistory>, NightHistoryReload<BevelHistory> {
  late BevelMetric _metric = widget.metric;
  late Future<List<BevelPoint>> _points = _load();

  @override
  bool get followsNight => widget.window == null && switch (widget.metric) {
    BevelMetric.restingBpm ||
    BevelMetric.hrvMs ||
    BevelMetric.sleepSdnn ||
    BevelMetric.breathsPerMinute ||
    BevelMetric.experimentalOxygen ||
    BevelMetric.sleepMinutes ||
    BevelMetric.skinTempC => true,
    _ => false,
  };

  @override
  bool get revisionReloads => widget.window != null || followsNight || widget.metric == BevelMetric.steps;

  @override
  void reload() {
    final next = _load();
    setState(() {
      _points = next;
    });
  }

  Future<List<BevelPoint>> _load() async {
    final rows = await widget.load(_metric);
    return [...rows]..sort((a, b) => b.date.compareTo(a.date));
  }

  void _openSteps(String day) {
    Navigator.of(context).push<void>(
      MaterialPageRoute(builder: (c) => RelayGlass.page(c, (_) => DayStepsDetail.history(day))),
    );
  }

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c)!;
    final metric = _metric;
    final window = widget.window;
    final name = metric == BevelMetric.heartRate ? l.ecgAvgHr : metric._label(l);
    return RelayGlass.page(
      c,
      (c) => Scaffold(
        body: SafeArea(
          bottom: window == null,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: S.x4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                NavBar(l.readinessDetailHistoryTitle),
                if (window != null) Align(alignment: AlignmentDirectional.centerStart, child: window.picker(c)),
                Expanded(
                  child: FutureBuilder<List<BevelPoint>>(
                    future: _points,
                    builder: (context, snapshot) {
                      final p = RelayGlass.of(context);
                      Widget heading() {
                        if (window != null) {
                          return Padding(
                            padding: const EdgeInsets.symmetric(vertical: S.x3),
                            child: window.ranges(context),
                          );
                        }
                        if (!metric._hrv) return Text(name, style: F.t2.copyWith(color: p.ink));
                        return _hrvSwitch(l, metric, p.on(RelayInk.teal), (next) {
                          if (next == _metric) return;
                          _metric = next;
                          reload();
                        });
                      }
                      if (snapshot.connectionState != ConnectionState.done) {
                        final loading = Center(child: CircularProgressIndicator(semanticsLabel: l.activityLoading));
                        return window == null && !metric._hrv ? loading : ListView(children: [heading(), loading]);
                      }
                      if (snapshot.hasError) {
                        return ListView(
                          children: [
                            heading(),
                            Text(l.bevelHistoryError, style: F.body.copyWith(color: p.ink)),
                            const SizedBox(height: S.x4),
                            BigButton(l.homeTryAgain, onTap: reload),
                          ],
                        );
                      }
                      final rows = snapshot.requireData;
                      final explanation = switch (metric) {
                        BevelMetric.heartRate when window != null => '${l.ecgAvgHr} · ${l.settingsBackupDaily}',
                        BevelMetric.hrvMs => l.relayEntireSleepHrv,
                        BevelMetric.sleepSdnn => '${l.healthSubOvernight} · ${l.investigateSdnn}',
                        BevelMetric.experimentalOxygen => l.relayStrapOxygenMissing,
                        _ => null,
                      };
                      if (rows.isEmpty) {
                        return SingleChildScrollView(
                          padding: EdgeInsets.only(bottom: window == null ? 0 : MediaQuery.paddingOf(c).bottom),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              heading(),
                              if (explanation != null)
                                Text(explanation, style: F.body.copyWith(color: p.ink2)),
                              if (metric != BevelMetric.experimentalOxygen)
                                Text(
                                  window == null ? l.metricDetailNoHistoryYet(name)
                                      : '${l.readinessDetailLastNDays(window.days)} · ${l.workoutNoReadingValue}',
                                  style: F.body.copyWith(color: p.ink2),
                                ),
                            ],
                          ),
                        );
                      }

                      final date = DateFormat.yMMMd(l.localeName);
                      return ListenableBuilder(
                        listenable: widget.units,
                        builder: (_, _) => ListView.builder(
                          key: metric == BevelMetric.steps ? PageStorageKey((metric, window?.days)) : null,
                          itemCount: rows.length + 1,
                          itemBuilder: (_, i) {
                            if (i == 0) {
                              return Padding(
                                padding: EdgeInsets.only(top: window == null ? S.x4 : 0, bottom: S.x4),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    heading(),
                                    if (metric == BevelMetric.heartRate && window != null)
                                      Text(explanation!, style: F.body.copyWith(color: p.ink2)),
                                    if (window != null || (metric != BevelMetric.steps && rows.length > 1))
                                      BevelTrend(rows, metric, widget.units, name, key: ValueKey(metric), window: window),
                                    if (explanation != null && metric != BevelMetric.heartRate)
                                      Text(explanation, style: F.body.copyWith(color: p.ink2)),
                                  ],
                                ),
                              );
                            }
                            final row = rows[i - 1];
                            final local = row.date.toLocal();
                            final stepDay = metric == BevelMetric.steps ? dayLabelOf(local) : null;
                            final value = metric._format(l, widget.units, row.value);
                            Widget reading(bool stale) => _Reading(
                              label: [
                                date.format(local),
                                if (row.pending && value != null) l.relayNightPreliminary,
                              ].join(' · '),
                              value:
                                  value ??
                                  (row.pending ? l.relayNightPending : l.workoutNoReadingValue),
                              detail: [if (row.pending) l.relayNightNote].join(' · '),
                              missing: value == null,
                              stale: stale,
                              estimated: metric._estimated && (window == null || value != null),
                              disclosure: stepDay != null,
                              actionLabel: stepDay == null ? null : l.bevelSteps,
                              onTap: stepDay == null ? null : () => _openSteps(stepDay),
                            );
                            final first = i == 1;
                            final last = i == rows.length;
                            return Container(
                              decoration: BoxDecoration(
                                color: p.card,
                                borderRadius: BorderRadius.vertical(
                                  top: first ? R.rXl.topLeft : Radius.zero,
                                  bottom: last ? R.rXl.bottomLeft : Radius.zero,
                                ),
                              ),
                              padding: const EdgeInsets.symmetric(horizontal: S.x4),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  if (!first) Divider(height: 1, color: p.line),
                                  if ((stepDay != null || (window != null && metric == BevelMetric.activeKcal)) &&
                                      dayLabelOf(local) == todayLabel() && value != null)
                                    StepFreshness(dayLabelOf(local), reading)
                                  else
                                    reading(false),
                                ],
                              ),
                            );
                          },
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class BevelTrend extends StatefulWidget {
  const BevelTrend(this.rows, this.metric, this.units, this.name, {super.key, this.window});
  final HistoryWindow? window;
  final List<BevelPoint> rows;
  final BevelMetric metric;
  final UnitsController units;
  final String name;

  @override
  State<BevelTrend> createState() => _TrendState();
}

class _TrendState extends State<BevelTrend> {
  int _detailDays = 7;
  int get _days => widget.window?.days ?? _detailDays;
  int? _selection;

  @override
  Widget build(BuildContext context) {
    final window = widget.window;
    if (window != null && (widget.metric == BevelMetric.steps || widget.metric == BevelMetric.activeKcal)) {
      return StepFreshness(window.today, (stale) => _chart(context, stale));
    }
    return _chart(context, false);
  }

  Widget _chart(BuildContext context, bool stale) {
    final p = RelayGlass.of(context);
    final l = AppLocalizations.of(context)!;
    final metric = widget.metric;
    final window = widget.window;
    final accent = window?.accent(p) ?? p.on(metric._signal ?? (metric._estimated ? p.hot : p.coral));
    final byDay = {for (final row in widget.rows) dayLabelOf(row.date.toLocal()): row};
    final last = window?.today ?? dayLabelOf(widget.rows.first.date.toLocal());
    final dates = [for (int i = _days - 1; i >= 0; i--) dayLabelBefore(last, i)!];
    final selected = window == null ? _selection ?? _days - 1 : dates.indexOf(window.day);
    // Bars merge narrow columns. Use individual points for the 90-day view
    // so each position still denotes a single calendar day on small screens.
    final bars = window != null && _days <= 30 && (metric == BevelMetric.steps || metric._estimated);
    final position = bars ? (selected + .5) / _days : selected / (_days - 1);
    int index(double v) => bars ? (v * _days).floor().clamp(0, _days - 1) : (v * (_days - 1)).round();
    String? format(BevelPoint? row) => metric._format(l, widget.units, row?.value);
    String displayDate(String day) => DateFormat.yMMMd(l.localeName).format(DateTime.parse(day));
    String displayReading(String day) {
      final row = byDay[day];
      final value = format(row);
      return [
        value ?? (row?.pending == true ? l.relayNightPending
            : metric == BevelMetric.experimentalOxygen ? l.bandFirmwareUnavailable : l.workoutNoReadingValue),
        if (row?.pending == true && value != null) l.relayNightPreliminary,
        if (stale && day == last && value != null) l.bevelStale,
        if (metric._estimated && value != null) l.homeCaloriesEstimated,
      ].join(' · ');
    }

    String describe(double v) {
      final day = dates[index(v)];
      return '${displayDate(day)} · ${displayReading(day)}';
    }

    // Never interpolate a missing day or turn a provisional reading into a
    // settled point. The dated list below retains every supplied status.
    double? coordinate(BevelPoint? row) {
      if (row == null || row.pending || format(row) == null) return null;
      final value = row.value!.toDouble();
      return metric == BevelMetric.skinTempC ? widget.units.tempValue(value) : value;
    }

    final series = [for (final day in dates) coordinate(byDay[day])];
    final decimals =
        metric == BevelMetric.skinTempC ||
        metric == BevelMetric.breathsPerMinute ||
        metric == BevelMetric.experimentalOxygen;
    final axis = metric == BevelMetric.experimentalOxygen && series.any((v) => v != null)
        ? const AxisSpec(min: 70, max: 100, format: axisInt)
        : AxisSpec.of(series.whereType<double>(), floor: bars ? 0 : null,
            format: decimals ? axisFixed : axisInt);
    final date = DateFormat.MMMd(l.localeName);
    if (window == null && !widget.rows.any((row) => coordinate(row) != null)) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: S.x3),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (window != null)
            DayNav(day: window.day, days: dates.reversed.toList(), onDay: window.onDay)
          else
            _Segments([l.metricDetailRange7Days, l.metricDetailRange30Days], _days == 7 ? 0 : 1,
                accent, (i) => setState(() {
                  _detailDays = i == 0 ? 7 : 30;
                  _selection = null;
                })),
          const SizedBox(height: S.x4),
          Text.rich(
            TextSpan(children: [
              TextSpan(
                text: '${displayDate(dates[selected])}\n',
                style: F.body.copyWith(color: accent),
              ),
              TextSpan(
                text: displayReading(dates[selected]),
                style: (bigText(context) ? F.t2 : F.n34).copyWith(color: p.ink),
              ),
            ]),
          ),
          const SizedBox(height: S.x3),
          if (axis != null)
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(
                        height: MediaQuery.textScalerOf(context).scale(9),
                        child: bars ? CustomPaint(painter: _BarPointer(position, p.ink)) : null,
                      ),
                      Scrubber(
                        value: position,
                        step: bars ? 1 / _days : 1 / (_days - 1),
                        label: widget.name,
                        describe: describe,
                        onChanged: (v) {
                          if (window == null) {
                            setState(() => _selection = index(v));
                          } else {
                            window.onDay(dates[index(v)]);
                          }
                        },
                        child: CustomPaint(
                          size: const Size(double.infinity, 130),
                          foregroundPainter: bars
                              ? Bars([for (final (i, v) in series.indexed) i == selected ? v : null],
                                  p.ink, axis: axis)
                              : _TrendDots(series, axis, accent, p.bg, selected),
                          painter: bars ? Bars(series, accent, axis: axis) : LineChart(
                            series,
                            accent,
                            axis: axis,
                            fill: axis.min == 0,
                            dotInk: p.bg,
                            dots: false,
                            selectedX: position,
                          ),
                        ),
                      ),
                      const SizedBox(height: S.x2),
                      Wrap(
                        alignment: WrapAlignment.spaceBetween,
                        spacing: S.x2,
                        children: [
                          for (final day in [dates.first, dates.last])
                            Text(
                              date.format(DateTime.parse(day)),
                              style: F.cap.copyWith(color: p.ink2),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: S.x3),
                SizedBox(
                  height: 130 + MediaQuery.textScalerOf(context).scale(18),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      for (final tick in axis.tickValues)
                        Text(axis.format(tick), style: F.cap.copyWith(color: p.ink2)),
                    ],
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

// The marker sits outside the plot so selecting a gap cannot draw a zero.
class _BarPointer extends CustomPainter {
  const _BarPointer(this.position, this.color);
  final double position;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final x = position * size.width;
    final half = math.min(4.0, math.min(x, size.width - x));
    canvas.drawPath(Path()
      ..moveTo(x - half, 0)
      ..lineTo(x + half, 0)
      ..lineTo(x, size.height * .7)
      ..close(), Paint()..color = color);
  }

  @override
  bool shouldRepaint(_BarPointer old) => old.position != position || old.color != color;
}

class _TrendDots extends CustomPainter {
  const _TrendDots(this.series, this.axis, this.color, this.background, this.selected);
  final List<double?> series;
  final AxisSpec axis;
  final Color color, background;
  final int selected;

  @override
  void paint(Canvas canvas, Size size) {
    final point = Paint()..color = color;
    final fill = Paint()..color = background;
    for (final (i, value) in series.indexed) {
      if (value == null) continue;
      final at = Offset(size.width * i / (series.length - 1), size.height * (1 - axis.t(value)));
      final radius = i == selected ? 6.0 : series.length == 7 ? 4.5 : 2.5;
      canvas.drawCircle(at, radius, point);
      canvas.drawCircle(at, radius - 2, fill);
    }
  }

  @override
  bool shouldRepaint(_TrendDots old) => old.selected != selected || old.color != color ||
      old.background != background || old.axis != axis || !listEquals(old.series, series);
}
