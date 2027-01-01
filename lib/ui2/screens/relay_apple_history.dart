import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import '../../data/day_label.dart';
import '../../health/apple_sync_history.dart';
import '../../health/health_export.dart' show HealthLinkState;
import '../../health/health_permission_status.dart' show HealthPermType;
import '../../l10n/app_localizations.dart';
import '../../l10n/date_text.dart';
import '../../state/app_state.dart';
import '../../state/clock_format.dart';
import '../profile/health_store.dart' show healthTypeLabel;
import '../profile/profile.dart' show goto;
import '../ui2.dart';

class RelayAppleHistory extends StatefulWidget {
  const RelayAppleHistory.entry({super.key, required this.day}) : entry = true;
  const RelayAppleHistory._detail(this.day) : entry = false;

  final String day;
  final bool entry;

  @override
  State<RelayAppleHistory> createState() => _RelayAppleHistoryState();
}

class _RelayAppleHistoryState extends State<RelayAppleHistory>
    with WidgetsBindingObserver {
  static const _firstDay = '1900-01-01';
  late String _day = _boundedDay(widget.day);
  final _dayRevision = ValueNotifier(0);
  Future<AppleSyncDay>? _read;
  Future<DateTime?>? _lastConfirmed;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    AppleSyncHistory.revision.addListener(_reload);
  }

  @override
  void didUpdateWidget(RelayAppleHistory oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.day != widget.day) _select(widget.day);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _reload();
  }

  @override
  void dispose() {
    _dayRevision.dispose();
    AppleSyncHistory.revision.removeListener(_reload);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _reload() => _select(_day);

  String _boundedDay(String day) {
    final today = todayLabel();
    if (day.compareTo(_firstDay) < 0) return _firstDay;
    return day.compareTo(today) > 0 ? today : day;
  }

  void _select(String day) {
    setState(() {
      _day = _boundedDay(day);
      _read = null;
      _lastConfirmed = null;
    });
    if (!widget.entry) _dayRevision.value++;
  }

  Future<void> _pick() async {
    final current = DateTime.parse(_boundedDay(_day));
    final first = DateTime.parse(_firstDay);
    final last = DateUtils.dateOnly(DateTime.now());
    final picker = bigText(context)
        ? showDialog<DateTime>(
            context: context,
            builder: (_) => _HistoryDayPicker(current, first, last),
          )
        : showDatePicker(
            context: context,
            firstDate: first,
            initialDate: current,
            lastDate: last,
            helpText: AppLocalizations.of(context)!.metricDetailChooseDayHelp,
          );
    final date = await picker;
    if (mounted && date != null) _select(dayLabelOf(date));
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final (enabled, unavailable) = context.select<AppState, (bool, bool)>(
      (app) => (
        app.healthSyncEnabled,
        app.healthState == HealthLinkState.unsupported,
      ),
    );
    final notice = unavailable
        ? l.settingsHealthSyncUnsupported
        : !enabled
        ? l.relayAppleOff
        : null;
    if (widget.entry) {
      return FutureBuilder<DateTime?>(
        future: _lastConfirmed ??= context.read<AppState>().lastAppleSyncConfirmation(),
        builder: (context, snapshot) {
          final loading = snapshot.connectionState != ConnectionState.done;
          final latest = snapshot.data;
          final status = loading
              ? l.activityLoading
              : snapshot.hasError
              ? l.wellnessLoadFailedTitle
              : latest == null
              ? l.relayAppleUnconfirmed
              : '${l.relayAppleLastSent}: ${_stamp(l, latest)}';
          final entry = _entry(context, l, notice, status);
          if (loading || !snapshot.hasError) return entry;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              entry,
              TextButton(onPressed: _reload, child: Text(l.healthTryAgain)),
            ],
          );
        },
      );
    }
    return _history(context, notice: notice);
  }

  void _openCategory(BuildContext context, HealthPermType type) {
    goto(
      context,
      ListenableBuilder(
        listenable: _dayRevision,
        builder: (c, _) => _history(c, type: type),
      ),
    );
  }

  Widget _history(BuildContext context, {String? notice, HealthPermType? type}) {
    // Both routes share one lazy read, including retries and bursts of revisions.
    return FutureBuilder<AppleSyncDay>(
      future: _read ??= context.read<AppState>().appleSyncDay(_day),
      builder: (context, snapshot) {
        final l = AppLocalizations.of(context)!;
        final loading = snapshot.connectionState != ConnectionState.done;
        final data = loading ? null : snapshot.data;
        final failed = !loading && (snapshot.hasError || data?.day != _day);
        final summaries = [
          if (data?.day == _day)
            for (final summary in data!.summaries)
              if (type == null || summary.type == type) summary,
        ];
        // AppleSyncDay already orders by measurement start, then attempt, newest first.
        // Denied permissions are counts only, even if an old row has a payload.
        final entries = [
          if (type != null && data?.day == _day)
            for (final e in data!.entries)
              if (e.type == type && e.status != AppleSyncStatus.denied) e,
        ];
        final status = loading
            ? l.activityLoading
            : failed
            ? l.wellnessLoadFailedTitle
            : entries.isEmpty && summaries.isEmpty
            ? l.relayAppleEmpty
            : null;
        return RelayGlass.page(context, (c) {
          final p = P.of(c);
          final body = F.body.copyWith(color: p.ink2);
          final header = <Widget>[
            if (type != null)
              Text(displayDay(_day, l), style: body, textAlign: TextAlign.center)
            else ...[
              _dayControls(l, p),
              const SizedBox(height: S.x2),
              if (notice != null)
                Text(notice, style: F.head.copyWith(color: p.ink)),
              Text(l.relayAppleScope, style: body),
              const SizedBox(height: S.x4),
            ],
            if (status != null) ...[
              Semantics(liveRegion: true, child: Text(status, style: body)),
              if (failed)
                TextButton(onPressed: _reload, child: Text(l.healthTryAgain)),
            ] else if (type == null) ...[
              Semantics(
                header: true,
                child: Text(
                  l.healthTabOverview,
                  style: F.head.copyWith(color: p.ink),
                ),
              ),
              for (final summary in summaries)
                _Summary(summary, onTap: () => _openCategory(c, summary.type)),
            ] else if (entries.isEmpty) ...[
              for (final summary in summaries) _Summary(summary),
              Text('${l.relayHealthTypes}: ${l.wearableNotAvailable}', style: body),
            ],
          ];
          return Scaffold(
            backgroundColor: p.bg,
            body: SafeArea(
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: S.x4),
                    child: NavBar(type == null ? l.relayAppleHistory : healthTypeLabel(l, type)),
                  ),
                  Expanded(
                    child: ListView.builder(
                      key: status == null ? PageStorageKey(_day) : ValueKey(_day),
                      padding: const EdgeInsets.fromLTRB(S.x4, 0, S.x4, S.x10),
                      itemCount: header.length + entries.length,
                      itemBuilder: (_, i) => i < header.length
                          ? header[i]
                          : _Measurement(entries[i - header.length], _day),
                    ),
                  ),
                ],
              ),
            ),
          );
        });
      },
    );
  }

  Widget _dayControls(AppLocalizations l, P p) => Row(
    children: [
      IconButton(
        tooltip: l.metricDetailPreviousDay,
        icon: const Icon(LucideIcons.chevronLeft),
        color: p.ink,
        onPressed: _day == _firstDay ? null : () => _select(dayLabelBefore(_day, 1)!),
      ),
      Expanded(
        child: TextButton(
          onPressed: _pick,
          child: Text(
            displayDay(_day, l),
            textAlign: TextAlign.center,
            style: F.head.copyWith(color: p.ink),
          ),
        ),
      ),
      IconButton(
        tooltip: l.metricDetailNextDay,
        icon: const Icon(LucideIcons.chevronRight),
        color: p.ink,
        onPressed: _day.compareTo(todayLabel()) >= 0
            ? null
            : () => _select(dayLabelBefore(_day, -1)!),
      ),
    ],
  );

  Widget _entry(
    BuildContext c,
    AppLocalizations l,
    String? notice,
    String status,
  ) {
    final p = P.of(c);
    final detail = [?notice, status].join('\n');
    return Pressable(
      semanticLabel: '${l.relayAppleHistory}. $detail',
      onTap: () => goto(c, RelayAppleHistory._detail(_day)),
      child: ExcludeSemantics(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: S.x3),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l.relayAppleHistory,
                      style: F.head.copyWith(color: p.ink),
                    ),
                    Text(detail, style: F.body.copyWith(color: p.ink2)),
                  ],
                ),
              ),
              Icon(LucideIcons.chevronRight, color: p.ink2, size: 18),
            ],
          ),
        ),
      ),
    );
  }
}

