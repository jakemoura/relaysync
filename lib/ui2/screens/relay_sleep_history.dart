import 'dart:async';

import 'package:flutter/cupertino.dart' as ios;
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show SemanticsService;
import 'package:intl/intl.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import '../../compute/nap_edits.dart';
import '../../data/day_label.dart';
import '../../data/db.dart';
import '../../l10n/app_localizations.dart';
import '../../state/app_state.dart';
import '../../state/clock_format.dart';
import '../../state/live_sleep_policy.dart';
import '../../state/relay_sleep_history.dart';
import '../ui2.dart';
import 'bevel_dashboard.dart' show HistoryWindow;
import 'metric_detail.dart' show DayNav;
import 'naps.dart';
import 'signal.dart';
import 'sleep_detail.dart' show SleepData;

String _duration(AppLocalizations l, num minutes) {
  final number = NumberFormat.decimalPattern(l.localeName);
  return l.supplementHoursMinutesValue(
    number.format(minutes.round() ~/ 60),
    number.format(minutes.round() % 60),
  );
}

String _stamp(AppLocalizations l, DateTime time) =>
    '${DateFormat.yMMMd(l.localeName).format(time)} · ${formatClock(time.hour, time.minute)}';

String _shiftedNote(AppLocalizations l, DateTime wake) =>
    l.relaySleepShifted(DateFormat.yMMMd(l.localeName).format(wake));

String _napRules(AppLocalizations l) =>
    l.guideAddNapRulesBody('${kMinManualNapSec ~/ 60}', '${kMaxManualNapSec ~/ 3600}');

String _kind(AppLocalizations l, RelaySleepSession row) => [
  row.nap ? l.dayTimelineNap : l.healthRowSleep,
  if (row.removed)
    l.napsRemovedSection
  else if (row.updating)
    row.minutes == null && row.preliminaryWindow == null
        ? l.relayNightPending
        : l.relayNightPreliminary
  else if (row.manual)
    l.napsYouLoggedThis,
].join(' · ');

String _failure(AppLocalizations l, Object error) {
  debugPrint('[sleep history] ${error.runtimeType}');
  if (error is SleepCorrectionUnavailable) {
    return l.sleepDetailCorrectionUnavailable;
  }
  return l.sleepDetailCorrectionNotSaved;
}

Future<void> _refreshNap(AppState app) async {
  try {
    await app.reanalyzeForNapEdit(reportPending: true);
  } catch (error) {
    debugPrint('[sleep history] saved nap update failed: ${error.runtimeType}');
    throw const SleepUpdatePending();
  }
}

class _SavedUpdate extends StatefulWidget {
  const _SavedUpdate(this.day, this.pending, {required this.nap, this.restoring});
  final String day;
  final SleepUpdatePending pending;
  final bool nap;
  final RelaySleepSession? restoring;

  @override
  State<_SavedUpdate> createState() => _SavedUpdateState();
}

enum _SavedStatus { pending, refreshFailed, unverified, refreshed }

class _SavedUpdateState extends State<_SavedUpdate> with RevisionReload<_SavedUpdate> {
  late SleepUpdatePending _pending = widget.pending;
  bool _busy = false;
  _SavedStatus _status = _SavedStatus.pending;

  @override
  bool get revisionReloads => widget.nap;

  @override
  void initState() {
    super.initState();
    if (widget.nap) reload();
  }

  Future<bool> _verified(AppState app) async {
    final row = widget.restoring;
    if (row == null) return true;
    final rows = await RelaySleepSession.readDay(app.repo!, row.day);
    return rows.any(row.restoredBy);
  }

