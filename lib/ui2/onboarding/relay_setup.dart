import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../health/health_export.dart';
import '../../health/health_permission_status.dart';
import '../../l10n/app_localizations.dart';
import '../../state/app_state.dart';
import '../../state/experimental_oxygen.dart' show oxygenSharingKey;
import '../../state/prefs.dart';
import '../../state/units_controller.dart';
import '../profile/devices.dart' show RePair;
import '../profile/health_store.dart';
import '../profile/profile.dart' show goto;
import '../profile/relay_settings.dart';
import '../screens/signal.dart';
import '../ui2.dart';
import 'apple_profile_card.dart';
import 'profile_setup.dart';

enum RelaySetupStep {
  band,
  profile,
  health,
  background,
  done;

  static RelaySetupStep get saved {
    final value = Prefs.setupProgress;
    return values.firstWhere((step) => step.name == value, orElse: () => band);
  }
}

class RelaySetup extends StatefulWidget {
  const RelaySetup({super.key, required this.initial, required this.onDone});
  final RelaySetupStep initial;
  final VoidCallback onDone;

  @override
  State<RelaySetup> createState() => _RelaySetupState();
}

class _RelaySetupState extends State<RelaySetup> {
  late RelaySetupStep _step = widget.initial;
  final _saveError = GlobalKey();
  bool _saving = false;
  bool _failed = false;
  bool _requesting = false;
  bool _changingUnits = false;
  Set<HealthPermType>? _draft;
  Set<HealthPermType>? _available;

  bool get _busy => _saving || _requesting || _changingUnits;

  @override
  void initState() {
    super.initState();
    unawaited(_refreshGrants());
  }

  Future<void> _refreshGrants() async {
    final app = context.read<AppState>();
    if (_step != RelaySetupStep.health || !app.healthIsApple) return;
    if (app.healthSyncEnabled) {
      await app.refreshHealthPermissions();
      return;
    }
    if (_draft != null || app.healthOptional.isNotEmpty ||
        app.healthState == HealthLinkState.unsupported) {
      return;
    }
    // Write capability only. No sample access and no authorization sheet.
    final types = {...appleCoreTypes, ...appleOptionalPrefs.keys, HealthPermType.oxygenSaturation};
    final status = await MethodChannelHealthAuthReader().read(
      [for (final type in types) type.key],
    );
    if (!mounted || app.healthSyncEnabled || _draft != null) return;
    final available = {
      for (final type in types)
        if (status[type.key] != HealthWriteAuth.unsupported &&
            (type != HealthPermType.rmssd || status[type.key] != HealthWriteAuth.unknown))
          type,
    };
    final fresh = Prefs.loaded && ![
      kHealthSyncPref, Prefs.appleCoreTypes, 'health_share_rmssd',
      ...appleOptionalPrefs.values, oxygenSharingKey,
    ].any(Prefs.containsKey);
    setState(() {
      _available = available;
      _draft = fresh ? available : {
        if (Prefs.appleCoreChoice != null) ...app.healthCore,
      }.intersection(available);
    });
  }

  Widget _healthPicker(BuildContext c) {
    const oxygen = HealthPermType.oxygenSaturation;
    final pair = c.select<AppState, String?>((app) => app.oxygen.setupPair?.remoteId);
    final draft = _draft!;
    return Surface(child: AppleSharingPicker(
      key: ValueKey(pair),
      enabled: !_busy,
      initial: pair == null ? draft.difference({oxygen}) : draft,
      available: _available!,
      onDraft: (choices) {
        // Keep the draft preference across pairing trips, never submit a
        // disabled row or undo an explicit opt-out when returning.
        if (pair == null && draft.contains(oxygen)) choices.add(oxygen);
        _draft = choices;
      },
      onSetupRequest: _requestHealth,
    ));
  }

  Future<void> _pickUnits(UnitSystem system) async {
    if (_busy) return;
    setState(() => _changingUnits = true);
    try {
      await context.read<UnitsController>().setSystem(system);
    } finally {
      if (mounted) setState(() => _changingUnits = false);
    }
  }

