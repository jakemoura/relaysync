import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import '../../health/health_import_state.dart';
import '../../l10n/app_localizations.dart';
import '../../state/app_state.dart';
import '../../state/prefs.dart';
import '../../state/units_controller.dart';
import '../../sync/reset_gate.dart';
import '../profile/profile.dart' show SetRow;
import '../ui2.dart';

// The edit route can close before a write completes. Keep its retry state
// with this app session, not the route or the unconfirmed preference.
class _ProfileChoice extends ValueNotifier<({bool busy, bool? failed})> {
  _ProfileChoice() : super((busy: false, failed: null));

  final generation = ResetGate.generation;
  static final _choices = Expando<_ProfileChoice>();

  static _ProfileChoice forApp(AppState app) {
    final choice = _choices[app];
    if (choice != null && choice.generation == ResetGate.generation) {
      return choice;
    }
    return _choices[app] = _ProfileChoice();
  }

  Future<bool> save(AppState app, bool next) async {
    value = (busy: true, failed: value.failed);
    var saved = false;
    try {
      saved = await app.setAppleProfileSyncEnabled(next);
      return saved;
    } finally {
      value = (busy: false, failed: saved ? null : next);
    }
  }
}

class AppleProfileCard extends StatefulWidget {
  const AppleProfileCard({
    super.key,
    required this.onBusy,
    required this.enabled,
    this.onImported,
    this.profile,
    this.units,
  });

  final ValueChanged<bool> onBusy;
  final bool enabled;
  final ValueChanged<Map<String, dynamic>>? onImported;
  final Map<String, dynamic>? profile;
  final UnitsController? units;

  @override
  State<AppleProfileCard> createState() => _AppleProfileCardState();
}