  @override
  Future<void> reload() async {
    if (_busy || _status == _SavedStatus.refreshed) return;
    final token = beginRead(#nap);
    final app = context.read<AppState>();
    try {
      // A revision can also mean a review started or another day changed.
      if (await LocalDb.activityReviewPending(widget.day)) return;
      final verified = await _verified(app);
      if (stillNewest(#nap, token)) {
        setState(() => _status = verified ? _SavedStatus.refreshed : _SavedStatus.unverified);
      }
    } catch (error) {
      debugPrint('[sleep history] nap refresh check failed: ${error.runtimeType}');
      if (stillNewest(#nap, token)) setState(() => _status = _SavedStatus.refreshFailed);
    }
  }

  Future<void> _retry() async {
    if (_busy || _status == _SavedStatus.refreshed) return;
    if (widget.nap) beginRead(#nap);
    setState(() => _busy = true);
    final app = context.read<AppState>();
    try {
      if (widget.nap) {
        await _refreshNap(app);
      } else {
        await app.retrySleepUpdate(widget.day, _pending);
      }
      if (!await _verified(app)) {
        _status = _SavedStatus.unverified;
        return;
      }
      if (mounted) Navigator.pop(context);
      return;
    } on SleepUpdatePending catch (error) {
      _pending = error;
      _refreshFailed();
    } catch (error) {
      debugPrint('[sleep history] refresh failed: ${error.runtimeType}');
      _refreshFailed();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (mounted && widget.nap) await reload();
  }

  void _refreshFailed() {
    if (!mounted) return;
    _status = _SavedStatus.refreshFailed;
    // Consecutive failures have identical text, so a live region alone can miss them.
    unawaited(SemanticsService.sendAnnouncement(
      View.of(context),
      AppLocalizations.of(context)!.relaySleepRefreshFailed,
      Directionality.of(context),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    return PopScope(
      canPop: !_busy,
      child: Scaffold(
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.symmetric(horizontal: S.x4),
            children: [
              NavBar(l.sleepDetailWindowWaitingTitle),
              const SizedBox(height: S.x4),
              Semantics(
                liveRegion: _status != _SavedStatus.refreshFailed,
                child: Text(
                  switch (_status) {
                    _SavedStatus.pending => l.relaySleepSavedPending,
                    _SavedStatus.refreshFailed => l.relaySleepRefreshFailed,
                    _SavedStatus.unverified => l.sleepDetailCorrectionFailedTitle,
                    _SavedStatus.refreshed => l.relaySleepRefreshed,
                  },
                  style: F.body.copyWith(color: P.of(context).ink),
                ),
              ),
              const SizedBox(height: S.x4),
              // Keep Done in the same list slot if refresh finishes mid-tap.
              Visibility(
                visible: _status != _SavedStatus.refreshed,
                child: BigButton(l.homeTryAgain, busy: _busy, onTap: _busy ? null : _retry),
              ),
              TextButton(
                onPressed: _busy ? null : () => Navigator.pop(context),
                child: Text(l.actionDone),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

typedef _History = ({List<RelaySleepSession> rows, bool more, SleepRecovery? recovery});

class RelaySleepHistory extends StatefulWidget {
  const RelaySleepHistory({super.key, this.selected, this.window});
  final RelaySleepSession? selected;
  final HistoryWindow? window;

  @override
  State<RelaySleepHistory> createState() => _RelaySleepHistoryState();
}

class _RelaySleepHistoryState extends State<RelaySleepHistory>
    with RevisionReload<RelaySleepHistory>, NightHistoryReload<RelaySleepHistory> {
  late Future<_History> _data = _read();
  late int _limit = widget.window?.days ?? 30;
  bool _busy = false;
  String? _error;
  _SavedUpdate? _saved;

  Future<_History> _read() async {
    final app = context.read<AppState>();
    final repo = app.repo;
    if (repo == null) throw StateError('Sleep store unavailable');
    final selected = widget.selected;
    if (selected == null) {
      final window = widget.window;
      final data = await RelaySleepSession.load(repo, _limit);
      if (window != null && _limit <= window.days) {
        final rows = data.rows.where((r) => window.contains(r.day)).toList();
        return (rows: rows, more: data.more || rows.length < data.rows.length, recovery: null);
      }
      return (rows: data.rows, more: data.more, recovery: null);
    }
    final rows = await RelaySleepSession.readDay(repo, selected.day, forHistory: true);
    return (
      rows: rows
          .where((r) => r.nap == selected.nap && (!r.nap || r.start == selected.start))
          .toList(),
      more: false,
      recovery: selected.nap ? null : await sleepRecovery(app, selected.day),
    );
  }

  @override
  void reload() {
    final next = _read();
    setState(() {
      _data = next;
    });
  }

  Future<void> _open(Widget page) async {
    await Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => page));
    if (mounted) {
      _error = null;
      reload();
    }
  }

  Future<void> _change(RelaySleepSession row, String action, SleepRecovery? recovery) async {
    if (_busy) return;
    final app = context.read<AppState>();
    final l = AppLocalizations.of(context)!;
    final rejectingNight = !row.nap && !row.manual && row.source != 'confirmed';
    if (!row.removed &&
        await showDialog<bool>(
              context: context,
              builder: (c) => AlertDialog(
                title: Text(action),
                scrollable: true,
                insetPadding: rejectingNight ? const EdgeInsets.all(S.x3) : null,
                content: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (rejectingNight) ...[
                      Text(l.relaySleepUndoLimit),
                      const SizedBox(height: S.x3),
                    ],
                    if (row.from != null && row.to != null) ...[
                      Text('${l.activityStart} · ${_stamp(l, row.from!)}'),
                      Text('${l.activityEnd} · ${_stamp(l, row.to!)}'),
                    ] else
                      Text(DateFormat.yMMMd(l.localeName).format(DateTime.parse(row.day))),
                  ],
                ),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(c), child: Text(l.actionCancel)),
                  TextButton(onPressed: () => Navigator.pop(c, true), child: Text(action)),
                ],
              ),
            ) !=
            true) {
      return;
    }
    if (!mounted || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final guard = await LocalDb.sleepWriteGuard(
        row.day,
        napStart: row.nap ? row.start : null,
        interval: row.nap && row.removed ? (start: row.start!, end: row.end!) : null,
      );
      final current = await _read();
      if (current.recovery != recovery || !current.rows.any(row.sameEntry)) {
        _error = l.relaySleepRecordChanged;
        return;
      }
      if (row.nap) {
        if (row.removed) {
          final conflict = await checkSleepEntry(
            app.repo!,
            row.from!,
            row.to!,
            nap: true,
            replacing: row,
          );
          if (conflict != null) {
            _error = _napRules(l);
            return;
          }
          await NapsData.restore(row.day, row.start!, guard: guard);
        } else {
          await NapsData.remove(row.day, row.start!, row.end!, manual: row.manual, guard: guard);
        }
        await _refreshNap(app);
      } else if (row.manual && row.night.isEmpty) {
        await app.undoPendingSleep(row.day, guard: guard);
      } else if (row.manual || row.removed || row.source == 'confirmed') {
        await app.clearSleepOverride(row.day, guard: guard);
      } else {
        await app.rejectSleep(row.day, guard: guard);
      }
      final after = (await _read()).rows;
      if (after.any(row.sameEntry) || (row.removed && !after.any(row.restoredBy))) {
        _error = l.sleepDetailCorrectionFailedTitle;
      } else if (mounted) {
        Navigator.pop(context);
      }
    } on SleepEditConflict {
      _error = l.relaySleepRecordChanged;
    } on SleepUpdatePending catch (pending) {
      _saved = _SavedUpdate(row.day, pending, nap: row.nap, restoring: row.removed ? row : null);
    } catch (error) {
      _error = _failure(l, error);
    } finally {
      _busy = false;
      if (mounted) reload();
    }
  }

  @override
  Widget build(BuildContext context) => RelayGlass.page(context, (c) {
    if (_saved case final saved?) return saved;
    final l = AppLocalizations.of(c)!;
    final p = P.of(c);
    final selected = widget.selected;
    final title = selected == null
        ? l.readinessDetailHistoryTitle
        : selected.nap
        ? l.dayTimelineNap
        : l.healthRowSleep;
    return PopScope(
      canPop: !_busy,
      child: Scaffold(
        body: SafeArea(
          bottom: widget.window == null,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: S.x4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                NavBar(title),
                Expanded(
                  child: FutureBuilder<_History>(
                    future: _data,
                    builder: (_, snapshot) {
                      final ready = snapshot.connectionState == ConnectionState.done;
                      final data = ready ? snapshot.data : null;
                      final day = widget.window?.day;
                      final rows = data?.rows ?? const <RelaySleepSession>[];
                      final ordered = day == null || rows.firstOrNull?.day == day ? rows : [
                        ...rows.where((row) => row.day == day),
                        ...rows.where((row) => row.day != day),
                      ];
                      return ListView(
                        padding: EdgeInsets.only(
                          top: S.x3,
                          bottom: S.x3 + (widget.window == null ? 0 : MediaQuery.paddingOf(c).bottom),
                        ),
                        children: [
                          if (selected == null) ...[
                            OverflowBar(
                              alignment: MainAxisAlignment.spaceBetween,
                              children: [
                                widget.window?.picker(c) ??
                                    Text(l.healthRowSleep, style: F.t1.copyWith(color: p.ink)),
                                TextButton.icon(
                                  style: TextButton.styleFrom(minimumSize: const Size(S.tap, S.tap),
                                    foregroundColor: p.on(RelayInk.violet)),
                                  icon: const Icon(LucideIcons.plus, size: 18),
                                  label: Text(l.relayAddSleep),
                                  onPressed: () => _open(const _SleepEditor()),
                                ),
                              ],
                            ),
                            if (widget.window case final window?) ...[
                              const SizedBox(height: S.x2),
                              window.ranges(c, collapse: _limit <= window.days ? null : () {
                                _limit = window.days;
                                reload();
                              }),
                              if (_limit > window.days)
                                Text(l.alarmAllDays, style: F.body.copyWith(color: p.ink2)),
                              const SizedBox(height: S.x3),
                            ],
                            if (data != null && data.rows.isNotEmpty) _dates(c, data.rows),
                            const SizedBox(height: S.x3),
                          ],
                          if (_error != null)
                            Semantics(
                              liveRegion: true,
                              child: Text(_error!, style: F.body.copyWith(color: p.ink)),
                            ),
                          if (!ready || _busy)
                            const Center(child: CircularProgressIndicator())
                          else if (data == null) ...[
                            Text(l.bevelHistoryError, style: F.body.copyWith(color: p.ink)),
                            TextButton(onPressed: reload, child: Text(l.homeTryAgain)),
                          ] else if (data.rows.isEmpty)
                            Text(
                              widget.window != null && data.more
                                  ? '${l.readinessDetailLastNDays(widget.window!.days)} · ${l.workoutNoReadingValue}'
                                  : l.metricDetailNoHistoryYet(
                                selected?.nap == true ? l.dayTimelineNap : l.healthRowSleep,
                              ),
                              style: F.body.copyWith(color: p.ink2),
                            )
                          else if (selected != null)
                            ..._detail(c, data.rows.single, data.recovery)
                          else
                            for (final row in ordered) ...[
                              _tile(c, row, featured: row == ordered.first && !row.nap &&
                                  !row.removed && row.shiftedWake == null),
                              const SizedBox(height: S.x2),
                            ],
                          if (data?.more == true)
                            TextButton(
                              onPressed: () {
                                final window = widget.window;
                                if (window != null && window.days < 90) {
                                  window.onDays(window.days == 7 ? 30 : 90);
                                  return;
                                }
                                _limit += 30;
                                reload();
                              },
                              child: Text(l.streakMore),
                            ),
                        ],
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
  });

  Widget _dates(BuildContext c, List<RelaySleepSession> rows) {
    final l = AppLocalizations.of(c)!;
    final p = P.of(c);
    final accent = p.on(RelayInk.violet);
    final window = widget.window;
    final latest = window?.today ?? rows.first.day;
    final chosen = rows.any((r) => r.day == window?.day) ? window!.day : rows.first.day;
    if (window != null && window.days > 7) {
      return DayNav(day: chosen, days: rows.map((r) => r.day).toSet().toList(), onDay: window.onDay);
    }
    Widget day(String id) {
      final date = DateTime.parse(id);
      final entry = rows.where((r) => r.day == id).firstOrNull;
      final selected = chosen == id;
      return Semantics(selected: selected, child: Pressable(
        key: ValueKey('history-day-$id'),
        semanticLabel: DateFormat.yMMMMEEEEd(l.localeName).format(date),
        onTap: entry == null ? null : () {
          window?.onDay(id);
          _open(RelaySleepHistory(selected: entry));
        },
        child: ExcludeSemantics(child: Column(children: [
          Text(DateFormat.E(l.localeName).format(date), style: F.cap.copyWith(color: p.ink2)),
          const SizedBox(height: S.x1),
          Container(
            decoration: BoxDecoration(shape: BoxShape.circle,
                color: selected ? accent : null, border: !selected && entry != null
                    ? Border.all(color: accent) : null),
            constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
            alignment: Alignment.center,
            child: Text(DateFormat.d(l.localeName).format(date), style: F.head.copyWith(
                color: selected ? p.bg : entry != null ? p.ink : p.ink3)),
          ),
        ])),
      ));
    }
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      reverse: true,
      child: Row(children: [
        for (var i = 6; i >= 0; i--)
          ConstrainedBox(
            constraints: BoxConstraints(minWidth: (MediaQuery.sizeOf(c).width - 2 * S.x4) / 7),
            child: day(dayLabelBefore(latest, i)!),
          ),
      ]),
    );
  }

  Widget _tile(BuildContext c, RelaySleepSession row, {required bool featured}) {
    final p = P.of(c);
    final l = AppLocalizations.of(c)!;
    final date = DateFormat.yMMMd(l.localeName).format(DateTime.parse(row.day));
    final window = row.displayWindow;
    final key = ValueKey('sleep-${row.day}-${row.nap ? row.start : "main"}');
    void open() => _open(RelaySleepHistory(selected: row));
    if (featured) {
      final stages = SleepData.stagesOf(row.night);
      final plot = stages.any((s) => s != null);
      return Pressable(
        key: key,
        onTap: open,
        child: SignalSky(child: Builder(builder: (c) {
          final ink = P.of(c);
          return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            const SizedBox(height: S.x2),
            Row(children: [
              const Icon(LucideIcons.moon, size: 17, color: RelayInk.ivory),
              const SizedBox(width: S.x2),
              Expanded(child: Text(_kind(l, row), style: F.head.copyWith(color: ink.ink))),
              Icon(LucideIcons.chevronRight, size: 18, color: ink.ink),
            ]),
            const SizedBox(height: S.x2),
            if (row.minutes case final m?) Text(_duration(l, m), style: F.n34.copyWith(color: ink.ink)),
            Text(date, style: F.cap.copyWith(color: ink.ink)),
            if (row.updating) Text(l.relayNightNote, style: F.cap.copyWith(color: ink.ink)),
            if (plot) ...[
              const SizedBox(height: S.x4),
              Text('${l.sleepDetailStagesSection} · ${l.homeCaloriesEstimated}',
                  style: F.cap.copyWith(color: ink.ink2)),
              _StagePreview(stages, window),
              if (stages.contains(null)) Text(l.relaySleepGaps, style: F.cap.copyWith(color: ink.ink2)),
            ],
            if (!plot && window != null)
              Text('${formatClock(window.start.hour, window.start.minute)} – '
                  '${formatClock(window.end.hour, window.end.minute)}', style: F.cap.copyWith(color: ink.ink)),
            const SizedBox(height: S.x2),
          ]);
        })),
      );
    }
    return Surface(
      key: key,
      onTap: open,
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(_kind(l, row), style: F.cap.copyWith(color: p.on(RelayInk.blue))),
                const SizedBox(height: S.x1),
                OverflowBar(
                  alignment: MainAxisAlignment.spaceBetween,
                  spacing: S.x2,
                  children: [
                    Text(date, style: F.head.copyWith(color: p.ink)),
                    if (row.minutes case final m?)
                      Text(_duration(l, m), style: F.head.copyWith(color: p.ink)),
                  ],
                ),
                if (window != null)
                  Text(
                    '${formatClock(window.start.hour, window.start.minute)} – '
                    '${formatClock(window.end.hour, window.end.minute)}',
                    style: F.cap.copyWith(color: p.ink2),
                  ),
                if (row.updating) Text(l.relayNightNote, style: F.cap.copyWith(color: p.ink2)),
                if (row.shiftedWake case final wake?)
                  Text(_shiftedNote(l, wake), style: F.cap.copyWith(color: p.ink2)),
              ],
            ),
          ),
          const SizedBox(width: S.x2),
          Icon(LucideIcons.chevronRight, size: 18, color: p.ink2),
        ],
      ),
    );
  }

  List<Widget> _detail(BuildContext c, RelaySleepSession row, SleepRecovery? recovery) {
    final l = AppLocalizations.of(c)!;
    final p = P.of(c);
    final pending = row.manual && row.night.isEmpty && !row.nap;
    final canChange =
        row.nap ||
        (pending && recovery != SleepRecovery.eveningPruned) ||
        recovery == SleepRecovery.automatic;
    final action = row.nap
        ? row.removed
              ? l.napsPutBackLabel
              : row.manual
              ? l.napsDeleteLabel
              : l.napsNotANapLabel
        : row.removed
        ? l.sleepDetailUndoRejection
        : row.manual || row.source == 'confirmed'
        ? l.sleepDetailBackToAutomatic
        : l.sleepDetailNotSleep;
    return [
      Text(
        DateFormat.yMMMMd(l.localeName).format(DateTime.parse(row.day)),
        style: F.t2.copyWith(color: p.ink),
      ),
      if (row.updating || row.manual || row.removed)
        Text(_kind(l, row), style: F.body.copyWith(color: p.on(RelayInk.blue))),
      if (row.minutes case final m?) Text(_duration(l, m), style: F.t1.copyWith(color: p.ink)),
      if (row.updating) Text(l.relayNightNote, style: F.body.copyWith(color: p.ink2)),
      if (row.displayWindow case final window?) ...[
        Text('${l.activityStart} · ${_stamp(l, window.start)}', style: F.body.copyWith(color: p.ink2)),
        Text('${l.activityEnd} · ${_stamp(l, window.end)}', style: F.body.copyWith(color: p.ink2)),
      ],
      const SizedBox(height: S.x4),
      if (row.shiftedWake case final wake?)
        Text(_shiftedNote(l, wake), style: F.body.copyWith(color: p.ink2))
      else if (!row.removed && (!row.updating || row.night.isNotEmpty))
        _Stages(row),
      const SizedBox(height: S.x4),
      if (!row.updating && !pending && recovery == SleepRecovery.unavailable)
        Text(l.sleepDetailCorrectionNoRecordings, style: F.body.copyWith(color: p.ink2)),
      if (!row.updating && recovery == SleepRecovery.eveningPruned)
        Text(
          row.removed ? l.sleepDetailNotSleepNoUndo : l.relaySleepPartialNight,
          style: F.body.copyWith(color: p.ink2),
        ),
      if (!row.nap && !row.removed && !row.updating && row.from != null && row.to != null && canChange)
        BigButton(
          l.sleepDetailChangeTimes,
          soft: true,
          color: RelayInk.blue,
          onTap: () => _open(_SleepEditor(edit: row)),
        ),
      if (canChange &&
          !row.updating &&
          (row.nap || row.removed || row.manual || row.night.isNotEmpty))
        TextButton(
          onPressed: () => _change(row, action, recovery),
          child: Text(action, style: TextStyle(color: row.removed ? p.on(RelayInk.blue) : p.ink2)),
        ),
      BigButton(
        l.relayAddSleep,
        icon: LucideIcons.plus,
        onTap: () => _open(_SleepEditor(day: row.day)),
      ),
    ];
  }
}

class _StagePreview extends StatelessWidget {
  const _StagePreview(this.stages, this.window);
  final List<SleepStage?> stages;
  final ({DateTime start, DateTime end})? window;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c)!;
    final span = window;
    String time(DateTime t) => formatClock(t.hour, t.minute);
    final names = [for (final s in SleepStage.values) if (stages.contains(s)) s.label(l)];
    return Semantics(
      image: true,
      excludeSemantics: true,
      label: [
        l.sleepDetailHypnogramLabel, ...names,
        if (span != null) '${time(span.start)} – ${time(span.end)}',
        if (stages.contains(null)) l.relaySleepGaps,
      ].join(', '),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (!bigText(c)) ...[
          SizedBox(height: 114, child: Column(children: [
            for (final s in SleepStage.values)
              Expanded(child: Align(
                widthFactor: 1,
                child: Text(stages.contains(s) ? s.label(l) : '', style: F.cap.copyWith(color: p.ink2)),
              )),
          ])),
          const SizedBox(width: S.x2),
        ],
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          SizedBox(height: 114, child: SleepData.stagePlot(stages, p)),
          if (span != null)
            Wrap(alignment: WrapAlignment.spaceBetween, spacing: S.x2, children: [
              for (final t in [span.start, span.end]) Text(time(t), style: F.cap.copyWith(color: p.ink)),
            ]),
          if (bigText(c)) Text(names.join(' · '), style: F.cap.copyWith(color: p.ink)),
        ])),
      ]),
    );
  }
}