class _HistoryDayPicker extends StatefulWidget {
  const _HistoryDayPicker(this.initial, this.first, this.last);
  final DateTime initial, first, last;

  @override
  State<_HistoryDayPicker> createState() => _HistoryDayPickerState();
}

class _HistoryDayPickerState extends State<_HistoryDayPicker> {
  final _form = GlobalKey<FormState>();
  late DateTime _selected = widget.initial;
  late DateTime _anchor = widget.initial;
  bool _typing = false;

  bool _acceptInput() {
    if (!_typing) return true;
    final form = _form.currentState!;
    if (!form.validate()) return false;
    form.save();
    return true;
  }

  void _toggleInput() {
    if (!_acceptInput()) return;
    setState(() {
      _typing = !_typing;
      if (!_typing) _anchor = _selected;
    });
  }

  void _confirm() {
    if (_acceptInput()) Navigator.pop(context, _selected);
  }

  @override
  Widget build(BuildContext context) {
    final m = MaterialLocalizations.of(context);
    final l = AppLocalizations.of(context)!;
    const center = ValueKey('history-day');
    Widget row(int offset) {
      final date = DateTime(_anchor.year, _anchor.month, _anchor.day + offset);
      final selected = DateUtils.isSameDay(date, _selected);
      return TextButton(
        style: TextButton.styleFrom(minimumSize: const Size(44, 48)),
        onPressed: () => setState(() => _selected = date),
        child: Semantics(
          selected: selected,
          child: Row(
            children: [
              SizedBox(width: 32, child: selected ? const Icon(Icons.check) : null),
              Expanded(child: Text(m.formatFullDate(date))),
            ],
          ),
        ),
      );
    }

    return Dialog.fullscreen(
      child: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.all(S.x3),
              child: Row(
                children: [
                  Expanded(child: Text(l.metricDetailChooseDayHelp, style: F.head)),
                  IconButton(
                    tooltip: _typing ? m.calendarModeButtonLabel : m.inputDateModeButtonLabel,
                    icon: Icon(_typing ? Icons.calendar_today : Icons.edit),
                    onPressed: _toggleInput,
                  ),
                ],
              ),
            ),
            Expanded(
              child: _typing
                  ? SingleChildScrollView(
                      padding: const EdgeInsets.all(S.x4),
                      child: Form(
                        key: _form,
                        child: InputDatePickerFormField(
                          initialDate: _selected,
                          firstDate: widget.first,
                          lastDate: widget.last,
                          autofocus: true,
                          onDateSaved: (date) => _selected = date,
                          onDateSubmitted: (_) => _confirm(),
                        ),
                      ),
                    )
                  // Recenter on typed dates, not on every row tap.
                  : CustomScrollView(
                      center: center,
                      slivers: [
                        SliverList.builder(
                          itemCount: calendarDaysBetween(_anchor, widget.last),
                          itemBuilder: (_, i) => row(i + 1),
                        ),
                        SliverList.builder(
                          key: center,
                          itemCount: calendarDaysBetween(widget.first, _anchor) + 1,
                          itemBuilder: (_, i) => row(-i),
                        ),
                      ],
                    ),
            ),
            OverflowBar(
              alignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: Text(m.cancelButtonLabel),
                ),
                TextButton(onPressed: _confirm, child: Text(m.okButtonLabel)),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

String _stamp(AppLocalizations l, DateTime time, [String? day, bool offset = false]) {
  final local = time.toLocal();
  var clock = formatClockOf(local);
  if (offset) {
    final minutes = local.timeZoneOffset.inMinutes;
    String two(int n) => n.toString().padLeft(2, '0');
    clock += ' UTC${minutes < 0 ? '-' : '+'}${two(minutes.abs() ~/ 60)}:${two(minutes.abs() % 60)}';
  }
  return dayLabelOf(local) == day
      ? clock
      : '${localizedDate(local, l.localeName)} · $clock';
}

String _amount(AppLocalizations l, double value, String unit) {
  final suffix = switch (unit) {
    'ms' => l.wearableUnitMs,
    'count' => l.dayStepsUnit,
    'kcal' => l.wearableUnitKcal,
    'bpm' => l.wearableUnitBpm,
    'breaths/min' => l.wearableUnitBrMin,
    '°C' => l.wearableUnitCelsius,
    'min' => l.wearableUnitMin,
    _ => unit,
  };
  final number = NumberFormat.decimalPattern(l.localeName);
  final text = value != 0 && number.format(value) == number.format(0)
      ? NumberFormat.scientificPattern(l.localeName).format(value)
      : number.format(value);
  return '$text $suffix';
}

class _Status extends StatelessWidget {
  const _Status(this.status, this.detail);
  final AppleSyncStatus status;
  final String detail;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final p = P.of(context);
    final (icon, label) = switch (status) {
      AppleSyncStatus.sent => (Icons.check_circle_outline, l.relayAppleSent),
      AppleSyncStatus.pending => (Icons.schedule, l.relayNightPending),
      AppleSyncStatus.failed => (Icons.error_outline, l.relayAppleFailed),
      AppleSyncStatus.denied => (Icons.block, l.healthPermDenied),
    };
    return Row(
      children: [
        Icon(icon, color: p.ink2, size: 18),
        const SizedBox(width: S.x2),
        Expanded(
          child: Text('$label: $detail', style: F.body.copyWith(color: p.ink)),
        ),
      ],
    );
  }
}

class _Summary extends StatelessWidget {
  const _Summary(this.summary, {this.onTap});
  final AppleSyncSummary summary;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final counts = NumberFormat.decimalPattern(l.localeName);
    final p = P.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: S.x2),
      child: MergeSemantics(
        child: Surface(
          onTap: onTap,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      healthTypeLabel(l, summary.type),
                      style: F.head.copyWith(color: p.ink),
                    ),
                  ),
                  if (onTap != null)
                    Icon(LucideIcons.chevronRight, color: p.ink2, size: 18),
                ],
              ),
              if (summary.total case final total?)
                Text(
                  '${l.relayAppleTotal}: ${_amount(l, total, summary.unit)}',
                  style: F.body.copyWith(color: p.ink),
                ),
              for (final (status, count) in [
                (AppleSyncStatus.sent, summary.sentCount),
                (AppleSyncStatus.pending, summary.pendingCount),
                (AppleSyncStatus.failed, summary.failedCount),
                (AppleSyncStatus.denied, summary.deniedCount),
              ])
                if (count > 0) _Status(status, counts.format(count)),
            ],
          ),
        ),
      ),
    );
  }
}

class _Measurement extends StatelessWidget {
  const _Measurement(this.entry, this.day);
  final AppleSyncEntry entry;
  final String day;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final p = P.of(context);
    final start = entry.start?.toLocal();
    final end = entry.end?.toLocal();
    final showOffsets = start != null && end != null && start.timeZoneOffset != end.timeZoneOffset;
    final interval = switch ((start, end)) {
      (null, null) => l.devicesTimeUnknown,
      (final start?, final end?) when start == end => _stamp(l, start, day),
      (final start, final end) => [
        start == null ? l.devicesTimeUnknown : _stamp(l, start, day, showOffsets),
        end == null ? l.devicesTimeUnknown : _stamp(l, end, day, showOffsets),
      ].join(' – '),
    };
    final value = entry.value;
    return MergeSemantics(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Divider(height: S.x5, color: p.line),
          Text(
            value == null ? l.wearableNotAvailable : _amount(l, value, entry.unit),
            style: F.t2.copyWith(color: p.ink),
          ),
          Text(
            '${l.readinessDetailMeasured}: $interval',
            style: F.body.copyWith(color: p.ink2),
          ),
          _Status(entry.status, _stamp(l, entry.updatedAt, day, showOffsets)),
        ],
      ),
    );
  }
}
