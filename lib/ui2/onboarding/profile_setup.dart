import '../../l10n/display_text.dart';
// Profile setup.
//
// The audit found this screen promising one thing and enforcing another: the
// copy said "leave a field blank and only that metric stays unknown — never
// guessed", and the validator then refused to continue until all four were
// filled. A promise the form contradicts is worse than no promise, because it
// teaches the user that the honesty copy elsewhere is decoration too.
//
// So: every field is optional except sex, which is the one input with no
// honest default — the analytics coefficient tables key on it and the
// midpoint of two sexes is a third person. Everything else that is blank
// simply withholds the metrics that need it.

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../compute/profile.dart' show plausibleAgeYears, plausibleHeightCm, plausibleWeightKg;
import '../../l10n/app_localizations.dart';
import '../../l10n/date_text.dart';
import '../../state/app_state.dart';
import '../../state/prefs.dart';
import '../../state/units_controller.dart';
import '../profile/health_store.dart';
import '../screens/home_screen.dart' show monthShortName, weekdayShortName;
import '../ui2.dart';
import 'apple_profile_card.dart';

class ProfileSetupScreen extends StatefulWidget {
  /// Called after the profile has been written. The router uses it to let a
  /// deliberately-partial profile through the gate.
  final VoidCallback? onDone;

  final bool bevel;
  final bool editing;

  const ProfileSetupScreen({super.key, this.onDone, this.bevel = false, this.editing = false});

  @override
  State<ProfileSetupScreen> createState() => _ProfileSetupScreenState();
}

class _ProfileSetupScreenState extends State<ProfileSetupScreen> {
  @override
  Widget build(BuildContext c) {
    final app = context.read<AppState>();
    final apple = widget.bevel && app.healthIsApple;
    return ProfileSetupView(
      bevel: widget.bevel,
      editing: widget.editing,
      appleProfile: apple,
      healthBuilder:
          widget.bevel &&
              !widget.editing &&
              app.onboardChoice == 'new' &&
              app.healthIsApple &&
              !app.healthSyncEnabled
          ? (_) => const HealthStoreScreen()
          : null,
      initial: app.user ?? const {},
      recoveryFields: {
        if (widget.bevel && widget.editing)
          for (final key in Prefs.unconfirmedProfileFields)
            if (const {'sex', 'age', 'height_cm', 'weight_kg'}.contains(key) &&
                app.user?[key] == null)
              key,
      },
      units: context.watch<UnitsController>(),
      cycleTracking: app.cycleTrackingEnabled,
      onSave: (fields) async {
        if (fields.isNotEmpty) await app.updateProfile(fields);
        if (!mounted) return;
        if (widget.editing) {
          Navigator.of(context).pop();
        } else {
          widget.onDone?.call();
        }
      },
      onCycleTracking: widget.bevel ? null : app.setCycleTrackingEnabled,
    );
  }
}

/// The three answers the analytics coefficient tables can take.
///
/// 'other' maps to the non-binary block FOR CALORIES, which is the published
/// mean of the two sex constants. It does NOT for training load: Banister
/// publishes two constants and no third, so `nonbinary` collapses onto the
/// male pair everywhere TRIMP and the 0–21 strain score are computed
/// (`derivation_engine.dart` says so at its collapse). The screen says which,
/// because a woman who picks it is otherwise scored as a man with nothing on
/// screen admitting it.
List<(String, String)> _sexes(BuildContext c) {
  final l = AppLocalizations.of(c);
  return [
    ('m', l?.profileSetupSexMale ?? 'Male'),
    ('f', l?.profileSetupSexFemale ?? 'Female'),
    ('other', l?.profileSetupSexPreferNotToSay ?? 'Prefer not to say'),
  ];
}

class ProfileSetupView extends StatefulWidget {
  final Map<String, dynamic> initial;
  final Set<String> recoveryFields;
  final Future<void> Function(Map<String, dynamic> fields) onSave;

  final bool bevel;
  final bool editing;
  final WidgetBuilder? healthBuilder;
  final bool appleProfile;

  /// Storage is metric regardless of the selected display units.
  final UnitsController? units;

