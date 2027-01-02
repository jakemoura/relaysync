import 'dart:async';

import 'package:flutter/cupertino.dart'
    show CupertinoActionSheet, CupertinoActionSheetAction, showCupertinoModalPopup;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderAbstractViewport;
import 'package:provider/provider.dart';

import '../../ble/band_status_l10n.dart';
import '../../compute/profile.dart';
import '../../data/day_label.dart';
import '../../data/db.dart' show LocalDb;
import '../../data/local_repository.dart';
import '../../health/apple_sync_history.dart';
import '../../health/health_permission_status.dart' show HealthPermType;
import '../../l10n/app_localizations.dart';
import '../../models/overnight_vitals.dart';
import '../../state/app_state.dart';
import '../../state/clock_format.dart';
import '../../state/relay_activity.dart';
import '../../state/relay_band.dart';
import '../../state/relay_dashboard_day.dart';
import '../../state/units_controller.dart';
import '../onboarding/profile_setup.dart';
import '../profile/alarm.dart';
import '../profile/devices.dart' show RePair;
import '../profile/profile.dart' show goto;
import '../profile/relay_settings.dart';
import '../ui2.dart';
import 'bevel_dashboard.dart';
import 'day_steps.dart' show liveBandHasNoCounter;
import 'home_screen.dart' show dbRebuiltCard;
import 'relay_apple_history.dart';
import 'relay_oxygen.dart';
import 'relay_sleep_history.dart';
import 'signal.dart';
import 'sleep_detail.dart' show SleepData;

String _restingProfileHint(AppLocalizations l, Map<String, dynamic>? user) {
  final profile = Profile.fromMap(user);
  final fields = [
    if (profile.sex == null) l.profileSetupSexHeader,
    if (!plausibleAgeYears(profile.ageYears ?? 0)) l.profileSetupAgeLabel,
    if (!plausibleHeightCm(profile.heightCm ?? 0)) l.profileSetupHeightLabel,
    if (!plausibleWeightKg(profile.weightKg ?? 0)) l.profileSetupWeightLabel,
  ];
  return '${l.profileEditProfile}: ${fields.isEmpty ? l.profileEditProfileSub : fields.join(' · ')}';
}

Map<BevelMetric, num?> _nightValues(OvernightVitals? night) => {
  BevelMetric.sleepMinutes: night?.sleepMinutes,
  BevelMetric.restingBpm: night?.restingBpm,
  BevelMetric.hrvMs: night?.hrvMs,
  BevelMetric.breathsPerMinute: night?.respirationPerMinute,
  BevelMetric.skinTempC: night?.skinTemperatureC,
};

// getDayHrv can fall back to a previous bundle for Today. Require the exact
// sleep window in the same read before using its whole-night SDNN or stages.
Future<({num? sdnn, List<SleepStage?> stages})> _sleepDetails(
  LocalRepository repo,
  String day,
  OvernightVitals? night, {
  bool includeStages = false,
}) async {
  const empty = (sdnn: null, stages: <SleepStage?>[]);
  if (night == null || night.wakeDay != day || night.isPrior && day == todayLabel()) return empty;
  final window = night.sleepWindow;
  if (window == null) return empty;
  final sleep = await repo.getSleepHistoryNight(day);
  if (sleep['onset_ts'] != (window.start.millisecondsSinceEpoch / 1000).round() ||
      sleep['wake_ts'] != (window.end.millisecondsSinceEpoch / 1000).round() ||
      sleep['health_sleep_disputed'] == true) {
    return empty;
  }
  final sdnn = (await repo.getDayHrv(day))['sdnn'];
  return (
    sdnn: sdnn is num && sdnn.isFinite && sdnn >= 0 ? sdnn : null,
    stages: includeStages ? SleepData.stagesOf(sleep) : const <SleepStage?>[],
  );
}