class _Stages extends StatelessWidget {
  const _Stages(this.row);
  final RelaySleepSession row;

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c)!;
    final p = P.of(c);
    final night = row.night;
    final stages = SleepData.stagesOf(night);
    final hasPlot = stages.any((stage) => stage != null);
    final totals = {
      SleepStage.awake: night['awake_min'],
      SleepStage.rem: night['rem_min'],
      SleepStage.light: night['light_min'],
      SleepStage.deep: night['deep_min'],
    };
    final colors = Hypnogram.cols(p);
    return Surface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (hasPlot || totals.values.any((v) => v is num))
            Text(
              '${l.sleepDetailStagesSection} · ${l.homeCaloriesEstimated}',
              style: F.head.copyWith(color: p.ink),
            ),
          if (hasPlot) ...[
            const SizedBox(height: S.x3),
            Semantics(
              label: [
                l.sleepDetailHypnogramLabel,
                for (final stage in SleepStage.values)
                  if (stages.contains(stage)) stage.label(l),
                if (stages.contains(null)) l.relaySleepGaps,
              ].join(', '),
              image: true,
              child: SizedBox(height: 128, child: SleepData.stagePlot(stages, p)),
            ),
            if (stages.contains(null))
              ExcludeSemantics(
                child: Text(l.relaySleepGaps, style: F.cap.copyWith(color: p.ink2)),
              ),
            const SizedBox(height: S.x3),
          ] else
            Text(l.relayNoStages, style: F.body.copyWith(color: p.ink2)),
          for (final stage in SleepStage.values)
            if (totals[stage] is num || stages.contains(stage))
              Padding(
                padding: const EdgeInsets.symmetric(vertical: S.x1),
                child: OverflowBar(
                  alignment: MainAxisAlignment.spaceBetween,
                  spacing: S.x3,
                  children: [
                    Text(stage.label(l), style: F.head.copyWith(color: colors[stage])),
                    Text(
                      totals[stage] is num
                          ? _duration(l, totals[stage] as num)
                          : l.sleepDetailNotMeasuredCap,
                      style: F.body.copyWith(color: p.ink),
                    ),
                  ],
                ),
              ),
        ],
      ),
    );
  }
}