  /// Cycle tracking, offered here rather than left off in Settings where
  /// nobody found it. [cycleTracking] is the current setting; null leaves the
  /// switch to follow the sex picked (on for female).
  final bool? cycleTracking;
  final Future<void> Function(bool on)? onCycleTracking;

  const ProfileSetupView({
    super.key,
    required this.onSave,
    this.bevel = false,
    this.editing = false,
    this.healthBuilder,
    this.appleProfile = false,
    this.initial = const {},
    this.recoveryFields = const {},
    this.units,
    this.cycleTracking,
    this.onCycleTracking,
  });

  @override
  State<ProfileSetupView> createState() => _ProfileSetupViewState();
}

class _ProfileSetupViewState extends State<ProfileSetupView> {
  late final UnitsController _units =
      widget.units ?? UnitsController.seed(widget.bevel ? UnitSystem.imperial : UnitSystem.metric);
  // Parse the draft in the units it was actually rendered in, not a mutable
  // preference that may already have changed.
  late UnitsController _u = UnitsController.seed(_units.system);
  late String? _sex = (widget.initial['sex'] as String?)?.toLowerCase();
  late final _age = TextEditingController(text: _str(widget.initial['age']));
  final _feet = TextEditingController();
  final _height = TextEditingController();
  final _weight = TextEditingController();
  late num? _shownCm = widget.initial['height_cm'] as num?;
  late num? _shownKg = widget.initial['weight_kg'] as num?;
  late final Map<String, dynamic> _baseline;