AppleSyncEntry? latestDaytimeSdnn(AppleSyncDay data, DateTime now) {
  if (data.day != dayLabelOf(now)) return null;
  AppleSyncEntry? latest;
  for (final entry in data.entries) {
    final start = entry.start, end = entry.end, value = entry.value;
    if (entry.type != HealthPermType.hrv || entry.status == AppleSyncStatus.denied ||
        start == null || end == null || dayLabelOf(start.toLocal()) != data.day ||
        end.isAfter(now) || end.difference(start) != const Duration(minutes: 5) ||
        value == null || !value.isFinite || value < 0) {
      continue;
    }
    if (latest == null || end.isAfter(latest.end!)) latest = entry;
  }
  return latest;
}

Future<List<BevelPoint>> _history(
  AppState app,
  BevelMetric metric,
  DateTime now, {
  int? days,
  bool Function()? current,
}) async {
  final repo = app.repo;
  if (repo == null) throw StateError('Dashboard store unavailable');
  final today = dayLabelOf(now);
  if (metric == BevelMetric.experimentalOxygen) {
    return [
      for (final entry in app.oxygen.value.nights.entries)
        if (entry.value.value != null && entry.key.compareTo(today) <= 0)
          BevelPoint(date: DateTime.parse(entry.key), value: entry.value.value),
    ];
  }
  final profile = app.user;
  final first = days == null ? null : dayLabelBefore(today, days - 1)!;
  final dates = {today, ...await repo.availableDays()}
      .where(
        (date) =>
            date.compareTo(today) <= 0 &&
            (first == null || date.compareTo(first) >= 0) &&
            dayLabelBefore(date, 0) == date,
      )
      .toList();
  if (days != null) dates.sort((a, b) => b.compareTo(a));
  final rows = <BevelPoint>[];
  // Decode one stored day at a time, never a month of raw curves at once.
  for (final date in dates.take(days ?? 30)) {
    if (current != null && !current()) return [];
    final num? value;
    var pending = false;
    switch (metric) {
      case BevelMetric.sleepSdnn:
        value = await repo.sharingDayReads(() async {
          final night = date == today
              ? OvernightVitals.forDashboardDay(await repo.getTodayWithoutSleepHrv(), today)
              : await repo.getPastNight(date, includeHrv: false);
          pending = date == today && night?.isUpdating == true;
          return (await _sleepDetails(repo, date, night)).sdnn;
        });
      case BevelMetric.heartRate:
        value = await repo.primaryAverageHr(date);
      case BevelMetric.restingKcal:
        value = RelayActivity(date, null).energyAt(now, profile).restingKcal;
      case BevelMetric.steps || BevelMetric.activeKcal:
        final activity = await RelayActivity.load(repo, date);
        value = metric == BevelMetric.steps
            ? activity.steps
            : activity.energyAt(now, profile).activeKcal;
      default:
        final includeHrv = metric == BevelMetric.hrvMs;
        final night = date == today
            ? OvernightVitals.forDashboardDay(
                includeHrv ? await repo.getToday() : await repo.getTodayWithoutSleepHrv(),
                today,
              )
            : await repo.getPastNight(date, includeHrv: includeHrv);
        value = night?.wakeDay == date ? _nightValues(night)[metric] : null;
        pending = date == today && night?.isUpdating == true;
    }
    rows.add(BevelPoint(date: DateTime.parse(date), value: value, pending: pending));
  }
  return rows.any((row) => row.value != null || row.pending) ? rows : [];
}

class _HistoryTab extends StatefulWidget {
  const _HistoryTab({super.key});

  @override
  State<_HistoryTab> createState() => _HistoryTabState();
}