class _SleepEditor extends StatefulWidget {
  const _SleepEditor({this.day, this.edit});
  final String? day;
  final RelaySleepSession? edit;

  @override
  State<_SleepEditor> createState() => _SleepEditorState();
}

class _SleepEditorState extends State<_SleepEditor> {
  late DateTime _from, _to;
  bool _nap = false, _busy = false, _edited = false, _skipped = false;
  bool? _activeStart;
  final _messageKey = GlobalKey();
  String? _error;
  _SavedUpdate? _saved;

  @override
  void initState() {
    super.initState();
    if (widget.edit case final edit?) {
      _from = edit.from!;
      _to = edit.to!;
    } else {
      _defaults();
    }
  }

  void _defaults() {
    final now = DateTime.now();
    final base = widget.day == null ? now : DateTime.parse(widget.day!);
    final end = DateTime(base.year, base.month, base.day, _nap ? 14 : 7, _nap ? 30 : 0);
    final elapsed = now.microsecondsSinceEpoch % Duration.microsecondsPerMinute;
    _to = end.isAfter(now) ? now.subtract(Duration(microseconds: elapsed)) : end;
    if (_nap || end.isAfter(now)) {
      _from = _to.subtract(Duration(minutes: _nap ? 30 : 480));
    } else {
      _from = DateTime(base.year, base.month, base.day - 1, 23);
    }
  }

