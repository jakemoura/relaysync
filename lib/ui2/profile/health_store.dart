// APPLE HEALTH / HEALTH CONNECT — the sub-screen behind the Data-group row in
// Settings. Top: the on/off switch for writing. Below it, only while on: the
// per-type WRITE authorization the store currently reports, plus the two ways
// to change it.
//
// WHY THIS SCREEN EXISTS: on iOS a write grant can be revoked in OS Settings
// at any moment, and an ungranted HealthKit write silently no-ops — the old
// row only noticed on a failed export. The status is read natively
// (`openstrap/health_auth`, because HealthKit answers authorizationStatus for
// the share side while the `health` plugin cannot see it) on every resume and
// every open of this screen, and anything unreadable shows as "Unknown", never
// as a guessed grant.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../health/health_export.dart' show HealthLinkState, appleHrvPrefs, appleOptionalPrefs, appleCoreTypes;
import '../../health/health_permission_status.dart';
import '../../l10n/app_localizations.dart';
import '../../state/app_state.dart';
import '../../state/relay_features.dart';
import '../ui2.dart';
import 'profile.dart' show SetRow, settingsGroup;
import 'settings.dart' show healthStoreSub, healthSyncSub, toggleHealthSync;

/// The route behind the "Apple Health" / "Health Connect" row in Settings → Data.
class HealthStoreScreen extends StatefulWidget {
  const HealthStoreScreen({super.key});

  @override
  State<HealthStoreScreen> createState() => _HealthStoreScreenState();
}