class _HistoryTabState extends State<_HistoryTab>
    with RevisionReload<_HistoryTab>, NightHistoryReload<_HistoryTab> {
  BevelMetric _metric = BevelMetric.sleepMinutes;
  int _days = 7;
  String? _day;
  String _today = todayLabel();
  int _refresh = 0;

  @override
  bool get revisionReloads => false;

  @override
  void reload() => setState(() {
    _today = todayLabel();
    _refresh++;
  });

  @override
  Widget build(BuildContext context) {
    final app = context.read<AppState>();
    final metric = _metric;
    final days = _days;
    final today = _today;
    final first = dayLabelBefore(today, days - 1)!;
    // Sleep's More action can expose older sessions. Its loaded rows bound
    // selection; other metrics must stay within their chart's calendar days.
    final inRange = _day != null && _day!.compareTo(first) >= 0 && _day!.compareTo(today) <= 0;
    final window = HistoryWindow(
      metric: metric,
      days: days,
      today: today,
      day: metric == BevelMetric.sleepMinutes || inRange ? _day ?? today : today,
      onMetric: (value) => setState(() {
        if (!inRange) _day = null;
        _metric = value;
      }),
      onDays: (value) => setState(() {
        _days = value;
        if (_day != null && _day!.compareTo(dayLabelBefore(today, value - 1)!) < 0) _day = null;
      }),
      onDay: (day) {
        if (mounted) setState(() => _day = day);
      },
    );
    final key = ValueKey((metric, days, today));
    // Profile saves notify listeners without advancing the insights revision.
    final energyInputs = switch (metric) {
      BevelMetric.activeKcal => context.select<AppState, double?>((a) => Profile.fromMap(a.user).weightKg),
      BevelMetric.restingKcal => context.select<AppState, (double?, double?, int?, String?)>((a) {
        final profile = Profile.fromMap(a.user);
        return (profile.weightKg, profile.heightCm, profile.ageYears, profile.sex);
      }),
      _ => null,
    };

    Future<List<BevelPoint>> load(BevelMetric metric) {
      final token = beginRead(#metric);
      return _history(
        app,
        metric,
        DateTime.now(),
        days: days,
        current: () =>
            stillNewest(#metric, token) && _metric == metric && _days == days && _today == today,
      );
    }

    return switch (metric) {
      BevelMetric.sleepMinutes => RelaySleepHistory(key: key, window: window),
      BevelMetric.experimentalOxygen => RelayOxygen(
        key: key,
        controller: app.oxygen,
        today: today,
        window: window,
      ),
      _ => BevelHistory(
        metric,
        context.watch<UnitsController>(),
        load,
        key: ValueKey((metric, days, today, _refresh, energyInputs)),
        window: window,
      ),
    };
  }
}

class RelayHome extends StatefulWidget {
  const RelayHome({
    super.key,
    this.now = DateTime.now,
    this.endSleep,
  });

  final DateTime Function() now;
  final Future<bool> Function(String date)? endSleep;

  @override
  RelayHomeState createState() => RelayHomeState();
}

class RelayHomeState extends State<RelayHome>
    with RevisionReload<RelayHome>, WidgetsBindingObserver {
  SignalTab _tab = SignalTab.today;
  final _pages = PageController(keepPage: false);
  Key _historyKey = UniqueKey();

  void showSettings() => _select(SignalTab.settings);

  void _select(SignalTab tab) {
    if (!_pages.hasClients || ModalRoute.isCurrentOf(context) == false) return;
    _pages.jumpToPage(tab.index);
  }

  void _changedPage(int index) {
    final next = SignalTab.values[index];
    if (next == _tab) return;
    setState(() => _tab = next);
    if (next == SignalTab.today) reload();
  }

  void _openSleep() {
    setState(() => _historyKey = UniqueKey());
    _select(SignalTab.history);
  }

  // Taps jump directly. A drag moves the pages under a single stationary bar.
  @override
  Widget build(BuildContext context) => RelayGlass.page(context, (c) => PopScope<Object?>(
    canPop: _tab == SignalTab.today,
    onPopInvokedWithResult: (popped, _) {
      if (!popped) _select(SignalTab.today);
    },
    child: Scaffold(
      extendBody: true,
      backgroundColor: P.of(c).bg,
      bottomNavigationBar: SignalBar(_tab, _select),
      body: PageView.custom(
        controller: _pages,
        onPageChanged: _changedPage,
        childrenDelegate: SliverChildListDelegate(
          [
            for (final tab in SignalTab.values)
              KeepAlive(
                keepAlive: tab == SignalTab.today || tab == SignalTab.history,
                child: TickerMode(
                  enabled: tab == _tab,
                  child: RepaintBoundary(
                    child: switch (tab) {
                      SignalTab.today => Builder(builder: _dashboard),
                      SignalTab.history => _HistoryTab(key: _historyKey),
                      SignalTab.alarms => const AlarmScreen(),
                      SignalTab.settings => const RelaySettings(),
                    },
                  ),
                ),
              ),
          ],
          addAutomaticKeepAlives: false,
          addRepaintBoundaries: false,
          addSemanticIndexes: false,
        ),
      ),
    ),
  ));

  RelayDashboardDay? _day;
  int _dayToken = 0;
  bool _reviewAfterRead = false;
  final _endSleepNoticeKey = GlobalKey();
  String? _endSleepNotice;
  VoidCallback? _dismissEndSleepBar;
  num? _sleepSdnn;
  List<SleepStage?> _stages = const [];
  AppleSyncEntry? _latestSdnn;
  Timer? _tick;
  bool _manualSyncPending = false;
  bool _endingSleep = false;
  bool _foreground = true;
  late String _date = dayLabelOf(widget.now());
  AppState? _source;
  final _pulse = <({int at, int bpm})>[];
  String? _strap;
  int? _lastStamp;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final app = context.read<AppState>();
    if (identical(_source, app)) return;
    _source?.removeListener(_observePulse);
    _source?.oxygen.removeListener(_oxygenChanged);
    _pulse.clear();
    _lastStamp = null;
    _source = app..addListener(_observePulse);
    app.oxygen.addListener(_oxygenChanged);
    unawaited(app.oxygen.refresh());
    _observePulse();
  }

  void _oxygenChanged() {
    if (mounted) setState(() {});
  }

  // The shared BPM buffer has no wrist or time metadata. Only connect samples
  // observed here, including state changes between two rendered frames.
  void _observePulse() {
    final app = _source!;
    final now = DateTime.now();
    final bpm = relayBand(app, now).bpm;
    final strap = app.paired?.remoteId;
    if (_strap != strap) {
      _strap = strap;
      _pulse.clear();
      _lastStamp = null;
    }
    final at = app.dashboardPulseAt;
    if (!_foreground ||
        bpm == null ||
        at == null ||
        app.device.wristOn != true) {
      _pulse.clear();
      _lastStamp = at ?? _lastStamp;
      return;
    }
    final previous = _lastStamp;
    if (at == previous) return;
    if ((previous != null && at < previous) ||
        app.liveHrTrace(LocalDb.kPrimaryDeviceId).lastOrNull != bpm) {
      _pulse.clear();
      return;
    }
    _lastStamp = at;
    _pulse.removeWhere(
      (s) =>
          s.at <
          now.millisecondsSinceEpoch - AppState.liveHrMaxAge.inMilliseconds,
    );
    if (_pulse.length == AppState.liveHrTraceMax) _pulse.removeAt(0);
    _pulse.add((at: at, bpm: bpm));
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    AppleSyncHistory.revision.addListener(_readLatestSdnn);
    _readLatestSdnn();
    reload();
  }

  Future<void> _readLatestSdnn() async {
    final token = beginRead(#daytimeSdnn);
    final app = context.read<AppState>();
    if (!_foreground || !app.healthIsApple) return;
    final date = dayLabelOf(widget.now());
    AppleSyncEntry? reading;
    try {
      final day = await app.appleSyncDay(date);
      reading = latestDaytimeSdnn(day, widget.now());
    } on Exception catch (error) {
      debugPrint('[dashboard] SDNN read failed: ${error.runtimeType}');
    }
    if (stillNewest(#daytimeSdnn, token) && _foreground && date == dayLabelOf(widget.now())) {
      setState(() => _latestSdnn = reading);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive) return;
    _foreground = state == AppLifecycleState.resumed;
    _tick?.cancel();
    _observePulse();
    if (_foreground) {
      setState(() => _date = dayLabelOf(widget.now()));
      unawaited(_source?.oxygen.refresh());
      _readLatestSdnn();
      reload();
    }
  }

  @override
  void dispose() {
    _pages.dispose();
    AppleSyncHistory.revision.removeListener(_readLatestSdnn);
    _source?.removeListener(_observePulse);
    _source?.oxygen.removeListener(_oxygenChanged);
    WidgetsBinding.instance.removeObserver(this);
    _tick?.cancel();
    super.dispose();
  }

  @override
  Future<void> reload() async {
    final token = beginRead(#today);
    final repo = context.read<AppState>().repo;
    if (!_foreground || repo == null) return;
    final now = widget.now();
    final (day, details) = await repo.sharingDayReads(() async {
      final day = await RelayDashboardDay.load(repo, now);
      try {
        return (day, await _sleepDetails(repo, day.activity.dayId, day.night, includeStages: true));
      } on Exception catch (error) {
        debugPrint('[dashboard] sleep detail read failed: ${error.runtimeType}');
        return (day, null);
      }
    });
    if (stillNewest(#today, token) &&
        _foreground &&
        day.activity.dayId == dayLabelOf(widget.now())) {
      if (day.night?.isUpdating != true || day.night?.matchesDetection(_day?.night) != true) {
        _clearEndSleepNotice();
      }
      setState(() {
        _dayToken = token;
        _day = day;
        _sleepSdnn = details?.sdnn;
        _stages = details?.stages ?? const [];
      });
      if (_reviewAfterRead && day.night?.isUpdating == true && day.night?.endSleepWindow != null) {
        _showEndSleepNotice(AppLocalizations.of(context)!.relaySleepRecordChanged);
      }
      _reviewAfterRead = false;
    }
  }

  void _schedule(DateTime now, int? liveAt) {
    _tick?.cancel();
    if (!_foreground) return;
    final ms = now.millisecondsSinceEpoch;
    final minute = DateTime.fromMillisecondsSinceEpoch(ms - ms % 60000 + 60000);
    final expiry = liveAt == null
        ? minute
        : DateTime.fromMillisecondsSinceEpoch(
            liveAt + AppState.liveHrMaxAge.inMilliseconds + 1,
          );
    var next = expiry.isBefore(minute) ? expiry : minute;
    final wake = _day?.night?.endSleepWindow?.end;
    if (wake != null && wake.isAfter(now) && wake.isBefore(next)) next = wake;
    _tick = Timer(
      _date == dayLabelOf(now) ? next.difference(now) : Duration.zero,
      () {
        final date = dayLabelOf(widget.now());
        if (date != _date) {
          _readLatestSdnn();
          reload();
        }
        setState(() => _date = date);
      },
    );
  }

  Future<void> _sync() async {
    final app = context.read<AppState>();
    if (_manualSyncPending || app.syncingNow || !app.isPaired) return;
    setState(() => _manualSyncPending = true);
    try {
      await app.syncNow();
    } on Exception catch (error) {
      debugPrint('[dashboard] sync failed: ${error.runtimeType}');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              AppLocalizations.of(context)!.devicesCouldNotReachSensor,
            ),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _manualSyncPending = false);
        reload();
      }
    }
  }

  void _clearEndSleepNotice() {
    _dismissEndSleepBar?.call();
    _dismissEndSleepBar = null;
    if (_endSleepNotice != null) setState(() => _endSleepNotice = null);
  }

  void _showEndSleepNotice(String message, {String? compact}) {
    _clearEndSleepNotice();
    if (bigText(context) || MediaQuery.sizeOf(context).height < 680) {
      setState(() => _endSleepNotice = compact ?? message);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_foreground || _tab != SignalTab.today) return;
        final notice = _endSleepNoticeKey.currentContext;
        final box = notice?.findRenderObject();
        if (notice == null || box == null) return;
        // The dashboard scrolls behind the bar. Reveal just the obscured
        // portion so the retry button stays in view.
        final position = Scrollable.of(notice, axis: Axis.vertical).position;
        final bottom = RenderAbstractViewport.of(box).getOffsetToReveal(box, 1).offset;
        final target = bottom + MediaQuery.paddingOf(notice).bottom + S.x2;
        if (target > position.pixels) {
          position.jumpTo(target.clamp(position.minScrollExtent, position.maxScrollExtent));
        }
      });
      return;
    }
    // A queued bar cannot be closed until the preceding message has left.
    var visible = false;
    late final ScaffoldFeatureController<SnackBar, SnackBarClosedReason> bar;
    void dismiss() {
      if (visible) bar.close();
    }
    _dismissEndSleepBar = dismiss;
    bar = ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(message),
      onVisible: () {
        visible = true;
        if (_dismissEndSleepBar != dismiss) bar.close();
      },
    ));
    bar.closed.then((_) {
      if (_dismissEndSleepBar == dismiss) _dismissEndSleepBar = null;
    });
  }

  Future<void> _confirmEndSleep(String date, OvernightVitals displayed) async {
    if (_endingSleep || ModalRoute.isCurrentOf(context) == false) return;
    final window = displayed.endSleepWindow;
    if (window == null) return;
    _clearEndSleepNotice();
    final l = AppLocalizations.of(context)!;
    if (window.end.isAfter(widget.now())) {
      setState(() {});
      _showEndSleepNotice(l.relaySleepRecordChanged);
      return;
    }
    String time(DateTime t) => formatClock(t.toLocal().hour, t.toLocal().minute);
    final range = '${time(window.start)} – ${time(window.end)}';
    final confirm = await showCupertinoModalPopup<bool>(
      context: context,
      builder: (c) => CupertinoActionSheet(
        title: Text(l.relayEndSleepTitle, style: TextStyle(color: P.of(c).ink)),
        message: Text(l.relayEndSleepBody(range), style: TextStyle(color: P.of(c).ink2)),
        actions: [
          CupertinoActionSheetAction(
            isDefaultAction: true,
            onPressed: () => Navigator.pop(c, true),
            child: Text(l.relayEndSleep),
          ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(c, false),
          child: Text(l.actionCancel),
        ),
      ),
    );
    if (!mounted || confirm != true || _endingSleep) return;
    final app = context.read<AppState>();
    // A correction may change the stages without changing either time.
    final now = widget.now();
    if (!_foreground || date != dayLabelOf(now)) return;
    if (!stillNewest(#today, _dayToken)) {
      _reviewAfterRead = true;
      return;
    }
    final night = _day?.night;
    if (night == null || !night.isUpdating || night.wakeDay != date) {
      return;
    }
    if (!displayed.matchesDetection(night) || window.end.isAfter(now)) {
      setState(() {});
      _showEndSleepNotice(l.relaySleepRecordChanged);
      return;
    }
    if (app.syncingNow || _manualSyncPending) {
      _showEndSleepNotice(l.relayEndSleepError);
      return;
    }
    bool stillCurrent() => mounted && _day?.night?.isUpdating == true &&
        displayed.matchesDetection(_day?.night) && date == dayLabelOf(widget.now());
    setState(() => _endingSleep = true);
    try {
      final ended = await (widget.endSleep?.call(date) ??
          app.endPreliminarySleep(date, expected: displayed));
      if (!mounted) return;
      if (ended) {
        await reload();
      } else if (stillCurrent()) {
        _showEndSleepNotice(l.relayEndSleepError, compact: l.sleepLiveEndFailed);
      }
    } catch (error) {
      debugPrint('[dashboard] end sleep failed: ${error.runtimeType}');
      if (stillCurrent()) _showEndSleepNotice(l.sleepLiveEndFailed);
    } finally {
      if (mounted) setState(() => _endingSleep = false);
    }
  }

  Widget _dashboard(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final now = widget.now();
    final app = context.read<AppState>();
    final band = context.select<AppState, RelayBand>(
      (a) => relayBand(a, DateTime.now()),
    );
    context.select<AppState, int>((a) => a.liveHrTraceRev);
    final wristOn = context.select<AppState, bool?>((a) => a.device.wristOn);
    final liveAt = context.select<AppState, int?>((a) => a.dashboardPulseAt);
    final bpm = liveAt == null ? null : band.bpm;
    final cutoff =
        now.millisecondsSinceEpoch - AppState.liveHrMaxAge.inMilliseconds;
    final trace = _pulse.where((s) => s.at >= cutoff);
    final paired = context.select<AppState, bool>((a) => a.isPaired);
    final noCounter = liveBandHasNoCounter(context) == true;
    // The recent-records window can outlive the link. It prevents duplicate
    // taps, but doesn't mean a new connection is being attempted.
    final recentData = context.select<AppState, bool>((a) => a.syncingNow);
    final syncing = recentData || _manualSyncPending;
    // The manual request can still be waiting for phone steps after the
    // band session has ended.
    final sessionBusy = context.select<AppState, bool>((a) => a.busy);
    final reconnecting = _manualSyncPending && sessionBusy && !band.connected;
    final profile = context.select<AppState, Map<String, dynamic>?>(
      (a) => a.user,
    );
    _schedule(now, bpm == null ? null : trace.firstOrNull?.at ?? liveAt);
    final date = dayLabelOf(now);
    final day = _day?.activity.dayId == date ? _day : null;
    final night = day?.night;
    final oxygen = app.oxygen.value;
    final reading = night?.wakeDay == date ? oxygen.nights[date] : null;
    final activity = day?.activity ?? RelayActivity(date, null);
    final energy = activity.energyAt(now, profile);
    final last = band.lastSync;
    final staleActivity = activity.steps != null && relayActivityStale(band, now);
    final fault = band.fault == null
        ? null
        : localizedBandStatus(context, band.fault!);
    SyncPhase? syncPhase() {
      if (!paired || !syncing) return null;
      if (fault != null) return SyncPhase.unavailable;
      if (band.connected && recentData) return SyncPhase.syncing;
      if (reconnecting) return SyncPhase.connecting;
      return _manualSyncPending ? SyncPhase.working : SyncPhase.unavailable;
    }

    void pair() => goto(context, const RePair());
    void openEditProfile() =>
        goto(context, const ProfileSetupScreen(bevel: true, editing: true));
    final readings = <BevelMetric, num?>{
      BevelMetric.heartRate: bpm,
      ..._nightValues(night),
      BevelMetric.sleepSdnn: day == null ? null : _sleepSdnn,
      BevelMetric.experimentalOxygen: reading?.value,
      BevelMetric.steps: activity.steps,
      BevelMetric.activeKcal: energy.activeKcal,
      BevelMetric.restingKcal: energy.restingKcal,
    };
    return BevelDashboard(
      now: widget.now,
      connected: band.connected,
      trace: wristOn == true && bpm != null && _pulse.lastOrNull?.at == liveAt
          ? trace.toList(growable: false)
          : const [],
      batteryPct: band.batteryPct,
      batteryStale: band.batteryStale,
      lastSync: band.lastSync,
      units: context.watch<UnitsController>(),
      wakeDay: night?.wakeDay,
      sleepWindow: night?.sleepWindow,
      stages: day == null ? const [] : _stages,
      latestSdnn: switch (_latestSdnn) {
        AppleSyncEntry(:final start?, :final end?, :final value?)
            when dayLabelOf(start.toLocal()) == date && !end.isAfter(now) => (at: end, value: value),
        _ => null,
      },
      isPrior: night?.isPrior ?? false,
      nightUpdating: night?.isUpdating ?? false,
      hasPreliminaryReadings: night?.hasPreliminaryReadings == true ||
          (night?.isUpdating == true && reading?.value != null),
      onEndSleep: night != null && night.wakeDay == date && night.isUpdating &&
              night.endSleepWindow?.end.isAfter(now) == false && !syncing && !_endingSleep
          ? () => _confirmEndSleep(date, night)
          : null,
      endingSleep: _endingSleep,
      endSleepNotice: _endSleepNotice,
      endSleepNoticeKey: _endSleepNoticeKey,
      readings: readings,
      stale: {
        if (staleActivity) ...[BevelMetric.steps, BevelMetric.activeKcal],
      },
      staleAt: {
        if (staleActivity && last != null && dayLabelOf(last) == date)
          for (final metric in [BevelMetric.steps, BevelMetric.activeKcal])
            metric: last,
      },
      missingReasons: {
        BevelMetric.heartRate: !paired
            ? l.liveHrNotPairedWhy
            : !band.connected
            ? l.liveHrNotConnectedWhy
            : wristOn == false
            ? l.dayTimelineBandOffWrist
            : l.liveHrNoReadingTitle,
        BevelMetric.sleepMinutes: l.sleepDetailNoNightTitle,
        BevelMetric.experimentalOxygen: reading?.value == null && oxygen.enabled &&
                (oxygen.busy || night?.isUpdating == true || reading?.pending == true)
            ? l.relayNightPending
            : l.bandFirmwareUnavailable,
        BevelMetric.steps: noCounter
            ? l.relayStepsUnsupported
            : paired && day != null && !day.failed
            ? l.relayStepsMissing
            : l.relayStepsUnavailable,
        BevelMetric.activeKcal: activity.steps == null
            ? l.bevelActiveNeedsSteps
            : '${l.activitySetupCaloriesNeedWeight} ${l.profileEditProfile}',
        if (energy.restingKcal == null)
          BevelMetric.restingKcal: _restingProfileHint(l, profile),
        for (final metric in [
          BevelMetric.hrvMs,
          BevelMetric.sleepSdnn,
          BevelMetric.restingBpm,
          BevelMetric.breathsPerMinute,
          BevelMetric.skinTempC,
        ])
          metric: night?.wakeDay == null
              ? l.healthWhyNoReadingLastNight
              : l.readinessDetailNotMeasured,
      },
      bandWarning: fault == null
          ? null
          : StatusCard(
              fault.title,
              fault.reason,
              fix: fault.fix ?? '',
              pad: const EdgeInsets.symmetric(horizontal: S.x2, vertical: S.x4),
            ),
      warnings: [
        ?dbRebuiltCard(app.dbRebuild, l),
        if (day?.failed == true || app.repo == null)
          StatusCard(
            l.homeLoadFailedTitle,
            l.homeLoadFailedBody,
            fix: l.homeTryAgain,
            onFix: reload,
          ),
        if (!paired)
          StatusCard(
            l.devicesNoBandPaired,
            l.pairingSkipNote,
            fix: l.devicesPairABand,
            onFix: pair,
          ),
      ],
      syncPhase: syncPhase(),
      onSync: paired && !syncing ? _sync : null,
      profileActions: {
        if (activity.steps != null && energy.activeKcal == null)
          BevelMetric.activeKcal: openEditProfile,
        if (energy.restingKcal == null)
          BevelMetric.restingKcal: openEditProfile,
      },
      connectionAction: !paired
          ? (label: l.devicesPairABand, run: pair)
          : syncing
          ? null
          : (label: l.devicesSyncNow, run: _sync),
      alarmEntry: const RelayAlarmEntry(),
      appleHistoryEntry: app.healthIsApple
          ? RelayAppleHistory.entry(day: date)
          : null,
      onOxygenHistory: () => Navigator.of(context).push<void>(
        MaterialPageRoute(builder: (_) => RelayOxygen(controller: app.oxygen, today: date)),
      ),
      onSleepHistory: _openSleep,
      loadHistory: (metric) => _history(app, metric, widget.now()),
    );
  }
}