  void _select(bool? nap) {
    if (_busy || nap == null || nap == _nap) return;
    setState(() {
      _nap = nap;
      _error = null;
      _skipped = false;
      if (!_edited) _defaults();
    });
  }

  void _change(bool start, DateTime? value) {
    if (_busy || _activeStart != start) return;
    setState(() {
      _error = null;
      _skipped = value == null;
      if (value == null) return;
      _edited = true;
      final old = start ? _from : _to;
      // Preserve the exact instant (including seconds and the DST fold) if unchanged.
      if (DateUtils.isSameDay(old, value) && TimeOfDay.fromDateTime(old) == TimeOfDay.fromDateTime(value)) {
        return;
      }
      if (start) {
        _from = value;
      } else {
        _to = value;
      }
    });
  }

  String? _validation(AppLocalizations l, DateTime now) {
    if (_from.isAfter(now) || _to.isAfter(now)) return _nap ? l.napsInFuture : l.relaySleepFuture;
    final start = _from.millisecondsSinceEpoch ~/ 1000;
    final end = _to.millisecondsSinceEpoch ~/ 1000;
    final valid = _nap
        ? manualNapWindowIsValid(start, end)
        : LiveSleepPolicy.resolve(start, end).verdict == LiveSleepVerdict.ok;
    if (_skipped || !valid || _from.isBefore(DateTime(1970))) {
      return _nap ? l.napsInvalidWindow : l.relaySleepRange;
    }
    return null;
  }