class _AppleProfileCardState extends State<AppleProfileCard>
    with AutomaticKeepAliveClientMixin {
  final _feedback = GlobalKey();
  AppleProfileImportResult? _result;
  bool _importing = false;

  @override
  bool get wantKeepAlive => true;

  _ProfileChoice get _choice => _ProfileChoice.forApp(context.read<AppState>());
  bool get _ready => widget.enabled && !ResetGate.active && !_choice.value.busy;
  bool get _canImport => _ready && _choice.value.failed != false;

  void _reveal() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final message = _feedback.currentContext;
      if (message != null) Scrollable.ensureVisible(message, alignment: .72);
    });
  }

  Future<void> _import() async {
    if (!_canImport) return;
    final choice = _choice;
    choice.value = (busy: true, failed: null);
    FocusScope.of(context).unfocus();
    setState(() => _importing = true);
    widget.onBusy(true);
    try {
      final result = await context
          .read<AppState>()
          .importProfileFromAppleHealth();
      if (!mounted) return;
      if (result.changed.isNotEmpty) widget.onImported?.call(result.changed);
      setState(() => _result = result);
      _reveal();
    } finally {
      choice.value = (busy: false, failed: null);
      if (mounted) {
        setState(() => _importing = false);
        widget.onBusy(false);
      }
    }
  }

  Future<void> _toggle() async {
    if (!_ready) return;
    final app = context.read<AppState>();
    final next = !app.appleProfileSyncEnabled;
    setState(() => _result = null);
    widget.onBusy(true);
    try {
      final saved = await _choice.save(app, next);
      if (mounted && !saved) _reveal();
    } finally {
      if (mounted) widget.onBusy(false);
    }
  }

  String _message(AppLocalizations l, AppleProfileImportResult result) {
    final names = {
      'sex': l.profileSetupSexHeader,
      'age': l.profileSetupAgeLabel,
      'height': l.profileSetupHeightLabel,
      'weight': l.profileSetupWeightLabel,
    };
    String fields(List<String> keys) => keys
        .map((key) {
          final name = names[key]!;
          if (l.localeName == 'de') {
            return name[0] + name.substring(1).toLowerCase();
          }
          return name.toLowerCase();
        })
        .join(', ');
    String updated() =>
        l.settingsImportUpdated(fields(result.changedFields), 'Apple Health');
    return switch (result.status) {
      AppleProfileImportStatus.updated => updated(),
      AppleProfileImportStatus.unchanged => l.settingsImportNoChange(
        fields(result.foundFields),
      ),
      AppleProfileImportStatus.empty => l.relayProfileEmpty,
      AppleProfileImportStatus.permissionDenied => l.settingsImportNoPermission(
        'Apple Health',
      ),
      AppleProfileImportStatus.unsupported => l.wearableNotAvailable,
      AppleProfileImportStatus.error => l.relayProfileReadFailed,
      AppleProfileImportStatus.saveFailed =>
        result.changed.isEmpty
            ? l.wellnessCouldNotSave
            : '${updated()} ${l.napAutoLogSaveFailed}',
    };
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final enabled = context.select<AppState, bool>(
      (a) => a.appleProfileSyncEnabled,
    );
    return ListenableBuilder(
      listenable: _choice,
      builder: (context, _) => _card(context, enabled),
    );
  }

  Widget _card(BuildContext context, bool syncEnabled) {
    final p = P.of(context);
    final l = AppLocalizations.of(context)!;
    final failed = _choice.value.failed;
    final result = failed == null ? _result : null;
    final success =
        result?.status == AppleProfileImportStatus.updated ||
        result?.status == AppleProfileImportStatus.unchanged;
    final refresh = success || Prefs.containsKey(HealthImport.profile.key);
    final profile = widget.profile;
    final units = widget.units;
    final sex = switch (profile?['sex']) {
      'm' => l.profileSetupSexMale,
      'f' => l.profileSetupSexFemale,
      'other' => l.profileSetupSexPreferNotToSay,
      _ => null,
    };
    String height(UnitsController units, num cm) {
      if (!units.isImperial) return units.height(cm)!;
      final (feet, inches) = UnitsController.feetAndInches(cm);
      return '$feet ft $inches in';
    }

    final stats = [
      if (sex != null) '${l.profileSetupSexHeader}: $sex',
      if (profile?['age'] case final num age) '${l.profileSetupAgeLabel}: $age',
      if (profile?['height_cm'] case final num cm when units != null)
        '${l.profileSetupHeightLabel}: ${height(units, cm)}',
      if (profile?['weight_kg'] case final num kg when units != null)
        '${l.profileSetupWeightLabel}: ${units.weight(kg)}',
    ];
    Widget message(String text, {bool error = true}) => Padding(
      padding: const EdgeInsets.only(top: S.x3),
      child: Semantics(
        key: _feedback,
        container: true,
        liveRegion: true,
        child: Text(
          text,
          style: F.cap.copyWith(color: error ? p.on(C.red) : p.ink),
        ),
      ),
    );

    return Surface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(l.relayProfileRead, style: F.cap.copyWith(color: p.ink2)),
          if (stats.isNotEmpty) ...[
            const SizedBox(height: S.x3),
            Wrap(
              spacing: S.x4,
              runSpacing: S.x1,
              children: [
                for (final stat in stats)
                  Text(stat, style: F.cap.copyWith(color: p.ink)),
              ],
            ),
          ],
          const SizedBox(height: S.x3),
          Semantics(
            container: true,
            enabled: _canImport,
            button: true,
            child: BigButton(
              refresh
                  ? l.relayProfileRefresh
                  : l.workoutImportFromStore('Apple Health'),
              color: _canImport || _importing ? RelayInk.teal : p.ink2,
              soft: true,
              busy: _importing,
              onTap: _canImport ? _import : null,
            ),
          ),
          if (result != null) message(_message(l, result), error: !success),
          const SizedBox(height: S.x3),
          Divider(height: 1, color: p.line),
          Semantics(
            container: true,
            enabled: _ready,
            child: SetRow(
              LucideIcons.refreshCw,
              RelayInk.teal,
              l.relayProfilePeriodic,
              toggle: syncEnabled,
              onTap: _ready ? _toggle : null,
            ),
          ),
          if (failed != null)
            message(failed ? l.wellnessCouldNotSave : l.relayProfileStopFailed),
        ],
      ),
    );
  }
}