class _HealthStoreScreenState extends State<HealthStoreScreen>
    with WidgetsBindingObserver {
  bool _pendingCore = false;
  bool _changing = false;
  bool _savingCore = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refresh();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Back from the HealthKit grant sheet or OS Settings: re-read the status.
    if (state == AppLifecycleState.resumed) _refresh();
  }

  void _refresh() {
    final app = context.read<AppState>();
    if (app.healthSyncEnabled) unawaited(app.refreshHealthPermissions());
  }

  @override
  Widget build(BuildContext c) => PopScope<Object?>(
    canPop: !_pendingCore,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop && _pendingCore && !_savingCore && !_changing) {
        unawaited(_confirmDiscard());
      }
    },
    child: RelayGlass.page(c, _content, enabled: kRelayBevel),
  );

  Future<void> _confirmDiscard() async {
    final route = ModalRoute.of(context);
    if (route?.isCurrent != true) return;
    final l = AppLocalizations.of(context)!;
    final discard = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        scrollable: true,
        insetPadding: const EdgeInsets.all(S.x4),
        title: Text(l.relayHealthUnsaved),
        actions: [
          for (final (result, label) in [(false, l.relayHealthKeepEditing), (true, l.relayHealthDiscard)])
            TextButton(
              style: TextButton.styleFrom(minimumSize: const Size(S.tap, S.tap)),
              onPressed: () {
                if (ModalRoute.of(c)!.isCurrent) Navigator.pop(c, result);
              },
              child: Text(label),
            ),
        ],
      ),
    );
    if (discard == true && mounted && route!.isCurrent) Navigator.pop(context);
  }

  Widget _content(BuildContext c) {
    c.select<AppState, (bool, Object, String, Object, Object)>((a) => (
        a.healthSyncEnabled,
        a.healthState,
        a.healthStoreName,
        a.healthOptional,
        a.healthPermissions));
    final app = c.read<AppState>();
    final l = AppLocalizations.of(c);
    final p = P.of(c);
    final store = app.healthStoreName;
    final writeLabel =
        l?.settingsWriteToHealthStoreRowTitle(store) ?? 'Write to $store';
    // A failed request still needs a retry, but does not revoke other grants.
    final summary = app.healthIsApple && app.healthPermissions.isNotEmpty
        ? (app.healthPermissions.containsValue(HealthWriteAuth.authorized)
            ? HealthLinkState.ready
            : HealthLinkState.needsPermission)
        : app.healthState;
    final noSelection = app.healthSyncEnabled && app.healthIsApple &&
        app.healthCore.isEmpty && app.healthOptional.isEmpty && !app.oxygen.sharing;
    Future<void> saveChoice(Future<bool> Function() change, {bool oxygenStop = false}) async {
      if (_changing || _savingCore) return;
      setState(() => _changing = true);
      try {
        if (await change() || !c.mounted) return;
        if (oxygenStop && app.oxygen.stopPending) return;
        ScaffoldMessenger.of(c).showSnackBar(SnackBar(
            content: Text(l?.journalComposeSaveFailed ??
                'Could not save. Check storage and retry.')));
      } finally {
        if (mounted) setState(() => _changing = false);
      }
    }

    Future<void> toggle() async {
      await saveChoice(() => toggleHealthSync(app));
      if (mounted && !app.healthSyncEnabled && _pendingCore) {
        setState(() => _pendingCore = false);
      }
    }

    void toggleOptional(HealthPermType type) {
      final enabling = !app.healthOptional.contains(type);
      if (_pendingCore && enabling) {
        ScaffoldMessenger.of(c).showSnackBar(SnackBar(
            content: Text(l?.relayHealthUnsaved ?? 'Changes not saved yet')));
        return;
      }
      unawaited(saveChoice(() => app.setHealthOptional(type, enabling)));
    }

    String optionalHint(HealthPermType type) {
      final status = app.healthPermissions[type.key] ?? HealthWriteAuth.unknown;
      return [
        if (app.healthSyncEnabled && app.healthOptional.contains(type))
          '$store: ${_permissionStyle(l, status).$3}.',
        _optionalHint(l!, type),
        if (type == HealthPermType.hrv || type == HealthPermType.rmssd)
          l.healthAppleSampledHint,
        if (type == HealthPermType.wristTemperature)
          l.healthApplePastNights,
      ].join(' ');
    }

    final canEdit = !_changing && !_savingCore && app.healthSyncEnabled;
    final canRequest = canEdit && !_pendingCore && !noSelection;
    final undecided = app.healthIsApple && {...app.healthCore, ...app.healthOptional}.any((type) {
      final status = app.healthPermissions[type.key] ?? HealthWriteAuth.unknown;
      return status == HealthWriteAuth.notDetermined || status == HealthWriteAuth.unknown;
    });
    Future<void> request([HealthPermType? type]) => saveChoice(() async {
      if (_pendingCore || !app.healthSyncEnabled) return false;
      await app.requestHealth(measurement: type);
      return true;
    });
    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: S.x4),
            child: NavBar(store),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(S.x4, 0, S.x4, S.x10),
              children: [
                if (app.healthIsApple) ...[
                  settingsGroup(c, l!.settingsGroupWrite, [
                    SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      title: Text(writeLabel, style: F.body.copyWith(color: p.ink)),
                      value: app.healthSyncEnabled,
                      onChanged: _changing || _savingCore ? null : (_) => toggle(),
                    ),
                    AppleSharingPicker(
                      key: ValueKey(app.healthSyncEnabled),
                      enabled: canEdit,
                      initial: app.healthCore,
                      onPending: (pending) => setState(() => _pendingCore = pending),
                      onSaving: (saving) => setState(() => _savingCore = saving),
                      optionalRows: [
                        for (final type in appleOptionalPrefs.keys) ...[
                          Divider(height: 1, color: p.line),
                          Semantics(
                            checked: app.healthOptional.contains(type),
                            enabled: canEdit,
                            child: SetRow(_typeIcon(type), _typeColor(type), healthTypeLabel(l, type),
                                sub: optionalHint(type),
                                trailing: _check(p, app.healthOptional.contains(type)),
                                onTap: canEdit ? () => toggleOptional(type) : null),
                          ),
                          if (canRequest && appleHrvPrefs.containsKey(type) &&
                              app.healthOptional.contains(type) &&
                              app.healthPermissions[type.key] == HealthWriteAuth.notDetermined)
                            SetRow(LucideIcons.sliders, C.blue,
                                '${l.healthTryAgain}: ${healthTypeLabel(l, type)}',
                                onTap: () => request(type)),
                        ],
                      ],
                    ),
                    _oxygenRow(c, app, l, canEdit,
                        (on) => saveChoice(() => app.setOxygenSharing(on), oxygenStop: !on), request),
                  ]),
                  if (noSelection || !app.healthSyncEnabled || summary != HealthLinkState.ready)
                    Text(noSelection ? l.relayHealthChoose : healthSyncSub(c, app.healthSyncEnabled, summary, store),
                        style: F.cap.copyWith(color: p.ink2)),
                ] else
                settingsGroup(c, l?.settingsGroupWrite ?? 'Write', [
                  Semantics(
                    container: true,
                    child: SetRow(LucideIcons.heartPulse, C.red, writeLabel,
                      sub: healthSyncSub(c, app.healthSyncEnabled, summary, store),
                      trailing: Semantics(
                        container: true,
                        label: writeLabel,
                        child: Switch(
                            value: app.healthSyncEnabled,
                            onChanged: (_) => unawaited(toggle())),
                      ),
                      chevron: false,
                      onTap: () => unawaited(app.healthSyncEnabled
                          ? switch (summary) {
                              HealthLinkState.notInstalled ||
                              HealthLinkState.needsUpdate =>
                                app.installHealthConnect(),
                              HealthLinkState.needsPermission => app.openHealthConnect(),
                              _ => toggle(),
                            }
                          : toggle()),
                    ),
                  ),
                ]),
                if (app.healthSyncEnabled) ...[
                  if (!app.healthIsApple)
                    settingsGroup(
                        c, l?.settingsGroupPermissions ?? 'Permissions', [
                      SetRow(LucideIcons.externalLink, C.blue,
                          l?.settingsHealthManageStoreRowTitle(store) ??
                              'Manage in $store',
                          sub: l?.settingsHealthManageStoreRowSub(store) ??
                              'Permissions are granted per app in the $store app',
                          onTap: () => app.openHealthConnect()),
                    ]),
                  if (app.healthIsApple)
                    settingsGroup(c, l?.settingsGroupManage ?? 'Manage', [
                      // HealthKit only shows its grant sheet for types that
                      // are still NOT decided — an answered allow/deny is
                      // never re-prompted, so this row is a request, not
                      // "manage"; existing choices change in the system
                      // settings (path in the sub-line and the row below).
                      if (!_pendingCore && undecided) SetRow(LucideIcons.sliders, C.blue,
                          l?.settingsHealthRequestPermsTitle ??
                              'Request permissions',
                          sub: l?.relayHealthRequestHint ?? '',
                          onTap: canRequest ? () => request() : null),
                      SetRow(LucideIcons.settings, C.blue,
                          l?.settingsHealthOpenSystemTitle ?? 'Open Health app',
                          sub: l?.settingsHealthOpenSystemSub(store) ??
                              'Existing choices change in iOS Settings under Health → Data Access & Devices → this app',
                          onTap: () async {
                        // x-apple-health:// opens the Health app (declared in
                        // Info.plist's LSApplicationQueriesSchemes). Launch
                        // directly and fall back to this app's own Settings
                        // page only if the launch actually fails —
                        // canLaunchUrl alone is not reliable for it.
                        try {
                          await launchUrl(Uri.parse('x-apple-health://'),
                              mode: LaunchMode.externalApplication);
                        } catch (_) {
                          await launchUrl(Uri.parse('app-settings:'),
                              mode: LaunchMode.externalApplication);
                        }
                      }),
                    ]),
                ],
              ],
            ),
          ),
        ]),
      ),
    );
  }

  static (Color, IconData, String) _permissionStyle(
      AppLocalizations? l, HealthWriteAuth status) => switch (status) {
      HealthWriteAuth.authorized => (
          C.green,
          LucideIcons.check,
          l?.healthPermAuthorized ?? 'Allowed'
        ),
      HealthWriteAuth.denied => (
          C.red,
          LucideIcons.x,
          l?.healthPermDenied ?? 'Denied'
        ),
      HealthWriteAuth.notDetermined => (
          C.orange,
          LucideIcons.circle,
          l?.healthPermNotDetermined ?? 'Not asked'
        ),
      HealthWriteAuth.unsupported => (
          C.orange,
          LucideIcons.circleHelp,
          l?.healthPermUnsupported ?? 'Not supported'
        ),
      HealthWriteAuth.unknown => (
          C.orange,
          LucideIcons.circleHelp,
          l?.healthPermUnknown ?? 'Unknown'
        ),
    };

  Widget _oxygenRow(BuildContext c, AppState app, AppLocalizations l, bool canEdit,
      Future<void> Function(bool) setSharing,
      Future<void> Function(HealthPermType) request) {
    const type = HealthPermType.oxygenSaturation;
    return ValueListenableBuilder(
      valueListenable: app.oxygen,
      builder: (context, state, _) {
        final on = app.oxygen.sharing;
        if (app.oxygen.stopPending) {
          return SetRow(_typeIcon(type), _typeColor(type), l.appleOxygenTitle,
              sub: l.appleOxygenRetryStop,
              onTap: _changing || _savingCore || state.busy ? null
                  : () => setSharing(false));
        }
        final status = app.healthPermissions[type.key] ?? HealthWriteAuth.unknown;
        return Column(children: [
          Semantics(
            checked: on,
            child: SetRow(_typeIcon(type), _typeColor(type), l.appleOxygenTitle,
              sub: on ? '${app.healthStoreName}: ${_permissionStyle(l, status).$3}' : l.appleOxygenOff,
              trailing: _check(P.of(c), on),
              onTap: !canEdit || state.busy || (_pendingCore && !on) ? null : () async {
                if (!on) {
                  final pair = app.oxygen.setupPair;
                  if (pair == null || (state.failed && !state.pairingIssue)) {
                    final path = '${l.healthSubOvernight} → ${l.strapOxygenTitle}';
                    final reason = switch (state) {
                      _ when state.clearing => '${l.strapOxygenClearFailed}\n\n$path → ${l.strapOxygenRetryClear}',
                      _ when state.failed && !state.pairingIssue => '${l.strapOxygenError}\n\n$path → ${l.healthTryAgain}',
                      _ when app.paired?.generation != 'gen5' => l.strapOxygenPair,
                      _ => l.strapOxygenCheckPair,
                    };
                    await showDialog<void>(
                      context: c,
                      builder: (d) => AlertDialog(
                        scrollable: true,
                        title: Text(l.appleOxygenTitle),
                        content: Text(reason),
                        actions: [
                          TextButton(onPressed: () => Navigator.pop(d),
                              child: Text(MaterialLocalizations.of(d).okButtonLabel)),
                        ],
                      ),
                    );
                    return;
                  }
                  Future<bool?> confirm(String notice, String action) => showDialog<bool>(
                    context: c,
                    builder: (d) => AlertDialog(
                      scrollable: true,
                      title: Text(l.appleOxygenTitle),
                      content: Text(notice),
                      actions: [
                        TextButton(onPressed: () => Navigator.pop(d, false),
                            child: Text(MaterialLocalizations.of(d).cancelButtonLabel)),
                        TextButton(onPressed: () => Navigator.pop(d, true),
                            child: Text(action)),
                      ],
                    ),
                  );
                  bool stillPaired() {
                    if (app.oxygen.stillPaired(pair)) return true;
                    ScaffoldMessenger.of(c).showSnackBar(SnackBar(
                      content: Text(l.strapOxygenCheckPair),
                    ));
                    return false;
                  }
                  if (!state.enabled) {
                    final local = await confirm(l.strapOxygenConsent, l.strapOxygenAllow);
                    if (!c.mounted || local != true || !stillPaired()) {
                      return;
                    }
                    await app.oxygen.enable();
                    if (!c.mounted) return;
                    if (app.oxygen.value.failed) {
                      ScaffoldMessenger.of(c).showSnackBar(SnackBar(
                        content: Text(app.oxygen.value.pairingIssue ? l.strapOxygenCheckPair : l.strapOxygenError),
                      ));
                      return;
                    }
                  }
                  if (!app.healthSyncEnabled || !stillPaired()) return;
                  final agreed = await confirm(l.appleOxygenNotice, l.appleOxygenAllow);
                  if (!c.mounted || agreed != true || !stillPaired()) {
                    return;
                  }
                }
                await setSharing(!on);
              }),
          ),
          if (on && canEdit && status == HealthWriteAuth.notDetermined)
            SetRow(LucideIcons.sliders, C.blue, '${l.healthTryAgain}: ${l.appleOxygenTitle}',
                onTap: () => request(type)),
        ]);
      },
    );
  }

  static String _optionalHint(AppLocalizations l, HealthPermType type) => switch (type) {
    HealthPermType.activeEnergy => l.healthAppleActiveHint,
    HealthPermType.basalEnergy => l.healthAppleRestHint,
    HealthPermType.hrv => l.healthAppleSdnnHint,
    HealthPermType.rmssd => l.healthAppleRmssdHint,
    HealthPermType.wristTemperature => l.healthAppleWristHint,
    _ => throw StateError('Unexpected optional type: $type'),
  };

  static IconData _typeIcon(HealthPermType t) => switch (t) {
        HealthPermType.sleep => LucideIcons.moonStar,
        HealthPermType.restingHr => LucideIcons.heartPulse,
        HealthPermType.hrv || HealthPermType.rmssd => LucideIcons.waves,
        HealthPermType.wristTemperature => LucideIcons.thermometer,
        HealthPermType.oxygenSaturation => LucideIcons.droplet,
        HealthPermType.respRate => LucideIcons.wind,
        HealthPermType.heartRate => LucideIcons.gauge,
        HealthPermType.activeEnergy => LucideIcons.flame,
        HealthPermType.basalEnergy => LucideIcons.flame,
        HealthPermType.steps => LucideIcons.footprints,
        HealthPermType.workout => LucideIcons.medal,
        HealthPermType.weight => LucideIcons.scale,
      };

  static Color _typeColor(HealthPermType t) => switch (t) {
        HealthPermType.sleep => C.indigo,
        HealthPermType.restingHr => C.red,
        HealthPermType.hrv || HealthPermType.rmssd => C.blue,
        HealthPermType.wristTemperature => C.orange,
        HealthPermType.oxygenSaturation => C.purple,
        HealthPermType.respRate => C.teal,
        HealthPermType.heartRate => C.red,
        HealthPermType.activeEnergy => C.orange,
        HealthPermType.basalEnergy => C.yellow,
        HealthPermType.steps => C.teal,
        HealthPermType.workout => C.purple,
        HealthPermType.weight => C.sky,
      };
}