  Future<void> _save() async {
    final from = _from, to = _to;
    final l = AppLocalizations.of(context)!;
    if (_busy || _validation(l, DateTime.now()) != null) return;
    final app = context.read<AppState>();
    final day = dayLabelOf(_nap ? from : to);
    final start = from.millisecondsSinceEpoch ~/ 1000;
    final end = to.millisecondsSinceEpoch ~/ 1000;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final guard = await LocalDb.sleepWriteGuard(
        day,
        napStart: _nap ? start : null,
        interval: (start: start, end: end),
      );
      final issue = await checkSleepEntry(app.repo!, from, to, nap: _nap, replacing: widget.edit);
      if (!mounted) return;
      if (issue != null) {
        _error = switch (issue) {
          SleepEntryError.invalid => _nap ? l.napsInvalidWindow : l.relaySleepRange,
          SleepEntryError.future => _nap ? l.napsInFuture : l.relaySleepFuture,
          SleepEntryError.conflict => _nap ? _napRules(l) : l.relaySleepConflict,
        };
        return;
      }
      if (_nap) {
        await NapsData.logManual(day, start, end, guard: guard);
        await _refreshNap(app);
      } else {
        final applied = await app.setSleepOverride(
          day,
          from,
          to,
          guard: guard,
          requireSubstrate: widget.edit != null && widget.edit!.night.isNotEmpty,
        );
        if (!applied) {
          _error = l.sleepDetailCorrectionFailedTitle;
          return;
        }
      }
      if (mounted) Navigator.pop(context);
    } on SleepEditConflict {
      _error = _nap ? _napRules(l) : l.relaySleepRecordChanged;
    } on SleepUpdatePending catch (pending) {
      _saved = _SavedUpdate(day, pending, nap: _nap);
    } catch (error) {
      _error = _failure(l, error);
    } finally {
      if (mounted) setState(() => _busy = false);
      if (mounted && _error != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          final message = _messageKey.currentContext;
          if (message != null) Scrollable.ensureVisible(message);
        });
      }
    }
  }

  Widget _header(BuildContext c, bool valid) {
    final l = AppLocalizations.of(c)!;
    final p = P.of(c);
    final english = Localizations.localeOf(c).languageCode == 'en';
    final title = Semantics(
      header: true,
      child: Text(
        widget.edit == null
            ? (english ? 'Add sleep' : l.relayAddSleep)
            : (english ? 'Change times' : l.sleepDetailChangeTimes),
        textAlign: TextAlign.center,
        style: F.head.copyWith(color: p.ink),
      ),
    );
    final cancel = ios.CupertinoButton(
      padding: EdgeInsets.zero,
      onPressed: _busy ? null : () => Navigator.pop(c),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(l.actionCancel, style: F.head.copyWith(fontWeight: FontWeight.w400)),
      ),
    );
    final save = ios.CupertinoButton(
      padding: EdgeInsets.zero,
      onPressed: _busy || !valid ? null : _save,
      child: _busy
          ? Semantics(label: l.activitySummarySaving, child: const ios.CupertinoActivityIndicator())
          : FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(l.actionSave, style: F.head.copyWith(color: valid ? p.on(RelayInk.blue) : p.ink2)),
            ),
    );
    final stacked = bigText(c) || !english;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: S.x4, vertical: S.x1),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(child: Align(alignment: AlignmentDirectional.centerStart, child: cancel)),
              if (!stacked) title else const SizedBox(width: S.x4),
              Expanded(child: Align(alignment: AlignmentDirectional.centerEnd, child: save)),
            ],
          ),
          if (stacked) title,
        ],
      ),
    );
  }

  Widget _field(BuildContext c, bool start, DateTime value, DateTime now, String? invalid) {
    final l = AppLocalizations.of(c)!;
    final p = P.of(c);
    final active = _activeStart == start;
    final label = start ? l.activityStart : l.activityEnd;
    final date = value.year == now.year ? DateFormat.MMMd(l.localeName) : DateFormat.yMMMd(l.localeName);
    final badgeStyle = F.body.copyWith(
      color: active ? p.on(RelayInk.blue) : p.ink,
      fontFeatures: F.n17.fontFeatures,
    );
    final duration = MediaQuery.disableAnimationsOf(c) ? Duration.zero : const Duration(milliseconds: 240);
    void toggle() => setState(() {
      _activeStart = active ? null : start;
      _skipped = false;
    });
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          key: ValueKey(start ? 'sleep-start' : 'sleep-end'),
          container: true,
          excludeSemantics: true,
          button: true,
          enabled: !_busy,
          expanded: active,
          label: label,
          value: _stamp(l, value),
          onTap: _busy ? null : toggle,
          child: Pressable(
            onTap: _busy ? null : toggle,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: S.x4, vertical: S.x3),
              child: SizedBox(
                width: double.infinity,
                child: Wrap(
                  spacing: S.x2,
                  runSpacing: S.x1,
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(label, style: F.head.copyWith(fontWeight: FontWeight.w400, color: p.ink)),
                    Container(
                      decoration: BoxDecoration(
                        color: active ? p.wash(RelayInk.blue) : p.card2,
                        borderRadius: R.rSm,
                      ),
                      padding: const EdgeInsets.symmetric(horizontal: S.x2, vertical: S.x1),
                      child: Wrap(
                        spacing: S.x3,
                        children: [
                          Text(date.format(value), style: badgeStyle),
                          Text(formatClockOf(value), style: badgeStyle),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        Builder(
          builder: (wheel) => AnimatedSize(
            duration: duration,
            curve: Curves.easeOutCubic,
            alignment: Alignment.topCenter,
            onEnd: () {
              if (active) {
                Scrollable.ensureVisible(
                  wheel,
                  alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
                  duration: duration,
                );
              }
            },
            child: active
                ? IgnorePointer(
                    ignoring: _busy,
                    child: Column(
                      children: [
                        if (bigText(c) || MediaQuery.sizeOf(c).height < 650)
                          _wheelHint(c, now, invalid),
                        _SleepWheel(
                          key: ValueKey(_nap),
                          value: value,
                          now: now,
                          onChanged: (time) => _change(start, time),
                        ),
                      ],
                    ),
                  )
                : const SizedBox.shrink(),
          ),
        ),
      ],
    );
  }

  Widget _selector(BuildContext c) {
    final l = AppLocalizations.of(c)!;
    final p = P.of(c);
    return ios.CupertinoSlidingSegmentedControl<bool>(
      groupValue: _nap,
      disabledChildren: _busy ? const {false, true} : const {},
      onValueChanged: _select,
      children: {
        for (final nap in [false, true])
          nap: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: S.tap),
            child: Center(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  nap ? l.dayTimelineNap : l.healthRowSleep,
                  style: F.body.copyWith(
                    color: p.ink,
                    fontWeight: nap == _nap ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
              ),
            ),
          ),
      },
    );
  }

  String _elapsed(AppLocalizations l) {
    final minutes = _to.difference(_from).inMinutes;
    if (minutes <= 0 || _skipped) return '—';
    return minutes < 60
        ? l.supplementMinutesValue(NumberFormat.decimalPattern(l.localeName).format(minutes))
        : _duration(l, minutes);
  }

  // The main summary may scroll out of view at accessibility sizes. Reserve
  // one line so that crossing a limit never moves the wheel under the finger.
  Widget _wheelHint(BuildContext c, DateTime now, String? invalid) {
    final l = AppLocalizations.of(c)!;
    final p = P.of(c);
    final min = (_nap ? kMinManualNapSec : LiveSleepPolicy.minSeconds) ~/ 60;
    final max = (_nap ? kMaxManualNapSec : LiveSleepPolicy.maxSeconds) ~/ 3600;
    final range = '${l.supplementMinutesValue('$min')} – ${l.supplementHoursValue('$max')}';
    final hint = _from.isAfter(now) || _to.isAfter(now)
        ? '${l.activityEnd} ≤ ${formatClockOf(now)}'
        : '${l.ecgDuration}: ${invalid == null ? _elapsed(l) : range}';
    return SizedBox(
      height: MediaQuery.textScalerOf(c).scale(22),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(hint, style: F.cap.copyWith(color: invalid == null ? p.ink2 : p.ink)),
      ),
    );
  }

  Widget _summary(BuildContext c) {
    final l = AppLocalizations.of(c)!;
    final p = P.of(c);
    final duration = _elapsed(l);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: S.x6),
      child: Column(
        children: [
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              duration,
              semanticsLabel: '${l.ecgDuration}: $duration',
              style: F.n34.copyWith(color: p.ink),
            ),
          ),
          const SizedBox(height: S.x2),
          Text(
            '${formatClockOf(_from)} – ${formatClockOf(_to)}',
            style: F.body.copyWith(color: p.ink2),
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => RelayGlass.page(context, (c) {
    if (_saved case final saved?) return saved;
    final p = P.of(c);
    final now = DateTime.now();
    final invalid = _validation(AppLocalizations.of(c)!, now);
    return PopScope(
      canPop: !_busy,
      child: ios.CupertinoTheme(
        data: ios.CupertinoThemeData(
          brightness: Theme.of(c).brightness,
          primaryColor: p.on(RelayInk.blue),
          textTheme: ios.CupertinoTextThemeData(
            dateTimePickerTextStyle: F.head.copyWith(color: p.ink, fontWeight: FontWeight.w500),
          ),
        ),
        child: Scaffold(
          body: SafeArea(
            child: Column(
              children: [
                _header(c, invalid == null),
                Expanded(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(S.x4),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (widget.edit == null) _selector(c),
                        _summary(c),
                        Surface(
                          pad: EdgeInsets.zero,
                          child: Column(
                            children: [
                              _field(c, true, _from, now, invalid),
                              Divider(height: 1, thickness: 0, indent: S.x4, color: p.line),
                              _field(c, false, _to, now, invalid),
                            ],
                          ),
                        ),
                        if (invalid ?? _error case final message?)
                          Padding(
                            padding: const EdgeInsets.only(top: S.x3),
                            child: Semantics(
                              key: _messageKey,
                              liveRegion: true,
                              child: Text(message, style: F.body.copyWith(color: p.ink)),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  });
}

class _SleepWheel extends StatefulWidget {
  const _SleepWheel({super.key, required this.value, required this.now, required this.onChanged});

  final DateTime value, now;
  final ValueChanged<DateTime?> onChanged;

  @override
  State<_SleepWheel> createState() => _SleepWheelState();
}

class _SleepWheelState extends State<_SleepWheel> {
  FixedExtentScrollController? _hours, _minutes;

  // CupertinoDatePicker reports a normalized local DateTime. Keep the raw
  // wheel positions so a skipped 02:30 is never silently saved as 03:30.
  bool _watchClock(ScrollStartNotification event) {
    final picker = event.context?.findAncestorWidgetOfExactType<ios.CupertinoPicker>();
    if (picker?.childDelegate case ListWheelChildLoopingListDelegate(:final children)) {
      if (children.length == 24) _hours = picker!.scrollController;
      if (children.length == 60) _minutes = picker!.scrollController;
    }
    return false;
  }

  void _changed(DateTime time) {
    final before = time.subtract(const Duration(days: 1));
    final gap = time.timeZoneOffset - before.timeZoneOffset;
    if (gap > Duration.zero && time.subtract(gap).timeZoneOffset != time.timeZoneOffset) {
      final hour = _hours?.selectedItem ?? widget.value.hour;
      final minute = _minutes?.selectedItem ?? widget.value.minute;
      if (hour % 12 != time.hour % 12 || minute % 60 != time.minute) {
        widget.onChanged(null);
        return;
      }
    }
    widget.onChanged(time);
  }

  @override
  Widget build(BuildContext context) {
    final min = DateTime(1970);
    final value = widget.value;
    return NotificationListener<ScrollStartNotification>(
      onNotification: _watchClock,
      child: SizedBox(
        height: 216,
        child: ios.CupertinoDatePicker(
          mode: ios.CupertinoDatePickerMode.dateAndTime,
          initialDateTime: value.isAfter(widget.now) ? widget.now : value.isBefore(min) ? min : value,
          minimumDate: min,
          maximumDate: widget.now,
          use24hFormat: MediaQuery.alwaysUse24HourFormatOf(context),
          onDateTimeChanged: _changed,
        ),
      ),
    );
  }
}
