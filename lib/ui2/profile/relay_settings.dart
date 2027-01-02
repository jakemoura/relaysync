import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_localizations.dart';
import '../../state/app_lock.dart';
import '../../state/app_state.dart';
import '../../sync/sync_policy.dart' show BackgroundSyncInterval;
import '../onboarding/profile_setup.dart';
import '../ui2.dart';
import 'alarm.dart';
import 'data.dart';
import 'devices.dart' show RePair, confirmForgetBand;
import 'health_store.dart';
import 'profile.dart' show SetRow, goto, settingsGroup;
import 'settings.dart' show toggleAppLock;

class RelaySettings extends StatelessWidget {
  const RelaySettings({super.key, this.openExternalUrl});

  final Future<bool> Function(Uri)? openExternalUrl;

  @override
  Widget build(BuildContext context) => RelayGlass.page(context, _content);

  Widget _content(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final app = context.read<AppState>();
    final paired = context.select<AppState, bool>((a) => a.isPaired);
    return Scaffold(
      backgroundColor: P.of(context).bg,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: S.x4),
              child: NavBar(l.settingsNavTitle),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(S.x4, S.x2, S.x4, S.x10),
                children: [
                  settingsGroup(context, l.settingsGroupGeneral, [
                    SetRow(
                      LucideIcons.user,
                      C.blue,
                      l.profileEditProfile,
                      onTap: () => goto(
                        context,
                        const ProfileSetupScreen(bevel: true, editing: true),
                      ),
                    ),
                    SetRow(
                      LucideIcons.alarmClock,
                      C.indigo,
                      l.alarmNavTitle,
                      onTap: () => goto(context, const AlarmScreen()),
                    ),
                    if (defaultTargetPlatform == TargetPlatform.iOS)
                      const BackgroundSyncRow(),
                    if (paired)
                      SetRow(
                        LucideIcons.bluetoothOff,
                        C.red,
                        l.pairUnpairBand,
                        danger: true,
                        chevron: false,
                        onTap: () => confirmForgetBand(
                          context,
                          app,
                          app.strapName ?? l.devicesYourBand,
                        ),
                      )
                    else
                      SetRow(
                        LucideIcons.bluetooth,
                        C.blue,
                        l.devicesPairABand,
                        onTap: () => goto(context, const RePair()),
                      ),
                  ]),
                  const SizedBox(height: S.x5),
                  settingsGroup(context, l.settingsGroupYourData, [
                    SetRow(
                      LucideIcons.heart,
                      C.pink,
                      app.healthStoreName,
                      onTap: () => goto(context, const HealthStoreScreen()),
                    ),
                    SetRow(
                      LucideIcons.hardDrive,
                      C.teal,
                      l.relayBackupDebug,
                      onTap: () => goto(
                        context,
                        const DataScreen(section: DataSection.backup),
                      ),
                    ),
                    SetRow(
                      LucideIcons.upload,
                      C.orange,
                      l.dataImportTitle,
                      onTap: () => goto(
                        context,
                        const DataScreen(section: DataSection.import),
                      ),
                    ),
                    ListenableBuilder(
                      listenable: AppLock.instance,
                      builder: (c, _) => SetRow(
                        LucideIcons.lock,
                        C.blue,
                        l.settingsAppLockRowTitle,
                        toggle: AppLock.instance.enabled,
                        onTap: () => toggleAppLock(c),
                      ),
                    ),
                  ]),
                  const SizedBox(height: S.x5),
                  _FeedbackGroup(openExternalUrl),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _FeedbackGroup extends StatefulWidget {
  const _FeedbackGroup(this.openExternalUrl);

  final Future<bool> Function(Uri)? openExternalUrl;

  @override
  State<_FeedbackGroup> createState() => _FeedbackGroupState();
}

class _FeedbackGroupState extends State<_FeedbackGroup> {
  int _attempt = 0;
  bool _failed = false;

  Future<void> _openIssues() async {
    final attempt = ++_attempt;
    if (_failed) setState(() => _failed = false);
    final launch = widget.openExternalUrl;
    bool opened;
    try {
      opened = launch == null
          ? await open3rdPartyLink(kRelaySyncIssuesUrl)
          : await launch(Uri.parse(kRelaySyncIssuesUrl));
    } catch (_) {
      opened = false;
    }
    if (!mounted || attempt != _attempt || opened) return;
    setState(() => _failed = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || attempt != _attempt || !_failed) return;
      Scrollable.ensureVisible(
        context,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final p = P.of(context);
    final row = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          container: true,
          child: SetRow(
            LucideIcons.messageSquareText,
            C.blue,
            l.settingsReportIssueRowTitle,
            sub: l.relayFeedbackSub,
            external: true,
            onTap: _openIssues,
          ),
        ),
        if (_failed)
          Semantics(
            container: true,
            liveRegion: true,
            child: Padding(
              padding: const EdgeInsets.only(bottom: S.x3),
              child: Text(
                l.relayFeedbackOpenFailed,
                style: F.cap.copyWith(color: p.on(C.red)),
              ),
            ),
          ),
      ],
    );
    // Include the overlaid SignalBar in the bounds revealed by ensureVisible.
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.paddingOf(context).bottom),
      child: settingsGroup(context, l.settingsGroupFeedback, [row]),
    );
  }
}