  Future<bool> _saveStep(RelaySetupStep next) async {
    if (next == RelaySetupStep.done) {
      // Reaching the shell changes the fallback for installations without a
      // units preference to Metric. Keep the fresh default before that latch.
      final units = context.read<UnitsController>();
      if (units.isImperial) {
        try {
          await units.setSystem(units.system);
        } on StateError {
          return false;
        } on Exception {
          return false;
        }
        if (!mounted) return false;
      }
    }
    return Prefs.setStringAcked(Prefs.setup21, next.name);
  }

  Future<void> _go(RelaySetupStep next) async {
    if (_busy) return;
    setState(() => _saving = true);
    final saved = await _saveStep(next);
    if (!mounted) return;
    if (saved && next == RelaySetupStep.done) {
      widget.onDone();
      return;
    }
    setState(() {
      _saving = false;
      _failed = !saved;
      if (saved) _step = next;
    });
    if (saved) unawaited(_refreshGrants());
  }

  Future<void> _requestHealth(Set<HealthPermType> selected) async {
    if (_busy || _step != RelaySetupStep.health) return;
    setState(() {
      _requesting = true;
      _failed = false;
    });
    var saved = false;
    try {
      saved = await context.read<AppState>().saveAppleSelection(selected);
    } finally {
      if (mounted) {
        setState(() {
          _requesting = false;
          _failed = !saved;
          if (saved) _draft = null;
        });
        if (!saved) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            final message = _saveError.currentContext;
            if (message != null) Scrollable.ensureVisible(message, alignment: .7);
          });
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) => RelayGlass.page(context, _page);