  bool get _split => widget.bevel && _u.isImperial;
  String _draft(num? value) =>
      value == null ? '' : value.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '');

  String get _shownWeight => widget.bevel && _shownKg != null
      ? _draft(_u.weightValue(_shownKg!))
      : _u.weightField(_shownKg);

  @override
  void initState() {
    super.initState();
    _baseline = {...widget.initial};
    _fill();
    if (widget.bevel) _units.addListener(_unitsChanged);
  }

  void _fill() {
    _fillHeight();
    _weight.text = _shownWeight;
  }

  void _fillHeight() {
    if (_split) {
      final (feet, inches) = UnitsController.feetAndInches(_shownCm);
      _feet.text = feet;
      _height.text = inches;
    } else {
      _feet.clear();
      _height.text = widget.bevel ? _draft(_shownCm) : _u.heightField(_shownCm);
    }
  }

  void _applyImport(Map<String, dynamic> changed) {
    // The engine already committed this subset. Leave every other draft intact.
    setState(() {
      _baseline.addAll(changed);
      if (changed['sex'] case final String sex) _sex = sex;
      if (changed['age'] case final num age) _age.text = '$age';
      if (changed['height_cm'] case final num cm) {
        _shownCm = cm;
        _fillHeight();
      }
      if (changed['weight_kg'] case final num kg) {
        _shownKg = kg;
        _weight.text = _shownWeight;
      }
    });
  }

  static String _str(Object? v) => v == null ? '' : '$v';

  double? _heightCm() => _split
      ? UnitsController.feetToCmKeeping(_feet.text, _height.text, _shownCm)
      : widget.bevel
      ? (_height.text.trim() == _draft(_shownCm)
            ? _shownCm?.toDouble()
            : _u.heightToCm(_height.text))
      : _u.heightToCmKeeping(_height.text, _shownCm);
  double? _weightKg() =>
      _weight.text.trim() == _shownWeight ? _shownKg?.toDouble() : _u.weightToKg(_weight.text);

  /// Null until touched: then it follows the sex picked, on for female.
  bool? _cycle;
  bool get _cycleOn => _cycle ?? (widget.cycleTracking == true || _sex == 'f');

  @override
  void dispose() {
    _units.removeListener(_unitsChanged);
    _age.dispose();
    _feet.dispose();
    _height.dispose();
    _weight.dispose();
    _u.dispose();
    if (widget.units == null) _units.dispose();
    super.dispose();
  }

  /// Only what was actually entered. A field that opened filled and was
  /// cleared writes an explicit null: the save merges into the stored
  /// profile, so leaving it out kept the old value feeding calories and load.
  /// A field that opened blank and stayed blank writes nothing, so a value
  /// that arrived meanwhile (a scale weighing in) is not nulled. The fields
  /// are typed in the units on their labels and stored in metric.
  Map<String, dynamic> _fields() {
    final out = <String, dynamic>{if (_sex != null) 'sex': _sex};
    void put(String key, Object? v) {
      if (v != null || _baseline[key] != null) out[key] = v;
    }

    put('age', Typed.of(_age.text).value?.round());
    put('height_cm', _heightCm());
    put('weight_kg', _weightKg());
    if (widget.editing && widget.appleProfile) {
      out.removeWhere((key, value) => _baseline[key] == value);
    }
    return out;
  }

  /// Continue, unless something typed cannot be read — a typo is not a blank,
  /// and dropping it silently is how a body ends up half-described.
  bool _saving = false;
  bool _saveFailed = false;
  final _saveButton = GlobalKey();

  bool _valid({bool includeAge = true, bool showErrors = true}) {
    final heightLabel = _split
        ? AppLocalizations.of(context)?.bevelHeight ?? 'Height (ft, in)'
        : uiText(context, _u.heightLabel);
    final bad = [
      if (includeAge && Typed.of(_age.text).bad)
        AppLocalizations.of(context)?.settingsAgeFieldLabel ?? 'Age',
      if (Typed.of(_height.text).bad) heightLabel,
      if (Typed.of(_weight.text).bad) uiText(context, _u.weightLabel),
    ];
    if (bad.isNotEmpty) {
      if (showErrors) sayUnreadable(context, bad);
      return false;
    }
    final age = Typed.of(_age.text).value;
    final height = _heightCm();
    final weight = _weightKg();
    final off = [
      if (includeAge && age != null && !plausibleAgeYears(age))
        AppLocalizations.of(context)?.settingsAgeFieldLabel ?? 'Age',
      if (height != null
          ? !plausibleHeightCm(height)
          : _feet.text.trim().isNotEmpty || _height.text.trim().isNotEmpty)
        heightLabel,
      if (weight != null && !plausibleWeightKg(weight)) uiText(context, _u.weightLabel),
    ];
    if (off.isNotEmpty) {
      if (showErrors) sayImplausible(context, off);
      return false;
    }
    return true;
  }

  Future<void> _changeUnits(UnitSystem next) async {
    if (_saving || (next == _u.system && next == _units.system) || !_valid(includeAge: false)) {
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() => _saving = true);
    try {
      await _units.setSystem(next);
      // A restore during invalid input may already have set this preference.
      // In that case there is no notification to convert the corrected draft.
      if (mounted) _unitsChanged();
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _unitsChanged() {
    // A preference refresh isn't a submission. Leave incomplete edits in their
    // original units and report errors only on an explicit pick or save.
    if (_units.system == _u.system || !_valid(includeAge: false, showErrors: false)) return;
    setState(() {
      _shownCm = _heightCm();
      _shownKg = _weightKg();
      _u.dispose();
      _u = UnitsController.seed(_units.system);
      _fill();
    });
  }

  Future<void> _continue() async {
    if (_saving || !_valid()) return;
    setState(() {
      _saving = true;
      _saveFailed = false;
    });
    try {
      final fields = _fields();
      final health = widget.bevel && !widget.editing ? widget.healthBuilder : null;
      final navigator = Navigator.of(context);
      if (widget.bevel) {
        // Keep the new default on restart, even if the picker was untouched.
        await _units.setSystem(_units.system);
      } else {
        await widget.onCycleTracking?.call(_cycleOn);
      }
      if (!mounted) return;
      await widget.onSave(fields);
      // A complete profile can replace this widget with the shell immediately.
      // Present the optional step above it, never as a new startup gate.
      if (health != null && navigator.mounted) {
        await navigator.push(MaterialPageRoute<void>(builder: (_) => _HealthStep(health)));
      }
    } catch (e) {
      // updateProfile throws on a refused write on purpose; say so and stay
      // here so Continue can be tried again.
      if (!mounted) return;
      if (widget.bevel) {
        setState(() => _saveFailed = true);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          final button = _saveButton.currentContext;
          if (button != null) {
            Scrollable.ensureVisible(
              button,
              alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
            );
          }
        });
      } else {
        final l = AppLocalizations.of(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(l?.healthCouldNotSaveIt('$e') ?? 'Could not save it: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext c) => RelayGlass.page(c, _content, enabled: widget.bevel);

  Widget _content(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final sexes = _sexes(c);
    final recovery = widget.recoveryFields.where((key) => _baseline[key] == null).toSet();
    final recoverHeight = recovery.contains('height_cm');
    Iterable<Widget> measurements(List<Widget> fields) {
      if (!widget.bevel) return fields;
      return [
        Surface(
          pad: const EdgeInsets.symmetric(horizontal: S.x4, vertical: S.x1),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (index, field) in fields.indexed) ...[
                if (index > 0) Divider(height: 1, color: p.line),
                field,
              ],
            ],
          ),
        ),
        if (recovery.isNotEmpty) const SizedBox(height: S.x3),
      ];
    }

    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(S.x4, S.x6, S.x4, S.x8),
          children: [
            if (widget.editing)
              NavBar(l?.settingsEditProfileNavTitle ?? 'Edit profile')
            else
              Text(l?.profileSetupTitle ?? 'About you', style: F.t1.copyWith(color: p.ink)),
            if (recovery.isEmpty) ...[
              const SizedBox(height: S.x3),
              Text(
                widget.bevel
                    ? l!.bevelProfile
                    : l?.profileSetupBody ??
                          'Sex is the one choice you need to make to continue. Age, '
                              'height and weight change how your data is scored; leave '
                              'any of them blank and only the metrics that need it stay '
                              'unavailable.',
                style: F.body.copyWith(color: p.ink2),
              ),
            ],
            if (widget.bevel && widget.appleProfile) ...[
              const SizedBox(height: S.x4),
              AppleProfileCard(
                enabled: !_saving,
                onImported: _applyImport,
                onBusy: (busy) => setState(() => _saving = busy),
              ),
            ],
            const SizedBox(height: S.x6),
            Text(
              recovery.contains('sex')
                  ? '${l!.profileSetupSexHeader} · ${l.bevelReenter}'
                  : l?.profileSetupSexHeader ?? 'SEX',
              style: F.over.copyWith(color: p.ink3),
            ),
            const SizedBox(height: S.x2),
            for (final options
                in widget.bevel && MediaQuery.textScalerOf(c).scale(13) > 18
                    ? sexes.map((sex) => [sex])
                    : [sexes])
              ChoiceTiles<String>(
                color: widget.bevel ? RelayInk.teal : C.green,
                options: options,
                selected: _sex,
                onPick: (key) => setState(() => _sex = key),
              ),
            // Which constants that choice actually gets. Calories average the
            // two published sets; training load has no third set to average,
            // so it uses the male one — said here rather than nowhere.
            if (!widget.bevel && _sex == 'other') ...[
              const SizedBox(height: S.x2),
              Text(
                l?.profileSetupOtherSexNote ??
                    'Calories use the mean of the two published sets. Training '
                        'load and strain have only two published constants and no '
                        'third, so they use the male pair.',
                style: F.cap.copyWith(color: p.ink3, height: 1.45),
              ),
            ],
            const SizedBox(height: S.x5),
            if (widget.bevel) ...[
              BevelUnitsPicker(units: _u, onPick: _changeUnits),
              const SizedBox(height: S.x5),
            ],
            ...measurements([
              _Field(
                _age,
                l?.profileSetupAgeLabel ?? 'AGE',
                l?.profileSetupAgeUnit ?? 'years',
                widget.bevel
                    ? ''
                    : l?.profileSetupAgeConsequence ??
                          'Without it: heart-rate zones, calories, fitness age.',
                showUnit: widget.bevel,
                recovering: recovery.contains('age'),
              ),
              if (_split)
                _Field(
                  _feet,
                  l!.profileSetupHeightLabel,
                  'ft',
                  '',
                  showUnit: true,
                  recovering: recoverHeight,
                ),
              _Field(
                _height,
                l?.profileSetupHeightLabel ?? 'HEIGHT',
                uiText(c, _u.isImperial ? 'in' : 'cm'),
                widget.bevel
                    ? ''
                    : l?.profileSetupHeightConsequence ??
                          'Without it: stride length, and distance from steps.',
                decimal: true,
                showUnit: widget.bevel,
                recovering: recoverHeight,
              ),
              _Field(
                _weight,
                l?.profileSetupWeightLabel ?? 'WEIGHT',
                uiText(c, _u.isImperial ? 'lb' : 'kg'),
                widget.bevel
                    ? ''
                    : l?.profileSetupWeightConsequence ?? 'Without it: calories and training load.',
                decimal: true,
                showUnit: widget.bevel,
                recovering: recovery.contains('weight_kg'),
              ),
            ]),
            if (recovery.isNotEmpty) ...[
              Semantics(
                liveRegion: true,
                child: Text(l!.bevelProfileRecovery, style: F.body.copyWith(color: p.on(RelayInk.amber))),
              ),
              const SizedBox(height: S.x4),
            ],
            // Offered to everyone, on by default for a female profile.
            // Changeable any time in Settings; switching it off keeps what
            // was logged.
            if (!widget.bevel)
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                value: _cycleOn,
                onChanged: (v) => setState(() => _cycle = v),
                title: Text(
                  l?.settingsCycleTrackingRowTitle ?? 'Cycle tracking',
                  style: F.body.copyWith(color: p.ink),
                ),
                subtitle: Text(
                  l?.profileSetupCycleSub ??
                      'Log your period in Health. You can change this later.',
                  style: F.cap.copyWith(color: p.ink3),
                ),
              ),
            const SizedBox(height: S.x5),
            if (_saveFailed) ...[
              Semantics(
                container: true,
                liveRegion: true,
                child: Text(l!.wellnessCouldNotSave, style: F.body.copyWith(color: p.on(C.red))),
              ),
              const SizedBox(height: S.x2),
            ],
            BigButton(
              widget.editing ? l!.actionSave : l?.actionContinue ?? 'Continue',
              key: _saveButton,
              color: C.green,
              onTap: (_sex == null || _saving) ? null : _continue,
            ),
            if (_sex == null) ...[
              const SizedBox(height: S.x2),
              Text(
                l?.profileSetupPickOneToContinue ?? 'Pick one option above to continue.',
                style: F.cap.copyWith(color: p.ink3),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class BevelUnitsPicker extends StatelessWidget {
  const BevelUnitsPicker({super.key, required this.units, this.onPick});

  final UnitsController units;
  final Future<void> Function(UnitSystem)? onPick;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: units,
    builder: (c, _) {
      final l = AppLocalizations.of(c);
      final options = [
        (UnitSystem.imperial, '${l?.settingsUnitsImperial ?? 'Imperial'}\nft / in · lb · °F'),
        (UnitSystem.metric, '${l?.settingsUnitsMetric ?? 'Metric'}\ncm · kg · °C'),
      ];
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(l?.settingsUnitsRowTitle ?? 'Units', style: F.head.copyWith(color: P.of(c).ink)),
          for (final option in options) ...[
            const SizedBox(height: S.x2),
            ChoiceTiles<UnitSystem>(
              color: RelayInk.teal,
              options: [option],
              selected: units.system,
              onPick: (system) async {
                try {
                  await (onPick ?? units.setSystem)(system);
                } catch (_) {
                  if (!c.mounted) return;
                  ScaffoldMessenger.of(c).showSnackBar(
                    SnackBar(
                      content: Text(l?.wellnessCouldNotSave ?? 'Could not save. Try again.'),
                    ),
                  );
                }
              },
            ),
          ],
        ],
      );
    },
  );
}

class _HealthStep extends StatelessWidget {
  const _HealthStep(this.builder);
  final WidgetBuilder builder;

  @override
  Widget build(BuildContext c) => RelayGlass.page(c, _content);

  Widget _content(BuildContext c) {
    final l = AppLocalizations.of(c)!;
    final p = P.of(c);
    return Scaffold(
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(S.x5),
          children: [
            Text('Apple Health', style: F.t1.copyWith(color: p.ink)),
            const SizedBox(height: S.x3),
            Surface(
              child: Text(l.bevelHealth, style: F.body.copyWith(color: p.ink2)),
            ),
            const SizedBox(height: S.x6),
            BigButton(
              l.bevelPermissions,
              onTap: () {
                Navigator.of(c).pushReplacement(MaterialPageRoute<void>(builder: builder));
              },
            ),
            const SizedBox(height: S.x2),
            BigButton(l.pairingSkipForNow, soft: true, onTap: () => Navigator.of(c).pop()),
          ],
        ),
      ),
    );
  }
}