class BackgroundSyncRow extends StatefulWidget {
  const BackgroundSyncRow({super.key});

  @override
  State<BackgroundSyncRow> createState() => _BackgroundSyncRowState();
}

class _BackgroundSyncRowState extends State<BackgroundSyncRow> {
  int _attempt = 0;
  bool _failed = false;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final p = P.of(context);
    final current = context.select<AppState, BackgroundSyncInterval>(
      (app) => app.backgroundSyncInterval,
    );
    String label(BackgroundSyncInterval interval) => switch (interval) {
      BackgroundSyncInterval.one => l.syncIntervalOne,
      BackgroundSyncInterval.five => l.syncIntervalFive,
      BackgroundSyncInterval.fifteen => l.syncIntervalFifteen,
    };
    final row = SetRow(
      LucideIcons.refreshCw,
      C.teal,
      l.syncIntervalTitle,
      sub: label(current),
      trailing: bigText(context)
          ? Icon(LucideIcons.chevronRight, size: 17, color: p.ink3)
          : null,
      onTap: () async {
        final app = context.read<AppState>();
        final choice = await showModalBottomSheet<BackgroundSyncInterval>(
          context: context,
          backgroundColor: p.card,
          showDragHandle: true,
          isScrollControlled: true,
          useSafeArea: true,
          builder: (sheet) => ListenableBuilder(
            listenable: app,
            builder: (_, _) {
              final selected = app.backgroundSyncInterval;
              return SafeArea(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(S.x5, 0, S.x5, S.x4),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Semantics(
                        header: true,
                        child: Text(
                          l.syncIntervalTitle,
                          style: F.t2.copyWith(color: p.ink),
                        ),
                      ),
                      const SizedBox(height: S.x3),
                      for (final option in BackgroundSyncInterval.values)
                        Semantics(
                          container: true,
                          selected: option == selected,
                          child: Pressable(
                            onTap: () => Navigator.pop(sheet, option),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                vertical: S.x3,
                              ),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      label(option),
                                      style: F.body.copyWith(color: p.ink),
                                    ),
                                  ),
                                  if (option == selected)
                                    Icon(
                                      LucideIcons.check,
                                      color: p.on(C.teal),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      Divider(color: p.line),
                      Text(
                        l.syncIntervalHint,
                        style: F.cap.copyWith(color: p.ink2),
                      ),
                      const SizedBox(height: S.x2),
                      TextButton(
                        onPressed: () => Navigator.pop(sheet),
                        child: Text(l.actionCancel),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        );
        if (choice == null || !mounted) return;
        final attempt = ++_attempt;
        if (_failed) setState(() => _failed = false);
        final saved = await app.setBackgroundSyncInterval(choice);
        if (mounted && attempt == _attempt && !saved) {
          setState(() => _failed = true);
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!context.mounted || !_failed || attempt != _attempt) return;
            Scrollable.ensureVisible(
              context,
              alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
            );
          });
        }
      },
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        row,
        if (_failed)
          Semantics(
            container: true,
            liveRegion: true,
            child: Padding(
              padding: const EdgeInsets.only(bottom: S.x3),
              child: Text(
                l.devicesRequestNotSaved,
                style: F.cap.copyWith(color: p.on(C.red)),
              ),
            ),
          ),
      ],
    );
  }
}