  Widget _page(BuildContext c) {
    final l = AppLocalizations.of(c)!;
    final p = RelayGlass.of(c);
    final app = c.read<AppState>();
    final (paired, band, sharing, status, permissions) = c
        .select<
          AppState,
          (bool, String?, bool, HealthLinkState, Map<String, HealthWriteAuth>)
        >(
          (a) => (
            a.isPaired,
            a.strapName,
            a.healthSyncEnabled,
            a.healthState,
            a.healthPermissions,
          ),
        );
    final ios = Theme.of(c).platform == TargetPlatform.iOS;
    final steps = [
      RelaySetupStep.band,
      RelaySetupStep.profile,
      if (ios || app.healthIsApple) RelaySetupStep.health,
      if (ios) RelaySetupStep.background,
    ];
    final step = steps.contains(_step) ? _step : steps.last;
    final index = steps.indexOf(step);
    final last = index == steps.length - 1;
    final title = switch (step) {
      RelaySetupStep.band => l.relaySetupTitle,
      RelaySetupStep.profile => l.profileSetupTitle,
      RelaySetupStep.health => app.healthStoreName,
      RelaySetupStep.background => l.syncIntervalTitle,
      RelaySetupStep.done => throw StateError('Setup already finished'),
    };
    Widget body(String text) =>
        Text(text, style: F.body.copyWith(color: p.ink2));
    Widget review(String label, Widget page) => BigButton(
      label,
      soft: true,
      color: p.coral,
      onTap: _busy ? null : () async {
        await goto(c, page);
        if (mounted && step == RelaySetupStep.health && !app.healthSyncEnabled) {
          await _refreshGrants();
        }
      },
    );
    final unsupported =
        !app.healthIsApple || status == HealthLinkState.unsupported;
    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: SingleChildScrollView(
          key: ValueKey(step),
          padding: const EdgeInsets.fromLTRB(S.x4, S.x4, S.x4, S.x8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: index == 0
                    ? SizedBox(height: 48, width: 44, child: Center(
                        child: CustomPaint(size: const Size(44, 32), painter: SignalMark(p.coral)),
                      ))
                    : BackButton(onPressed: () => _go(steps[index - 1])),
              ),
              Semantics(
                liveRegion: true,
                child: Text(
                  l.guideStepOf('${index + 1}', '${steps.length}'),
                  style: F.head.copyWith(color: p.on(p.coral)),
                ),
              ),
              const SizedBox(height: S.x2),
              Semantics(
                header: true,
                child: Text(title, style: F.t2.copyWith(color: p.ink)),
              ),
              const SizedBox(height: S.x4),
              if (step == RelaySetupStep.band) ...[
                body(app.legacyUpgrade ? l.relayLegacyNotice : l.relaySetupIntro),
                const SizedBox(height: S.x5),
                Surface(child: Row(children: [
                  const CustomPaint(size: Size.square(40), painter: SignalStrap()),
                  const SizedBox(width: S.x3),
                  Expanded(child: body(paired
                      ? '${l.pairingPairedTitle}: ${band ?? l.devicesYourBand}'
                      : l.devicesNoBandPaired)),
                ])),
                if (!paired) ...[
                  const SizedBox(height: S.x3),
                  review(l.devicesPairABand, const RePair()),
                ],
              ] else if (step == RelaySetupStep.profile) ...[
                body(l.relaySetupProfile),
                if (app.healthIsApple) ...[
                  const SizedBox(height: S.x4),
                  AppleProfileCard(
                    enabled: !_busy,
                    profile: c.select<AppState, Map<String, dynamic>?>((a) => a.user),
                    units: c.watch<UnitsController>(),
                    onBusy: (busy) => setState(() => _requesting = busy),
                  ),
                ],
                const SizedBox(height: S.x4),
                review(
                  l.profileEditProfile,
                  const ProfileSetupScreen(bevel: true, editing: true),
                ),
                const SizedBox(height: S.x5),
                BevelUnitsPicker(
                  units: c.watch<UnitsController>(),
                  onPick: _pickUnits,
                ),
              ] else if (step == RelaySetupStep.health) ...[
                if (unsupported && !_requesting)
                  body(l.settingsHealthSyncUnsupported)
                else ...[
                  body(l.bevelHealth),
                  const SizedBox(height: S.x3),
                  if (_requesting || (!sharing && app.healthOptional.isEmpty)) ...[
                    if (_draft == null)
                      Semantics(liveRegion: true, child: body(l.activityLoading))
                    else
                      _healthPicker(c),
                  ] else ...[
                    Semantics(
                      liveRegion: true,
                      child: !sharing
                          ? body(l.settingsHealthSyncOff(app.healthStoreName))
                          : app.healthCore.isEmpty && app.healthOptional.isEmpty && !app.oxygen.sharing
                          ? body(l.relayHealthChoose)
                          : permissions.isNotEmpty
                          ? ApplePermissionSummary(statuses: permissions)
                          : body(
                              status == HealthLinkState.ready
                                  ? l.settingsAppleHealthSyncReady
                                  : l.settingsAppleHealthSyncNeedsPermission,
                            ),
                    ),
                    const SizedBox(height: S.x3),
                    review(l.bevelPermissions, const HealthStoreScreen()),
                  ],
                ],
              ] else ...[
                body(l.syncIntervalHint),
                const SizedBox(height: S.x4),
                const Surface(child: BackgroundSyncRow()),
              ],
              const SizedBox(height: S.x6),
              if (_failed)
                Semantics(
                  key: _saveError,
                  liveRegion: true,
                  child: Text(
                    l.wellnessCouldNotSave,
                    style: F.body.copyWith(color: p.on(C.red)),
                  ),
                ),
              BigButton(
                last
                    ? l.actionDone
                    : step == RelaySetupStep.health && !sharing && !unsupported
                    ? l.relaySetupNoSharing
                    : l.actionContinue,
                busy: _saving,
                onTap: _busy
                    ? null
                    : () => _go(last ? RelaySetupStep.done : steps[index + 1]),
              ),
              if (!last) ...[
                const SizedBox(height: S.x2),
                TextButton(
                  style: TextButton.styleFrom(
                    minimumSize: const Size(48, 48),
                    foregroundColor: p.ink2,
                  ),
                  onPressed: _busy ? null : () => _go(RelaySetupStep.done),
                  child: Text(l.relaySetupSkip, textAlign: TextAlign.center),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