class _Field extends StatelessWidget {
  final TextEditingController controller;
  final String label, unit, consequence;

  /// Height and weight take a decimal; age does not. A plain number keyboard
  /// on iOS has no separator key at all, so 72.5 kg could not be typed.
  final bool decimal, showUnit, recovering;
  const _Field(
    this.controller,
    this.label,
    this.unit,
    this.consequence, {
    this.decimal = false,
    this.showUnit = false,
    this.recovering = false,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final fieldLabel = showUnit ? '$label ($unit)' : label;
    final l = AppLocalizations.of(c);
    final status = recovering ? l!.bevelReenter : l?.profileSetupOptional ?? 'OPTIONAL';
    final caption = ExcludeSemantics(
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        spacing: S.x2,
        children: [
          Text(fieldLabel, style: F.over.copyWith(color: p is RelayInk ? p.ink : p.ink3)),
          Text(status, style: F.over.copyWith(color: recovering ? p.on(RelayInk.amber) : p.ink3)),
        ],
      ),
    );
    final input = Semantics(
      label: '$fieldLabel, $status',
      child: TextField(
        controller: controller,
        keyboardType: decimal
            ? const TextInputType.numberWithOptions(decimal: true)
            : TextInputType.number,
        style: F.head.copyWith(color: p.ink),
        decoration: InputDecoration(
          filled: p is RelayInk ? true : null,
          fillColor: p is RelayInk ? p.bg : null,
          hint: ExcludeSemantics(
            excluding: showUnit,
            child: Text(unit, style: F.head.copyWith(color: p.ink3)),
          ),
          isDense: true,
          contentPadding: EdgeInsets.symmetric(
            vertical: S.x3,
            horizontal: p is RelayInk ? S.x3 : 0,
          ),
          enabledBorder: p is RelayInk
              ? OutlineInputBorder(
                  borderRadius: R.rLg,
                  borderSide: BorderSide(color: p.line),
                )
              : UnderlineInputBorder(borderSide: BorderSide(color: p.line)),
          focusedBorder: p is RelayInk
              ? OutlineInputBorder(
                  borderRadius: R.rLg,
                  borderSide: BorderSide(color: p.on(RelayInk.teal)),
                )
              : UnderlineInputBorder(borderSide: BorderSide(color: p.on(C.green))),
        ),
      ),
    );
    if (p is RelayInk && !bigText(c)) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: S.x2),
        child: Row(
          children: [
            Expanded(child: caption),
            const SizedBox(width: S.x3),
            SizedBox(width: 100, child: input),
          ],
        ),
      );
    }
    return Padding(
      padding: p is RelayInk
          ? const EdgeInsets.symmetric(vertical: S.x2)
          : const EdgeInsets.only(bottom: S.x4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          caption,
          const SizedBox(height: S.x1),
          input,
          const SizedBox(height: S.x1),
          if (consequence.isNotEmpty) Text(consequence, style: F.cap.copyWith(color: p.ink3)),
        ],
      ),
    );
  }
}

// No day-0 "unlock contract" card. There was one — locked headline, unlock
// date, nights banked, live HR beside it — and nothing ever built it. Day zero
// is carried by `StatusCard.forMetric`, which already says how many more
// nights the metric needs.

/// "Thu 4 Sep" — a date a person can hold, not an ISO string. Local by
/// construction; the app's day labels are local everywhere.
String formatDay(DateTime d, [AppLocalizations? l]) => l?.localeName.startsWith('ru') == true
    ? localizedDate(d, l!.localeName, pattern: 'EEE d MMM')
    : '${weekdayShortName(d.weekday, l)} ${d.day} ${monthShortName(d.month, l)}';