String healthTypeLabel(AppLocalizations? l, HealthPermType t) =>
      switch (t) {
        HealthPermType.sleep => l?.healthTypeSleep ?? 'Sleep',
        HealthPermType.restingHr => l?.healthTypeRestingHr ?? 'Resting heart rate',
        HealthPermType.hrv => '${l?.healthTypeHrv ?? 'HRV'} (SDNN)',
        HealthPermType.rmssd => l?.healthAppleRecoveryHrv ?? 'Recovery HRV (RMSSD)',
        HealthPermType.wristTemperature => l?.healthAppleWrist ?? 'Wrist skin temperature',
        HealthPermType.oxygenSaturation => l?.appleOxygenTitle ?? 'Blood Oxygen',
        HealthPermType.respRate => l?.healthTypeRespRate ?? 'Respiratory rate',
        HealthPermType.heartRate => l?.healthTypeHeartRate ?? 'Heart rate',
        HealthPermType.activeEnergy =>
          l?.healthTypeActiveEnergy ?? 'Active energy',
        HealthPermType.basalEnergy => l?.healthTypeBasalEnergy ?? 'Resting Energy',
        HealthPermType.steps => l?.healthTypeSteps ?? 'Steps',
        HealthPermType.workout => l?.healthTypeWorkout ?? 'Workouts',
        HealthPermType.weight => l?.healthTypeWeight ?? 'Weight',
      };

class ApplePermissionSummary extends StatelessWidget {
  const ApplePermissionSummary({super.key, required this.statuses});
  final Map<String, HealthWriteAuth> statuses;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    return Text([
      for (final type in HealthPermType.values)
        if (statuses[type.key] case final status?)
          '${healthTypeLabel(l, type)}: ${_HealthStoreScreenState._permissionStyle(l, status).$3}',
    ].join('\n'), style: F.body.copyWith(color: P.of(context).ink));
  }
}

Widget _check(P p, bool checked) => SizedBox.square(
  dimension: 20,
  child: checked ? Icon(LucideIcons.check, size: 20, color: p.on(C.blue)) : null,
);

class AppleSharingPicker extends StatefulWidget {
  const AppleSharingPicker({
    super.key,
    required this.initial,
    this.enabled = true,
    this.onSetupRequest,
    this.onDraft,
    this.available = const {},
    this.onPending,
    this.onSaving,
    this.optionalRows = const [],
  });
  final Set<HealthPermType> initial;
  final bool enabled;
  final Future<void> Function(Set<HealthPermType>)? onSetupRequest;
  final ValueChanged<bool>? onPending;
  final ValueChanged<bool>? onSaving;
  final List<Widget> optionalRows;
  final ValueChanged<Set<HealthPermType>>? onDraft;
  final Set<HealthPermType> available;
  bool get setup => onSetupRequest != null;

  @override
  State<AppleSharingPicker> createState() => _AppleSharingPickerState();
}

class _AppleSharingPickerState extends State<AppleSharingPicker>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  late final _selected = {...widget.initial};
  late Set<HealthPermType> _saved = widget.initial;
  bool _busy = false;
  bool _failed = false;
  bool _expanded = false;

  String _scope(AppLocalizations l) =>
      _selected.map((t) => healthTypeLabel(l, t)).join(', ');

  bool get _canSave => widget.setup
      ? _selected.isNotEmpty
      : _selected.length != _saved.length || !_saved.containsAll(_selected);

  Future<void> _request() async {
    if (_busy || !widget.enabled || !_canSave) return;
    setState(() {
      _busy = true;
      _failed = false;
    });
    final setup = widget.onSetupRequest;
    if (setup != null) {
      try {
        final l = AppLocalizations.of(context)!;
        final store = context.read<AppState>().healthStoreName;
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
            scrollable: true,
            insetPadding: const EdgeInsets.all(S.x4),
            title: Text(l.settingsWriteToHealthStoreRowTitle(store),
                style: F.head.copyWith(color: Theme.of(c).colorScheme.onSurface)),
            content: Text('${_scope(l)}\n\n${l.relayHealthScope}'),
            actions: [
              for (final (result, label) in [(false, l.actionCancel), (true, l.activityConfirm)])
                TextButton(
                  style: TextButton.styleFrom(minimumSize: const Size(S.tap, S.tap)),
                  onPressed: () {
                    if (ModalRoute.of(c)!.isCurrent) Navigator.pop(c, result);
                  },
                  child: Text(label),
                ),
            ],
          ),
        );
        if (confirmed == true && mounted && widget.enabled) await setup({..._selected});
      } finally {
        if (mounted) setState(() => _busy = false);
      }
      return;
    }
    widget.onSaving?.call(true);
    try {
      final saved = await context.read<AppState>().saveAppleSelection({..._selected});
      if (!mounted) return;
      if (saved) widget.onPending?.call(false);
      setState(() {
        if (saved) _saved = {..._selected};
        _failed = !saved;
      });
    } finally {
      if (mounted) {
        widget.onSaving?.call(false);
        setState(() => _busy = false);
      }
    }
  }

  Widget _choice(BuildContext c, HealthPermType type) {
    final l = AppLocalizations.of(c)!;
    final p = P.of(c);
    final app = c.read<AppState>();
    final checked = _selected.contains(type);
    final title = healthTypeLabel(l, type);
    final status = app.healthPermissions[type.key] ?? HealthWriteAuth.unknown;
    final hint = widget.setup
        ? appleOptionalPrefs.containsKey(type)
            ? _HealthStoreScreenState._optionalHint(l, type)
            : null
        : app.healthSyncEnabled && _saved.contains(type)
            ? _HealthStoreScreenState._permissionStyle(l, status).$3
            : null;
    return Semantics(
      key: ValueKey(type),
      checked: checked,
      enabled: widget.enabled && !_busy,
      child: Pressable(
        semanticLabel: [title, ?hint].join('. '),
        onTap: _busy || !widget.enabled ? null : () {
          setState(() {
            _failed = false;
            if (checked) {
              _selected.remove(type);
            } else {
              _selected.add(type);
            }
          });
          widget.onDraft?.call({..._selected});
          widget.onPending?.call(_canSave);
        },
        child: ExcludeSemantics(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: S.x3),
            child: Row(children: [
              Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(title, style: F.body.copyWith(color: p.ink)),
                if (hint != null) Text(hint, style: F.cap.copyWith(color: p.ink2)),
              ])),
              const SizedBox(width: S.x2),
              _check(p, checked),
            ]),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final l = AppLocalizations.of(context)!;
    final p = P.of(context);
    final enabled = widget.enabled && !_busy && _canSave;
    final app = context.read<AppState>();
    final count = _selected.length + (widget.setup ? 0 : app.healthOptional.length);
    final removing = [
      if (!widget.setup && app.healthSyncEnabled)
        for (final type in _saved.difference(_selected))
          if (app.healthPermissions[type.key] == HealthWriteAuth.authorized)
            healthTypeLabel(l, type),
    ];
    final pickerPermissions = {
      for (final type in {..._saved, ...app.healthOptional})
        type.key: ?app.healthPermissions[type.key],
    };
    final summary = [
      l.relayHealthCount(count),
      if (!widget.setup && !_expanded && app.healthSyncEnabled &&
          pickerPermissions.containsValue(HealthWriteAuth.denied))
        healthStoreSub(context, true, app.healthState, app.healthStoreName, pickerPermissions),
    ];
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Semantics(
        expanded: _expanded,
        child: SetRow(
          LucideIcons.list, C.blue, l.relayHealthTypes,
          sub: summary.join('\n'),
          trailing: Icon(_expanded ? LucideIcons.chevronDown : LucideIcons.chevronRight,
              color: p.ink2, size: 18),
          onTap: () => setState(() => _expanded = !_expanded),
        ),
      ),
      if (_expanded) ...[
        for (final type in appleCoreTypes) ...[
          Divider(height: 1, color: p.line),
          _choice(context, type),
        ],
        if (widget.available.isNotEmpty || widget.optionalRows.isNotEmpty) ...[
          const SizedBox(height: S.x3),
          Semantics(header: true, child: Text(l.profileSetupOptional, style: F.head.copyWith(color: p.ink))),
          for (final type in widget.available) ...[
            Divider(height: 1, color: p.line),
            _choice(context, type),
          ],
          ...widget.optionalRows,
        ],
      ],
      if (widget.setup && _canSave)
        Semantics(liveRegion: true, child: Text(
          _scope(l),
          style: F.body.copyWith(color: p.ink),
        )),
      if (widget.setup ? !_canSave : _canSave)
        Semantics(
          liveRegion: true,
          child: Text(
            _failed ? l.wellnessCouldNotSave
                : widget.setup ? l.relayHealthChoose : l.relayHealthUnsaved,
            style: F.body.copyWith(color: _failed ? p.on(C.red) : p.ink2),
          ),
        ),
      if (removing.isNotEmpty)
        Semantics(
          liveRegion: true,
          child: Text(l.relayHealthUntilSave(removing.join(', ')),
              style: F.body.copyWith(color: p.ink)),
        ),
      if (_canSave) ...[
        const SizedBox(height: S.x2),
        Semantics(
          button: true,
          enabled: enabled,
          child: BigButton(
            widget.setup ? l.relayHealthReview
                : _failed ? l.healthTryAgain
                : !_saved.containsAll(_selected) ? l.settingsHealthRequestPermsTitle : l.actionSave,
            soft: true,
            color: enabled || _busy ? C.teal : p.ink3,
            busy: _busy && (!widget.setup || !widget.enabled),
            onTap: enabled ? _request : null,
          ),
        ),
        const SizedBox(height: S.x2),
      ],
    ]);
  }
}
