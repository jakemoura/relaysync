import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show ImageByteFormat, SemanticsAction, Tristate;

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph, RenderRepaintBoundary;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_blue_plus/flutter_blue_plus.dart' show BluetoothDevice;
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:intl/intl.dart';
import 'package:openstrap_edge/app.dart';
import 'package:openstrap_edge/coach/coach_config.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart' show kAlgoVersion;
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart' show LocalDb;
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/data/models.dart' show DeviceState;
import 'package:openstrap_edge/health/apple_sync_history.dart';
import 'package:openstrap_edge/health/health_export.dart';
import 'package:openstrap_edge/health/health_import_state.dart' show HealthImport;
import 'package:openstrap_edge/health/health_permission_status.dart';
import 'package:openstrap_edge/health/health_profile_import.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/models/overnight_vitals.dart';
import 'package:openstrap_edge/notify/notification_service.dart';
import 'package:openstrap_edge/state/alarm_schedule.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/clock_format.dart';
import 'package:openstrap_edge/state/experimental_oxygen.dart';
import 'package:openstrap_edge/state/locale_controller.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/units_controller.dart';
import 'package:openstrap_edge/sync/paired_device.dart';
import 'package:openstrap_edge/theme/theme_controller.dart';
import 'package:openstrap_edge/theme/theme_switcher.dart';
import 'package:openstrap_edge/ui2/onboarding/apple_profile_card.dart';
import 'package:openstrap_edge/ui2/onboarding/profile_setup.dart';
import 'package:openstrap_edge/ui2/onboarding/relay_setup.dart';
import 'package:openstrap_edge/ui2/pairing/pair_band_view.dart';
import 'package:openstrap_edge/ui2/profile/alarm.dart';
import 'package:openstrap_edge/ui2/profile/health_store.dart';
import 'package:openstrap_edge/ui2/profile/profile.dart' show SetRow;
import 'package:openstrap_edge/ui2/profile/relay_settings.dart';
import 'package:openstrap_edge/ui2/screens/bevel_dashboard.dart';
import 'package:openstrap_edge/ui2/screens/day_steps.dart';
import 'package:openstrap_edge/ui2/screens/relay_apple_history.dart';
import 'package:openstrap_edge/ui2/screens/relay_home.dart';
import 'package:openstrap_edge/ui2/screens/relay_oxygen.dart';
import 'package:openstrap_edge/ui2/screens/signal.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'backup/backup_support.dart';
import 'support/app_state_sync_harness.dart'
    show SyncFakeEngine, deriveDbSetUp, deriveDbTearDown;
import 'support/bundled_fonts.dart';
import 'support/failing_preferences_store.dart';
import 'support/guide_r2_pixels.dart';
import 'support/periodic_hrv_fixture.dart';

class _Repo extends LocalRepository {
  @override
  Future<Map<String, dynamic>> getSleepHistoryNight(String date) async => {};

  bool failed = false;
  Map<String, dynamic>? morning;
  Completer<Map<String, dynamic>>? heldMorning;
  int? steps = 0;
  double? oxygen;
  Map<String, num> oxygenHistory = const {};
  final prior = dayLabelBefore(todayLabel(), 1)!;

  @override
  Future<Map<String, num>> pastOxygenBefore(String date) async => oxygenHistory;

  @override
  Future<OvernightVitals?> getPastNight(String date, {bool includeHrv = true}) async =>
      date == prior ? OvernightVitals.fromToday(_priorNight()) : null;

  @override
  Future<List<String>> availableDays() async => [
    dayLabelBefore(todayLabel(), -1)!,
    todayLabel(),
    prior,
    dayLabelBefore(prior, 1)!,
  ];

  @override
  Future<Map<String, dynamic>> getToday() async {
    if (heldMorning case final held?) return held.future;
    return morning ?? _priorNight();
  }

  Map<String, dynamic> _priorNight() => {
    'status': {
      'today_day': todayLabel(),
      'overnight_day': dayLabelBefore(todayLabel(), 1),
      'overnight_state': 'building',
      'showing_prior_overnight': true,
    },
    'daily': {'readiness': 74, 'strain': 12.4, 'resting_hr': 57},
    'hrv': {'rmssd': 83, 'confidence': .9},
    'sleep_rmssd': 46,
    'sleep': {'duration_min': 420},
    'sleep_window': {
      'onset_ms': (localDayStartSec(prior)! - 3600) * 1000,
      'offset_ms': (localDayStartSec(prior)! + 6 * 3600) * 1000,
    },
    'skin_temp_c': 33,
    'spo2': {'odi_per_hour': 99},
    'spo2_percent': ?oxygen,
    'coach': {'summary': 'legacy advice'},
  };

  @override
  Future<Map<String, dynamic>> getDaySteps(String date) async {
    if (failed) throw Exception('synthetic read failure');
    if (date == prior) {
      return {'day_total': 2000, 'day_source': 'strap_counter'};
    }
    if (date != todayLabel()) return {'day_total': 555, 'day_source': 'phone'};
    return {'day_total': steps, 'day_source': 'strap_counter'};
  }
}

class _EmptyHistoryRepo extends _Repo {
  @override
  Future<Map<String, dynamic>> getToday() async => {};

  @override
  Future<Map<String, dynamic>> getSleepHistoryNight(String date) async => {};

  @override
  Future<Map<String, dynamic>> getDayNaps(String date) async => {};
}

class _StepsRepo extends _Repo {
  bool listed = true;
  int count = 2000;
  Completer<Map<String, dynamic>>? held;

  @override
  Future<List<String>> availableDays() async =>
      listed ? super.availableDays() : [todayLabel()];

  @override
  Future<Map<String, dynamic>> getDaySteps(String date) async {
    if (date != prior || failed) return super.getDaySteps(date);
    if (held != null) return held!.future;
    final start = localDayStartSec(prior)!;
    final end = localDayEndSec(prior)!;
    return {
      'day_total': count,
      'day_source': 'strap_counter',
      'strap': count,
      'total': count,
      'spans': [
        for (final (from, to, n) in [
          (start, start + 1, 2),
          (start + 3590, start + 3610, 20),
          (end - 1800, end, count - 22),
        ])
          {'start_ts': from, 'end_ts': to, 'source': 'band', 'steps': n},
      ],
    };
  }
}

class _LongStepsRepo extends _Repo {
  static const oldest = '2025-11-03';

  @override
  Future<List<String>> availableDays() async =>
      [for (var i = 27; i >= 0; i--) dayLabelBefore(oldest, -i)!];

  @override
  Future<Map<String, dynamic>> getDaySteps(String date) async {
    if (date != oldest) return {'day_total': 0, 'day_source': 'strap_counter'};
    final start = localDayStartSec(date)!;
    return {
      'day_total': 2400,
      'day_source': 'strap_counter',
      'spans': [
        for (var hour = 0; hour < 24; hour++)
          {
            'source': 'band',
            'start_ts': start + hour * 3600,
            'end_ts': start + (hour + 1) * 3600,
            'steps': 100,
          },
      ],
    };
  }
}

class _ProfileReader extends HealthProfileImporter {
  _ProfileReader() : super(isApple: true);
  int requests = 0;
  bool allowed = true;
  bool locked = false;
  HealthProfileSnapshot next = const HealthProfileSnapshot(
    sex: 'f', ageYears: 34, heightCm: 177.8, weightKg: 72.5,
  );

  @override
  Future<bool> requestPermission() async {
    requests++;
    return allowed;
  }

  @override
  Future<HealthProfileSnapshot> read({DateTime? now}) async {
    if (locked) throw StateError('locked');
    return next;
  }
}

class _ProfileApp extends _App {
  _ProfileApp(_ProfileReader reader) : super(reader: reader);
  final saves = <Map<String, dynamic>>[];
  bool apple = true;

  @override
  bool get healthIsApple => apple;

  @override
  Future<Map<String, dynamic>> updateProfile(Map<String, dynamic> fields, {int? resetGeneration}) {
    saves.add(fields);
    return super.updateProfile(fields, resetGeneration: resetGeneration);
  }
}

class _App extends AppState {
  _App({SyncFakeEngine? engine, this.useReceipts = false, HealthProfileImporter? reader})
      : super.forTesting(engine: engine, healthProfileImporter: reader) {
    initialized = true;
    repo = _Repo();
    user = {'sex': 'm', 'weight_kg': 75, 'height_cm': 180, 'age': 30};
  }

  int syncs = 0;
  int healthRequests = 0;
  final bool useReceipts;
  int readingReceipts = 0;
  Future<DateTime?>? confirmation;
  AppleSyncDay? receiptDay;

  @override
  Future<DateTime?> lastAppleSyncConfirmation() async {
    if (confirmation case final pending?) return pending;
    return useReceipts ? await super.lastAppleSyncConfirmation() : null;
  }

  @override
  Future<AppleSyncDay> appleSyncDay(String day) async {
    if (receiptDay case final supplied?) return supplied;
    if (!useReceipts) return AppleSyncDay(day: day, entries: const [], summaries: const []);
    readingReceipts++;
    try {
      return await super.appleSyncDay(day);
    } finally {
      readingReceipts--;
    }
  }

  @override
  String? wearableAdapter;
  @override
  String get healthStoreName => 'Apple Health';
  @override
  List<HealthPermType> get healthPermTypes => [
    ...healthPermTypesFor(HealthExporter(isApple: true).requestedHealthTypes),
    ...healthOptional,
  ];
  @override
  Future<void> requestHealth({HealthPermType? measurement}) async {
    healthRequests++;
  }

  @override
  DateTime? lastRecordAt;
  @override
  bool get healthIsApple => true;
  @override
  Future<void> openSession({bool foreground = true}) async {}
  @override
  Future<void> syncNow() async {
    syncs++;
    (repo! as _Repo).steps = 1000;
  }

  void feedPulse(int? bpm, int at, {bool? worn = true}) {
    device
      ..wristOn = worn
      ..liveHrAt = bpm == null ? null : at
      ..liveHr = bpm;
    // Feed the real HR buffer without dispatching battery/wrist storage.
    debugFeedEngineState(
      LocalDb.kPrimaryDeviceId,
      DeviceState()
        ..connection = device.connection
        ..liveHrAt = device.liveHrAt
        ..liveHr = bpm,
    );
  }
}

class _OfflineAlarmApp extends _App {
  @override
  List<AlarmItem> get alarms => const [
    AlarmItem(id: 'wake', hour: 8, minute: 0, weekdaysMask: kAlarmEveryDayMask),
  ];
  @override
  bool get alarmConfirmed => true;
}

class _SignalRepo extends _Repo {
  @override
  Future<Map<String, dynamic>> getSleepHistoryNight(String date) async {
    final start = localDayStartSec(date)!;
    return {
      'onset_ts': start - 3960,
      'wake_ts': start + 24300,
      'hypnogram': [
        {'t': start - 3960, 'stage': 'light'},
        {'t': start - 1900, 'stage': 'deep'},
        {'t': start + 600, 'stage': 'light'},
        {'t': start + 3500, 'stage': 'rem'},
        {'t': start + 5700, 'stage': 'light'},
        {'t': start + 8200, 'stage': 'deep'},
        {'t': start + 11000, 'stage': 'light'},
        {'t': start + 12600, 'stage': 'wake'},
        {'t': start + 13140, 'stage': 'rem'},
        {'t': start + 16000, 'stage': 'light'},
        {'t': start + 21000, 'stage': 'rem'},
        {'t': start + 24300, 'stage': 'rem'},
      ],
    };
  }

  @override
  Future<Map<String, dynamic>> getDayHrv(String date) async => {'sdnn': 72};

  final days = [for (var n = 1; n <= 6; n++) dayLabelBefore(todayLabel(), n)!];

  @override
  Future<List<String>> availableDays() async => days;

  @override
  Future<OvernightVitals?> getPastNight(String date, {bool includeHrv = true}) async =>
      OvernightVitals.fromSettled(date, {
        'sleep': {'duration_min': 420},
        'sleep_rmssd': [56, 54, 61, 49, 56, 51][days.indexOf(date)],
      }, isPrior: true);
}

class _SignalApp extends _App {
  @override
  List<AlarmItem> get alarms => const [
    AlarmItem(id: 'morning', hour: 6, minute: 45, weekdaysMask: kAlarmEveryDayMask,
        smartWindowMinutes: 30),
    AlarmItem(id: 'later', hour: 8, minute: 0, weekdaysMask: kAlarmEveryDayMask, enabled: false),
  ];
}

class _SyncingApp extends _App {
  bool recentData = false;
  late Completer<void> request;

  @override
  bool busy = false;

  @override
  bool get syncingNow => recentData;

  @override
  Future<void> syncNow() {
    syncs++;
    busy = !isConnected;
    request = Completer<void>();
    return request.future;
  }

  void updateLink({
    required bool connected,
    bool receiving = false,
    bool paused = false,
  }) {
    busy = false;
    recentData = receiving;
    device.connection = connected ? 'connected' : 'disconnected';
    device.autoReconnectPaused = paused;
    notifyListeners();
  }
}

class _PermissionsApp extends _App {
  @override
  Future<void> refreshHealthPermissions() async {}
}

class _HeldSetupWrite extends FailingPreferencesStore {
  _HeldSetupWrite(super.delegate, {required super.key});

  final started = Completer<void>();
  final release = Completer<bool>();

  @override
  Future<bool> setValue(String type, String name, Object value) async {
    if (name == 'flutter.$key' && !started.isCompleted) {
      started.complete();
      if (!await release.future) return false;
    }
    return delegate.setValue(type, name, value);
  }
}

class _UpgradeApp extends _PermissionsApp {
  int sessions = 0;
  int healthResumes = 0;
  int profileResumes = 0;
  int automaticPrompts = 0;

  @override
  Future<bool> refreshProfileFromAppleHealthIfDue({DateTime? now, bool force = false}) async {
    profileResumes++;
    return true;
  }

  @override
  Future<void> openSession({bool foreground = true}) async {
    sessions++;
  }

  @override
  Future<void> checkHealth() async {}

  @override
  Future<void> runCadenceChecks() async {}

  @override
  Future<int> resumeAppleHealth() async => ++healthResumes;

  @override
  Future<void> maybeRequestRmssdHealth() async {
    automaticPrompts++;
  }
}

void _expectWholeWords(WidgetTester t, String text, {Finder? within}) {
  final target = find.text(text);
  final label = t.renderObject<RenderParagraph>(
    within == null ? target : find.descendant(of: within, matching: target),
  );
  expect(label.didExceedMaxLines, isFalse);
  for (final word in RegExp(r'\S+').allMatches(text)) {
    final boxes = label.getBoxesForSelection(
      TextSelection(baseOffset: word.start, extentOffset: word.end),
    );
    expect(boxes.map((box) => box.top).toSet(), hasLength(1), reason: word[0]);
  }
}

Future<void> _mount(
  WidgetTester t,
  _App app, {
  double scale = 1,
  String language = 'en',
  bool setupComplete = true,
  bool inactive = false,
  AppThemeChoice appearance = AppThemeChoice.dark,
  Size size = const Size(375, 667),
  ClockFormat clockFormat = ClockFormat.h24,
}) async {
  final units = setupComplete
      ? UnitsController.seed(UnitSystem.metric)
      : await UnitsController.bootstrap();
  if (setupComplete) {
    await Prefs.setStringAcked(Prefs.setup21, 'done');
  } else {
    t.binding.handleAppLifecycleStateChanged(
      inactive ? AppLifecycleState.inactive : AppLifecycleState.resumed,
    );
  }
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = size;
  t.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(t.view.reset);
  addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
  await t.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<AppState>(create: (_) => app),
        ChangeNotifierProvider(create: (_) => CoachConfig()),
        ChangeNotifierProvider(
          create: (_) =>
              ThemeController.seed(appearance, Brightness.dark),
        ),
        ChangeNotifierProvider(create: (_) => LocaleController.seed(language)),
        ChangeNotifierProvider(create: (_) => units),
        ChangeNotifierProvider(
          create: (_) => ClockFormatController.seed(clockFormat),
        ),
      ],
      child: const RepaintBoundary(key: Key('relay-frame'), child: OpenStrapApp()),
    ),
  );
  themeSwitchKey.currentState!.run(() {});
  if (inactive) {
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    return;
  }
  await t.pumpAndSettle();
}

Future<void> _tap(WidgetTester t, Finder target) async {
  await t.ensureVisible(target);
  await t.pumpAndSettle();
  await t.tap(target);
  await t.pumpAndSettle();
}

final _settingsScroll = find.descendant(
  of: find.byType(RelaySettings),
  matching: find.byWidgetPredicate((w) => w is Scrollable && w.axisDirection == AxisDirection.down),
).first;

Future<void> _discloseHealth(WidgetTester t) async {
  final l = AppLocalizations.of(t.element(find.byType(AppleSharingPicker)))!;
  final sleep = find.byKey(const ValueKey(HealthPermType.sleep));
  expect(sleep, findsNothing);
  await _tap(t, find.text(l.relayHealthTypes));
  expect(sleep, findsOneWidget);
}

Future<void> _confirmSharing(WidgetTester t) async {
  await _tap(t, find.text('Review and share'));
  expect(find.byType(AlertDialog), findsOneWidget);
  await _tap(t, find.text('Confirm'));
}

Future<void> _openStepHistory(WidgetTester t) async {
  final detail = find.byType(DayStepsDetail);
  expect(t.widget<DayStepsDetail>(detail).day, todayLabel());
  final l = AppLocalizations.of(t.element(detail))!;
  await _tap(t, find.text(l.readinessDetailHistoryTitle));
}

bool _checked(WidgetTester t, HealthPermType type) =>
    t.widget<Semantics>(find.byKey(ValueKey(type))).properties.checked!;

void _supportedHealth(WidgetTester t, {bool rmssd = true, Map<String, String> statuses = const {}}) {
  const channel = MethodChannel('openstrap/health_auth');
  final messenger = t.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (call) async {
    expect(call.method, 'writeStatus');
    final keys = (call.arguments['types'] as List).cast<String>();
    expect(keys, unorderedEquals([
      for (final type in {...appleCoreTypes, ...appleOptionalPrefs.keys, HealthPermType.oxygenSaturation})
        type.key,
    ]));
    return [
      for (final key in keys)
        {'type': key, 'status': key == 'rmssd' && !rmssd ? 'unsupported' : statuses[key] ?? 'notDetermined'},
    ];
  });
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
}

Future<void> _setupFrame(WidgetTester t, String name) async {
  const output = String.fromEnvironment('SETUP_RENDERS');
  if (output.isEmpty) return;
  final frame = t.renderObject<RenderRepaintBoundary>(find.byKey(const Key('relay-frame')));
  await t.runAsync(() async {
    final image = await frame.toImage(pixelRatio: 2);
    final png = await image.toByteData(format: ImageByteFormat.png);
    await File('$output/$name.png').writeAsBytes(png!.buffer.asUint8List());
    image.dispose();
  });
}

final _chart = find.byKey(const ValueKey('relay-live-trace'));

RenderRepaintBoundary _traceBoundary(WidgetTester t) =>
    t.element(_chart).findAncestorRenderObjectOfType<RenderRepaintBoundary>()!;

Future<void> _motionFrame(WidgetTester t, int ms) async {
  const output = String.fromEnvironment('MOTION_RENDERS');
  if (output.isEmpty) return;
  final boundary = _traceBoundary(t);
  await t.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 2);
    final png = await image.toByteData(format: ImageByteFormat.png);
    await File('$output/${ms.toString().padLeft(4, '0')}.png').writeAsBytes(png!.buffer.asUint8List());
    image.dispose();
  });
}

void main() {
  final ios = TargetPlatformVariant.only(TargetPlatform.iOS);
  test('latest SDNN uses the newest completed five-minute reading, not a sleep minute or RMSSD', () {
    final now = DateTime(2026, 12, 31, 15, 2);
    AppleSyncEntry entry(int minute, double value, {int duration = 5, HealthPermType type = HealthPermType.hrv}) {
      final start = DateTime(2026, 12, 31, 14, minute);
      return AppleSyncEntry(type: type, start: start, end: start.add(Duration(minutes: duration)),
          updatedAt: now, value: value, status: AppleSyncStatus.sent);
    }
    final day = AppleSyncDay(day: dayLabelOf(now), entries: [
      entry(60, 90), entry(55, 88, duration: 1), entry(50, 81, type: HealthPermType.rmssd),
      entry(45, 44), entry(20, 30),
    ], summaries: const []);
    expect(latestDaytimeSdnn(day, now)?.value, 44);
    expect(latestDaytimeSdnn(day, DateTime(2027, 1, 1)), isNull);
  });
  testWidgets('Signal scrolls the measured edge across frames between equal BPM packets', (t) async {
    await t.runAsync(loadFonts);
    SharedPreferences.setMockInitialValues({'onboard.completed': true});
    await Prefs.reload();
    final app = _App()..paired = PairedDevice('primary', 'A');
    app.device.connection = 'connected';
    await _mount(t, app, size: const Size(393, 852));
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final (i, bpm) in [66, 68, 65, 78, 67, 68, 72].indexed) {
      app.feedPulse(bpm, now - 8000 + i * 1000);
    }
    await t.pump();
    final boundary = _traceBoundary(t);
    final dashboard = t.widget<BevelDashboard>(find.byType(BevelDashboard));
    Future<double> crest() async {
      final r = await r2RasterOf(t, boundary);
      // Find the bright measured ridge, excluding the endpoint, grid and threads.
      for (var y = 0; y < r.height; y++) {
        final xs = [
          for (var x = 0; x < r.width - 24; x++)
            if (r.bytes[4 * (y * r.width + x)] > 230 &&
                r.bytes[4 * (y * r.width + x) + 3] > 230) x,
        ];
        if (xs.isNotEmpty) return (xs.first + xs.last) / 2;
      }
      throw StateError('No measured ridge');
    }
    final initial = await crest();
    await _motionFrame(t, 0);
    for (var ms = 40; ms <= 1000; ms += 40) {
      await t.pump(const Duration(milliseconds: 40));
      await _motionFrame(t, ms);
    }
    final first = await crest();
    expect(first, lessThan(initial - 1));
    app.feedPulse(72, now - 1000);
    await t.pump();
    expect(await crest(), closeTo(first, 1));
    final current = t.widget<BevelDashboard>(find.byType(BevelDashboard));
    expect(current.readings[BevelMetric.heartRate], dashboard.readings[BevelMetric.heartRate]);
    var previous = first;
    for (var ms = 1040; ms <= 2000; ms += 40) {
      await t.pump(const Duration(milliseconds: 40));
      await _motionFrame(t, ms);
      if (ms == 1400) await _setupFrame(t, 'repeated');
      if (ms % 200 != 0) continue;
      final next = await crest();
      expect(next, lessThan(previous - 1), reason: 'wave at $ms ms');
      previous = next;
      expect(t.widget<BevelDashboard>(find.byType(BevelDashboard)), same(current));
      expect(find.text('72 bpm'), findsOneWidget);
      expect(find.text('65–78 bpm'), findsOneWidget);
    }
    app.feedPulse(65, now);
    await t.pump();
    expect(find.text('65 bpm'), findsOneWidget);
    for (var ms = 2040; ms <= 3000; ms += 40) {
      await t.pump(const Duration(milliseconds: 40));
      await _motionFrame(t, ms);
      if (ms == 2400) await _setupFrame(t, 'changing');
    }
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  testWidgets('Signal keeps the painted geometry through rollover and an interrupted rescale', (t) async {
    final units = UnitsController.seed(UnitSystem.metric);
    addTearDown(units.dispose);
    final start = DateTime.now().millisecondsSinceEpoch - 8000;
    final samples = [
      for (final (i, bpm) in [61, 67, 69, 72, 65, 66, 70].indexed)
        (at: start + i * 1000, bpm: bpm),
    ];
    Future<void> show() async {
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.dark),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: BevelDashboard(
          connected: true, units: units, onSettings: () {}, onAlarm: () {},
          loadHistory: (_) async => [], warnings: const [],
          readings: {BevelMetric.heartRate: samples.last.bpm}, trace: [...samples],
        ),
      ));
    }
    await show();
    await t.pump(const Duration(milliseconds: 800));
    Future<R2Raster> frame() => r2RasterOf(t, _traceBoundary(t));
    final before = await frame();
    samples.removeAt(0);
    samples.add((at: start + 7000, bpm: 91));
    await show();
    expect(find.text('91 bpm'), findsOneWidget);
    expect(find.text('65–91 bpm'), findsOneWidget);
    int changes(R2Raster a, R2Raster b) {
      var n = 0;
      for (var i = 0; i < a.bytes.length; i += 4) {
        if ((a.bytes[i + 3] - b.bytes[i + 3]).abs() > 20) n++;
      }
      return n;
    }
    expect(changes(before, await frame()), lessThan(20));
    await t.pump(const Duration(milliseconds: 330));
    final mid = await frame();
    expect(changes(before, mid), greaterThan(100));
    samples.removeAt(0);
    samples.add((at: start + 7330, bpm: 59));
    await show();
    expect(find.text('59 bpm'), findsOneWidget);
    expect(find.text('59–91 bpm'), findsOneWidget);
    expect(changes(mid, await frame()), lessThan(20));
    await t.pump(const Duration(milliseconds: 110));
    expect(changes(mid, await frame()), greaterThan(100));
    final interrupted = await frame();
    samples.removeAt(0);
    await show();
    expect(changes(interrupted, await frame()), lessThan(20));
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  for (final bpm in [60, 120]) {
    testWidgets('Signal halo follows $bpm bpm independently of one-second delivery', (t) async {
      SharedPreferences.setMockInitialValues({'onboard.completed': true});
      await Prefs.reload();
      final app = _App()..paired = PairedDevice('primary', 'A');
      app.device.connection = 'connected';
      await _mount(t, app, size: const Size(393, 852));
      final now = DateTime.now().millisecondsSinceEpoch;
      for (var n = 4; n >= 2; n--) {
        app.feedPulse(bpm, now - n * 1000);
      }
      await t.pump();
      final boundary = _traceBoundary(t);
      Future<bool> expanded() async {
        final r = await r2RasterOf(t, boundary);
        // Count the halo beyond the solid dot, independent of its vertical position.
        var extent = 0;
        var clipped = 0;
        for (var y = 0; y < r.height; y++) {
          if (r.bytes[4 * (y * r.width + r.width - 5) + 3] > 45) extent++;
          if (r.bytes[4 * (y * r.width + r.width - 1) + 3] > 45) clipped++;
        }
        expect(clipped, 0, reason: 'the halo must fit inside the repaint boundary');
        return extent >= 14;
      }
      expect(await expanded(), isFalse);
      for (var ms = 250; ms <= 2000; ms += 250) {
        await t.pump(const Duration(milliseconds: 250));
        if (ms == 1000) {
          app.feedPulse(bpm, now - 1000);
          await t.pump();
        }
        if (bpm == 120 || ms % 500 == 0) {
          expect(await expanded(), ms % (60000 ~/ bpm) != 0, reason: '$ms ms');
        }
      }
      expect(find.text('$bpm–$bpm bpm'), findsOneWidget);
      if (bpm == 60) {
        await t.pump(const Duration(milliseconds: 500));
        expect(await expanded(), isTrue);
        app.feedPulse(120, now - 500);
        await t.pump();
        expect(find.text('120 bpm'), findsOneWidget);
        expect(await expanded(), isTrue, reason: 'a new rate must not reset the phase');
        await t.pump(const Duration(milliseconds: 250));
        expect(await expanded(), isFalse, reason: '120 bpm takes 250 ms for half a beat');
        await t.pump(const Duration(milliseconds: 250));
        expect(await expanded(), isTrue);
      }
      await t.pumpWidget(const SizedBox.shrink());
    }, variant: ios);
  }
  testWidgets('Signal stops and restarts on accessibility, lifecycle and live gates', (t) async {
    SharedPreferences.setMockInitialValues({'onboard.completed': true});
    await Prefs.reload();
    final app = _App()..paired = PairedDevice('primary', 'A');
    app.device.connection = 'connected';
    var now = DateTime.now();
    await t.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<AppState>(create: (_) => app),
        ChangeNotifierProvider(create: (_) => UnitsController.seed(UnitSystem.metric)),
      ],
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: RelayHome(now: () => now),
      ),
    ));
    await t.pumpAndSettle();
    var stamp = now.millisecondsSinceEpoch - 7000;
    void feed(int bpm, {bool worn = true}) => app.feedPulse(bpm, stamp += 300, worn: worn);
    Future<void> moving() async {
      final boundary = _traceBoundary(t);
      final first = await r2RasterOf(t, boundary);
      await t.pump(const Duration(milliseconds: 150));
      expect((await r2RasterOf(t, boundary)).bytes, isNot(orderedEquals(first.bytes)));
    }
    Future<void> stopped() async {
      await t.pump();
      final boundary = _traceBoundary(t);
      final first = await r2RasterOf(t, boundary);
      await t.pump(const Duration(milliseconds: 200));
      expect((await r2RasterOf(t, boundary)).bytes, orderedEquals(first.bytes));
      expect(t.binding.transientCallbackCount, 0);
    }
    Future<void> restart() async {
      feed(67);
      await t.pump();
      expect(_chart, findsNothing);
      feed(70);
      await t.pump();
      expect(find.text('67–70 bpm'), findsOneWidget);
      await moving();
    }
    await restart();
    addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
    for (final features in const [
      FakeAccessibilityFeatures(reduceMotion: true),
      FakeAccessibilityFeatures(disableAnimations: true),
    ]) {
      t.platformDispatcher.accessibilityFeaturesTestValue = features;
      await stopped();
      feed(71);
      await stopped();
      expect(find.text('71 bpm'), findsOneWidget);
      t.platformDispatcher.clearAccessibilityFeaturesTestValue();
      await t.pump();
      await moving();
    }
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await stopped();
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    expect(t.binding.transientCallbackCount, 0);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pump();
    expect(_chart, findsNothing);
    await restart();
    feed(73, worn: false);
    await t.pump();
    expect(_chart, findsNothing);
    expect(t.binding.transientCallbackCount, 0);
    await restart();
    app.device.connection = 'disconnected';
    feed(74);
    await t.pump();
    expect(_chart, findsNothing);
    expect(t.binding.transientCallbackCount, 0);
    app.device.connection = 'connected';
    await restart();
    now = now.add(AppState.liveHrMaxAge);
    await t.pump(AppState.liveHrMaxAge);
    expect(_chart, findsNothing);
    expect(t.binding.transientCallbackCount, 0);
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  testWidgets('Preliminary oxygen updates and settled JSON retains stages and SDNN', (t) async {
    SharedPreferences.setMockInitialValues({'onboard.completed': true});
    await Prefs.reload();
    final repo = _SignalRepo();
    final app = _SignalApp()
      ..repo = repo
      ..paired = PairedDevice('primary', 'A');
    final day = todayLabel();
    final start = localDayStartSec(day)!;
    final window = {'onset_ms': (start - 3960) * 1000.0, 'offset_ms': (start + 24300) * 1000.0};
    repo.morning = {
      'status': {'today_day': day, 'overnight_state': 'building', 'recovery_state': 'provisional'},
      'sleep_provisional': {'provisional': true, 'duration_min': 462},
      'sleep_window_provisional': window,
    };
    await _mount(t, app, size: const Size(393, 852));
    BevelDashboard dashboard() => t.widget(find.byType(BevelDashboard));
    const metric = BevelMetric.experimentalOxygen;
    final tile = find.byKey(const ValueKey(metric));
    app.oxygen.value = OxygenState(enabled: true, nights: {repo.prior: const OxygenNight(value: 99)});
    await t.pump();
    expect(dashboard().readings[metric], isNull);
    expect(dashboard().missingReasons[metric], 'Pending');
    app.oxygen.value = OxygenState(enabled: true, nights: {day: const OxygenNight(value: 96.1)});
    await t.pumpAndSettle();
    expect(dashboard().nightUpdating, isTrue);
    expect(dashboard().missingReasons[metric], isNot('Pending'));
    expect(find.descendant(of: tile, matching: find.textContaining('96.1')), findsOneWidget);
    repo.morning = jsonDecode(jsonEncode({
      'status': {'today_day': day, 'overnight_day': day, 'overnight_state': 'ready'},
      'sleep': {'duration_min': 462},
      'sleep_window': window,
    })) as Map<String, dynamic>;
    app.oxygen.value = OxygenState(enabled: true, nights: {day: const OxygenNight(value: 96.4)});
    app.bumpInsights();
    await t.pumpAndSettle();
    expect(dashboard().nightUpdating, isFalse);
    expect(dashboard().readings[metric], 96.4);
    expect(dashboard().stages, isNotEmpty);
    expect(find.text('HRV · SDNN'), findsOneWidget);
    expect(dashboard().readings[BevelMetric.sleepSdnn], 72);
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  for (final appearance in [AppThemeChoice.dark, AppThemeChoice.light]) {
    testWidgets('Signal destinations return to the live dashboard in ${appearance.name}', (t) async {
      await t.runAsync(loadFonts);
      SharedPreferences.setMockInitialValues({'onboard.completed': true});
      await Prefs.reload();
      final app = _SignalApp()
        ..repo = _SignalRepo()
        ..paired = PairedDevice('primary', 'A');
      app.device.connection = 'connected';
      app.device.batteryPct = 78;
      app.lastRecordAt = DateTime.now();
      final repo = app.repo! as _Repo;
      final start = localDayStartSec(todayLabel())!;
      repo.steps = 6428;
      repo.morning = {
        'status': {'today_day': todayLabel(), 'overnight_day': todayLabel(), 'overnight_state': 'ready'},
        'sleep': {'duration_min': 462},
        'sleep_window': {'onset_ms': (start - 3960) * 1000.0, 'offset_ms': (start + 24300) * 1000.0},
        'sleep_rmssd': 58,
        'daily': {'resting_hr': 54},
      };
      await _mount(t, app, size: const Size(393, 852), appearance: appearance);
      expect(find.text('HRV · RMSSD'), findsOneWidget);
      expect(find.text('HRV · SDNN'), findsOneWidget);
      expect(find.text('72 ms'), findsOneWidget);
      expect(find.text('Stages · Estimated'), findsOneWidget);
      expect(find.text('Vitals'), findsNothing);
      await _setupFrame(t, 'vitals-${appearance.name}');
      await _tap(t, find.byKey(const ValueKey(BevelMetric.sleepSdnn)));
      expect(find.text('Overnight · SDNN'), findsOneWidget);
      expect(find.text('72 ms'), findsWidgets);
      await _setupFrame(t, 'sdnn-${appearance.name}');
      await _tap(t, find.text('RMSSD'));
      expect(find.text('72 ms'), findsNothing);
      expect(find.textContaining('Entire Sleep'), findsOneWidget);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      final now = DateTime.now().millisecondsSinceEpoch;
      final beats = [62,64,63,67,69,64,66,68,67,71,69,66,63,65,62,66,68,72,70,74,69,66,68];
      for (final (i, beat) in beats.indexed) {
        app.feedPulse(beat, now - (beats.length - i - 1) * 360);
      }
      await t.pumpAndSettle();
      final trace = find.byKey(const ValueKey('relay-live-trace'));
      expect(trace, findsOneWidget);
      expect(find.text('RelaySync'), findsOneWidget);
      expect(Theme.of(t.element(trace)).brightness,
          appearance == AppThemeChoice.dark ? Brightness.dark : Brightness.light);
      await _setupFrame(t, 'signal-${appearance.name}');
      for (final metric in [BevelMetric.heartRate, BevelMetric.sleepMinutes]) {
        expect(find.descendant(of: find.byKey(ValueKey(metric)),
            matching: find.byIcon(LucideIcons.chevronRight)), findsOneWidget);
      }
      expect(t.getSize(trace).height, greaterThan(100));
      expect(t.getTopLeft(find.byKey(const ValueKey(BevelMetric.sleepMinutes))).dy,
          lessThan(t.getTopLeft(find.byKey(const ValueKey(BevelMetric.hrvMs))).dy));
      await _tap(t, find.byKey(const ValueKey(BevelMetric.hrvMs)));
      expect(find.byType(Scrubber), findsOneWidget);
      expect(t.widget<Scrubber>(find.byType(Scrubber)).describe(.5), contains('61 ms'));
      await _setupFrame(t, 'signal-hrv-${appearance.name}');
      await _tap(t, find.text('30 days'));
      await _setupFrame(t, 'signal-hrv-month-${appearance.name}');
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      await _tap(t, find.bySemanticsLabel('Alarms'));
      expect(find.byType(AlarmScreen), findsOneWidget);
      await _setupFrame(t, 'signal-alarms-${appearance.name}');
      expect(find.bySemanticsLabel('New alarm'), findsNothing);
      expect(find.text('Add alarm'), findsOneWidget);
      expect(find.text('06:15'), findsOneWidget);
      await _tap(t, find.bySemanticsLabel('Settings'));
      expect(find.byType(RelaySettings), findsOneWidget);
      await _setupFrame(t, 'signal-settings-${appearance.name}');
      await _tap(t, find.text('Apple Health'));
      await _setupFrame(t, 'signal-health-${appearance.name}');
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      await _tap(t, find.bySemanticsLabel('Today'));
      expect(find.byType(BevelDashboard), findsOneWidget);
      app.feedPulse(null, now, worn: false);
      await t.pump();
      expect(trace, findsNothing);
      expect(app.syncs, 0);
      expect(app.healthRequests, 0);
      await t.pumpWidget(const SizedBox.shrink());
    }, variant: ios);
  }
  testWidgets('Blood Oxygen requires pairing and ignores retired choices', (t) async {
    await t.runAsync(loadFonts);
    SharedPreferences.setMockInitialValues({
      'onboard.completed': true, 'health_sync': true,
      'health_direct_oxygen_scope': 'old', 'health_oxygen_saturation_from_ms': 1,
    });
    await Prefs.reload();
    final app = _App()..healthSyncEnabled = true;
    await _mount(t, app, size: const Size(390, 844));
    await _tap(t, find.bySemanticsLabel('Settings'));
    await _tap(t, find.text('Apple Health'));
    final row = find.text('Blood Oxygen');
    expect(row, findsOneWidget);
    await t.ensureVisible(row);
    await t.pumpAndSettle();
    await _setupFrame(t, 'oxygen-apple-settings');
    expect(find.text('Pair a WHOOP 5.0 to enable estimates.'), findsOneWidget);
    expect(find.textContaining('separate percentage'), findsNothing);
    expect(find.text('Allow sharing'), findsNothing);
    await _setupFrame(t, 'oxygen-apple-unsupported');
    expect(app.healthRequests, 0);
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);
  testWidgets('Settings has no retired experiment or invite on a paired Gen5', (t) async {
    const db = 'relay_paired_settings.db';
    await t.runAsync(() => deriveDbSetUp(db));
    addTearDown(() => deriveDbTearDown(db));
    await t.runAsync(loadFonts);
    SharedPreferences.setMockInitialValues({'onboard.completed': true});
    await Prefs.reload();
    final app = _App()..paired = PairedDevice('primary', 'SYNTH5', generation: 'gen5');
    await _mount(t, app, size: const Size(390, 844));
    await _tap(t, find.bySemanticsLabel('Settings'));
    expect(find.byType(RelaySettings), findsOneWidget);
    final l = AppLocalizations.of(t.element(find.byType(RelaySettings)))!;
    await t.ensureVisible(find.text(l.settingsAppLockRowTitle));
    await t.pumpAndSettle();
    expect(find.text('Nightly comparison'), findsNothing);
    expect(find.bySemanticsLabel(RegExp('Nightly comparison|Oxygen signal|Manual SpO')), findsNothing);
    expect(find.text('Apple Health'), findsOneWidget);
    await _setupFrame(t, 'settings');
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);
  group('Apple sync history', () {
    const name = 'relay_apple_history_ui.db';
    final day = todayLabel();
    final prior = dayLabelBefore(day, 1)!;
    final midnight = DateTime.parse(day);
    setUp(() async {
      await deriveDbSetUp(name);
      await LocalDb.instance;
      SharedPreferences.setMockInitialValues({'onboard.completed': true});
      await Prefs.reload();
    });
    tearDown(() => deriveDbTearDown(name));

    Future<void> receipt(String type, String status, int slot, int at,
        {double? value, String? date, int? end}) async {
      int stamp(int hour) => DateTime(midnight.year, midnight.month, midnight.day, hour)
          .millisecondsSinceEpoch;
      await (await LocalDb.instance).insert('apple_sync_history', {
        'day_id': date ?? day,
        'metric': type,
        'scope': type,
        'slot': slot,
        'confirmed': status == 'sent' ? 1 : 0,
        'start_ms': value == null ? null : stamp(slot),
        'end_ms': value == null ? null : stamp(end ?? slot),
        'value': value,
        'status': status,
        'updated_ms': stamp(at),
      });
    }


    Future<void> waitFor(WidgetTester t, Finder target) async {
      for (var i = 0; i < 200 && target.evaluate().isEmpty; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await t.pump(const Duration(milliseconds: 16));
      }
      expect(target, findsWidgets);
    }

    Future<void> back(WidgetTester t) async {
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
    }

    testWidgets('Signal History switches through the shell without stacking tabs or requesting Health', (t) async {
      await t.runAsync(loadFonts);
      final app = _App()..repo = _EmptyHistoryRepo();
      await _mount(t, app, size: const Size(393, 852), appearance: AppThemeChoice.light);
      final picker = find.byKey(const Key('history-picker'));
      final bar = find.byType(SignalBar);
      final originalBar = t.element(bar);
      final route = ModalRoute.of(originalBar);
      final bounds = t.getRect(bar);
      Future<void> switchTo(String label, SignalTab tab) async {
        await t.tap(find.bySemanticsLabel(label));
        await t.pump();
        final incoming = switch (tab) {
          SignalTab.alarms => find.byType(AlarmScreen),
          SignalTab.settings => find.byType(RelaySettings),
          SignalTab.history => find.byType(RelayOxygen),
          SignalTab.today => find.byType(BevelDashboard),
        };
        expect(t.getTopLeft(incoming).dx, 0);
        expect(bar, findsOneWidget);
        expect(t.element(bar), same(originalBar));
        expect(t.getRect(bar), bounds);
        expect(t.widget<SignalBar>(bar).selected, tab);
        expect(ModalRoute.of(t.element(bar)), same(route));
        expect(route!.isCurrent, isTrue);
        expect(find.byType(BevelDashboard), findsNothing);
      }
      await t.tap(find.bySemanticsLabel('History'));
      await t.pump();
      await waitFor(t, picker);
      await waitFor(t, find.textContaining('No history for Sleep'));
      await t.pumpAndSettle();
      await _tap(t, picker);
      await _setupFrame(t, 'history-light-menu');
      await _tap(t, find.byKey(const ValueKey('pick-experimentalOxygen')));
      expect(find.text('Pair a WHOOP 5.0 to enable estimates.'), findsOneWidget);
      await _setupFrame(t, 'history-light-oxygen');
      await switchTo('Alarms', SignalTab.alarms);
      await switchTo('Settings', SignalTab.settings);
      expect(find.byType(RelaySettings), findsOneWidget);
      expect(find.byType(AlarmScreen, skipOffstage: false), findsNothing);
      await switchTo('Alarms', SignalTab.alarms);
      await switchTo('History', SignalTab.history);
      expect(find.text('Pair a WHOOP 5.0 to enable estimates.'), findsOneWidget);
      final swipe = await t.startGesture(const Offset(260, 340));
      await swipe.moveBy(const Offset(-35, 0));
      await t.pump();
      await swipe.moveBy(const Offset(-120, 0));
      await t.pump();
      expect(t.getTopLeft(find.byType(RelayOxygen)).dx, lessThan(0));
      expect(t.getTopLeft(find.byType(AlarmScreen)).dx, inExclusiveRange(0, bounds.width));
      expect(t.getRect(bar), bounds);
      await swipe.moveBy(const Offset(-110, 0));
      await swipe.up();
      await t.pumpAndSettle();
      expect(t.widget<SignalBar>(bar).selected, SignalTab.alarms);
      await t.flingFrom(const Offset(110, 330), const Offset(210, 0), 850);
      await t.pumpAndSettle();
      expect(t.widget<SignalBar>(bar).selected, SignalTab.history);
      expect(find.text('Pair a WHOOP 5.0 to enable estimates.'), findsOneWidget);
      await switchTo('Settings', SignalTab.settings);
      await _tap(t, find.text('Apple Health'));
      await t.flingFrom(const Offset(240, 360), const Offset(-160, 0), 850);
      await t.pumpAndSettle();
      expect(find.byType(HealthStoreScreen), findsOneWidget);
      await t.timedDragFrom(const Offset(120, 350), const Offset(38, 0), const Duration(milliseconds: 400));
      await t.pumpAndSettle();
      expect(find.byType(HealthStoreScreen), findsOneWidget);
      await t.flingFrom(const Offset(140, 360), const Offset(180, 0), 850);
      await t.pumpAndSettle();
      expect(find.byType(HealthStoreScreen), findsNothing);
      expect(t.widget<SignalBar>(bar).selected, SignalTab.settings);
      await back(t);
      expect(find.byType(BevelDashboard), findsOneWidget);
      expect(picker, findsNothing);
      expect(app.healthRequests, 0);
      expect(app.syncs, 0);
      await t.pumpWidget(const SizedBox.shrink());
    }, variant: ios);

    testWidgets('combined writer populates Today, Steps and both HRV history rows', (t) async {
      const channel = MethodChannel('openstrap/health_auth');
      final messenger = t.binding.defaultBinaryMessenger;
      final windows = <String, num>{};
      var batches = 0;
      final start = DateTime(midnight.year, midnight.month, midnight.day, 8);
      final from = start.millisecondsSinceEpoch;
      final now = start.add(const Duration(hours: 5));
      messenger.setMockMethodCallHandler(channel, (call) async {
        final args = call.arguments as Map;
        if (call.method == 'writeStatus') {
          return [for (final type in args['types'] as List) {'type': type, 'status': 'authorized'}];
        }
        if (call.method == 'saveHrvWindow') {
          expect(args['startTime'], from);
          expect(args['endTime'], from + 300000);
          final type = args['type'] as String;
          expect(windows.containsKey(type), isFalse);
          windows[type] = args['value'] as num;
          return 'written';
        }
        expect(call.method, 'saveVitals');
        expect((args['samples'] as List).map((s) => s['value']), [120, 35]);
        batches++;
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await t.runAsync(() async {
        await loadFonts();
        SharedPreferences.setMockInitialValues({
          'onboard.completed': true,
          kHealthSyncPref: true,
          Prefs.appleCoreTypes: 'steps',
          'health_hrv_from_ms': from,
          'health_rmssd_from_ms': from,
        });
        await Prefs.reload();
        await recordHrvBlock(from);
        await (await LocalDb.instance).rawUpdate(
            'UPDATE decoded_onehz SET ax = NULL WHERE rec_ts = ?', [from ~/ 1000 + 106]);
        await LocalDb.putDayResult(
          dayId: day, algoVersion: kAlgoVersion,
          // Use an overnight block rather than a daytime quiet-pair bin.
          windowJson: jsonEncode({
            'onset_ms': start.subtract(const Duration(hours: 7)).millisecondsSinceEpoch,
            'offset_ms': start.add(const Duration(minutes: 10)).millisecondsSinceEpoch,
          }),
          source: 'band', deviceFamily: 'gen5',
          payloadJson: jsonEncode({
            'steps': {
              'source': 'strap_counter', 'value': 155, 'band_measured': 155,
              'by_source': {'strap_counter': 155},
              'spans': [
                for (final (hour, steps) in [(1, 120), (2, 35)])
                  {'start_ts': from ~/ 1000 + hour * 3600,
                    'end_ts': from ~/ 1000 + hour * 3600 + 600, 'steps': steps},
              ],
            },
          }),
        );
        final writer = HealthExporter(isApple: true, now: () => now);
        expect(await writer.exportAll(), 1);
        await LocalDb.close();
        expect(await writer.exportAll(), 0);
        expect(windows.keys, unorderedEquals(['hrv', 'rmssd']));
        expect(batches, 1);
      });
      final app = _App(useReceipts: true)
        ..paired = PairedDevice('primary', 'SYNTH5', generation: 'gen5')
        ..repo = LocalRepositoryImpl(getProfileMap: () => const {})
        ..lastRecordAt = DateTime.now()
        ..healthState = HealthLinkState.ready
        ..healthSyncEnabled = true;
      app.device.connection = 'connected';
      await _mount(t, app, size: const Size(390, 844));
      final entry = find.byType(RelayAppleHistory);
      await waitFor(t, entry);
      await t.ensureVisible(entry);
      await waitFor(t, find.textContaining('13:00'));
      final steps = find.byKey(const ValueKey(BevelMetric.steps));
      await waitFor(t, find.descendant(of: steps, matching: find.textContaining('155')));
      await Scrollable.ensureVisible(t.element(steps), alignment: .5);
      await t.pumpAndSettle();
      await _setupFrame(t, '01-today-steps');
      await t.tap(steps);
      await t.pump();
      await waitFor(t, find.byType(ChartFrame));
      await t.pumpAndSettle();
      expect(find.bySemanticsLabel('155 steps'), findsWidgets);
      expect(find.byType(ChartFrame), findsOneWidget);
      await _setupFrame(t, '02-timeline');
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      await t.ensureVisible(entry);
      await t.pumpAndSettle();
      await t.tap(entry);
      await t.pump();
      await waitFor(t, find.text('Confirmed total: 155 steps'));
      await t.pumpAndSettle();
      expect(find.text('HRV (SDNN)'), findsWidgets);
      expect(find.text('Recovery HRV (RMSSD)'), findsWidgets);
      await _setupFrame(t, '03-writer-history');
      expect(find.text('Measurements'), findsNothing);
      expect(find.textContaining('Measured:'), findsNothing);
      for (final (metric, label) in [('hrv', 'HRV (SDNN)'), ('rmssd', 'Recovery HRV (RMSSD)')]) {
        await _tap(t, find.text(label));
        expect(find.textContaining('08:00 – 08:05'), findsOneWidget);
        expect(find.text('${NumberFormat.decimalPattern('en').format(windows[metric])} ms'),
            findsOneWidget);
        expect(find.text('Sent: 13:00'), findsOneWidget);
        if (metric == 'hrv') await _setupFrame(t, '08-writer-hrv');
        await back(t);
      }
      expect(app.healthRequests, 0);
      expect(app.syncs, 0);
      expect(batches, 1);
      await t.pumpWidget(const SizedBox.shrink());
    }, variant: ios);

    testWidgets('separates measurement, send and attempt; retains confirmed totals', (t) async {
      await t.runAsync(() async {
        await loadFonts();
        await receipt('steps', 'sent', 8, 11, value: 120, end: 9);
        await receipt('steps', 'sent', 9, 10, value: 35, end: 10);
        await receipt('steps', 'failed', 8, 12, value: 180, end: 9);
        await receipt('steps', 'pending', 10, 13, value: 99, end: 11);
        await receipt('sleep', 'sent', -1, 7, value: 365, end: 6);
        await receipt('hrv', 'denied', -2, 14, date: prior);
      });
      final app = _App(useReceipts: true);
      await _mount(t, app, size: const Size(390, 844));
      final entry = find.byType(RelayAppleHistory);
      await t.ensureVisible(entry);
      await waitFor(t, find.textContaining('11:00'));
      expect(t.getSemantics(entry).label, contains('Last confirmed send'));
      expect(t.getSize(entry).height, greaterThanOrEqualTo(44));
      await _setupFrame(t, '12-history-entry');
      await _tap(t, entry);
      await waitFor(t, find.text('Confirmed total: 155 steps'));
      expect(find.text('Sharing is off.'), findsOneWidget);
      expect(find.text('Sent: 2'), findsOneWidget);
      expect(find.text('Pending: 1'), findsOneWidget);
      expect(find.text('Failed: 1'), findsOneWidget);
      await _setupFrame(t, '13-history-summary');
      await _tap(t, find.text('Confirmed total: 155 steps'));
      final list = find.byType(Scrollable).first;
      await t.scrollUntilVisible(find.text('Failed: 12:00'), 180, scrollable: list);
      await t.pumpAndSettle();
      expect(find.text('Measured: 08:00 – 09:00'), findsWidgets);
      expect(find.text('180 steps'), findsOneWidget);
      expect(find.text('365 min'), findsNothing);
      await _setupFrame(t, '14-history-attempt');
      await back(t);
      await _tap(t, find.text('Sleep'));
      expect(find.textContaining('23:00 – 06:00'), findsOneWidget);
      expect(find.text('365 min'), findsOneWidget);
      await back(t);
      await t.scrollUntilVisible(find.byTooltip('Previous day'), -220, scrollable: list);
      await _tap(t, find.byTooltip('Previous day'));
      await waitFor(t, find.text('Denied: 1'));
      expect(find.text('HRV (SDNN)'), findsOneWidget);
      expect(find.textContaining('Confirmed total'), findsNothing);
      expect(find.textContaining('No sync activity'), findsNothing);
      expect(find.text('0 ms'), findsNothing);
      await _setupFrame(t, '15-history-denied');
      await _tap(t, find.byTooltip('Previous day'));
      await waitFor(t, find.textContaining('No sync activity'));
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(find.byType(BevelDashboard), findsOneWidget);
      expect(app.syncs, 0);
      expect(app.healthRequests, 0);
      expect(app.healthSyncEnabled, isFalse);
    }, variant: ios);

    testWidgets('Blood Oxygen history separates sent and failed corrections', (t) async {
      await t.runAsync(() async {
        await loadFonts();
        await receipt('oxygen_saturation', 'sent', 1, 10, value: 96.5, end: 7);
        await receipt('oxygen_saturation', 'failed', 2, 11, value: 95.5, end: 7);
      });
      final app = _App(useReceipts: true);
      await _mount(t, app, size: const Size(390, 844));
      await _tap(t, find.byType(RelayAppleHistory));
      final row = find.text('Blood Oxygen');
      await waitFor(t, row);
      await _tap(t, row);
      await waitFor(t, find.text('96.5 %'));
      expect(find.text('95.5 %'), findsOneWidget);
      expect(find.textContaining('Sent'), findsWidgets);
      expect(find.textContaining('Failed'), findsWidgets);
      await _setupFrame(t, 'oxygen-apple-history');
      await t.pumpWidget(const SizedBox.shrink());
    }, variant: ios);

    testWidgets('category keeps the selected day, exact type, newest first and Back position', (t) async {
      await t.runAsync(() async {
        await loadFonts();
        await receipt('hrv', 'sent', 3, 12, value: 99);
        await receipt('rmssd', 'sent', -1, 12, date: prior, value: 88);
        await receipt('steps', 'sent', -2, 12, date: prior, value: 98);
        await receipt('active_energy', 'sent', -3, 12, date: prior, value: 60);
        await receipt('basal_energy', 'sent', -4, 12, date: prior, value: 100);
        await receipt('hrv', 'pending', -5, 9, date: prior, value: 53);
        await receipt('hrv', 'failed', -6, 11, date: prior, value: 41);
      });
      final app = _App(useReceipts: true);
      await _mount(t, app, size: const Size(375, 580));
      await _tap(t, find.byType(RelayAppleHistory));
      await waitFor(t, find.text('HRV (SDNN)'));
      await _tap(t, find.byTooltip('Previous day'));
      await waitFor(t, find.text('Recovery HRV (RMSSD)'));
      final list = find.byType(Scrollable).first;
      final label = find.text('HRV (SDNN)');
      await t.scrollUntilVisible(label, 150, scrollable: list);
      await t.pumpAndSettle();
      expect(find.text('Measurements'), findsNothing);
      expect(find.textContaining('Measured:'), findsNothing);
      final card = find.ancestor(of: label, matching: find.byType(Surface));
      final node = t.getSemantics(card);
      expect(node.flagsCollection.isButton, isTrue);
      expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      expect(node.label, contains('HRV (SDNN)'));
      expect(node.label, contains('Pending: 1'));
      expect(node.label, contains('Failed: 1'));
      expect(find.descendant(of: card, matching: find.byIcon(LucideIcons.chevronRight)), findsOneWidget);
      double offset() => t.state<ScrollableState>(list).position.pixels;
      final before = offset();
      expect(before, greaterThan(0));
      await t.tapAt(t.getBottomRight(card) - const Offset(12, 12));
      await t.pumpAndSettle();
      expect(find.text(DateFormat.yMMMd('en').format(DateTime.parse(prior))), findsOneWidget);
      expect(find.text('99 ms'), findsNothing);
      expect(find.text('88 ms'), findsNothing);
      expect(find.text('Recovery HRV (RMSSD)'), findsNothing);
      expect(find.textContaining('Measured:'), findsNWidgets(2));
      expect(t.getTopLeft(find.text('53 ms')).dy, lessThan(t.getTopLeft(find.text('41 ms')).dy));
      expect(find.text('Measured: 19:00'), findsOneWidget);
      expect(find.textContaining('Pending:'), findsOneWidget);
      await t.runAsync(() => receipt('hrv', 'sent', -7, 12, date: prior, value: 39));
      LocalDb.appleSyncRevision.value++;
      await t.pump();
      await waitFor(t, find.text('39 ms'));
      expect(find.text('88 ms'), findsNothing);
      await back(t);
      expect(offset(), closeTo(before, .01));
      expect(label.hitTestable(), findsOneWidget);
      await _tap(t, find.text('Resting Energy'));
      expect(find.text('100 kcal'), findsOneWidget);
      expect(find.text('60 kcal'), findsNothing);
      expect(app.healthRequests, 0);
      expect(app.syncs, 0);
    }, variant: ios);

    testWidgets('open category refreshes, retries its day and clears removed data', (t) async {
      final app = _App();
      late AppleSyncDay initial, updated, removed;
      await t.runAsync(() async {
        await receipt('heart_rate', 'sent', -3, 10, date: prior, value: 75);
        await receipt('resting_hr', 'sent', -4, 11, date: prior, value: 60);
        initial = await AppleSyncHistory.load(prior);
        await receipt('heart_rate', 'sent', -2, 12, date: prior, value: 83);
        updated = await AppleSyncHistory.load(prior);
        await (await LocalDb.instance).delete('apple_sync_history', where: "metric = 'heart_rate'");
        removed = await AppleSyncHistory.load(prior);
      });
      await _mount(t, app);
      await _tap(t, find.byType(RelayAppleHistory));
      app.receiptDay = initial;
      await _tap(t, find.byTooltip('Previous day'));
      await _tap(t, find.text('Heart rate'));
      expect(find.text('75 bpm'), findsOneWidget);
      expect(find.text('60 bpm'), findsNothing);
      app.receiptDay = updated;
      LocalDb.appleSyncRevision.value++;
      await t.pumpAndSettle();
      expect(find.text('83 bpm'), findsOneWidget);
      expect(find.text('60 bpm'), findsNothing);
      app.receiptDay = AppleSyncDay(day: day, entries: updated.entries, summaries: updated.summaries);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pumpAndSettle();
      expect(find.text('Try again'), findsOneWidget);
      expect(find.text('83 bpm'), findsNothing);
      expect(find.textContaining('No sync activity'), findsNothing);
      app.receiptDay = updated;
      await _tap(t, find.text('Try again'));
      expect(find.text('83 bpm'), findsOneWidget);
      app.receiptDay = removed;
      LocalDb.appleSyncRevision.value++;
      await t.pumpAndSettle();
      expect(find.textContaining('No sync activity'), findsOneWidget);
      expect(find.textContaining('bpm'), findsNothing);
      await back(t);
      expect(find.text('Resting heart rate'), findsOneWidget);
      expect(find.text('Heart rate'), findsNothing);
      expect(app.healthRequests, 0);
      expect(app.syncs, 0);
    }, variant: ios);

    testWidgets('Today follows confirmed sends across measurement dates only', (t) async {
      await t.runAsync(() async {
        await loadFonts();
        await receipt('steps', 'pending', 8, 16, value: 120);
        await receipt('hrv', 'failed', 9, 17, value: 45);
        await receipt('rmssd', 'denied', 10, 18);
      });
      final app = _App(useReceipts: true);
      await _mount(t, app, size: const Size(390, 844));
      final entry = find.byType(RelayAppleHistory);
      await waitFor(t, find.textContaining('No confirmed sends yet.'));
      await t.runAsync(() => receipt('hrv', 'sent', -3, -1, date: prior, value: 52));
      LocalDb.appleSyncRevision.value++;
      final date = DateFormat.yMMMd('en').format(DateTime.parse(prior));
      await waitFor(t, find.textContaining('Last confirmed send: $date · 23:00'));
      await t.runAsync(() => receipt('rmssd', 'sent', -2, 12, date: prior, value: 50));
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await waitFor(t, find.textContaining('12:00'));
      await Scrollable.ensureVisible(t.element(entry), alignment: .8);
      await t.pumpAndSettle();
      expect(t.getSemantics(entry).label, contains('12:00'));
      await _setupFrame(t, '12-cross-day');
      await _tap(t, entry);
      await waitFor(t, find.text('Denied: 1'));
      expect(find.text('Sent: 1'), findsNothing);
      await _tap(t, find.byTooltip('Previous day'));
      await waitFor(t, find.text('Sent: 1'));
      expect(find.text('Sent: 1'), findsNWidgets(2));
      expect(app.healthRequests, 0);
      expect(app.syncs, 0);
    }, variant: ios);

    testWidgets('a late preview cannot replace a failure or a successful retry', (t) async {
      final old = Completer<DateTime?>();
      final app = _App()..confirmation = old.future;
      await _mount(t, app, size: const Size(390, 844));
      final failed = Completer<DateTime?>();
      app.confirmation = failed.future;
      LocalDb.appleSyncRevision.value++;
      await t.pump();
      failed.completeError(StateError('synthetic read failure'));
      await t.pumpAndSettle();
      expect(find.textContaining('This could not be read'), findsOneWidget);
      expect(find.textContaining('No confirmed sends'), findsNothing);
      app.confirmation = Future.value(midnight.add(const Duration(hours: 12)));
      await _tap(t, find.text('Try again'));
      old.complete(null);
      await t.pumpAndSettle();
      expect(find.textContaining('Last confirmed send'), findsOneWidget);
      expect(find.textContaining('No confirmed sends'), findsNothing);
      expect(app.healthRequests, 0);
      expect(app.syncs, 0);
    }, variant: ios);

    testWidgets('partial receipts never borrow a value or measurement time from the send', (t) async {
      await t.runAsync(loadFonts);
      DateTime at(int hour) => DateTime(midnight.year, midnight.month, midnight.day, hour);
      final app = _App()..receiptDay = AppleSyncDay(
        day: day,
        summaries: const [
          AppleSyncSummary(type: HealthPermType.hrv, sentCount: 1, pendingCount: 1,
              failedCount: 0, deniedCount: 0, total: null),
          AppleSyncSummary(type: HealthPermType.rmssd, sentCount: 0, pendingCount: 0,
              failedCount: 1, deniedCount: 0, total: null),
        ],
        entries: [
          AppleSyncEntry(type: HealthPermType.hrv, start: at(9), end: null,
              updatedAt: at(12), value: null, status: AppleSyncStatus.sent),
          AppleSyncEntry(type: HealthPermType.rmssd, start: null, end: at(8),
              updatedAt: at(13), value: 42.5, status: AppleSyncStatus.failed),
          AppleSyncEntry(type: HealthPermType.hrv, start: null, end: null,
              updatedAt: at(14), value: null, status: AppleSyncStatus.pending),
        ],
      );
      await _mount(t, app, size: const Size(390, 844));
      await _tap(t, find.byType(RelayAppleHistory));
      await _tap(t, find.text('HRV (SDNN)'));
      await t.ensureVisible(find.text('Pending: 14:00'));
      await t.pumpAndSettle();
      expect(find.text('Not available'), findsNWidgets(2));
      expect(find.text('0 ms'), findsNothing);
      expect(find.text('Measured: 09:00 – Time unknown'), findsOneWidget);
      expect(find.text('Measured: Time unknown'), findsOneWidget);
      expect(find.text('Sent: 12:00'), findsOneWidget);
      expect(find.text('42.5 ms'), findsNothing);
      await _setupFrame(t, '13-partial');
      await back(t);
      await _tap(t, find.text('Recovery HRV (RMSSD)'));
      expect(find.text('Measured: Time unknown – 08:00'), findsOneWidget);
      expect(find.text('42.5 ms'), findsOneWidget);
      expect(find.text('Failed: 13:00'), findsOneWidget);
    }, variant: ios);

    testWidgets('denied rows with stray values and times stay summary-only', (t) async {
      final at = DateTime(midnight.year, midnight.month, midnight.day, 3);
      final app = _App()..receiptDay = AppleSyncDay(
        day: day,
        summaries: const [
          AppleSyncSummary(type: HealthPermType.rmssd, sentCount: 0, pendingCount: 0,
              failedCount: 0, deniedCount: 1, total: null),
        ],
        entries: [
          AppleSyncEntry(type: HealthPermType.rmssd, start: at, end: at,
              updatedAt: at, value: 47.25, status: AppleSyncStatus.denied),
        ],
      );
      await _mount(t, app, size: const Size(390, 844));
      await _tap(t, find.byType(RelayAppleHistory));
      expect(find.text('Denied: 1'), findsOneWidget);
      expect(find.text('Measurements'), findsNothing);
      expect(find.textContaining('47.25'), findsNothing);
      expect(find.bySemanticsLabel(RegExp('47.25|03:00')), findsNothing);
      await _tap(t, find.text('Denied: 1'));
      expect(find.text('Denied: 1'), findsOneWidget);
      expect(find.text('Measurements: Not available'), findsOneWidget);
      expect(find.textContaining('Measured:'), findsNothing);
      expect(find.bySemanticsLabel(RegExp('47.25|03:00')), findsNothing);
    }, variant: ios);

    testWidgets('one minute spanning a clock change shows both local offsets', (t) async {
      await t.runAsync(loadFonts);
      final start = DateTime.utc(2026, 11, 1, 8, 59);
      final end = start.add(const Duration(minutes: 1));
      final measurementDay = dayLabelOf(start);
      final app = _App()..receiptDay = AppleSyncDay(
        day: measurementDay,
        summaries: const [
          AppleSyncSummary(type: HealthPermType.heartRate, sentCount: 1, pendingCount: 0,
              failedCount: 0, deniedCount: 0, total: null),
        ],
        entries: [
          AppleSyncEntry(type: HealthPermType.heartRate, start: start, end: end,
              updatedAt: end, value: 68, status: AppleSyncStatus.sent),
        ],
      );
      await _mount(t, app, size: const Size(390, 844));
      await _tap(t, find.byType(RelayAppleHistory));
      if (measurementDay != day) {
        await _tap(t, find.text(DateFormat.yMMMd('en').format(midnight)));
        Navigator.of(t.element(find.byType(DatePickerDialog))).pop(DateTime.parse(measurementDay));
        await t.pumpAndSettle();
      }
      await _tap(t, find.text('Heart rate'));
      final measured = find.textContaining('Measured:');
      final label = t.widget<Text>(measured).data!;
      if (start.toLocal().timeZoneOffset == end.toLocal().timeZoneOffset) {
        expect(label, isNot(contains(' UTC')));
      } else {
        expect(label, contains('01:59 UTC-07:00'));
        expect(label, contains('01:00 UTC-08:00'));
        expect(t.getSemantics(measured).label, contains('UTC-08:00'));
        await _setupFrame(t, '17-clock-change');
      }
    }, variant: ios);

    testWidgets('normal calendar and day arrows share the same bounds', (t) async {
      await _mount(t, _App());
      await _tap(t, find.byType(RelayAppleHistory));
      IconButton arrow(String label) => t.widget<IconButton>(
        find.byWidgetPredicate((w) => w is IconButton && w.tooltip == label),
      );
      expect(arrow('Next day').onPressed, isNull);
      await _tap(t, find.text(DateFormat.yMMMd('en').format(midnight)));
      final picker = find.byType(DatePickerDialog);
      final first = t.widget<DatePickerDialog>(picker).firstDate;
      expect(first, DateTime(1900));
      Navigator.of(t.element(picker)).pop(DateTime(1900, 1, 2));
      await t.pumpAndSettle();
      await _tap(t, find.byTooltip('Previous day'));
      expect(arrow('Previous day').onPressed, isNull);
      expect(arrow('Next day').onPressed, isNotNull);
      await _tap(t, find.text('Jan 1, 1900'));
      expect(t.widget<DatePickerDialog>(picker).initialDate, first);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      await _tap(t, find.byTooltip('Next day'));
      expect(find.text('Jan 2, 1900'), findsOneWidget);
    }, variant: ios);

    for (final lang in ['en', 'de']) {
      testWidgets('200% $lang date rows fit both digits, cancel and confirm', (t) async {
        await t.runAsync(loadFonts);
        await _mount(t, _App(), language: lang, scale: 2, size: const Size(320, 568));
        await _tap(t, find.byType(RelayAppleHistory));
        final m = MaterialLocalizations.of(t.element(find.byType(RelayAppleHistory)));
        Finder date(DateTime d) => find.text(DateFormat.yMMMd(lang).format(d));
        final anchor = DateTime(2024, 12, 31);
        await _tap(t, date(midnight));
        await _tap(t, find.byTooltip(m.inputDateModeButtonLabel));
        for (final invalid in [
          m.formatCompactDate(DateTime(1899, 12, 31)),
          m.formatCompactDate(DateTime(midnight.year + 1)),
          'not a date',
        ]) {
          await t.enterText(find.byType(TextFormField), invalid);
          await _tap(t, find.text(m.okButtonLabel));
          expect(find.byType(InputDatePickerFormField), findsOneWidget);
        }
        await t.enterText(find.byType(TextFormField), m.formatCompactDate(anchor));
        await _tap(t, find.text(m.okButtonLabel));
        await _tap(t, date(anchor));
        expect(find.byType(CalendarDatePicker), findsNothing);

        Future<void> checkDay(int dayNumber, {bool selected = false}) async {
          final label = m.formatFullDate(DateTime(2024, 12, dayNumber));
          final text = find.text(label);
          await t.scrollUntilVisible(text, 120, scrollable: find.byType(Scrollable).last);
          await t.pumpAndSettle();
          final button = find.ancestor(of: text, matching: find.byType(TextButton));
          expect(t.getSize(button).height, greaterThanOrEqualTo(44));
          final node = t.getSemantics(button);
          expect(node.label, label);
          expect(node.flagsCollection.isButton, isTrue);
          expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
          expect(node.flagsCollection.isSelected, selected ? Tristate.isTrue : Tristate.isFalse);
          final p = t.renderObject<RenderParagraph>(text);
          final start = label.indexOf('$dayNumber');
          final boxes = p.getBoxesForSelection(
            TextSelection(baseOffset: start, extentOffset: start + '$dayNumber'.length),
          );
          expect(boxes, isNotEmpty);
          expect(boxes.map((b) => b.top).toSet(), hasLength(1));
          for (final box in boxes) {
            expect(box.bottom, lessThanOrEqualTo(p.size.height + .01));
            expect(box.right, lessThanOrEqualTo(p.size.width + .01));
          }
        }

        await checkDay(31, selected: true);
        await checkDay(30);
        await checkDay(23);
        final choice = DateTime(2024, 12, 23);
        final row = find.text(m.formatFullDate(choice));
        t.semantics.tap(find.semantics.byLabel(m.formatFullDate(choice)));
        await t.pumpAndSettle();
        await checkDay(23, selected: true);
        expect(find.byIcon(Icons.check), findsOneWidget);
        await _setupFrame(t, '18-date-$lang');
        await checkDay(22);
        await checkDay(7);
        await _tap(t, find.text(m.formatFullDate(DateTime(2024, 12, 7))));
        await checkDay(7, selected: true);
        await _tap(t, find.text(m.cancelButtonLabel));
        await _tap(t, date(anchor));
        await checkDay(31, selected: true);
        await t.binding.handlePopRoute();
        await t.pumpAndSettle();
        await _tap(t, date(anchor));
        await checkDay(23);
        await _tap(t, row);
        await _tap(t, find.text(m.okButtonLabel));
        expect(date(choice), findsOneWidget);

        await _tap(t, date(choice));
        await _tap(t, find.byTooltip(m.inputDateModeButtonLabel));
        await t.enterText(find.byType(TextFormField), 'not a date');
        await _tap(t, find.byTooltip(m.calendarModeButtonLabel));
        expect(find.text(m.invalidDateFormatLabel), findsOneWidget);
        final typed = DateTime(2020, 2, 29);
        await t.enterText(find.byType(TextFormField), m.formatCompactDate(typed));
        await _tap(t, find.byTooltip(m.calendarModeButtonLabel));
        final typedRow = find.text(m.formatFullDate(typed));
        expect(typedRow.hitTestable(), findsOneWidget);
        expect(t.getSemantics(typedRow).flagsCollection.isSelected, Tristate.isTrue);
        await _setupFrame(t, '19-typed-$lang');
        await _tap(t, find.text(m.okButtonLabel));
        expect(date(typed), findsOneWidget);
      }, variant: ios);
    }

    testWidgets('reloads on revision and resume; read error retries the same date', (t) async {
      final app = _App(useReceipts: true);
      await _mount(t, app);
      await _tap(t, find.byType(RelayAppleHistory));
      await waitFor(t, find.textContaining('No sync activity'));
      await t.runAsync(() => receipt('rmssd', 'pending', 4, 8, value: 42.5));
      LocalDb.appleSyncRevision.value++;
      await waitFor(t, find.text('Pending: 1'));
      expect(find.text('42.5 ms'), findsNothing);
      expect(find.textContaining('Confirmed total'), findsNothing);
      await t.runAsync(() => receipt('steps', 'sent', 7, 8, value: 65));
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await waitFor(t, find.text('Confirmed total: 65 steps'));
      await t.runAsync(() => receipt('steps', 'invalid', -3, 10, date: prior));
      await _tap(t, find.byTooltip('Previous day'));
      await waitFor(t, find.text('Try again'));
      expect(find.text('Confirmed total: 65 steps'), findsNothing);
      expect(find.textContaining('No sync activity'), findsNothing);
      await t.runAsync(() async {
        await (await LocalDb.instance).delete('apple_sync_history',
            where: 'status = ?', whereArgs: ['invalid']);
        await receipt('steps', 'sent', -3, 10, date: prior, value: 77);
      });
      await _tap(t, find.text('Try again'));
      await waitFor(t, find.text('Confirmed total: 77 steps'));
      expect(app.healthRequests, 0);
      expect(app.syncs, 0);
    }, variant: ios);

    testWidgets('German at 200% keeps the local clock, value and status reachable', (t) async {
      await t.runAsync(() async {
        await loadFonts();
        await receipt('wrist_temperature', 'sent', 6, 14, value: 33.25);
      });
      final app = _App(useReceipts: true);
      await _mount(t, app, language: 'de', scale: 2,
          size: const Size(320, 568), clockFormat: ClockFormat.h12);
      await _tap(t, find.byType(RelayAppleHistory));
      for (var i = 0; i < 200 && app.readingReceipts > 0; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await t.pump(const Duration(milliseconds: 16));
      }
      expect(app.readingReceipts, 0);
      final list = find.byType(Scrollable).first;
      await t.scrollUntilVisible(find.text('Übersicht'), 150, scrollable: list);
      final category = find.text('Temperatur am Handgelenk');
      await t.scrollUntilVisible(category, 150, scrollable: list);
      await _tap(t, category);
      await t.scrollUntilVisible(find.textContaining('33,25'), 150, scrollable: list);
      await t.scrollUntilVisible(find.textContaining('2:00'), 100, scrollable: list);
      await t.pumpAndSettle();
      expect(find.textContaining('2:00').hitTestable(), findsOneWidget);
      expect(find.textContaining('6:00'), findsOneWidget);
      await _setupFrame(t, '16-history-de-large');
      expect(t.takeException(), isNull);
    }, variant: ios);
  });

  testWidgets('Strap steps opens the selected local day and follows store changes', (t) async {
    await t.runAsync(loadFonts);
    SharedPreferences.setMockInitialValues({'onboard.completed': true});
    await Prefs.reload();
    final repo = _StepsRepo();
    final app = _App()
      ..repo = repo
      ..paired = PairedDevice('primary', 'A');
    await _mount(t, app);
    final steps = find.byKey(const ValueKey(BevelMetric.steps));
    await Scrollable.ensureVisible(t.element(steps), alignment: .5);
    await t.pumpAndSettle();
    expect(find.descendant(of: steps, matching: find.byIcon(LucideIcons.chevronRight)), findsOneWidget);
    expect(t.getSemantics(steps).label, contains('View today’s strap timeline'));
    expect(t.getSize(steps).height, greaterThanOrEqualTo(44));
    await _setupFrame(t, '10-steps');
    await t.tapAt(t.getRect(steps).bottomRight - const Offset(12, 8));
    await t.pumpAndSettle();
    expect(find.text('0 steps'), findsOneWidget);
    expect(find.text('Out of date'), findsOneWidget);
    expect(find.text('2,000'), findsNothing);
    await _setupFrame(t, '10-today');
    await _openStepHistory(t);
    final date = DateFormat.yMMMd('en').format(DateTime.parse(repo.prior));
    final row = find.text(date);
    expect(t.getSemantics(row).getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
    await _setupFrame(t, '11-step-days');
    repo.listed = false;
    await _tap(t, row);
    expect(t.widget<DayStepsDetail>(find.byType(DayStepsDetail)).day, repo.prior);
    expect(find.text('Out of date'), findsNothing);
    expect(row, findsOneWidget);
    List<double?> bars() => t.widget<ChartFrame>(find.byType(ChartFrame)).series;
    expect(bars().take(3), [12, 10, null]);
    expect(bars().last, closeTo(1978, 1e-8));
    expect(t.widget<ChartFrame>(find.byType(ChartFrame)).title, contains('Estimated'));
    expect(find.text('2,000'), findsOneWidget);
    final old = repo.held = Completer<Map<String, dynamic>>();
    app.insightsRevision.value++;
    await t.pump();
    repo
      ..held = null
      ..listed = true
      ..count = 3500;
    app.insightsRevision.value++;
    await t.pumpAndSettle();
    old.complete({'day_total': 0, 'day_source': 'strap_counter'});
    await t.pumpAndSettle();
    expect(bars().last, closeTo(3478, 1e-8));
    expect(find.text('3,500'), findsOneWidget);
    await _tap(t, find.bySemanticsLabel('Back'));
    expect(find.byType(DayStepsDetail), findsNothing);
    expect(find.text('3,500'), findsOneWidget);
    await _tap(t, find.text('0 · Out of date'));
    expect(find.text('0 steps'), findsOneWidget);
    expect(find.text('Out of date'), findsOneWidget);
    expect(find.byType(ChartFrame), findsNothing);
    await _tap(t, find.bySemanticsLabel('Back'));
    await _tap(t, find.text('No reading'));
    expect(find.text('Steps unavailable'), findsOneWidget);
    expect(find.text('Out of date'), findsNothing);
    expect(find.textContaining('555'), findsNothing);
    expect(find.byType(ChartFrame), findsNothing);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(t.widget<DayStepsDetail>(find.byType(DayStepsDetail)).day, todayLabel());
    await _tap(t, find.bySemanticsLabel('Back'));
    expect(find.byType(BevelDashboard), findsOneWidget);
    expect(steps.hitTestable(), findsOneWidget);
  }, variant: ios);

  testWidgets('Steps freshness follows the strap while the timeline is open', (t) async {
    SharedPreferences.setMockInitialValues({'onboard.completed': true});
    await Prefs.reload();
    final repo = _Repo()..steps = 125;
    final app = _SyncingApp()
      ..repo = repo
      ..paired = PairedDevice('primary', 'A')
      ..lastRecordAt = DateTime.now().subtract(const Duration(hours: 13))
      ..updateLink(connected: true);
    await _mount(t, app, size: const Size(320, 568), scale: 2);
    await _tap(t, find.byKey(const ValueKey(BevelMetric.steps)));
    expect(find.text('Out of date'), findsOneWidget);
    expect(find.text('125 steps'), findsOneWidget);
    app.lastRecordAt = DateTime.now();
    app.updateLink(connected: true);
    await t.pumpAndSettle();
    expect(find.text('Out of date'), findsNothing);
    app.updateLink(connected: false);
    await t.pumpAndSettle();
    expect(find.text('Out of date'), findsOneWidget);
    repo.steps = null;
    app.insightsRevision.value++;
    await t.pumpAndSettle();
    expect(find.text('Steps unavailable'), findsOneWidget);
    expect(find.text('Out of date'), findsNothing);
    expect(app.syncs, 0);
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  for (final clock in [ClockFormat.h12, ClockFormat.h24]) {
    testWidgets('Full-day steps keep both midnights and History position in $clock', (t) async {
      SharedPreferences.setMockInitialValues({'onboard.completed': true});
      await Prefs.reload();
      await t.runAsync(loadFonts);
      final app = _App()
        ..repo = _LongStepsRepo()
        ..paired = PairedDevice('primary', 'A');
      await _mount(t, app, size: const Size(320, 568), clockFormat: clock);
      await _tap(t, find.byKey(const ValueKey(BevelMetric.steps)));
      await _openStepHistory(t);
      final oldest = find.text('Nov 3, 2025');
      await t.scrollUntilVisible(oldest, 240, scrollable: find.byType(Scrollable).first);
      await t.pumpAndSettle();
      double offset() => t.state<ScrollableState>(find.byType(Scrollable).first).position.pixels;
      final before = offset();
      expect(before, greaterThan(0));
      await t.tap(oldest);
      await t.pumpAndSettle();
      final row = find.byType(MetricRow);
      await t.ensureVisible(row);
      await t.pumpAndSettle();
      final range = clock == ClockFormat.h12
          ? '12:00\u00a0AM – 12:00\u00a0AM (Next day)'
          : '00:00 – 24:00';
      expect(t.widget<MetricRow>(row).name, range);
      expect(t.getSemantics(row).label, '$range, 2,400 steps');
      app.insightsRevision.value++;
      await t.pumpAndSettle();
      await _tap(t, find.bySemanticsLabel('Back'));
      expect(offset(), before);
      expect(oldest.hitTestable(), findsOneWidget);
    }, variant: ios);
  }

  testWidgets('Steps retries the same day and never invents times for a total', (t) async {
    await t.runAsync(loadFonts);
    SharedPreferences.setMockInitialValues({'onboard.completed': true});
    await Prefs.reload();
    final app = _App()..paired = PairedDevice('primary', 'A');
    await _mount(t, app, size: const Size(320, 640), scale: 2);
    await _tap(t, find.byKey(const ValueKey(BevelMetric.steps)));
    await _openStepHistory(t);
    (app.repo! as _Repo).failed = true;
    await _tap(t, find.text('2,000'));
    (app.repo! as _Repo).failed = false;
    final retry = find.text('Try again');
    await t.ensureVisible(retry);
    await t.pumpAndSettle();
    final action = t.getSemantics(retry);
    expect('Try again'.allMatches(action.label), hasLength(1));
    t.semantics.tap(find.semantics.byLabel(action.label));
    await t.pumpAndSettle();
    expect(find.textContaining('2,000'), findsOneWidget);
    expect(t.getSemantics(find.text('Time unknown')).label, '2,000 steps\nTime unknown');
    expect(find.byType(ChartFrame), findsNothing);
    expect(find.text('0 steps'), findsNothing);
  }, variant: ios);

  testWidgets('A single step across hours is not announced as a measured zero', (t) async {
    SharedPreferences.setMockInitialValues({'onboard.completed': true});
    await Prefs.reload();
    final repo = _StepsRepo();
    final start = localDayStartSec(repo.prior)!;
    repo.held = Completer<Map<String, dynamic>>()..complete({
      'day_total': 1,
      'day_source': 'strap_counter',
      'spans': [
        {'source': 'band', 'start_ts': start + 3590, 'end_ts': start + 3602, 'steps': 1},
      ],
    });
    final app = _App()
      ..repo = repo
      ..paired = PairedDevice('primary', 'A');
    await _mount(t, app);
    await _tap(t, find.byKey(const ValueKey(BevelMetric.steps)));
    await _openStepHistory(t);
    await _tap(t, find.text('1'));
    final chart = find.byType(ChartFrame);
    expect(t.widget<ChartFrame>(chart).series[1], closeTo(1 / 6, 1e-8));
    final spoken = t.getSemantics(chart).label;
    expect(spoken, contains('split between hours is estimated'));
    expect(spoken, isNot(contains('Latest')));
    expect(t.getSemantics(find.byType(InlineMetrics)).label, '1 step');
    final row = find.byType(MetricRow);
    await t.ensureVisible(row);
    await t.pumpAndSettle();
    expect(t.getSemantics(row).label, '00:59 – 01:00, 1 step');
  }, variant: ios);

  testWidgets('Steps shows complete translated time ranges at large text', (t) async {
    SharedPreferences.setMockInitialValues({'onboard.completed': true});
    await Prefs.reload();
    await t.runAsync(loadFonts);
    final app = _App()
      ..repo = _StepsRepo()
      ..paired = PairedDevice('primary', 'A');
    await _mount(t, app, size: const Size(320, 568), scale: 2,
        language: 'de', clockFormat: ClockFormat.h12);
    await _tap(t, find.byKey(const ValueKey(BevelMetric.steps)));
    await _openStepHistory(t);
    await _tap(t, find.text('2.000'));
    expect(find.byType(MetricRow), findsNWidgets(3));
    final stops = <int>{};
    for (final (i, count) in ['2', '20', '1.978'].indexed) {
      final row = find.byType(MetricRow).at(i);
      await t.ensureVisible(row);
      await t.pumpAndSettle();
      final node = t.getSemantics(row);
      stops.add(node.id);
      expect(node.label, '${t.widget<MetricRow>(row).name}, $count Schritte');
    }
    expect(stops, hasLength(3));
    final labels = find.descendant(of: find.byType(DayStepsDetail), matching: find.byType(RichText));
    for (final text in t.renderObjectList<RenderParagraph>(labels)) {
      expect(text.didExceedMaxLines, isFalse, reason: text.text.toPlainText());
    }
  }, variant: ios);

  for (final language in ['en', 'de']) {
    testWidgets('$language disconnected status names the action it invokes', (
      t,
    ) async {
      await t.runAsync(loadFonts);
      SharedPreferences.setMockInitialValues({
        'onboard.completed': true,
        'onboard.skipped_pairing': true,
      });
      await Prefs.reload();
      final app = _App();
      await app.chooseNewUser();
      await _mount(
        t,
        app,
        scale: 2,
        size: const Size(320, 568),
        language: language,
      );
      final l = AppLocalizations.of(t.element(find.byType(BevelDashboard)))!;
      final status = find.text(l.devicesNotConnected);
      expect(t.getSemantics(status).label, contains(l.devicesPairABand));
      await _tap(t, status);
      expect(find.byType(PairBandView), findsNothing);
      final caution = find.textContaining(language == 'en' ? 'do not reconnect' : 'nicht erneut');
      expect(caution, findsOneWidget);
      expect(find.textContaining(language == 'en' ? 'already syncing' : 'bereits läuft'), findsOneWidget);
      expect(find.textContaining(language == 'en' ? 'firmware update' : 'Firmware-Update'), findsOneWidget);
      await _tap(t, find.text(l.actionCancel));
      expect(app.syncs, 0);
      expect(find.byType(PairBandView), findsNothing);
      await _tap(t, status);
      expect(caution, findsOneWidget);
      expect(find.byType(PairBandView), findsNothing);
      await _setupFrame(t, 'signal-history-warning-$language-large');
      await Scrollable.ensureVisible(t.element(find.text(l.relayDirectWarning)), alignment: .5);
      await t.pumpAndSettle();
      await _setupFrame(t, 'signal-history-risk-$language-large');
      await t.ensureVisible(find.text(l.actionContinue));
      await t.pumpAndSettle();
      await _setupFrame(t, 'signal-history-choice-$language-large');
      await _tap(t, find.text(l.actionContinue));
      expect(find.byType(PairBandView), findsOneWidget);
      expect(find.byWidgetPredicate((w) => w is CustomPaint && w.painter is SignalStrap), findsOneWidget);
      await _setupFrame(t, 'signal-pair-$language-large');
      await t.scrollUntilVisible(find.text(l.whoopFirmwareWarningTitle), 180,
          scrollable: find.descendant(of: find.byType(PairBandView), matching: find.byType(Scrollable)).first);
      await t.pumpAndSettle();
      expect(find.text(l.whoopFirmwareWarningTitle).hitTestable(), findsOneWidget);
      await _setupFrame(t, 'signal-pair-firmware-$language-large');
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      app.paired = PairedDevice('primary', 'A');
      app.debugFeedEngineState(LocalDb.kPrimaryDeviceId, app.device);
      await t.pumpAndSettle();
      expect(t.getSemantics(status).label, contains(l.devicesSyncNow));
      expect(t.getSemantics(status).label, contains(l.devicesBattery));
      await _tap(t, status);
      expect(app.syncs, 1);
      await t.pumpWidget(const SizedBox.shrink());
    }, variant: ios);

    for (final (size, scale) in [
      (const Size(320, 568), 2.0),
      (const Size(402, 874), 1.0),
    ]) {
      testWidgets(
        '$language Health write switch and permission actions are separate at $scale',
        (t) async {
          await t.runAsync(loadFonts);
          SharedPreferences.setMockInitialValues({'onboard.completed': true});
          await Prefs.reload();
          final app = _PermissionsApp()
            ..paired = PairedDevice('primary', 'A')
            ..healthSyncEnabled = true
            ..healthState = HealthLinkState.needsPermission;
          await _mount(t, app, language: language, scale: scale, size: size);
          final l = AppLocalizations.of(
            t.element(find.byType(BevelDashboard)),
          )!;
          await _tap(t, find.bySemanticsLabel(l.settingsNavTitle));
          final store = app.healthStoreName;
          await t.scrollUntilVisible(
            find.text(store),
            180,
            scrollable: _settingsScroll,
          );
          await _tap(t, find.text(store));
          final write = l.settingsWriteToHealthStoreRowTitle(store);
          final control = find.semantics.byLabel(write);
          expect(find.text(l.relayHealthTypes), findsOneWidget);
          expect(find.byKey(const ValueKey(HealthPermType.sleep)), findsNothing);
          expect(app.healthRequests, 0);
          expect(t.getSemantics(find.byType(Switch)).label, write);
          expect(
            control.evaluate().single,
            isSemantics(hasToggledState: true, isToggled: true),
          );
          if (language == 'en' && scale == 1) {
            await _setupFrame(t, '04-write-collapsed');
            await _discloseHealth(t);
            await _setupFrame(t, '05-write-expanded');
            await _tap(t, find.text(l.relayHealthTypes));
            expect(app.healthRequests, 0);
          }
          final title = l.settingsHealthRequestPermsTitle;
          final detail = l.relayHealthRequestHint;
          final permission = find.text(l.settingsAppleHealthSyncNeedsPermission);
          await t.scrollUntilVisible(permission, 180, scrollable: find.byType(Scrollable).first);
          expect(permission, findsOneWidget);
          await t.scrollUntilVisible(
            find.text(title),
            180,
            scrollable: find.byType(Scrollable).first,
          );
          await t.pumpAndSettle();
          final manage = find.semantics.byLabel(RegExp(RegExp.escape(detail)));
          final node = manage.evaluate().single;
          expect(title.allMatches(node.label), hasLength(1));
          expect(detail.allMatches(node.label), hasLength(1));
          expect(node.flagsCollection.isButton, isTrue);
          expect(
            node.getSemanticsData().hasAction(SemanticsAction.tap),
            isTrue,
          );
          t.semantics.tap(manage);
          await t.pumpAndSettle();
          expect(app.healthRequests, 1);
          expect(app.healthSyncEnabled, isTrue);

          await t.scrollUntilVisible(
            find.byType(Switch),
            -180,
            scrollable: find.byType(Scrollable).first,
          );
          await t.pumpAndSettle();
          t.semantics.tap(control);
          await t.pumpAndSettle();
          expect(app.healthSyncEnabled, isFalse);
          expect(app.healthRequests, 1);
          expect(find.text(title), findsNothing);
          expect(
            control.evaluate().single,
            isSemantics(hasToggledState: true, isToggled: false),
          );
          await t.pumpWidget(const SizedBox.shrink());
        },
        variant: ios,
      );
    }

    for (final scale in [1.3, 2.0]) {
      testWidgets('$language overnight choices explain sharing and restrictions at $scale', (t) async {
        await t.runAsync(loadFonts);
        SharedPreferences.setMockInitialValues({'onboard.completed': true});
        await Prefs.reload();
        final app = _PermissionsApp()
          ..paired = PairedDevice('primary', 'A')
          ..healthSyncEnabled = true
          ..healthOptional = {HealthPermType.rmssd, HealthPermType.wristTemperature}
          ..healthPermissions = {
            'rmssd': HealthWriteAuth.unsupported,
            'wrist_temperature': HealthWriteAuth.denied,
          };
        await _mount(t, app, scale: scale, size: const Size(320, 568), language: language);
        final l = AppLocalizations.of(t.element(find.byType(BevelDashboard)))!;
        await _tap(t, find.bySemanticsLabel(l.settingsNavTitle));
        final scroll = find.byType(Scrollable).first;
        await t.scrollUntilVisible(find.text('Apple Health'), 180, scrollable: _settingsScroll);
        await _tap(t, find.text('Apple Health'));
        await _discloseHealth(t);
        for (final (title, status, hint) in [
          (l.healthAppleRecoveryHrv, l.healthPermUnsupported, l.healthAppleSampledHint),
          (l.healthAppleWrist, l.healthPermDenied, l.healthApplePastNights),
        ]) {
          final row = find.widgetWithText(SetRow, title);
          await t.scrollUntilVisible(row, 120, scrollable: scroll);
          await t.pumpAndSettle();
          final widget = t.widget<SetRow>(row);
          _expectWholeWords(t, title, within: row);
          _expectWholeWords(t, widget.sub, within: row);
          expect(t.getSemantics(row), isSemantics(hasCheckedState: true, isChecked: true));
          final spoken = t.getSemantics(row).label;
          for (final text in [status, hint]) {
            expect(widget.sub, contains(text));
            expect(spoken, contains(text));
          }
          if (title == l.healthAppleRecoveryHrv) {
            expect(widget.sub, isNot(contains(l.healthApplePastNights)));
            expect(spoken, isNot(contains(l.healthApplePastNights)));
          }
        }
        expect(app.healthRequests, 0);
        await t.pumpWidget(const SizedBox.shrink());
      }, variant: ios);
    }

    testWidgets(
      '$language Health permission names and statuses reflow together',
      (t) async {
        await t.runAsync(loadFonts);
        SharedPreferences.setMockInitialValues({'onboard.completed': true});
        await Prefs.reload();
        final app = _PermissionsApp()
          ..paired = PairedDevice('primary', 'A')
          ..healthSyncEnabled = true
          ..healthPermissions = {
            HealthPermType.respRate.key: HealthWriteAuth.notDetermined,
            HealthPermType.heartRate.key: HealthWriteAuth.denied,
            HealthPermType.restingHr.key: HealthWriteAuth.authorized,
          };
        await _mount(
          t,
          app,
          scale: 2,
          size: const Size(320, 568),
          language: language,
        );
        final l = AppLocalizations.of(t.element(find.byType(BevelDashboard)))!;
        await _tap(t, find.bySemanticsLabel(l.settingsNavTitle));
        await t.scrollUntilVisible(
          find.text('Apple Health'),
          180,
          scrollable: _settingsScroll,
        );
        await _tap(t, find.text('Apple Health'));
        await _discloseHealth(t);
        for (final (name, status) in [
          (l.healthTypeRespRate, l.healthPermNotDetermined),
          (l.healthTypeHeartRate, l.healthPermDenied),
          (l.healthTypeRestingHr, l.healthPermAuthorized),
          (l.healthTypeSleep, l.healthPermUnknown),
        ]) {
          await t.ensureVisible(find.text(name));
          await t.pumpAndSettle();
          _expectWholeWords(t, name);
          final node = t.getSemantics(find.text(name));
          expect(node.label, '$name. $status');
          expect(
            node.getSemanticsData().hasAction(SemanticsAction.tap),
            isTrue,
          );
        }
        expect(app.healthRequests, 0);
        await t.pumpWidget(const SizedBox.shrink());
      },
      variant: ios,
    );

    testWidgets(
      '$language narrow alarm editor offers seven independent day targets',
      (t) async {
        await t.runAsync(loadFonts);
        SharedPreferences.setMockInitialValues({'onboard.completed': true});
        await Prefs.reload();
        final app = _App()..paired = PairedDevice('primary', 'A');
        await _mount(
          t,
          app,
          scale: 2,
          size: const Size(320, 568),
          language: language,
        );
        final l = AppLocalizations.of(t.element(find.byType(BevelDashboard)))!;
        await _tap(t, find.byType(RelayAlarmEntry));
        await _tap(t, find.bySemanticsLabel(l.alarmNewTitle));
        for (final day in [
          l.wellnessMon,
          l.wellnessTue,
          l.wellnessWed,
          l.wellnessThu,
          l.wellnessFri,
          l.wellnessSat,
          l.wellnessSun,
        ]) {
          final target = find.bySemanticsLabel(day);
          await t.ensureVisible(target);
          await t.pumpAndSettle();
          expect(t.getSize(target).shortestSide, greaterThanOrEqualTo(44));
          final node = t.getSemantics(target);
          expect(node.label, day);
          expect(node.rect.shortestSide, greaterThanOrEqualTo(44));
          expect(
            node.getSemanticsData().hasAction(SemanticsAction.tap),
            isTrue,
          );
          final selected = node.flagsCollection.isSelected;
          await _tap(t, target);
          expect(
            t.getSemantics(target).flagsCollection.isSelected,
            isNot(selected),
          );
        }
        await t.pumpWidget(const SizedBox.shrink());
      },
      variant: ios,
    );
  }
  testWidgets(
    'Glass settings announce title, detail and value once at both sizes',
    (t) async {
      for (final scale in [1.0, 2.0]) {
        t.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
        await t.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (c) => RelayGlass.page(
                c,
                (_) => Scaffold(
                  body: SetRow(
                    Icons.timer,
                    C.blue,
                    'Interval',
                    sub: 'Time between updates',
                    value: '5 min',
                    onTap: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        final label = t.getSemantics(find.byType(SetRow)).label;
        for (final part in ['Interval', 'Time between updates', '5 min']) {
          expect(part.allMatches(label), hasLength(1), reason: label);
        }
      }
    },
    variant: ios,
  );

  group('dashboard after band confirmation', () {
    const db = 'relay_shell_confirmation.db';
    setUp(() async {
      await deriveDbSetUp(db);
      SharedPreferences.setMockInitialValues({'onboard.completed': true});
      await Prefs.reload();
      NotificationService.instance.debugRequestPermission = () async => false;
      NotificationService.instance.debugProbePermission = () async => false;
    });
    tearDown(() async {
      NotificationService.instance.debugRequestPermission = null;
      NotificationService.instance.debugProbePermission = null;
      await deriveDbTearDown(db);
    });

    for (final replace in [false, true]) {
      for (final worn in [false, true]) {
        testWidgets('replace=$replace initially worn=$worn', (t) async {
          final engine = SyncFakeEngine();
          final app = _App(engine: engine);
          engine.wire(app);
          if (replace) app.paired = PairedDevice('old', null);
          final band = BluetoothDevice.fromId('AA:BB:CC:DD:EE:99');
          final at = DateTime.now().millisecondsSinceEpoch - 3000;
          void pulse(int bpm, int stamp) {
            engine.state
              ..liveHr = bpm
              ..liveHrAt = stamp;
            engine.up();
          }

          engine.connectHook = () async {
            engine.state
              ..address = band.remoteId.str
              ..wristOn = worn;
            pulse(179, at);
            if (!worn) {
              engine.state.wristOn = true;
              engine.up();
            }
          };
          await t.runAsync(
            () => replace ? app.replaceWith(band) : app.pairWith(band),
          );
          expect(app.paired?.remoteId, band.remoteId.str);
          expect(app.liveHr, 179);
          await _mount(t, app);
          final hr = find.byKey(const ValueKey(BevelMetric.heartRate));
          final chart = find.byKey(const ValueKey('relay-live-trace'));
          expect(chart, findsNothing);
          if (!worn) {
            expect(find.text('179 bpm'), findsNothing);
            expect(t.getSemantics(hr).label, isNot(contains('179')));
            expect(find.text('No live reading'), findsOneWidget);
            pulse(64, at + 1000);
            await t.pump();
          }
          final first = worn ? 179 : 64;
          expect(find.text('$first bpm'), findsOneWidget);
          expect(t.getSemantics(hr).label, contains('$first bpm'));
          expect(chart, findsNothing);
          pulse(first + 1, at + 2000);
          await t.pump();
          expect(chart, findsOneWidget);
          expect(t.getSemantics(hr).label, contains('$first–${first + 1} bpm'));
          await t.pumpWidget(const SizedBox.shrink());
        }, variant: ios);
      }
    }
  });

  for (final (beforePair, fresh) in const [
    (true, null),
    (false, null),
    (false, 64),
    (false, 179),
  ]) {
    final timing = beforePair ? 'before pairing' : 'paired';
    testWidgets('first dashboard after wrist return fresh=$fresh $timing', (
      t,
    ) async {
      SharedPreferences.setMockInitialValues({'onboard.completed': true});
      await Prefs.reload();
      final app = _App();
      final primary = PairedDevice('primary', 'A');
      if (!beforePair) app.paired = primary;
      app.device
        ..connection = 'connected'
        ..address = 'PRIMARY';
      final now = DateTime.now().millisecondsSinceEpoch;
      app.feedPulse(179, now - 3000, worn: false);
      app.feedPulse(179, now - 3000);
      if (beforePair) app.paired = primary;
      if (fresh != null) app.feedPulse(fresh, now - 1500);
      await _mount(t, app);
      final hr = find.byKey(const ValueKey(BevelMetric.heartRate));
      final chart = find.byKey(const ValueKey('relay-live-trace'));
      if (fresh == null) {
        expect(find.text('179 bpm'), findsNothing);
        expect(t.getSemantics(hr).label, isNot(contains('179')));
        expect(find.text('No live reading'), findsOneWidget);
        expect(app.liveHr, 179);
        expect(app.liveHrTrace(LocalDb.kPrimaryDeviceId), [179]);
        expect(chart, findsNothing);
        app.feedPulse(64, now - 1000);
        await t.pump();
      }
      final first = fresh ?? 64;
      expect(find.text('$first bpm'), findsOneWidget);
      expect(t.getSemantics(hr).label, contains('$first bpm'));
      expect(t.getSemantics(hr).label, isNot(contains('–')));
      expect(chart, findsNothing);
      app.feedPulse(first + 1, now - 500);
      await t.pump();
      expect(chart, findsOneWidget);
      expect(t.getSemantics(hr).label, contains('$first–${first + 1} bpm'));
      await t.pumpWidget(const SizedBox.shrink());
    }, variant: ios);
  }

  testWidgets('off-wrist evidence does not follow a different paired band', (
    t,
  ) async {
    SharedPreferences.setMockInitialValues({'onboard.completed': true});
    await Prefs.reload();
    final app = _App()..paired = PairedDevice('primary', 'A');
    app.device
      ..connection = 'connected'
      ..address = 'primary';
    final at = DateTime.now().millisecondsSinceEpoch - 1000;
    app.feedPulse(179, at, worn: false);
    app.paired = PairedDevice('replacement', 'B');
    app.device.address = 'replacement';
    app.feedPulse(64, at);
    await _mount(t, app);
    expect(find.text('64 bpm'), findsOneWidget);
    expect(find.byKey(const ValueKey('relay-live-trace')), findsNothing);
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  for (final (language, size, scale) in const [
    ('en', Size(402, 874), 1.0),
    ('de', Size(430, 932), 1.0),
    ('en', Size(375, 667), 1.6),
    ('de', Size(375, 667), 1.6),
    ('en', Size(320, 568), 2.0),
    ('de', Size(320, 568), 2.0),
  ]) {
    testWidgets(
      '$language wrist-only updates cannot revive off-wrist HR at $scale',
      (t) async {
        await t.runAsync(loadFonts);
        SharedPreferences.setMockInitialValues({'onboard.completed': true});
        await Prefs.reload();
        final app = _App()..paired = PairedDevice('primary', 'A');
        app.device
          ..connection = 'connected'
          ..address = 'primary';
        await _mount(t, app, language: language, size: size, scale: scale);
        final l = AppLocalizations.of(t.element(find.byType(BevelDashboard)))!;
        final hr = find.byKey(const ValueKey(BevelMetric.heartRate));
        final chart = find.byKey(const ValueKey('relay-live-trace'));
        final now = DateTime.now().millisecondsSinceEpoch;
        void feed(int bpm, int age, {bool? worn = true}) =>
            app.feedPulse(bpm, now - age, worn: worn);

        feed(70, 6000);
        feed(71, 5000);
        await t.pump();
        expect(chart, findsOneWidget);
        feed(179, 4000, worn: false);
        await t.pump();
        final rev = app.liveHrTraceRev;
        for (final worn in [true, null, true]) {
          feed(179, 4000, worn: worn);
          await t.pump();
          expect(app.liveHrTraceRev, rev);
          expect(find.text('179 bpm'), findsNothing);
          expect(find.text(l.liveHrNoReadingTitle), findsOneWidget);
          expect(t.getSemantics(hr).label, isNot(contains('179')));
          expect(chart, findsNothing);
        }
        feed(64, 3000);
        await t.pump();
        expect(find.text('64 bpm'), findsOneWidget);
        expect(t.getSemantics(hr).label, isNot(contains('–')));
        expect(chart, findsNothing);
        feed(65, 2000);
        await t.pump();
        expect(chart, findsOneWidget);
        expect(find.text('64–65 bpm'), findsOneWidget);
        expect(t.getSemantics(hr).label, contains('64–65 bpm'));
        feed(65, 2000, worn: false);
        feed(65, 2000);
        await t.pump();
        expect(find.text('65 bpm'), findsNothing);
        expect(chart, findsNothing);
        feed(65, 1000);
        await t.pump();
        expect(find.text('65 bpm'), findsOneWidget);
        expect(chart, findsNothing);
        await t.pumpWidget(const SizedBox.shrink());
      },
      variant: ios,
    );
  }
  testWidgets(
    'a primary trace restarts after a wrist change, missing HR or stale samples',
    (t) async {
      SharedPreferences.setMockInitialValues({'onboard.completed': true});
      await Prefs.reload();
      final app = _App()..paired = PairedDevice('primary', 'A');
      app.device
        ..connection = 'connected'
        ..address = 'primary';
      await _mount(t, app);
      final now = DateTime.now().millisecondsSinceEpoch;
      void feed(int? bpm, int age, {bool worn = true}) =>
          app.feedPulse(bpm, now - age, worn: worn);

      for (var i = 0; i < AppState.liveHrTraceMax; i++) {
        feed(133, 3690000 - i * 1000);
      }
      final chart = find.byKey(const ValueKey('relay-live-trace'));
      final hr = find.byKey(const ValueKey(BevelMetric.heartRate));
      for (final age in [6000, 3000]) {
        if (age == 6000) {
          feed(133, 3601000);
          feed(135, 3600000);
          feed(null, 0);
        } else {
          feed(179, 4000, worn: false);
        }
        feed(64, age);
        await t.pump();
        expect(chart, findsNothing);
        expect(find.text('64 bpm'), findsOneWidget);
        expect(t.getSemantics(hr).label, isNot(contains('–')));
        feed(65, age - 1000);
        await t.pump();
        expect(chart, findsOneWidget);
        expect(find.text('64–65 bpm'), findsOneWidget);
        expect(t.getSemantics(hr).label, contains('64–65 bpm'));
      }
      expect(
        app.liveHrTrace(LocalDb.kPrimaryDeviceId),
        containsAll([135, 179]),
      );
      expect(
        app.liveHrTrace(LocalDb.kPrimaryDeviceId),
        hasLength(AppState.liveHrTraceMax),
      );
      t.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(
            highContrast: true,
            disableAnimations: true,
            reduceMotion: true,
          );
      addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
      await t.pumpAndSettle();
      final context = t.element(chart);
      expect(RelayGlass.of(context).contrastMode, isTrue);
      expect(motion(context, Motion.fast), Duration.zero);
      expect(t.getSemantics(hr).label, contains('64–65 bpm'));
      feed(null, 0);
      feed(65, 1000);
      await t.pump();
      expect(chart, findsNothing);
      expect(t.getSemantics(hr).label, isNot(contains('–')));
      feed(65, 500);
      await t.pump();
      expect(chart, findsOneWidget);
      expect(t.getSemantics(hr).label, contains('65–65 bpm'));
      for (final state in ['stale', 'other', 'off wrist', 'offline']) {
        app.device
          ..address = state == 'other' ? 'replacement' : 'primary'
          ..connection = state == 'offline' ? 'disconnected' : 'connected';
        feed(68, state == 'stale' ? 11000 : 0, worn: state != 'off wrist');
        await t.pump();
        expect(chart, findsNothing, reason: state);
        expect(find.text('68 bpm'), findsNothing, reason: state);
      }
      await t.pumpWidget(const SizedBox.shrink());
    },
    variant: ios,
  );
  testWidgets(
    'fresh setup can skip Health and reach pairing from the actual home',
    (t) async {
      _supportedHealth(t);
      await t.runAsync(loadFonts);
      SharedPreferences.setMockInitialValues({});
      await Prefs.reload();
      final app = _App()..user = null;
      await _mount(t, app, setupComplete: false);
      await _tap(t, find.text('Set up my band'));
      expect(find.text('Pair a band'), findsOneWidget);
      await _setupFrame(t, '01-band');
      await _tap(t, find.text('Pair a band'));
      expect(find.byType(PairBandView), findsNothing);
      expect(find.textContaining('Companion App Mode'), findsOneWidget);
      await _setupFrame(t, '01-before-pairing');
      await _tap(t, find.text('Cancel'));
      expect(app.syncs, 0);
      expect(app.healthRequests, 0);
      expect(find.byType(RelaySetup), findsOneWidget);
      await _tap(t, find.text('Continue'));
      await _setupFrame(t, '02-profile');
      expect(t.widget<BevelUnitsPicker>(find.byType(BevelUnitsPicker)).units.isImperial, isTrue);
      await _tap(t, find.text('Edit profile'));
      expect(
        t.widget<ProfileSetupScreen>(find.byType(ProfileSetupScreen)).editing,
        isTrue,
      );
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      await _tap(t, find.text('Continue'));
      expect(find.text('Review and share'), findsOneWidget);
      expect(find.textContaining('Choose what RelaySync can send to Apple Health.'), findsOneWidget);
      await _setupFrame(t, '03-health');
      expect(find.byKey(const ValueKey(HealthPermType.sleep)), findsOneWidget);
      await _setupFrame(t, '06-fresh-choices');
      await t.ensureVisible(find.text('Review and share'));
      await t.pumpAndSettle();
      await _setupFrame(t, '03-hrv');
      await _tap(t, find.text('Continue without sharing'));
      expect(find.byType(BackgroundSyncRow), findsOneWidget);
      await _setupFrame(t, '04-background');
      await _tap(t, find.text('Done'));
      expect(find.byType(BevelDashboard), findsOneWidget);
      expect(app.healthSyncEnabled, isFalse);
      expect(app.healthRequests, 0);
      final stored = await Prefs.readStored();
      expect(stored.keys.where((key) => key.startsWith('health')), isEmpty);
      expect(app.user, isNull);
      expect((await Prefs.readStored())[Prefs.setup21], 'done');
      await _tap(t, find.text('Pair a band'));
      expect(find.byType(PairBandView), findsNothing);
      expect(find.textContaining('Companion App Mode'), findsOneWidget);
      await _tap(t, find.text('Continue'));
      expect(find.byType(PairBandView), findsOneWidget);
      await t.pumpWidget(const SizedBox.shrink());
      await Prefs.reload();
      await _mount(t, _App()..user = null, setupComplete: false);
      expect(find.byType(BevelDashboard), findsOneWidget);
      expect(find.byType(RelaySetup), findsNothing);
      expect(t.element(find.byType(BevelDashboard)).read<UnitsController>().isImperial, isTrue);
      await t.pumpWidget(const SizedBox.shrink());
    },
    variant: ios,
  );

  Future<void> closeUpgrade(WidgetTester t, _UpgradeApp app) async {
    expect(app.healthRequests, 0);
    expect(app.healthResumes, 0);
    expect(app.automaticPrompts, 0);
    expect(app.healthSyncEnabled, isFalse);
    expect((await Prefs.readStored()).keys.where((k) => k.startsWith('health')), isEmpty);
    await t.pumpWidget(const SizedBox.shrink());
  }

  Future<void> reopenTwice(WidgetTester t) async {
    for (var launch = 0; launch < 2; launch++) {
      await Prefs.reload();
      expect(Prefs.setupProgress, 'done');
      final app = _UpgradeApp()..user = null;
      await app.loadLegacySetup();
      await _mount(t, app, setupComplete: false);
      expect(find.byType(BevelDashboard), findsOneWidget);
      expect(find.byType(RelaySetup), findsNothing);
      await closeUpgrade(t, app);
    }
  }

  testWidgets('1.x paired upgrade shows history notice before moving on', (t) async {
    await t.runAsync(loadFonts);
    SharedPreferences.setMockInitialValues({'onboard.completed': true});
    await SharedPreferencesStorePlatform.instance.setValue(
      'String', 'whoop5.savedPeripheralUUID', 'synthetic-primary',
    );
    await Prefs.reload();
    final app = _UpgradeApp()..paired = PairedDevice('primary', 'A');
    await app.loadLegacySetup();
    await _mount(t, app, setupComplete: false, inactive: true);
    expect(find.byType(RelaySetup, skipOffstage: false), findsNothing);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pumpAndSettle();
    expect(find.byType(RelaySetup), findsOneWidget);
    expect(find.textContaining('In-app history starts fresh today. '
        'Your 1.x history won’t appear in RelaySync. '
        'Anything already saved to Apple Health stays there.'), findsOneWidget);
    expect(find.textContaining('Your strap may still send earlier readings.'), findsOneWidget);
    expect(find.textContaining('Paired:'), findsOneWidget);
    await _setupFrame(t, 'upgrade-paired');
    await _tap(t, find.text('Skip setup'));
    expect(find.byType(BevelDashboard), findsOneWidget);
    await closeUpgrade(t, app);
    await reopenTwice(t);
  }, variant: ios);

  for (final storeOnly in [false, true]) {
    testWidgets('1.x upgrade resumes and finishes once, store only: $storeOnly', (t) async {
      await t.runAsync(loadFonts);
      _supportedHealth(t);
      SharedPreferences.setMockInitialValues({});
      await Prefs.reload();
      late final File file;
      if (storeOnly) {
        final paths = PathProviderPlatform.instance;
        final dbName = LocalDb.dbName;
        addTearDown(() {
          PathProviderPlatform.instance = paths;
          LocalDb.dbName = dbName;
        });
        final env = (await t.runAsync(() => BackupEnv.create('upgrade_setup.db')))!;
        addTearDown(env.dispose);
        file = File('${env.docs.path}/whoop_bevel_sync.sqlite');
        final fresh = _UpgradeApp()..user = null;
        await t.runAsync(fresh.loadLegacySetup);
        expect(fresh.route, AppRoute.welcome);
        fresh.dispose();
        await t.runAsync(() => file.writeAsString('synthetic legacy store'));
      } else {
        await SharedPreferencesStorePlatform.instance.setValue(
          'Bool', 'wbs.hasCompletedOnboarding.v1', true,
        );
      }
      await Prefs.reload();
      final app = _UpgradeApp()..user = null;
      await t.runAsync(app.loadLegacySetup);
      final suffix = storeOnly ? 'large' : 'normal';
      await _mount(t, app, setupComplete: false,
          size: storeOnly ? const Size(320, 568) : const Size(390, 844),
          scale: storeOnly ? 2 : 1);
      expect(find.byType(RelaySetup), findsOneWidget);
      final notice = find.textContaining('In-app history starts fresh today.');
      expect(t.getTopLeft(notice).dy, lessThan(t.getTopLeft(find.text('Pair a band')).dy));
      await _setupFrame(t, 'upgrade-$suffix');
      await t.ensureVisible(find.text('Pair a band'));
      await t.pumpAndSettle();
      await _setupFrame(t, 'upgrade-$suffix-pair');
      await _tap(t, find.text('Pair a band'));
      expect(find.byType(PairBandView), findsNothing);
      expect(find.textContaining('Companion App Mode'), findsOneWidget);
      expect(notice, findsNothing);
      await _setupFrame(t, 'before-pair-$suffix');
      await t.ensureVisible(find.text('Cancel'));
      await t.pumpAndSettle();
      await _setupFrame(t, 'before-pair-actions-$suffix');
      await _tap(t, find.text('Cancel'));
      expect(app.syncs, 0);
      await _tap(t, find.text('Continue'));
      await _tap(t, find.text('Continue'));
      expect(Prefs.setupProgress, 'health');
      await closeUpgrade(t, app);

      await Prefs.reload();
      final resumed = _UpgradeApp()..user = null;
      await t.runAsync(resumed.loadLegacySetup);
      await _mount(t, resumed, setupComplete: false);
      expect(find.byType(AppleSharingPicker), findsOneWidget);
      expect(appleOptionalPrefs.keys.every((type) => _checked(t, type)), isTrue);
      expect(appleCoreTypes.every((type) => _checked(t, type)), isTrue);
      await _tap(t, find.text('Continue without sharing'));
      await _tap(t, find.text('Done'));
      expect(find.byType(BevelDashboard), findsOneWidget);
      await closeUpgrade(t, resumed);
      await reopenTwice(t);
      if (storeOnly) expect(file.readAsStringSync(), 'synthetic legacy store');
    }, variant: ios);
  }

  testWidgets('2.1 fresh Skip preserves untouched Imperial across a cold start', (t) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
    await _mount(t, _App()..user = null, setupComplete: false);
    await _tap(t, find.text('Set up my band'));
    await _tap(t, find.text('Continue'));
    expect(t.widget<BevelUnitsPicker>(find.byType(BevelUnitsPicker)).units.isImperial, isTrue);
    await _tap(t, find.text('Skip setup'));
    expect(find.byType(BevelDashboard), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
    SharedPreferences.setMockInitialValues(await Prefs.readStored());
    await Prefs.reload();
    expect((await UnitsController.bootstrap()).isImperial, isTrue);
    expect(Prefs.setupProgress, 'done');
  }, variant: ios);

  testWidgets('2.1 fresh completion waits for the units write and retries refusal', (t) async {
    SharedPreferences.setMockInitialValues({Prefs.setup21: 'background'});
    final original = SharedPreferencesStorePlatform.instance;
    final held = _HeldSetupWrite(original, key: 'units_system');
    SharedPreferencesStorePlatform.instance = held;
    addTearDown(() => SharedPreferencesStorePlatform.instance = original);
    await Prefs.reload();
    await _mount(t, _App(), setupComplete: false);
    await t.tap(find.text('Done'));
    await t.pump();
    expect(held.started.isCompleted, isTrue);
    expect((await Prefs.readStored())[Prefs.setup21], 'background');
    held.release.complete(false);
    await t.pumpAndSettle();
    expect(find.text('Could not save. Try again.'), findsOneWidget);
    expect(find.byType(BevelDashboard), findsNothing);
    await _tap(t, find.text('Done'));
    expect(find.byType(BevelDashboard), findsOneWidget);
    expect((await Prefs.readStored())['units_system'], 'imperial');
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  testWidgets('2.1 Skip cannot overwrite an in-flight switch to Metric', (t) async {
    SharedPreferences.setMockInitialValues({Prefs.setup21: 'profile'});
    final original = SharedPreferencesStorePlatform.instance;
    final held = _HeldSetupWrite(original, key: 'units_system');
    SharedPreferencesStorePlatform.instance = held;
    addTearDown(() => SharedPreferencesStorePlatform.instance = original);
    await Prefs.reload();
    await _mount(t, _App(), setupComplete: false, size: const Size(390, 1100));
    await t.tap(find.textContaining('Metric'));
    await t.pump();
    expect(held.started.isCompleted, isTrue);
    await t.tap(find.text('Skip setup'));
    await t.pump();
    expect((await Prefs.readStored())[Prefs.setup21], 'profile');
    held.release.complete(true);
    await t.pumpAndSettle();
    await _tap(t, find.text('Skip setup'));
    expect(find.byType(BevelDashboard), findsOneWidget);
    expect((await Prefs.readStored())['units_system'], 'metric');
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  for (final requestFirst in [false, true]) {
    testWidgets('2.1 Health and Continue serialize, request first: $requestFirst', (t) async {
      _supportedHealth(t);
      SharedPreferences.setMockInitialValues({Prefs.setup21: 'health'});
      final original = SharedPreferencesStorePlatform.instance;
      final held = _HeldSetupWrite(original,
          key: requestFirst ? Prefs.appleCoreTypes : Prefs.setup21);
      SharedPreferencesStorePlatform.instance = held;
      addTearDown(() => SharedPreferencesStorePlatform.instance = original);
      await Prefs.reload();
      final app = _App();
      await _mount(t, app, setupComplete: false, size: const Size(390, 2600));
      await _tap(t, find.text('Steps'));
      final request = find.text('Review and share');
      final advance = find.text('Continue without sharing');
      if (requestFirst) {
        await _tap(t, request);
        expect(held.started.isCompleted, isFalse);
        await t.tap(find.text('Confirm'));
      } else {
        await t.tap(advance);
      }
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      expect(held.started.isCompleted, isTrue);
      await t.tap(requestFirst ? advance : request);
      await t.pump();
      expect(app.healthRequests, 0);
      expect((await Prefs.readStored())[Prefs.setup21], 'health');
      held.release.complete(true);
      await t.pumpAndSettle();
      if (requestFirst) {
        expect(app.healthRequests, 1);
        await _tap(t, find.text('Continue'));
      } else {
        expect((await Prefs.readStored()).containsKey(Prefs.appleCoreTypes), isFalse);
        expect(app.healthSyncEnabled, isFalse);
      }
      await _tap(t, find.text('Done'));
      expect(Prefs.setupProgress, 'done');
      expect(find.byType(BevelDashboard), findsOneWidget);
      await t.pumpWidget(const SizedBox.shrink());
    }, variant: ios);
  }

  testWidgets('2.1 upgrade resumes without touching prior choices and skips once', (t) async {
    await t.runAsync(loadFonts);
    final before = {
      'onboard.completed': true,
      'onboard.skipped_pairing': true,
      'onboard.saw_profile_setup': true,
      'health_sync': true,
      'health_rmssd_from_ms': 12345,
      Prefs.backgroundSyncKey: 900,
      'local_profile_json': '{"age":30}',
    };
    SharedPreferences.setMockInitialValues(before);
    await Prefs.reload();
    final app = _App()
      ..paired = PairedDevice('primary', 'A')
      ..healthSyncEnabled = true;
    await _mount(t, app, setupComplete: false);
    expect(find.textContaining('Paired:'), findsOneWidget);
    await _setupFrame(t, '05-upgrade');
    expect(find.text('Pair a band'), findsNothing);
    await _tap(t, find.text('Continue'));
    expect(find.byType(BevelUnitsPicker), findsOneWidget);
    await _tap(t, find.text('Continue'));
    expect(find.byType(AppleSharingPicker), findsNothing);
    expect(app.healthRequests, 0);
    expect((await Prefs.readStored())[Prefs.setup21], 'health');
    await t.pumpWidget(const SizedBox.shrink());
    await Prefs.reload();
    final resumed = _PermissionsApp()
      ..healthSyncEnabled = true
      ..healthOptional = {HealthPermType.rmssd};
    await _mount(t, resumed, setupComplete: false);
    expect(find.text('Review permissions'), findsOneWidget);
    await _tap(t, find.text('Review permissions'));
    await _discloseHealth(t);
    expect(appleCoreTypes.every((type) => _checked(t, type)), isTrue);
    expect((await Prefs.readStored()).containsKey(Prefs.appleCoreTypes), isFalse);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await _tap(t, find.text('Skip setup'));
    expect(find.byType(BevelDashboard), findsOneWidget);
    expect(resumed.healthRequests, 0);
    await t.pumpWidget(const SizedBox.shrink());
    await Prefs.reload();
    await _mount(t, _App(), setupComplete: false);
    expect(find.byType(RelaySetup), findsNothing);
    expect(find.byType(BevelDashboard), findsOneWidget);
    final stored = await Prefs.readStored();
    expect(stored.containsKey(Prefs.appleCoreTypes), isFalse);
    expect(stored.containsKey('units_system'), isFalse);
    expect((await UnitsController.bootstrap()).system, UnitSystem.metric);
    for (final item in before.entries) {
      expect(stored[item.key], item.value, reason: item.key);
    }
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  void visibleFeedback(WidgetTester t, Finder message) {
    final bounds = t.getRect(message);
    expect(bounds.intersect(Offset.zero & t.view.physicalSize), bounds);
    expect(message.hitTestable(), findsOneWidget);
    expect(t.getSemantics(message).flagsCollection.isLiveRegion, isTrue);
  }

  Future<void> profileDb(WidgetTester t) async {
    const db = 'relay_profile_card.db';
    await t.runAsync(() async {
      await deriveDbSetUp(db);
      await LocalDb.instance;
    });
    addTearDown(() => deriveDbTearDown(db));
  }

  Future<void> settleProfile(WidgetTester t) async {
    await t.pump();
    for (var i = 0; i < 400; i++) {
      if (t.widget<AppleProfileCard>(find.byType(AppleProfileCard)).enabled) break;
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 16));
    }
    expect(t.widget<AppleProfileCard>(find.byType(AppleProfileCard)).enabled, isTrue);
    await t.pumpAndSettle();
  }

  Future<void> tapProfile(WidgetTester t, Finder action) async {
    await t.ensureVisible(action);
    await t.pumpAndSettle();
    await t.tap(action);
    await settleProfile(t);
  }

  for (final fromSetup in [true, false]) {
    testWidgets('Apple body stats pending stop follows navigation from setup: $fromSetup', (t) async {
      await profileDb(t);
      await t.runAsync(loadFonts);
      SharedPreferences.setMockInitialValues({Prefs.setup21: 'profile', HealthImport.profile.key: 1});
      await Prefs.reload();
      final reader = _ProfileReader();
      final app = _ProfileApp(reader);
      expect(await t.runAsync(() => app.setAppleProfileSyncEnabled(true)), isTrue);
      final lang = fromSetup ? 'en' : 'de';
      await _mount(t, app, setupComplete: false, language: lang,
          appearance: fromSetup ? AppThemeChoice.dark : AppThemeChoice.light,
          size: const Size(320, 568), scale: 2);
      final l = AppLocalizations.of(t.element(find.byType(RelaySetup)))!;
      final warning = find.text(l.relayProfileStopFailed);
      final refresh = find.text(l.relayProfileRefresh);
      final toggle = find.widgetWithText(SetRow, l.relayProfilePeriodic);
      Future<void> edit() async {
        await _tap(t, find.text(l.profileEditProfile));
        await t.scrollUntilVisible(toggle, 120, scrollable: find.byType(Scrollable).first);
        await t.pumpAndSettle();
      }
      Future<void> back() async {
        await t.binding.handlePopRoute();
        await t.pumpAndSettle();
      }
      Future<void> checkBlocked() async {
        await t.ensureVisible(refresh);
        await t.pumpAndSettle();
        expect(t.getSemantics(refresh).getSemanticsData().hasAction(SemanticsAction.tap), isFalse);
        await t.tap(refresh);
        await t.pumpAndSettle();
        expect(reader.requests, 0);
        expect(app.appleProfileSyncEnabled, isTrue);
        expect(await app.refreshProfileFromAppleHealthIfDue(force: true), isFalse);
      }
      if (!fromSetup) await edit();
      final store = SharedPreferencesStorePlatform.instance;
      SharedPreferencesStorePlatform.instance =
          FailingPreferencesStore(store, key: 'apple_profile_sync_enabled');
      addTearDown(() => SharedPreferencesStorePlatform.instance = store);
      await t.ensureVisible(toggle);
      await t.pumpAndSettle();
      await t.tap(toggle);
      await settleProfile(t);
      visibleFeedback(t, warning);
      await checkBlocked();
      if (fromSetup) {
        await edit();
      } else {
        await back();
      }
      expect(warning, findsOneWidget);
      await checkBlocked();
      await Scrollable.ensureVisible(t.element(warning), alignment: .75);
      await t.pumpAndSettle();
      visibleFeedback(t, warning);
      expect(toggle.hitTestable(), findsOneWidget);
      await _setupFrame(t, 'pending-${fromSetup ? "edit" : "setup"}-$lang');
      SharedPreferencesStorePlatform.instance =
          FailingPreferencesStore(store, key: 'apple_profile_sync_enabled', throws: false);
      await t.tap(toggle);
      await settleProfile(t);
      visibleFeedback(t, warning);
      await checkBlocked();
      await t.ensureVisible(toggle);
      await t.pumpAndSettle();
      await t.tap(toggle);
      await settleProfile(t);
      expect(warning, findsNothing);
      expect(app.appleProfileSyncEnabled, isFalse);
      if (fromSetup) {
        await back();
      } else {
        await edit();
      }
      expect(warning, findsNothing);
      await t.ensureVisible(refresh);
      await t.pumpAndSettle();
      expect(t.getSemantics(refresh).getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      expect(reader.requests, 0);
      await t.pumpWidget(const SizedBox.shrink());
    }, variant: ios);
  }

  for (final (lang, appearance) in [('en', AppThemeChoice.dark), ('de', AppThemeChoice.light)]) {
    testWidgets('Apple body stats import, refresh and refused off at 200% $lang', (t) async {
      await profileDb(t);
      await t.runAsync(loadFonts);
      SharedPreferences.setMockInitialValues({Prefs.setup21: 'profile'});
      await Prefs.reload();
      final reader = _ProfileReader();
      final app = _ProfileApp(reader)..user = null;
      await _mount(t, app, setupComplete: false, language: lang, appearance: appearance,
          size: const Size(320, 568), scale: 2);
      final l = AppLocalizations.of(t.element(find.byType(RelaySetup)))!;
      final action = find.text(l.workoutImportFromStore('Apple Health'));
      final refresh = find.text(l.relayProfileRefresh);
      final toggle = find.widgetWithText(SetRow, l.relayProfilePeriodic);
      final switchNode = find.semantics.byLabel(l.relayProfilePeriodic);
      Future<void> refuseOff(String screen) async {
        await Scrollable.ensureVisible(t.element(toggle), alignment: .95);
        await t.pumpAndSettle();
        expect(t.getSize(toggle).height, greaterThanOrEqualTo(44));
        final node = switchNode.evaluate().single;
        expect(node.flagsCollection.isToggled, Tristate.isTrue);
        expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
        final store = SharedPreferencesStorePlatform.instance;
        SharedPreferencesStorePlatform.instance =
            FailingPreferencesStore(store, key: 'apple_profile_sync_enabled');
        try {
          await t.tap(toggle);
          await settleProfile(t);
          visibleFeedback(t, find.text(l.relayProfileStopFailed));
          expect(toggle.hitTestable(), findsOneWidget);
          expect(switchNode.evaluate().single.flagsCollection.isToggled, Tristate.isTrue);
          expect(app.appleProfileSyncEnabled, isTrue);
          expect(await app.refreshProfileFromAppleHealthIfDue(force: true), isFalse);
          await _setupFrame(t, '$screen-refused-$lang');
          t.semantics.tap(switchNode);
          await settleProfile(t);
          expect(find.text(l.relayProfileStopFailed), findsNothing);
          expect(app.appleProfileSyncEnabled, isFalse);
          expect(switchNode.evaluate().single.flagsCollection.isToggled, Tristate.isFalse);
        } finally {
          SharedPreferencesStorePlatform.instance = store;
        }
      }

      expect(reader.requests, 0);
      expect(action, findsOneWidget);
      await _tap(t, find.text(l.profileEditProfile));
      await t.scrollUntilVisible(action, 120, scrollable: find.byType(Scrollable).first);
      await Scrollable.ensureVisible(t.element(action), alignment: .85);
      await t.pumpAndSettle();
      await _setupFrame(t, 'edit-import-$lang');
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(reader.requests, 0);
      await Scrollable.ensureVisible(t.element(action), alignment: .85);
      await t.pumpAndSettle();
      expect(t.getSize(find.widgetWithText(BigButton, l.workoutImportFromStore('Apple Health'))).height,
          greaterThanOrEqualTo(44));
      expect(t.getSemantics(action).getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      await _setupFrame(t, 'setup-import-$lang');
      await tapProfile(t, action);
      expect(reader.requests, 1);
      expect(app.saves, hasLength(1));
      expect(app.appleProfileSyncEnabled, isTrue);
      expect(app.healthRequests, 0);
      expect(app.healthSyncEnabled, isFalse);
      expect(find.textContaining('160 lb'), findsOneWidget);
      expect(find.textContaining('5 ft 10 in'), findsOneWidget);
      expect(find.textContaining(l.profileSetupSexFemale), findsOneWidget);
      expect(find.textContaining('34'), findsOneWidget);
      expect(refresh, findsOneWidget);
      await Scrollable.ensureVisible(t.element(refresh), alignment: .95);
      await t.pumpAndSettle();
      await _setupFrame(t, 'setup-values-$lang');
      await refuseOff('setup');
      expect(reader.requests, 1);
      await _tap(t, find.textContaining(l.settingsUnitsMetric));
      expect(find.textContaining('72.5 kg'), findsOneWidget);
      expect(find.textContaining('177.8 cm'), findsOneWidget);
      await _tap(t, find.text(l.profileEditProfile));
      expect(find.byType(ProfileSetupView), findsOneWidget);
      await t.scrollUntilVisible(refresh, 120, scrollable: find.byType(Scrollable).first);
      reader.next = const HealthProfileSnapshot(weightKg: 68.5);
      await tapProfile(t, refresh);
      expect(reader.requests, 2);
      expect(app.saves.last, {'weight_kg': 68.5});
      visibleFeedback(t, find.text(l.settingsImportUpdated(lang == 'en' ? 'weight' : 'Gewicht', 'Apple Health')));
      await _setupFrame(t, 'edit-refresh-$lang');
      await refuseOff('edit');
      await t.scrollUntilVisible(find.text('68.5'), 140, scrollable: find.byType(Scrollable).first);
      expect(find.text('177.8'), findsOneWidget);
      expect(reader.requests, 2);
      expect(app.saves, hasLength(2));
      expect(app.healthRequests, 0);
      await t.scrollUntilVisible(find.text(l.actionSave), 140, scrollable: find.byType(Scrollable).first);
      await _tap(t, find.text(l.actionSave));
      expect(app.saves, hasLength(2));
      expect(find.textContaining('68.5 kg'), findsOneWidget);
      await tapProfile(t, toggle);
      expect(app.appleProfileSyncEnabled, isTrue);
      expect(reader.requests, 2);
      await t.pumpWidget(const SizedBox.shrink());
    }, variant: ios);
  }

  testWidgets('Apple body stats Settings import preserves drafts, precision and explicit clears', (t) async {
    await profileDb(t);
    await t.runAsync(loadFonts);
    SharedPreferences.setMockInitialValues({'onboard.completed': true});
    await Prefs.reload();
    final reader = _ProfileReader()
      ..next = const HealthProfileSnapshot(heightCm: 177.8, weightKg: 71.4321, sex: 'f');
    final app = _ProfileApp(reader)..user = {'sex': 'm', 'age': 29};
    await _mount(t, app, size: const Size(390, 1600));
    await _tap(t, find.bySemanticsLabel('Settings'));
    await _tap(t, find.text('Edit profile'));
    await _tap(t, find.textContaining('Imperial'));
    final inputs = find.byType(TextField);
    await t.enterText(inputs.first, '39');
    await tapProfile(t, find.text('Import from Apple Health'));
    expect(app.saves, hasLength(1));
    expect(app.user!['age'], 29);
    expect(app.user!['sex'], 'f');
    expect(t.widgetList<TextField>(inputs).map((f) => f.controller!.text),
        ['39', '5', '10', '157.48']);
    await t.enterText(inputs.last, '148,2');
    reader.next = const HealthProfileSnapshot(heightCm: 180);
    await tapProfile(t, find.text('Refresh from Apple Health'));
    expect(find.text('148,2'), findsOneWidget);
    await _tap(t, find.textContaining('Metric'));
    expect(find.text('180'), findsOneWidget);
    await t.enterText(inputs.last, '');
    await _tap(t, find.text('Save'));
    expect(app.saves, hasLength(3));
    expect(app.saves.last, {'age': 39, 'weight_kg': null});
    expect(app.user!['height_cm'], 180);
    expect(app.user!['weight_kg'], isNull);
    expect(app.healthRequests, 0);
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  testWidgets('Apple body stats denied, empty, unavailable read and retry leave setup optional', (t) async {
    await t.runAsync(loadFonts);
    _supportedHealth(t);
    SharedPreferences.setMockInitialValues({Prefs.setup21: 'profile'});
    await Prefs.reload();
    final reader = _ProfileReader()..allowed = false;
    final app = _ProfileApp(reader)..user = null;
    await _mount(t, app, setupComplete: false, scale: 2, size: const Size(320, 568));
    final l = AppLocalizations.of(t.element(find.byType(RelaySetup)))!;
    final action = find.text(l.workoutImportFromStore('Apple Health'));
    await _tap(t, action);
    visibleFeedback(t, find.text(l.settingsImportNoPermission('Apple Health')));
    reader
      ..allowed = true
      ..next = const HealthProfileSnapshot();
    await _tap(t, action);
    visibleFeedback(t, find.text(l.relayProfileEmpty));
    reader.locked = true;
    await _tap(t, action);
    visibleFeedback(t, find.text(l.relayProfileReadFailed));
    expect(app.saves, isEmpty);
    expect(app.appleProfileSyncEnabled, isFalse);
    expect(app.healthRequests, 0);
    await _tap(t, find.text(l.profileEditProfile));
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await _tap(t, find.text(l.actionContinue));
    expect(Prefs.setupProgress, 'health');
    await _tap(t, find.text(l.relaySetupSkip));
    expect(Prefs.setupProgress, 'done');
    expect(reader.requests, 3);
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  testWidgets('Apple body stats committed before preference refusal appear without resaving', (t) async {
    await profileDb(t);
    await t.runAsync(loadFonts);
    SharedPreferences.setMockInitialValues({Prefs.setup21: 'profile'});
    await Prefs.reload();
    final store = SharedPreferencesStorePlatform.instance;
    SharedPreferencesStorePlatform.instance = FailingPreferencesStore(store, key: 'apple_profile_sync_enabled');
    addTearDown(() => SharedPreferencesStorePlatform.instance = store);
    final reader = _ProfileReader()..next = const HealthProfileSnapshot(ageYears: 38);
    final app = _ProfileApp(reader)..user = {'sex': 'f'};
    await _mount(t, app, setupComplete: false, size: const Size(390, 1550));
    await _tap(t, find.text('Edit profile'));
    final l = AppLocalizations.of(t.element(find.byType(ProfileSetupView)))!;
    final action = find.text(l.workoutImportFromStore('Apple Health'));
    await tapProfile(t, action);
    visibleFeedback(t, find.textContaining(l.napAutoLogSaveFailed));
    expect(find.text('38'), findsOneWidget);
    expect(app.saves.single, {'age': 38});
    expect(app.appleProfileSyncEnabled, isFalse);
    await tapProfile(t, action);
    visibleFeedback(t, find.text(l.settingsImportNoChange('age')));
    expect(app.appleProfileSyncEnabled, isTrue);
    expect(app.saves, hasLength(1));
    await t.enterText(find.byType(TextField).first, '');
    await _tap(t, find.text(l.actionSave));
    expect(app.saves.last, {'age': null});
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  testWidgets('Apple body stats controls are absent on other stores', (t) async {
    SharedPreferences.setMockInitialValues({Prefs.setup21: 'profile'});
    await Prefs.reload();
    final reader = _ProfileReader();
    await _mount(t, _ProfileApp(reader)..apple = false, setupComplete: false);
    expect(find.textContaining('Apple Health'), findsNothing);
    await _tap(t, find.text('Edit profile'));
    expect(find.textContaining('Apple Health'), findsNothing);
    expect(reader.requests, 0);
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  testWidgets('Apple profile refresh resumes independently of sharing and stops on withdrawal', (t) async {
    const db = 'relay_profile_resume.db';
    await t.runAsync(() => deriveDbSetUp(db));
    addTearDown(() => deriveDbTearDown(db));
    SharedPreferences.setMockInitialValues({'onboard.completed': true});
    await Prefs.reload();
    final app = _UpgradeApp();
    expect(await t.runAsync(() => app.setAppleProfileSyncEnabled(true)), isTrue);
    await _mount(t, app, setupComplete: false, inactive: true);
    expect(app.profileResumes, 0);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pumpAndSettle();
    expect(app.profileResumes, 1);
    expect(app.healthResumes, 0);
    expect(await t.runAsync(() => app.setAppleProfileSyncEnabled(false)), isTrue);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pumpAndSettle();
    expect(app.profileResumes, 1);
    expect(app.healthRequests, 0);
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  testWidgets('2.1 background upgrade runs session work without setup or HRV prompts', (t) async {
    SharedPreferences.setMockInitialValues({
      'onboard.completed': true,
      kHealthSyncPref: true,
      'health_rmssd_from_ms': 12345,
    });
    await Prefs.reload();
    final app = _UpgradeApp()
      ..paired = PairedDevice('primary', 'A')
      ..healthSyncEnabled = true
      ..healthOptional = {HealthPermType.rmssd};
    await _mount(t, app, setupComplete: false, inactive: true);
    expect(find.byType(RelaySetup, skipOffstage: false), findsNothing);
    expect(app.sessions, greaterThan(0));
    expect((await Prefs.readStored())[Prefs.setup21], isNull);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pumpAndSettle();
    expect(find.byType(RelaySetup), findsOneWidget);
    expect(app.healthResumes, 1);
    await _tap(t, find.text('Skip setup'));
    expect(app.automaticPrompts, 0);
    expect(app.healthRequests, 0);
    expect((await Prefs.readStored())['health_rmssd_from_ms'], 12345);
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  for (final locale in AppLocalizations.supportedLocales) {
    testWidgets('setup shows all eleven measurements and respects Blood Oxygen opt-out: $locale', (t) async {
      _supportedHealth(t);
      SharedPreferences.setMockInitialValues({Prefs.setup21: 'health'});
      await Prefs.reload();
      final app = _App()..paired = PairedDevice('primary', 'A', generation: 'gen5');
      await _mount(t, app, setupComplete: false, scale: 2, size: const Size(320, 568),
          language: locale.languageCode);
      final l = AppLocalizations.of(t.element(find.byType(RelaySetup)))!;
      expect(l.localeName, locale.languageCode);
      for (final type in HealthPermType.values) {
        final row = find.byKey(ValueKey(type));
        if (type == HealthPermType.workout || type == HealthPermType.weight) {
          expect(row, findsNothing);
        } else {
          expect(_checked(t, type), isTrue, reason: type.key);
          expect(t.widget<Semantics>(row).properties.enabled, isTrue);
        }
      }
      expect(find.text(l.relayHealthCount(11)), findsOneWidget);
      await _tap(t, find.text(l.appleOxygenTitle));
      await _tap(t, find.byType(BackButton));
      await _tap(t, find.text(l.actionContinue));
      expect(_checked(t, HealthPermType.oxygenSaturation), isFalse);
      await _tap(t, find.text(l.relayHealthReview));
      final dialog = find.byType(AlertDialog);
      expect(find.descendant(of: dialog, matching: find.textContaining(l.appleOxygenTitle)), findsNothing);
      expect(app.healthRequests, 0);
      expect(app.oxygen.sharing, isFalse);
      await _tap(t, find.text(l.activityConfirm));
      expect(app.healthRequests, 1);
      expect(app.healthCore, appleCoreTypes);
      expect(app.healthOptional, appleOptionalPrefs.keys.toSet());
      expect(app.oxygen.sharing, isFalse);
      expect((await Prefs.readStored())[oxygenSharingKey], isNull);
      await t.pumpWidget(const SizedBox.shrink());
    }, variant: ios);
  }

  for (final gen4 in [false, true]) {
    testWidgets('setup disables Blood Oxygen without Gen5, gen4: $gen4', (t) async {
      _supportedHealth(t);
      SharedPreferences.setMockInitialValues({Prefs.setup21: 'health'});
      await Prefs.reload();
      final app = _App();
      if (gen4) app.paired = PairedDevice('old', 'B', generation: 'gen4');
      await _mount(t, app, setupComplete: false);
      final l = AppLocalizations.of(t.element(find.byType(RelaySetup)))!;
      const oxygen = HealthPermType.oxygenSaturation;
      final row = find.byKey(const ValueKey(oxygen));
      expect(find.text(l.strapOxygenPair), findsOneWidget);
      expect(t.widget<Semantics>(row).properties.enabled, isFalse);
      await _tap(t, row);
      expect(_checked(t, oxygen), isFalse);
      expect(find.text('10 selected'), findsOneWidget);
      if (gen4) {
        await _confirmSharing(t);
        expect(app.healthCore, appleCoreTypes);
        expect(app.healthOptional, appleOptionalPrefs.keys.toSet());
        expect(app.oxygen.sharing, isFalse);
        expect(app.healthRequests, 1);
      } else {
        await _tap(t, find.text('Steps'));
        await _tap(t, find.byType(BackButton));
        await _tap(t, find.byType(BackButton));
        app.paired = PairedDevice('primary', 'A', generation: 'gen5');
        await _tap(t, find.text('Continue'));
        await _tap(t, find.text('Continue'));
        expect(t.widget<Semantics>(row).properties.enabled, isTrue);
        expect(_checked(t, oxygen), isTrue);
        expect(_checked(t, HealthPermType.steps), isFalse);
        expect(find.text(l.strapOxygenPair), findsNothing);
        await _tap(t, find.text('Review and share'));
        expect(find.descendant(of: find.byType(AlertDialog), matching: find.textContaining(l.appleOxygenTitle)), findsOneWidget);
        await _tap(t, find.text('Cancel'));
        expect(app.healthRequests, 0);
        expect(app.oxygen.sharing, isFalse);
      }
      await t.pumpWidget(const SizedBox.shrink());
    }, variant: ios);
  }

  testWidgets('2.1 HRV alone is opt-in and leaves unrelated sharing off', (t) async {
    _supportedHealth(t);
    SharedPreferences.setMockInitialValues({Prefs.setup21: 'health'});
    await Prefs.reload();
    final app = _App();
    await _mount(t, app, setupComplete: false);
    for (final type in {...appleCoreTypes, ...appleOptionalPrefs.keys}) {
      expect(_checked(t, type), isTrue);
      if (type != HealthPermType.rmssd) await _tap(t, find.byKey(ValueKey(type)));
    }
    expect(app.healthRequests, 0);
    expect((await Prefs.readStored())['health_rmssd_from_ms'], isNull);
    await _confirmSharing(t);
    expect(app.healthRequests, 1);
    expect(app.healthCore, isEmpty);
    expect(app.healthOptional, {HealthPermType.rmssd});
    final stored = await Prefs.readStored();
    expect(stored['health_rmssd_from_ms'], greaterThan(0));
    expect(stored['health_hrv_from_ms'], isNull);
    expect(stored['health_share_active_energy'], isNull);
    expect(stored['health_share_wrist_temperature'], isNull);
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  testWidgets('fresh optional draft only writes when confirmed, never on a back trip', (t) async {
    await t.runAsync(loadFonts);
    _supportedHealth(t);
    SharedPreferences.setMockInitialValues({Prefs.setup21: 'health'});
    await Prefs.reload();
    final app = _App();
    await _mount(t, app, setupComplete: false);
    expect(find.text('10 selected'), findsOneWidget);
    expect(appleOptionalPrefs.keys.every((type) => _checked(t, type)), isTrue);
    expect(appleCoreTypes.every((type) => _checked(t, type)), isTrue);
    await _tap(t, find.byKey(const ValueKey(HealthPermType.activeEnergy)));
    await _tap(t, find.byType(BackButton));
    await _tap(t, find.text('Continue'));
    await _tap(t, find.text('Review and share'));
    expect(find.textContaining('Past days and nights'), findsOneWidget);
    final dialog = find.byType(AlertDialog);
    expect(find.descendant(of: dialog, matching: find.textContaining('Active Energy')), findsNothing);
    expect(find.descendant(of: dialog, matching: find.textContaining('Resting Energy')), findsOneWidget);
    await _setupFrame(t, '03-confirm');
    await _tap(t, find.text('Cancel'));
    expect(app.healthSyncEnabled, isFalse);
    expect(_checked(t, HealthPermType.activeEnergy), isFalse);
    expect((await Prefs.readStored()).keys.where((key) => key.startsWith('health')), isEmpty);
    expect(app.healthRequests, 0);
    await _confirmSharing(t);
    expect(app.healthRequests, 1);
    final stored = await Prefs.readStored();
    expect(appleCoreSelection(stored[Prefs.appleCoreTypes]), appleCoreTypes);
    expect(stored[kHealthSyncPref], isTrue);
    expect(stored['health_share_active_energy'], isNull);
    expect(stored['health_share_basal_energy'], isTrue);
    expect(stored['health_share_wrist_temperature'], isTrue);
    expect(stored['health_hrv_from_ms'], isPositive);
    expect(stored['health_rmssd_from_ms'], stored['health_hrv_from_ms']);
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  testWidgets('a refused setup save keeps the reviewed scope and requires another confirmation', (t) async {
    _supportedHealth(t);
    SharedPreferences.setMockInitialValues({Prefs.setup21: 'health'});
    final store = SharedPreferencesStorePlatform.instance;
    SharedPreferencesStorePlatform.instance = FailingPreferencesStore(store, key: kHealthSyncPref);
    addTearDown(() => SharedPreferencesStorePlatform.instance = store);
    await Prefs.reload();
    final app = _App();
    await _mount(t, app, setupComplete: false);
    await _tap(t, find.byKey(const ValueKey(HealthPermType.activeEnergy)));
    await _confirmSharing(t);
    expect(find.text('Could not save. Try again.'), findsOneWidget);
    expect(find.text('9 selected'), findsOneWidget);
    expect(_checked(t, HealthPermType.activeEnergy), isFalse);
    expect(app.healthRequests, 0);
    expect(app.healthSyncEnabled, isFalse);
    expect((await Prefs.readStored()).keys.where((key) => key.startsWith('health')), isEmpty);
    await _confirmSharing(t);
    expect(app.healthRequests, 1);
    expect(app.healthOptional, appleOptionalPrefs.keys.toSet().difference({HealthPermType.activeEnergy}));
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  for (final (language, appearance) in [('en', AppThemeChoice.dark), ('de', AppThemeChoice.light)]) {
    testWidgets('refused setup save reveals the error and Review at 200%: $language', (t) async {
      await t.runAsync(loadFonts);
      _supportedHealth(t);
      SharedPreferences.setMockInitialValues({Prefs.setup21: 'health'});
      final store = SharedPreferencesStorePlatform.instance;
      SharedPreferencesStorePlatform.instance = FailingPreferencesStore(store, key: kHealthSyncPref);
      addTearDown(() => SharedPreferencesStorePlatform.instance = store);
      await Prefs.reload();
      final app = _App()..paired = PairedDevice('primary', 'A', generation: 'gen5');
      await _mount(t, app, setupComplete: false, size: const Size(320, 568),
          scale: 2, language: language, appearance: appearance);
      final l = AppLocalizations.of(t.element(find.byType(RelaySetup)))!;
      final review = find.text(l.relayHealthReview);
      final error = find.text(l.wellnessCouldNotSave);
      await _tap(t, find.text(l.appleOxygenTitle));
      await Scrollable.ensureVisible(t.element(review), alignment: .90);
      await t.pumpAndSettle();
      await t.tap(review);
      await t.pumpAndSettle();
      await _tap(t, find.text(l.activityConfirm));

      final viewport = t.getRect(find.ancestor(of: error, matching: find.byType(SingleChildScrollView)));
      final button = find.ancestor(of: review, matching: find.byType(BigButton));
      for (final target in [error, button]) {
        final bounds = t.getRect(target);
        expect(viewport.intersect(bounds), bounds, reason: '$target inside $viewport');
        expect(target.hitTestable(), findsOneWidget);
      }
      await _setupFrame(t, '03-refused-$language');
      expect(_checked(t, HealthPermType.oxygenSaturation), isFalse);
      expect(find.text(l.relayHealthCount(10)), findsOneWidget);
      expect(app.healthSyncEnabled, isFalse);
      expect(app.oxygen.sharing, isFalse);
      expect(app.healthRequests, 0);
      expect((await Prefs.readStored()).keys.where((key) => key.startsWith('health')), isEmpty);

      await t.tap(review);
      await t.pumpAndSettle();
      final dialog = find.byType(AlertDialog);
      expect(dialog, findsOneWidget);
      expect(find.descendant(of: dialog, matching: find.textContaining(l.appleOxygenTitle)), findsNothing);
      expect(app.healthSyncEnabled, isFalse);
      expect(app.healthRequests, 0);
      await _tap(t, find.text(l.activityConfirm));
      expect(error, findsNothing);
      expect(app.healthRequests, 1);
      expect(app.healthSyncEnabled, isTrue);
      expect(app.healthCore, appleCoreTypes);
      expect(app.healthOptional, appleOptionalPrefs.keys.toSet());
      expect(app.oxygen.sharing, isFalse);
      expect((await Prefs.readStored())[oxygenSharingKey], isNull);
      await t.pumpWidget(const SizedBox.shrink());
    }, variant: ios);
  }

  for (final prior in [
    {kHealthSyncPref: false},
    {'health_hrv_from_ms': 0},
    {'health_share_active_energy': false},
    {oxygenSharingKey: 0},
  ]) {
    testWidgets('explicit off leaves draft empty: ${prior.keys.single}', (t) async {
      _supportedHealth(t);
      SharedPreferences.setMockInitialValues({Prefs.setup21: 'health', ...prior});
      await Prefs.reload();
      final app = _App()..paired = PairedDevice('primary', 'A', generation: 'gen5');
      await _mount(t, app, setupComplete: false);
      expect(_checked(t, HealthPermType.oxygenSaturation), isFalse);
      expect(appleCoreTypes.any((type) => _checked(t, type)), isFalse);
      expect(appleOptionalPrefs.keys.any((type) => _checked(t, type)), isFalse);
      await _tap(t, find.text('Skip setup'));
      expect(app.healthRequests, 0);
      expect(app.healthSyncEnabled, isFalse);
      final stored = await Prefs.readStored();
      expect(stored[prior.keys.single], prior.values.single);
      expect(stored[Prefs.appleCoreTypes], isNull);
      await t.pumpWidget(const SizedBox.shrink());
    }, variant: ios);
  }

  testWidgets('setup defaults depend on support, not profile or prior OS decisions', (t) async {
    _supportedHealth(t, statuses: {
      'sleep': 'unsupported',
      'oxygen_saturation': 'unsupported',
      'active_energy': 'unknown',
      'basal_energy': 'denied',
      'hrv': 'authorized',
      'rmssd': 'unknown',
    });
    SharedPreferences.setMockInitialValues({Prefs.setup21: 'health', 'local_profile_json': '{}'});
    await Prefs.reload();
    final app = _App()..paired = PairedDevice('primary', 'A', generation: 'gen5');
    await _mount(t, app, setupComplete: false);
    expect(find.byKey(const ValueKey(HealthPermType.rmssd)), findsNothing);
    expect(find.byKey(const ValueKey(HealthPermType.sleep)), findsNothing);
    expect(_checked(t, HealthPermType.oxygenSaturation), isFalse);
    expect(_checked(t, HealthPermType.activeEnergy), isTrue);
    expect(_checked(t, HealthPermType.basalEnergy), isTrue);
    expect(_checked(t, HealthPermType.hrv), isTrue);
    expect(_checked(t, HealthPermType.wristTemperature), isTrue);
    await _confirmSharing(t);
    expect(app.healthCore, appleCoreTypes.difference({HealthPermType.sleep}));
    expect(app.healthOptional, appleOptionalPrefs.keys.toSet().difference({HealthPermType.rmssd}));
    expect(app.healthRequests, 1);
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  testWidgets('2.1 refused completion stays on screen until acknowledged', (t) async {
    SharedPreferences.setMockInitialValues({'onboard.completed': true});
    final store = SharedPreferencesStorePlatform.instance;
    SharedPreferencesStorePlatform.instance = FailingPreferencesStore(store, key: Prefs.setup21);
    addTearDown(() => SharedPreferencesStorePlatform.instance = store);
    await Prefs.reload();
    await _mount(t, _App(), setupComplete: false);
    await _tap(t, find.text('Skip setup'));
    expect(find.text('Could not save. Try again.'), findsOneWidget);
    expect(find.byType(BevelDashboard), findsNothing);
    await _tap(t, find.text('Skip setup'));
    expect(find.byType(BevelDashboard), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  testWidgets('2.1 only requests explicitly checked sharing and permits denial', (t) async {
    _supportedHealth(t, rmssd: false);
    SharedPreferences.setMockInitialValues({Prefs.setup21: 'health'});
    await Prefs.reload();
    final app = _App();
    await _mount(t, app, setupComplete: false);
    expect(find.byKey(const ValueKey(HealthPermType.rmssd)), findsNothing);
    for (final type in {...appleCoreTypes, ...appleOptionalPrefs.keys}.difference({HealthPermType.rmssd})) {
      expect(_checked(t, type), isTrue);
      await _tap(t, find.byKey(ValueKey(type)));
    }
    expect(appleCoreTypes.any((type) => _checked(t, type)), isFalse);
    await _tap(t, find.text('Steps'));
    expect(app.healthRequests, 0);
    expect(app.healthSyncEnabled, isFalse);
    await _confirmSharing(t);
    expect(app.healthRequests, 1);
    expect(app.healthCore, {HealthPermType.steps});
    expect(app.healthOptional, isEmpty);
    expect(find.textContaining('No confirmed write access'), findsOneWidget);
    await _tap(t, find.text('Continue'));
    await _tap(t, find.text('Done'));
    expect(app.healthRequests, 1);
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  testWidgets('2.1 unavailable Health can be passed without making a request', (t) async {
    SharedPreferences.setMockInitialValues({Prefs.setup21: 'health'});
    await Prefs.reload();
    final app = _App()..healthState = HealthLinkState.unsupported;
    await _mount(t, app, setupComplete: false);
    expect(find.byType(AppleSharingPicker), findsNothing);
    await _tap(t, find.text('Continue'));
    expect(find.byType(BackgroundSyncRow), findsOneWidget);
    await _tap(t, find.byType(BackButton));
    expect(find.textContaining('no health store'), findsOneWidget);
    expect(app.healthRequests, 0);
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  testWidgets('2.1 legacy review can remove Steps alone then save SDNN only', (t) async {
    await t.runAsync(loadFonts);
    SharedPreferences.setMockInitialValues({
      'onboard.completed': true,
      Prefs.setup21: 'health',
      kHealthSyncPref: true,
      'health_hrv_from_ms': 12345,
    });
    await Prefs.reload();
    final app = _PermissionsApp()
      ..healthSyncEnabled = true
      ..healthOptional = {HealthPermType.hrv}
      ..healthPermissions = {
        'steps': HealthWriteAuth.authorized,
        'hrv': HealthWriteAuth.authorized,
      };
    await _mount(t, app, setupComplete: false);
    await _tap(t, find.text('Review permissions'));
    await _discloseHealth(t);
    final steps = find.byKey(const ValueKey(HealthPermType.steps));
    expect(_checked(t, HealthPermType.steps), isTrue);
    expect(Prefs.appleCoreChoice, isNull);
    await _setupFrame(t, '09-legacy');
    await _tap(t, steps);
    await _tap(t, find.text('Save'));
    await Prefs.reload();
    expect(app.healthCore, appleCoreTypes.difference({HealthPermType.steps}));
    expect(app.healthPermissions, {'hrv': HealthWriteAuth.authorized});
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await _tap(t, find.text('Review permissions'));
    await _discloseHealth(t);
    expect(_checked(t, HealthPermType.steps), isFalse);
    for (final type in appleCoreTypes.difference({HealthPermType.steps})) {
      expect(_checked(t, type), isTrue);
      await _tap(t, find.byKey(ValueKey(type)));
    }
    await _tap(t, find.text('Save'));
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await Prefs.reload();
    expect(Prefs.appleCoreChoice, '');
    expect(app.healthCore, isEmpty);
    expect(app.healthSyncEnabled, isTrue);
    expect((await Prefs.readStored())['health_hrv_from_ms'], 12345);
    expect(find.textContaining('HRV (SDNN): Allowed'), findsOneWidget);
    expect(app.healthRequests, 0);
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  testWidgets('2.1 collapsed removal survives Back and keeps SDNN after Save and Done', (t) async {
    await t.runAsync(loadFonts);
    SharedPreferences.setMockInitialValues({
      Prefs.setup21: 'health',
      Prefs.appleCoreTypes: 'steps',
      kHealthSyncPref: true,
      'health_hrv_from_ms': 12345,
    });
    await Prefs.reload();
    final app = _PermissionsApp()
      ..healthSyncEnabled = true
      ..healthOptional = {HealthPermType.hrv}
      ..healthPermissions = {
        'steps': HealthWriteAuth.authorized,
        'hrv': HealthWriteAuth.authorized,
      };
    await _mount(t, app, setupComplete: false, size: const Size(390, 844));
    await _tap(t, find.text('Review permissions'));
    await _setupFrame(t, '07-collapsed');
    expect(find.text('Request permissions'), findsNothing);
    await _discloseHealth(t);
    final steps = find.byKey(const ValueKey(HealthPermType.steps));
    expect(_checked(t, HealthPermType.steps), isTrue);
    await _tap(t, steps);
    expect(_checked(t, HealthPermType.steps), isFalse);
    await _tap(t, find.text('Measurements'));
    expect(steps, findsNothing);
    expect(find.text('Changes not saved yet'), findsOneWidget);
    expect(find.text('Steps will keep syncing until you save.'), findsOneWidget);
    expect(find.text('Save').hitTestable(), findsOneWidget);
    await _setupFrame(t, '07-removal');
    await _tap(t, find.bySemanticsLabel('Back'));
    expect(find.text('Discard changes'), findsOneWidget);
    await _setupFrame(t, '07-back');
    await _tap(t, find.text('Keep editing'));
    await t.flingFrom(const Offset(120, 280), const Offset(180, 0), 850);
    await t.pumpAndSettle();
    expect(find.text('Discard changes'), findsOneWidget);
    await _tap(t, find.text('Keep editing'));
    expect((await Prefs.readStored())[Prefs.appleCoreTypes], 'steps');
    final picker = find.byType(AppleSharingPicker);
    final action = find.descendant(of: picker, matching: find.byType(BigButton));
    await Scrollable.ensureVisible(t.element(action), alignment: .72);
    await t.pumpAndSettle();
    await _setupFrame(t, '07-pending');
    expect(t.widget<BigButton>(action).onTap, isNotNull);
    expect(t.widget<BigButton>(action).label, 'Save');
    await t.tap(action);
    await t.pumpAndSettle();
    expect(find.text('Saved'), findsNothing);
    expect(action, findsNothing);
    await _setupFrame(t, '08-saved');
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.textContaining('Steps: Allowed'), findsNothing);
    expect(find.textContaining('HRV (SDNN): Allowed'), findsOneWidget);
    await _tap(t, find.text('Review permissions'));
    await _discloseHealth(t);
    expect(_checked(t, HealthPermType.steps), isFalse);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await _tap(t, find.text('Continue'));
    await _tap(t, find.text('Done'));
    expect(find.byType(BevelDashboard), findsOneWidget);
    expect(app.healthRequests, 0);
    await Prefs.reload();
    expect(app.healthCore, isEmpty);
    expect(app.healthOptional, {HealthPermType.hrv});
    final stored = await Prefs.readStored();
    expect(stored[Prefs.appleCoreTypes], '');
    expect(stored[kHealthSyncPref], isTrue);
    expect(stored['health_hrv_from_ms'], 12345);
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  testWidgets('setup restores a saved core-only scope when review turns sharing off', (t) async {
    _supportedHealth(t);
    SharedPreferences.setMockInitialValues({
      Prefs.setup21: 'health',
      Prefs.appleCoreTypes: 'steps',
      kHealthSyncPref: true,
    });
    await Prefs.reload();
    final app = _PermissionsApp()..healthSyncEnabled = true;
    await _mount(t, app, setupComplete: false);
    await _tap(t, find.text('Review permissions'));
    await _tap(t, find.byType(Switch));
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.text('1 selected'), findsOneWidget);
    expect(_checked(t, HealthPermType.steps), isTrue);
    expect(app.healthSyncEnabled, isFalse);
    expect(app.healthRequests, 0);
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  testWidgets('2.1 system Back can discard a draft and master Off needs no draft decision', (t) async {
    SharedPreferences.setMockInitialValues({
      Prefs.setup21: 'health',
      Prefs.appleCoreTypes: 'steps',
      kHealthSyncPref: true,
      'health_hrv_from_ms': 12345,
    });
    await Prefs.reload();
    final app = _PermissionsApp()
      ..healthSyncEnabled = true
      ..healthOptional = {HealthPermType.hrv};
    await _mount(t, app, setupComplete: false, size: const Size(320, 568), scale: 2);
    Future<void> removeSteps() async {
      await _tap(t, find.text('Review permissions'));
      await _discloseHealth(t);
      expect(_checked(t, HealthPermType.steps), isTrue);
      await _tap(t, find.byKey(const ValueKey(HealthPermType.steps)));
    }
    await removeSteps();
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await _tap(t, find.text('Discard changes'));
    expect(app.healthCore, {HealthPermType.steps});
    await removeSteps();
    await _tap(t, find.byType(Switch));
    expect(app.healthSyncEnabled, isFalse);
    expect(find.text('Changes not saved yet'), findsNothing);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('Review permissions'), findsOneWidget);
    expect(app.healthRequests, 0);
    final stored = await Prefs.readStored();
    expect(stored[kHealthSyncPref], isFalse);
    expect(stored[Prefs.appleCoreTypes], 'steps');
    expect(stored['health_hrv_from_ms'], 12345);
  }, variant: ios);

  testWidgets('2.1 shows actual partial grants without requesting or resetting them', (t) async {
    SharedPreferences.setMockInitialValues({
      Prefs.setup21: 'health',
      Prefs.appleCoreTypes: 'steps,sleep',
      'health_sync': true,
    });
    await Prefs.reload();
    final app = _PermissionsApp()
      ..healthSyncEnabled = true
      ..healthPermissions = {
        'steps': HealthWriteAuth.authorized,
        'sleep': HealthWriteAuth.denied,
      };
    await _mount(t, app, setupComplete: false);
    expect(find.textContaining('Steps: Allowed'), findsOneWidget);
    expect(find.textContaining('Sleep: Denied'), findsOneWidget);
    await _tap(t, find.text('Continue'));
    await _tap(t, find.text('Done'));
    expect(app.healthRequests, 0);
    expect(app.healthSyncEnabled, isTrue);
    expect((await Prefs.readStored())[Prefs.appleCoreTypes], 'steps,sleep');
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  testWidgets(
    'dashboard settings ask only after a tap and keep energy off by default',
    (t) async {
      SharedPreferences.setMockInitialValues({'onboard.completed': true});
      await Prefs.reload();
      final app = _App()..paired = PairedDevice('primary', 'A');
      await _mount(t, app, scale: 1.6);
      await _tap(t, find.bySemanticsLabel('Settings'));
      Future<void> open(String name) async {
        await t.scrollUntilVisible(
          find.text(name),
          180,
          scrollable: find.byType(Scrollable).first,
        );
        await _tap(t, find.text(name));
      }

      await open('Apple Health');
      expect(find.byType(HealthStoreScreen), findsOneWidget);
      expect(app.healthRequests, 0);
      expect(find.text('Active Energy'), findsNothing);
      await _tap(t, find.byType(Switch));
      expect(app.healthRequests, 1);
      expect(app.healthOptional, isEmpty);
      await _discloseHealth(t);
      await open('Resting Energy');
      expect(app.healthRequests, 2);
      expect(app.healthOptional, {HealthPermType.basalEnergy});
      await t.pumpWidget(const SizedBox.shrink());
    },
    variant: ios,
  );

  for (final (language, scale, size, clockFormat) in const [
    ('en', 1.0, Size(320, 568), ClockFormat.h24),
    ('en', 2.0, Size(320, 568), ClockFormat.h24),
    ('de', 1.0, Size(320, 568), ClockFormat.h24),
    ('de', 2.0, Size(320, 568), ClockFormat.h24),
    ('de', 2.0, Size(375, 568), ClockFormat.h24),
    ('en', 1.0, Size(393, 852), ClockFormat.h24),
    ('en', 2.0, Size(320, 568), ClockFormat.h12),
  ]) {
    testWidgets(
      '$language $scale $size $clockFormat Glass shows the updating night, not yesterday',
      (t) async {
        await t.runAsync(loadFonts);
        SharedPreferences.setMockInitialValues({'onboard.completed': true});
        await Prefs.reload();
        final app = _App()..paired = PairedDevice('primary', 'A');
        final repo = app.repo! as _Repo;
        repo.oxygen = 97;
        final prior = await repo.getToday();
        final today = todayLabel();
        final partial = <String, dynamic>{
          ...prior,
          'status': {
            'today_day': today,
            'overnight_day': repo.prior,
            'overnight_state': 'building',
            'showing_prior_overnight': true,
            'recovery_state': 'night_in_progress',
          },
          'sleep_provisional': {
            'duration_min': {'value': 326, 'confidence': .8},
            'provisional': true,
          },
          'sleep_rmssd_provisional': 46,
          'skin_temp_provisional': {'value': 1.2, 'dev_c': .3},
        };
        repo.morning = partial;
        await _mount(
          t,
          app,
          language: language,
          size: size,
          clockFormat: clockFormat,
          scale: scale,
        );
        BevelDashboard dashboard() => t.widget(find.byType(BevelDashboard));
        expect(dashboard().readings[BevelMetric.sleepMinutes], 326);
        expect(dashboard().wakeDay, today);
        expect(dashboard().isPrior, isFalse);
        expect(dashboard().sleepWindow, isNull);
        expect(dashboard().readings[BevelMetric.hrvMs], 46);
        expect(dashboard().readings[BevelMetric.restingBpm], isNull);
        expect(dashboard().readings[BevelMetric.experimentalOxygen], isNull);
        expect(dashboard().readings[BevelMetric.skinTempC], isNull);
        final l = AppLocalizations.of(t.element(find.byType(BevelDashboard)))!;
        final date = DateFormat.yMMMd(
          l.localeName,
        ).format(DateTime.parse(today));
        final header = '${l.healthSubOvernight} · $date · ${l.relayNightPreliminary}';
        expect(find.text(header), findsOneWidget);
        expect(find.text(l.relayNightNote), findsOneWidget);
        expect(find.text(l.relayNightPending), findsWidgets);
        final sleep = find.byKey(const ValueKey(BevelMetric.sleepMinutes));
        await t.ensureVisible(sleep);
        await t.pumpAndSettle();
        expect(t.getSemantics(sleep).label, contains(header));
        expect(
          t.getSemantics(sleep).label,
          contains(l.supplementHoursMinutesValue('5', '26')),
        );
        final wakeTime = clockFormat == ClockFormat.h12 ? '6:00 AM' : '06:00';
        expect(t.getSemantics(sleep).label, isNot(contains(wakeTime)));
        final history = await dashboard().loadHistory(
          BevelMetric.experimentalOxygen,
        );
        expect(history, isEmpty, reason: 'Imported oxygen is not strap data');

        final temperature = find.byKey(const ValueKey(BevelMetric.skinTempC));
        await Scrollable.ensureVisible(t.element(temperature), alignment: .55);
        await t.pumpAndSettle();
        final originalCenter = t.getCenter(temperature);
        final scroll = Scrollable.of(t.element(temperature)).position;
        final originalOffset = scroll.pixels;
        final slots = {
          for (final metric in [
            BevelMetric.hrvMs,
            BevelMetric.restingBpm,
            BevelMetric.sleepMinutes,
            BevelMetric.breathsPerMinute,
            BevelMetric.experimentalOxygen,
            BevelMetric.skinTempC,
          ])
            metric: t.getRect(find.byKey(ValueKey(metric))),
        };

        Future<void> checkTargets() async {
          expect(scroll.pixels, originalOffset);
          await t.tapAt(originalCenter);
          await t.pumpAndSettle();
          expect(find.text(l.readinessDetailHistoryTitle), findsOneWidget);
          expect(find.text(l.healthRowSkinTemp), findsOneWidget);
          await t.binding.handlePopRoute();
          await t.pumpAndSettle();
          for (final slot in slots.entries) {
            expect(
              t.getRect(find.byKey(ValueKey(slot.key))),
              slot.value,
              reason: slot.key.name,
            );
          }
        }

        Future<void> revise(Map<String, dynamic> snapshot) async {
          repo.morning = snapshot;
          app.insightsRevision.value++;
          await t.pumpAndSettle();
        }

        final midnight = localDayStartSec(today)!;
        final earlyWake = DateTime.parse('${today}T05:00');
        await revise({
          ...partial,
          'status': {
            ...partial['status'] as Map,
            'recovery_state': 'provisional',
          },
          'sleep_window_provisional': {
            'onset_ms': (midnight - 3600) * 1000,
            'offset_ms': earlyWake.millisecondsSinceEpoch.toDouble(),
          },
          'skin_temp_c_provisional': 32.4,
          'daily': {
            'resting_hr_provisional': {'value': 52, 'confidence': .8},
          },
          'resp_provisional': {
            'value': 14.3,
            'confidence': .5,
            'provisional': true,
          },
        });
        expect(dashboard().readings[BevelMetric.restingBpm], 52);
        expect(dashboard().readings[BevelMetric.breathsPerMinute], 14.3);
        expect(dashboard().readings[BevelMetric.skinTempC], 32.4);
        expect(dashboard().sleepWindow!.end, earlyWake);
        final earlyTime = clockFormat == ClockFormat.h12 ? '5:00 AM' : '05:00';
        expect(find.textContaining(earlyTime), findsOneWidget);
        final measured = '${NumberFormat('0.0', l.localeName).format(32.4)} °C';
        expect(find.text(measured), findsOneWidget);
        expect(t.getSemantics(temperature).label, contains(measured));
        expect(find.text(header), findsOneWidget);
        final rate = t
            .widget<Text>(find.textContaining(l.wearableUnitBrMin))
            .data!;
        expect(
          rate.replaceAll('\n', ' '),
          '${NumberFormat('0.0', l.localeName).format(14.3)} ${l.wearableUnitBrMin}',
        );
        _expectWholeWords(t, rate);
        await checkTargets();

        // A return to sleep can extend the night and withdraw a previous vital.
        await revise({
          ...partial,
          'sleep_provisional': {'duration_min': 390, 'provisional': true},
          'sleep_rmssd_provisional': null,
        });
        expect(dashboard().readings[BevelMetric.sleepMinutes], 390);
        expect(dashboard().readings[BevelMetric.restingBpm], isNull);
        expect(dashboard().readings[BevelMetric.hrvMs], isNull);
        expect(dashboard().sleepWindow, isNull);
        expect(dashboard().readings[BevelMetric.skinTempC], isNull);
        expect(find.textContaining(earlyTime), findsNothing);
        expect(find.text(measured), findsNothing);
        await checkTargets();

        await revise({
          ...partial,
          'status': {
            'today_day': today,
            'overnight_day': today,
            'overnight_state': 'ready',
            'recovery_state': 'final',
          },
          'sleep': {'duration_min': 365},
          'sleep_window': {
            'onset_ms': (midnight - 3600) * 1000,
            'offset_ms': (midnight + 6 * 3600) * 1000,
          },
          'daily': {'resting_hr': 54},
          'hrv': null,
          'sleep_rmssd': null,
          'spo2_percent': 98,
          'skin_temp_c': 32.6,
        });
        expect(find.text(header), findsNothing);
        expect(dashboard().readings[BevelMetric.sleepMinutes], 365);
        expect(dashboard().readings[BevelMetric.restingBpm], 54);
        expect(dashboard().readings[BevelMetric.hrvMs], isNull);
        expect(dashboard().readings[BevelMetric.experimentalOxygen], isNull);
        expect(dashboard().readings[BevelMetric.skinTempC], 32.6);
        expect(dayLabelOf(dashboard().sleepWindow!.end), today);
        expect(find.text('${l.healthSubLastNight} · $date'), findsOneWidget);
        await checkTargets();
        await t.ensureVisible(sleep);
        await t.pumpAndSettle();
        expect(t.getSemantics(sleep).label, isNot(contains(l.relayNightPreliminary)));
        expect(find.text(l.relayNightNote), findsNothing);
        expect(t.getSemantics(sleep).label, contains(wakeTime));
        await t.pumpWidget(const SizedBox.shrink());
      },
      variant: ios,
    );
  }

  testWidgets('open History tracks pending, withdrawn and final readings, not late replies', (t) async {
    SharedPreferences.setMockInitialValues({'onboard.completed': true});
    await Prefs.reload();
    final app = _App()..paired = PairedDevice('primary', 'A');
    final repo = app.repo! as _Repo;
    final today = todayLabel();
    final pending = {
      ...repo._priorNight(),
      'status': {
        ...repo._priorNight()['status'] as Map,
        'recovery_state': 'night_in_progress',
      },
    };
    repo.morning = pending;
    await _mount(t, app);
    final date = DateFormat.yMMMd('en').format(DateTime.parse(today));
    final prior = DateFormat.yMMMd('en').format(DateTime.parse(repo.prior));
    BevelDashboard home() => t.widget(find.byType(BevelDashboard, skipOffstage: false));
    expect(home().readings[BevelMetric.restingBpm], isNull);
    expect(home().readings[BevelMetric.hrvMs], isNull);
    expect(home().readings[BevelMetric.sleepMinutes], isNull);
    expect(home().sleepWindow, isNull);
    expect(find.textContaining('· Pending'), findsOneWidget);
    await _tap(t, find.byKey(const ValueKey(BevelMetric.restingBpm)));
    expect(find.text('Pending'), findsOneWidget);
    expect(find.text(date), findsOneWidget);
    expect(find.text(prior), findsOneWidget);
    expect(find.text('57 bpm'), findsOneWidget);
    Future<void> revise(Map<String, dynamic> data) async {
      repo.morning = data;
      app.insightsRevision.value++;
      await t.pumpAndSettle();
    }
    final partial = {
      ...pending,
      'daily': {'resting_hr_provisional': 52},
      'sleep_rmssd_provisional': 46,
    };
    await revise(partial);
    expect(find.text('$date · Preliminary'), findsOneWidget);
    expect(find.text('52 bpm'), findsOneWidget);
    expect(home().readings[BevelMetric.restingBpm], 52);
    expect(find.text('57 bpm'), findsOneWidget);
    expect(find.text('Readings may change as we confirm your sleep.'), findsOneWidget);
    await revise(pending);
    expect(find.text('52 bpm'), findsNothing);
    expect(find.text('Pending'), findsOneWidget);
    expect(home().readings[BevelMetric.restingBpm], isNull);
    final late = Completer<Map<String, dynamic>>();
    repo.heldMorning = late;
    app.insightsRevision.value++;
    await t.pump();
    repo.heldMorning = null;
    final ready = {
      'status': {'today_day': today, 'overnight_day': today, 'overnight_state': 'ready'},
      'sleep': {'duration_min': 366},
      'daily': {'resting_hr': 54},
    };
    await revise(ready);
    late.complete(partial);
    await t.pumpAndSettle();
    expect(find.text('54 bpm'), findsOneWidget);
    expect(find.text('52 bpm'), findsNothing);
    expect(find.textContaining('Preliminary'), findsNothing);
    expect(home().readings[BevelMetric.restingBpm], 54);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await revise(partial);
    await _tap(t, find.byKey(const ValueKey(BevelMetric.hrvMs)));
    expect(find.text('46 ms'), findsNWidgets(2));
    expect(find.text('$date · Preliminary'), findsOneWidget);
    await revise({...pending, 'sleep_rmssd_provisional': 0});
    expect(find.text('0 ms'), findsOneWidget);
    expect(home().readings[BevelMetric.hrvMs], 0);
    await revise(ready);
    expect(find.text('0 ms'), findsNothing);
    expect(find.text('Pending'), findsNothing);
    expect(find.text('No reading'), findsNWidgets(2));
    for (final wrongDay in [repo.prior, dayLabelBefore(today, -1)!]) {
      await revise({
        ...partial,
        'status': {...partial['status'] as Map, 'today_day': wrongDay},
      });
      expect(home().readings[BevelMetric.hrvMs], isNull);
      expect(find.text('46 ms'), findsOneWidget);
      expect(find.textContaining('Preliminary'), findsNothing);
    }
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await revise(pending);
    await _tap(t, find.byKey(const ValueKey(BevelMetric.breathsPerMinute)));
    expect(find.text('Pending'), findsOneWidget);
    await revise({
      ...pending,
      'resp_provisional': {'value': 15.2, 'confidence': .7, 'provisional': true},
    });
    expect(find.textContaining('15.2 '), findsOneWidget);
    expect(find.text('$date · Preliminary'), findsOneWidget);
    expect(home().readings[BevelMetric.breathsPerMinute], 15.2);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    final early = {
      ...pending,
      'status': {...pending['status'] as Map, 'recovery_state': 'provisional'},
      'skin_temp_provisional': {'dev_c': .3},
    };
    await revise({...early, 'skin_temp_c_provisional': 32.4});
    await _tap(t, find.byKey(const ValueKey(BevelMetric.skinTempC)));
    expect(find.text('$date · Preliminary'), findsOneWidget);
    expect(find.text('32.4 °C'), findsOneWidget);
    await revise({...early, 'skin_temp_c_provisional': 32});
    expect(find.text('32.0 °C'), findsOneWidget);
    expect(find.text('32.4 °C'), findsNothing);
    await revise(early);
    expect(find.text('Pending'), findsOneWidget);
    expect(find.text('32.0 °C'), findsNothing);
    expect(find.text('33.0 °C'), findsOneWidget);
    expect(home().readings[BevelMetric.skinTempC], isNull);
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  const oxygenExplanation = 'RelaySync uses data from your WHOOP 5.0 while you sleep. '
      'Incomplete nights may have no reading.';

  testWidgets('single oxygen row cannot inherit legacy display consent', (t) async {
    SharedPreferences.setMockInitialValues({
      'onboard.completed': true,
      'health_share_oxygen_saturation': true,
      'health_direct_oxygen_scope': 'legacy',
    });
    await Prefs.reload();
    final app = _App()..paired = PairedDevice('primary', 'A', generation: 'gen5');
    final repo = app.repo! as _Repo;
    repo.morning = {
      'status': {'today_day': todayLabel(), 'overnight_day': todayLabel(), 'overnight_state': 'ready'},
      'sleep': {'duration_min': 420},
      'spo2_percent': 97, 'spo2': {'value': 96},
    };
    await _mount(t, app, size: const Size(390, 844));
    expect(find.text('SpO₂'), findsOneWidget);
    expect(find.textContaining('97.0'), findsNothing);
    expect(find.textContaining('Oxygen signal'), findsNothing);
    await _tap(t, find.byKey(const ValueKey(BevelMetric.experimentalOxygen)));
    expect(find.text(oxygenExplanation), findsOneWidget);
    expect(find.text('Unverified estimate'), findsNothing);
    expect(find.textContaining('Nightly comparison'), findsNothing);
    expect(app.healthRequests, 0);
    expect(app.syncs, 0);
    await _setupFrame(t, 'oxygen-off');
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: ios);

  testWidgets(
    'Overnight SpO2 never borrows imported or prior percentages',
    (t) async {
      SharedPreferences.setMockInitialValues({'onboard.completed': true});
      await Prefs.reload();
      final app = _App()..paired = PairedDevice('primary', 'A');
      final repo = app.repo! as _Repo;
      final today = todayLabel();
      final ready = {
        'status': {
          'today_day': today,
          'overnight_day': today,
          'overnight_state': 'ready',
        },
        'sleep': {'duration_min': 420},
      };
      repo.oxygenHistory = {repo.prior: 97};
      repo.morning = {...ready, 'spo2_percent': 96};
      await _mount(t, app);
      await _tap(t, find.byKey(const ValueKey(BevelMetric.experimentalOxygen)));
      expect(find.text(oxygenExplanation), findsOneWidget);
      expect(find.textContaining('96.0'), findsNothing);
      expect(find.textContaining('97.0'), findsNothing);

      repo.morning = ready;
      app.insightsRevision.value++;
      await t.pumpAndSettle();
      expect(find.textContaining('96.0'), findsNothing);
      expect(find.textContaining('97.0'), findsNothing);

      final late = Completer<Map<String, dynamic>>();
      repo.heldMorning = late;
      app.insightsRevision.value++;
      await t.pump();
      repo.heldMorning = null;
      repo.morning = {...ready, 'spo2_percent': 98};
      app.insightsRevision.value++;
      await t.pumpAndSettle();
      late.complete({...ready, 'spo2_percent': 95});
      await t.pumpAndSettle();
      expect(find.textContaining('98.0'), findsNothing);
      expect(find.textContaining('95.0'), findsNothing);
      expect(find.textContaining('97.0'), findsNothing);

      repo.morning = {...ready, 'spo2_percent': 99};
      app.insightsRevision.value++;
      await t.pumpAndSettle();
      expect(find.textContaining('98.0'), findsNothing);
      expect(find.textContaining('99.0'), findsNothing);
      expect(repo.oxygenHistory[repo.prior], 97);
      expect(find.textContaining('97.0'), findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
    },
    variant: ios,
  );

  testWidgets(
    'Overnight SpO2 stays unavailable for raw candidate, adapter and CSV',
    (t) async {
      SharedPreferences.setMockInitialValues({'onboard.completed': true});
      await Prefs.reload();
      final app = _App()
        ..paired = PairedDevice('primary', 'A', generation: 'gen5');
      final repo = app.repo! as _Repo;
      repo.morning = {
        'status': {
          'today_day': todayLabel(),
          'overnight_day': todayLabel(),
          'overnight_state': 'ready',
        },
        'sleep': {'duration_min': 420},
        'spo2': {'odi_per_hour': 99},
      };
      await _mount(t, app);
      final oxygen = find.byKey(const ValueKey(BevelMetric.experimentalOxygen));
      expect(oxygen, findsOneWidget);
      app.wearableAdapter = 'garmin';
      app.insightsRevision.value++;
      await t.pumpAndSettle();
      expect(oxygen, findsOneWidget);
      expect(
        find.descendant(of: oxygen, matching: find.text('Unavailable')),
        findsOneWidget,
      );
      repo.morning!['spo2_percent'] = 97;
      app.insightsRevision.value++;
      await t.pumpAndSettle();
      expect(
        find.descendant(of: oxygen, matching: find.textContaining('97.0')),
        findsNothing,
      );
      app.wearableAdapter = null;
      repo.morning!['spo2_percent'] = 96.5;
      app.insightsRevision.value++;
      await t.pumpAndSettle();
      expect(oxygen, findsOneWidget);
      expect(find.textContaining('96.5'), findsNothing);
      await t.ensureVisible(oxygen);
      await t.pumpAndSettle();
      expect(t.getSemantics(oxygen).label, contains('History'));
      repo.morning!['spo2_percent'] = 101;
      app.insightsRevision.value++;
      await t.pumpAndSettle();
      expect(oxygen, findsOneWidget);
      repo.oxygenHistory = {dayLabelBefore(repo.prior, 1)!: 97};
      app.insightsRevision.value++;
      await t.pumpAndSettle();
      expect(oxygen, findsOneWidget);
      expect(find.textContaining('97.0'), findsNothing);
      await _tap(t, oxygen);
      expect(find.textContaining('97.0'), findsNothing);
      expect(find.text(oxygenExplanation), findsOneWidget);
      await t.pumpWidget(const SizedBox.shrink());
    },
    variant: ios,
  );

  testWidgets(
    'missing energy inputs open the localized editor, not history or Health',
    (t) async {
      SharedPreferences.setMockInitialValues({'onboard.completed': true});
      await Prefs.reload();
      final app = _App()
        ..paired = PairedDevice('primary', 'A')
        ..user = {'sex': 'f', 'height_cm': 168};
      app.device.connection = 'connected';
      await _mount(t, app, scale: 1.6, language: 'de');
      final active = find.byKey(const ValueKey(BevelMetric.activeKcal));
      final resting = find.byKey(const ValueKey(BevelMetric.restingKcal));
      Future<String> label(Finder row) async {
        await t.ensureVisible(row);
        await t.pumpAndSettle();
        return t.getSemantics(row).label;
      }

      final first = await label(active);
      expect(first, contains('Gewicht'));
      expect(first, isNot(contains('Verlauf')));
      expect('Profil bearbeiten'.allMatches(first), hasLength(1));
      await _tap(t, active);
      expect(
        t.widget<ProfileSetupScreen>(find.byType(ProfileSetupScreen)).editing,
        isTrue,
      );
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      await app.updateProfile({'weight_kg': 71.5});
      await t.pumpAndSettle();
      expect(await label(active), contains('0 kcal'));
      expect(await label(active), contains('Verlauf'));
      final missingAge = await label(resting);
      expect(missingAge.toLowerCase(), contains('alter'));
      expect(missingAge.toLowerCase(), isNot(contains('gewicht')));
      expect(missingAge, isNot(contains('Verlauf')));
      await _tap(t, resting);
      expect(find.byType(ProfileSetupScreen), findsOneWidget);
      await t.scrollUntilVisible(
        find.text('ALTER (Jahre)'),
        120,
        scrollable: find.byType(Scrollable).first,
      );
      await t.enterText(find.byType(TextField).first, '37');
      await t.scrollUntilVisible(
        find.text('Speichern'),
        120,
        scrollable: find.byType(Scrollable).first,
      );
      await _tap(t, find.text('Speichern'));
      expect(find.byType(BevelDashboard), findsOneWidget);
      expect(await label(resting), contains('kcal'));
      expect(await label(resting), contains('Verlauf'));
      expect(app.healthRequests, 0);
      await t.pumpWidget(const SizedBox.shrink());
    },
    variant: ios,
  );

  for (final (lang, size, scale) in const [
    ('de', Size(375, 667), 1.6),
    ('de', Size(320, 568), 2.0),
    ('en', Size(375, 667), 1.0),
  ]) {
    testWidgets(
      'only an unresolved field asks for re-entry until the correction is saved $lang $scale',
      (t) async {
        await t.runAsync(loadFonts);
        SharedPreferences.setMockInitialValues({
          'onboard.completed': true,
          Prefs.backupProfileUnconfirmed: <String>['weight_kg'],
        });
        await Prefs.reload();
        final app = _App()
          ..paired = PairedDevice('primary', 'A')
          ..user = {'sex': 'f', 'height_cm': 168};
        await _mount(t, app, scale: scale, size: size, language: lang);
        final l = AppLocalizations.of(t.element(find.byType(BevelDashboard)))!;
        await _tap(
          t,
          find.bySemanticsLabel(lang == 'de' ? 'Einstellungen' : 'Settings'),
        );
        Future<void> edit() async {
          await _tap(t, find.text(l.settingsEditProfileNavTitle));
          await t.scrollUntilVisible(
            find.text('${l.profileSetupAgeLabel} (${l.profileSetupAgeUnit})'),
            140,
            scrollable: find.byType(Scrollable).first,
          );
          expect(find.text(l.profileSetupOptional), findsWidgets);
          await t.scrollUntilVisible(
            find.text(l.actionSave),
            140,
            scrollable: find.byType(Scrollable).first,
          );
          await t.pumpAndSettle();
        }

        await edit();
        expect(find.text(l.bevelReenter), findsOneWidget);
        final weightLabel = '${l.profileSetupWeightLabel} (kg)';
        final field = t.getSemantics(find.byType(TextField).last);
        expect(field.label, '$weightLabel, ${l.bevelReenter}');
        expect(field.flagsCollection.isTextField, isTrue);
        expect(
          t
              .getSemantics(find.text(l.bevelProfileRecovery))
              .flagsCollection
              .isLiveRegion,
          isTrue,
        );
        await _tap(t, find.text(l.actionSave));
        await app.updateProfile({'name': 'Fixture'});
        await edit();
        expect(find.text(l.bevelReenter), findsOneWidget);
        expect(find.text(l.bevelProfileRecovery), findsOneWidget);
        await t.enterText(find.byType(TextField).last, '72');
        await _tap(t, find.text(l.actionSave));
        expect(app.user!['weight_kg'], 72);
        await edit();
        expect(find.text(l.bevelReenter), findsNothing);
        expect(find.text(l.bevelProfileRecovery), findsNothing);
        expect(
          t.getSemantics(find.byType(TextField).last).label,
          '$weightLabel, ${l.profileSetupOptional}',
        );
        expect(app.healthRequests, 0);
        await t.pumpWidget(const SizedBox.shrink());
      },
      variant: ios,
    );
  }

  for (final (language, scale, reduced) in [
    ('en', 1.0, false),
    ('en', 1.0, true),
    ('de', 2.0, false),
    ('de', 2.0, true),
  ]) {
    testWidgets('$language sync changes in place, reduced motion: $reduced', (
      t,
    ) async {
      await t.runAsync(loadFonts);
      SharedPreferences.setMockInitialValues({'onboard.completed': true});
      await Prefs.reload();
      t.platformDispatcher.accessibilityFeaturesTestValue =
          FakeAccessibilityFeatures(disableAnimations: reduced);
      addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
      final app = _SyncingApp()
        ..paired = PairedDevice('primary', 'A')
        ..lastRecordAt = DateTime(2026, 1, 1, 19, 52);
      app.device.connection = 'connected';
      await _mount(
        t,
        app,
        language: language,
        scale: scale,
        size: scale > 1 ? const Size(320, 568) : const Size(393, 852),
      );
      final l = AppLocalizations.of(t.element(find.byType(BevelDashboard)))!;
      final sync = find.text(l.devicesSyncNow);
      final now = DateTime.now().millisecondsSinceEpoch;
      app.feedPulse(67, now - 1000);
      app.feedPulse(68, now);
      await t.pump();
      if (scale > 1) await t.ensureVisible(sync);
      await t.pumpAndSettle();
      final pulse = find.byKey(const ValueKey(BevelMetric.heartRate));
      final trace = find.byKey(const ValueKey('relay-live-trace'));
      final night = find.byKey(const ValueKey(BevelMetric.hrvMs));
      final saved = find.text(l.bevelLastSync);
      final anchors = [pulse, trace, saved, night];
      final before = anchors.map(t.getRect).toList();
      void expectStable() {
        expect(anchors.map(t.getRect), before);
      }

      final held = await t.startGesture(t.getCenter(sync));
      await t.pump(const Duration(milliseconds: 120));
      app.updateLink(connected: true, receiving: true);
      await t.pump();
      expect(t.takeException(), isNull);
      await held.up();
      expect(app.syncs, 0);
      expectStable();
      await t.pump(const Duration(milliseconds: 60));
      expectStable();
      await t.pumpAndSettle();
      expectStable();
      expect(find.text(l.devicesSyncing), findsOneWidget);
      app.updateLink(connected: true);
      await t.pumpAndSettle();
      expectStable();
      await t.tap(sync);
      await t.pump();
      expectStable();
      for (final receiving in [true, false, true]) {
        app.updateLink(connected: true, receiving: receiving);
        await t.pump();
        expectStable();
        final label = receiving ? l.devicesSyncing : l.supplementWorking13b7bf;
        final status = find.bySemanticsLabel(label);
        expect(t.getSemantics(status).flagsCollection.isLiveRegion, isTrue);
        expect(
          find.text(receiving ? l.supplementWorking13b7bf : l.devicesSyncing),
          findsNothing,
        );
        await t.pump(const Duration(milliseconds: 60));
        expectStable();
      }
      await t.pumpAndSettle();
      await t.tap(find.text(l.devicesSyncing));
      expect(app.syncs, 1);
      app.request.complete();
      app.updateLink(connected: true);
      await t.pumpAndSettle();
      expectStable();
      expect(sync, findsOneWidget);
      await t.pumpWidget(const SizedBox.shrink());
    }, variant: ios);
  }

  for (final (language, scale, width, bold) in [
    ('en', 1.3, 320.0, false),
    ('de', 2.0, 320.0, false),
    ('de', 2.0, 320.0, true),
    for (final width in [375.0, 390.0, 393.0, 402.0]) ('en', 1.0, width, false),
  ]) {
    final twelveHour = width > 320;
    for (final paused in [true, if (!twelveHour && !bold) false]) {
      for (final reduced in [false, if (!twelveHour && !bold) true]) {
        testWidgets(
          '$language Sync recovery, paused: $paused, reduced motion: $reduced, $width bold: $bold',
          (t) async {
            await t.runAsync(loadFonts);
            SharedPreferences.setMockInitialValues({'onboard.completed': true});
            await Prefs.reload();
            t.platformDispatcher.accessibilityFeaturesTestValue =
                FakeAccessibilityFeatures(
                  disableAnimations: reduced,
                  boldText: bold,
                );
            addTearDown(
              t.platformDispatcher.clearAccessibilityFeaturesTestValue,
            );
            final app = _SyncingApp()
              ..paired = PairedDevice('primary', 'A')
              ..lastRecordAt = twelveHour
                  ? DateTime(2026, 2, 8, 7, 2)
                  : DateTime(2026, 1, 1, 19, 52);
            if (twelveHour) t.view.padding = const FakeViewPadding(top: 44);
            await _mount(
              t,
              app,
              language: language,
              scale: scale,
              size: Size(width, 568),
              clockFormat: twelveHour ? ClockFormat.h12 : ClockFormat.h24,
            );
            final home = find.byType(BevelDashboard);
            final l = AppLocalizations.of(t.element(home))!;
            final sync = find.text(l.devicesSyncNow);
            final warning = find.text(l.bandStatusReconnectPausedTitle);
            expect(MediaQuery.boldTextOf(t.element(home)), bold);
            if (paused) {
              await _tap(t, sync);
              app.device.bondRefusals = 5;
              app.updateLink(connected: false, paused: true);
              app.request.complete();
              await t.pumpAndSettle();
              await t.ensureVisible(warning);
              await t.pumpAndSettle();
              expect(warning.hitTestable(), findsOneWidget);
              _expectWholeWords(t, l.bandStatusReconnectPausedTitle);
              _expectWholeWords(t, l.bandStatusReconnectPausedReason(5));
              expect(find.text(l.bandStatusReconnectPausedFix), findsOneWidget);
              await t.ensureVisible(find.text(l.bandStatusReconnectPausedFix));
              await t.pumpAndSettle();
              expect(
                find.text(l.bandStatusReconnectPausedFix).hitTestable(),
                findsOneWidget,
              );
            }
            Finder control(String text) => find.ancestor(
              of: find.text(text),
              matching: find.byType(Pressable),
            );
            // Reproduce the original narrow English tap near y=123. No
            // ensureVisible calls during recovery: they would mask a jump.
            await Scrollable.ensureVisible(
              t.element(control(l.devicesSyncNow)),
              alignment: twelveHour ? 1 : 0.19,
            );
            await t.pumpAndSettle();
            final before = t.getRect(control(l.devicesSyncNow));
            final gear = find.bySemanticsLabel(l.settingsNavTitle);
            final settings = t.getRect(gear);
            expect(before.top, greaterThanOrEqualTo(twelveHour ? 44 : 0));
            expect(before.bottom, lessThanOrEqualTo(568));
            final attempts = app.syncs;
            final point = twelveHour
                ? before.topCenter + const Offset(0, 1)
                : before.center;
            if (twelveHour) {
              expect(find.textContaining('7:02 AM'), findsOneWidget);
            }
            await t.tapAt(point);
            await t.pump();
            expect(app.syncs, attempts + 1);
            expect(warning, paused ? findsOneWidget : findsNothing);
            expect(
              t.getRect(
                control(
                  paused ? l.devicesSyncNow : l.bandStatusConnectingTitle,
                ),
              ),
              before,
            );
            app.device.bondRefusals = 0;
            if (twelveHour) app.lastRecordAt = DateTime(2026, 2, 28, 22, 58);
            app.updateLink(connected: true, receiving: true);
            await t.pump();
            final progress = control(l.devicesSyncing);
            void expectProgress() {
              expect(t.getRect(progress), before);
              expect(t.getRect(gear), settings);
              expect(find.text(l.devicesSyncing).hitTestable(), findsOneWidget);
              expect(warning, findsNothing);
              expect(find.text(l.bandStatusReconnectPausedFix), findsNothing);
              expect(
                find.textContaining(twelveHour ? '10:58 PM' : '19:52'),
                findsOneWidget,
              );
              final node = t.getSemantics(
                find.bySemanticsLabel(l.devicesSyncing),
              );
              expect(node.flagsCollection.isLiveRegion, isTrue);
              expect(node.hint, l.homeSyncingBody);
              expect(
                node.getSemanticsData().hasAction(SemanticsAction.tap),
                isFalse,
              );
            }

            expectProgress();
            if (twelveHour) {
              final text = t.renderObject<RenderParagraph>(
                find.descendant(
                  of: find.textContaining('10:58 PM'),
                  matching: find.byType(RichText),
                ),
              );
              final value = text.text.toPlainText();
              final boxes = text.getBoxesForSelection(
                TextSelection(
                  baseOffset: value.indexOf('10:58 PM'),
                  extentOffset: value.length,
                ),
              );
              expect(boxes.map((box) => box.top).toSet(), hasLength(1));
            }
            await t.tapAt(point);
            await t.pump(const Duration(milliseconds: 60));
            expectProgress();
            expect(ModalRoute.of(t.element(home))!.isCurrent, isTrue);
            expect(app.syncs, attempts + 1);
            await t.pumpAndSettle();
            expectProgress();
            if (paused) {
              // Exercise the live layout without dispatching engine side effects.
              app.device
                ..wristOn = true
                ..liveHrAt = DateTime.now().millisecondsSinceEpoch
                ..liveHr = 71;
              app.updateLink(connected: true, receiving: true);
              await t.pump();
              expect(
                t.widget<BevelDashboard>(home).readings[BevelMetric.heartRate],
                71,
              );
              expectProgress();
            }
            if (twelveHour) {
              app.request.complete();
              app.updateLink(connected: true);
              await t.pumpAndSettle();
              expect(t.getRect(control(l.devicesSyncNow)), before);
              expect(t.getRect(gear), settings);
              await t.tapAt(settings.topCenter + const Offset(0, 1));
              await t.pumpAndSettle();
              expect(find.byType(RelaySettings), findsOneWidget);
              expect(app.syncs, attempts + 1);
              await t.pumpWidget(const SizedBox.shrink());
              return;
            }
            await t.dragFrom(const Offset(160, 400), const Offset(0, -110));
            await t.pumpAndSettle();
            final scrolled = t.getRect(progress);
            expect(scrolled.top, lessThan(before.top));
            app.request.complete();
            app.updateLink(connected: true);
            await t.pumpAndSettle();
            expect(t.getRect(control(l.devicesSyncNow)), scrolled);
            expect(app.syncs, attempts + 1);
            await t.pumpWidget(const SizedBox.shrink());
          },
          variant: ios,
        );
      }
    }
  }

  for (final language in ['en', 'de']) {
    testWidgets('$language busy Sync distinguishes connecting from transfer', (
      t,
    ) async {
      await t.runAsync(loadFonts);
      SharedPreferences.setMockInitialValues({'onboard.completed': true});
      await Prefs.reload();
      final app = _SyncingApp()
        ..paired = PairedDevice('primary', 'A')
        ..lastRecordAt = DateTime(2026, 1, 1, 19, 52);
      await _mount(
        t,
        app,
        scale: 2,
        size: const Size(320, 568),
        language: language,
      );
      final l = AppLocalizations.of(t.element(find.byType(BevelDashboard)))!;
      Future<void> expectLocked(String label) async {
        expect(find.textContaining('19:52'), findsOneWidget);
        _expectWholeWords(t, label);
        await t.ensureVisible(find.text(label));
        await t.pumpAndSettle();
        final action = find.bySemanticsLabel(label);
        expect(
          t
              .getSemantics(action)
              .getSemanticsData()
              .hasAction(SemanticsAction.tap),
          isFalse,
        );
        final status = find.text(
          app.isConnected ? l.devicesConnected : l.devicesNotConnected,
        );
        await t.ensureVisible(status);
        await t.pumpAndSettle();
        final node = t.getSemantics(status);
        expect(node.label, isNot(contains(l.devicesSyncNow)));
        expect(node.label, isNot(contains(l.devicesPairABand)));
        expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isFalse);
      }

      final button = find.text(l.devicesSyncNow);
      await t.ensureVisible(button);
      await t.pumpAndSettle();
      final night = find.byKey(const ValueKey(BevelMetric.hrvMs));
      final nightTop = t.getTopLeft(night);
      await t.tap(button);
      await t.pumpAndSettle();
      expect(t.getTopLeft(night), nightTop);
      expect(app.syncs, 1);
      expect(find.text(l.homeConnectingBody), findsNothing);
      expect(find.text(l.homeSyncingBody), findsNothing);
      await expectLocked(l.bandStatusConnectingTitle);
      app.updateLink(connected: true);
      await t.pumpAndSettle();
      expect(find.text(l.bandStatusConnectingTitle), findsNothing);
      expect(find.text(l.homeSyncingBody), findsNothing);
      await expectLocked(l.supplementWorking13b7bf);
      app.updateLink(connected: true, receiving: true);
      await t.pumpAndSettle();
      expect(find.text(l.homeSyncingBody), findsNothing);
      await expectLocked(l.devicesSyncing);
      app.request.complete();
      await t.pumpAndSettle();
      app.updateLink(connected: false, receiving: true);
      await t.pumpAndSettle();
      expect(find.text(l.bandStatusConnectingTitle), findsNothing);
      expect(find.text(l.devicesSyncing), findsNothing);
      await expectLocked(l.devicesSyncNow);
      app.updateLink(connected: false);
      await t.pumpAndSettle();
      expect(find.text(l.devicesSyncNow), findsOneWidget);
      await t.pumpWidget(const SizedBox.shrink());
    }, variant: ios);

    testWidgets(
      '$language failed manual reconnect preserves guidance, timestamp and retry',
      (t) async {
        SharedPreferences.setMockInitialValues({'onboard.completed': true});
        await Prefs.reload();
        final app = _SyncingApp()
          ..paired = PairedDevice('primary', 'A')
          ..lastRecordAt = DateTime(2026, 1, 1, 19, 52);
        await _mount(t, app, language: language);
        final l = AppLocalizations.of(t.element(find.byType(BevelDashboard)))!;
        await _tap(t, find.text(l.devicesSyncNow));
        expect(find.text(l.bandStatusConnectingTitle), findsOneWidget);
        app.updateLink(connected: false, paused: true);
        await t.pumpAndSettle();
        expect(find.text(l.bandStatusConnectingTitle), findsNothing);
        expect(find.text(l.bandStatusReconnectPausedTitle), findsOneWidget);
        expect(find.text(l.homeSyncingBody), findsNothing);
        app.request.completeError(Exception('synthetic connection failure'));
        await t.pumpAndSettle();
        expect(find.text(l.devicesCouldNotReachSensor), findsOneWidget);
        expect(find.textContaining('19:52'), findsOneWidget);
        expect(find.text(l.devicesSyncNow), findsOneWidget);
        await t.pump(const Duration(seconds: 5));
        app.updateLink(connected: false);
        await t.pumpAndSettle();
        await _tap(t, find.text(l.devicesSyncNow));
        expect(app.syncs, 2);
        expect(find.text(l.bandStatusConnectingTitle), findsOneWidget);
        app.updateLink(connected: false);
        await t.pumpAndSettle();
        expect(find.text(l.bandStatusConnectingTitle), findsNothing);
        expect(find.text(l.supplementWorking13b7bf), findsOneWidget);
        expect(find.text(l.homeSyncingBody), findsNothing);
        app.request.complete();
        await t.pumpAndSettle();
        expect(find.text(l.bandStatusConnectingTitle), findsNothing);
        expect(find.text(l.devicesSyncNow), findsOneWidget);
        await t.pumpWidget(const SizedBox.shrink());
      },
      variant: ios,
    );
  }

  testWidgets(
    'large German Health review keeps words intact and remains optional',
    (t) async {
      _supportedHealth(t);
      await t.runAsync(loadFonts);
      SharedPreferences.setMockInitialValues({Prefs.setup21: 'profile'});
      await Prefs.reload();
      final app = _App();
      await app.chooseNewUser();
      await _mount(
        t,
        app,
        scale: 2,
        size: const Size(320, 568),
        language: 'de',
        setupComplete: false,
      );
      final l = AppLocalizations.of(
        t.element(find.byType(RelaySetup)),
      )!;
      await _tap(t, find.text(l.actionContinue));
      _expectWholeWords(t, l.relaySetupSkip);
      await _setupFrame(t, '06-de-200');
      await t.ensureVisible(find.text(l.relayHealthReview));
      await t.pumpAndSettle();
      _expectWholeWords(t, l.relayHealthReview);
      await _tap(t, find.text(l.relayHealthReview));
      await _setupFrame(t, '06-de-request-200');
      await _tap(t, find.text(l.actionCancel));
      await _tap(t, find.text(l.relaySetupSkip));
      expect(app.healthRequests, 0);
      expect(app.healthSyncEnabled, isFalse);
      await t.pumpWidget(const SizedBox.shrink());
    },
    variant: ios,
  );

  testWidgets(
    'German profile retry keeps the draft and the committed energy separate',
    (t) async {
      SharedPreferences.setMockInitialValues({'onboard.completed': true});
      await Prefs.reload();
      final app = _App()
        ..paired = PairedDevice('primary', 'A')
        ..repo = (_Repo()..steps = 1000);
      await app.updateProfile({'age': 37, 'height_cm': 168});
      final previous = SharedPreferencesStorePlatform.instance;
      SharedPreferencesStorePlatform.instance = FailingPreferencesStore(
        previous,
        key: 'local_profile_json',
        throws: false,
      );
      addTearDown(() => SharedPreferencesStorePlatform.instance = previous);
      await _mount(t, app, scale: 1.6, language: 'de');
      final home = find.byType(BevelDashboard, skipOffstage: false);
      num? active() =>
          t.widget<BevelDashboard>(home).readings[BevelMetric.activeKcal];
      expect(active(), closeTo(25.5, 1e-9));
      await _tap(t, find.bySemanticsLabel('Einstellungen'));
      await _tap(t, find.text('Profil bearbeiten'));
      await t.scrollUntilVisible(
        find.text('GEWICHT (kg)'),
        160,
        scrollable: find.byType(Scrollable).first,
      );
      await t.enterText(find.byType(TextField).last, '71,5');
      final save = find.text('Speichern');
      await t.scrollUntilVisible(
        save,
        120,
        scrollable: find.byType(Scrollable).first,
      );
      await _tap(t, save);
      expect(find.textContaining('Bad state'), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      final error = find.text(
        'Konnte nicht gespeichert werden. Versuche es erneut.',
      );
      expect(t.getSemantics(error).flagsCollection.isLiveRegion, isTrue);
      expect(save.hitTestable(), findsOneWidget);
      expect(t.getSemantics(save).label, 'Speichern');
      expect(find.text('71,5'), findsOneWidget);
      expect(app.user!['weight_kg'], 75);
      expect(active(), closeTo(25.5, 1e-9));
      await t.tap(save);
      await t.pumpAndSettle();
      expect(find.byType(RelaySettings), findsOneWidget);
      expect(error, findsNothing);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(app.user!['weight_kg'], 71.5);
      expect(active(), closeTo(24.31, 1e-9));
      expect(app.healthRequests, 0);
      await t.pumpWidget(const SizedBox.shrink());
    },
    variant: ios,
  );

  testWidgets(
    'missing strap readings explain the gap without asking for a profile',
    (t) async {
      SharedPreferences.setMockInitialValues({'onboard.completed': true});
      await Prefs.reload();
      final app = _App()
        ..paired = PairedDevice('primary', 'A', generation: 'gen5')
        ..repo = (_Repo()..steps = null);
      await _mount(t, app, language: 'de');
      final active = find.byKey(const ValueKey(BevelMetric.activeKcal));
      await t.ensureVisible(active);
      await t.pumpAndSettle();
      expect(t.getSemantics(active).label, contains('Schritte'));
      expect(
        t.getSemantics(active).label,
        isNot(contains('Profil bearbeiten')),
      );
      expect(find.textContaining('Armband'), findsWidgets);
      expect(find.textContaining('strap readings'), findsNothing);
      expect(find.textContaining('kcal'), findsOneWidget);
      await t.pumpWidget(const SizedBox.shrink());
    },
    variant: ios,
  );

  testWidgets(
    'a Gen4 band explains absent steps without losing resting energy',
    (t) async {
      SharedPreferences.setMockInitialValues({'onboard.completed': true});
      await Prefs.reload();
      final app = _App()
        ..paired = PairedDevice('primary', 'A', generation: 'gen4')
        ..repo = (_Repo()..steps = null);
      await _mount(t, app);
      final dashboard = t.widget<BevelDashboard>(find.byType(BevelDashboard));
      expect(dashboard.readings[BevelMetric.steps], isNull);
      expect(dashboard.readings[BevelMetric.activeKcal], isNull);
      expect(dashboard.readings[BevelMetric.restingKcal], isNotNull);
      expect(find.text('WHOOP 4.0 does not report steps.'), findsOneWidget);
      expect(find.text('Live heart rate'), findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
    },
    variant: ios,
  );

  testWidgets(
    'German Sync stays readable and actionable in the narrow paired shell',
    (t) async {
      await t.runAsync(loadFonts);
      SharedPreferences.setMockInitialValues({'onboard.completed': true});
      await Prefs.reload();
      final app = _App()..paired = PairedDevice('primary', 'A');
      await _mount(
        t,
        app,
        scale: 2,
        size: const Size(320, 568),
        language: 'de',
      );
      final l = AppLocalizations.of(t.element(find.byType(BevelDashboard)))!;
      final sync = find.text(l.devicesSyncNow);
      expect(sync, findsOneWidget);
      expect(t.renderObject<RenderParagraph>(sync).didExceedMaxLines, isFalse);
      await _tap(t, sync);
      expect(app.syncs, 1);
      await t.pumpWidget(const SizedBox.shrink());
    },
    variant: ios,
  );

  testWidgets(
    'one narrow alarm row keeps the offline edit distinct from the band time',
    (t) async {
      SharedPreferences.setMockInitialValues({'onboard.completed': true});
      await Prefs.reload();
      final app = _OfflineAlarmApp()..paired = PairedDevice('primary', 'A');
      app.device.alarmEpoch =
          DateTime(2027, 1, 4, 7).millisecondsSinceEpoch ~/ 1000;
      await withClock(Clock.fixed(DateTime(2027, 1, 4, 6)), () async {
        await _mount(t, app, scale: 2, size: const Size(320, 600));
        final entry = find.byType(RelayAlarmEntry);
        expect(entry, findsOneWidget);
        expect(t.getSize(entry).width, 320 - 4 * S.x4);
        final times = find.text(
          'Saved: Mon 08:00 · Sync needed\nBand: Mon 07:00 · Confirmed',
        );
        expect(times, findsOneWidget);
        await _tap(t, entry);
        expect(find.byType(AlarmScreen), findsOneWidget);
        await t.binding.handlePopRoute();
        await t.pumpAndSettle();
        expect(times, findsOneWidget);
        await t.pumpWidget(const SizedBox.shrink());
      });
    },
    variant: ios,
  );

  testWidgets(
    'upgrade shows strap facts, refreshes counts and opens one real alarm',
    (t) async {
      SharedPreferences.setMockInitialValues({
        'onboard.completed': true,
        Prefs.shellTabV2: 2,
      });
      await Prefs.reload();
      final app = _App()..paired = PairedDevice('primary', 'A');
      app.device
        ..connection = 'connected'
        ..liveHr = 68
        ..liveHrAt = DateTime.now().millisecondsSinceEpoch;
      await _mount(t, app, scale: 1.6);
      expect(find.byType(AppShell), findsNothing);
      expect(find.text('68 bpm'), findsOneWidget);
      expect(find.text('7h 0m'), findsNothing);
      expect(find.text('33.0 °C'), findsNothing);
      expect(find.text('0'), findsOneWidget);
      expect(find.textContaining('legacy advice'), findsNothing);
      BevelDashboard dashboard() => t.widget(find.byType(BevelDashboard));
      expect(dashboard().isPrior, isFalse);
      expect(dashboard().readings[BevelMetric.experimentalOxygen], isNull);
      expect(dashboard().readings[BevelMetric.restingKcal], isNotNull);
      await _tap(t, find.text('Sync now'));
      expect(app.syncs, 1);
      expect(dashboard().readings[BevelMetric.steps], 1000);
      expect(dashboard().readings[BevelMetric.activeKcal], closeTo(25.5, 0.01));
      (app.repo! as _Repo).failed = true;
      app.insightsRevision.value++;
      await t.pumpAndSettle();
      expect(dashboard().readings[BevelMetric.steps], isNull);
      expect(find.text('57 bpm'), findsNothing);
      (app.repo! as _Repo).failed = false;
      await _tap(t, find.text('Try again'));
      expect(dashboard().readings[BevelMetric.steps], 1000);
      await _tap(t, find.byKey(const ValueKey(BevelMetric.steps)));
      await _openStepHistory(t);
      expect(find.text('2,000'), findsOneWidget);
      expect(find.text('555'), findsNothing);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      await _tap(t, find.bySemanticsLabel('Back'));
      expect(dashboard().sleepWindow, isNull);
      final history = await dashboard().loadHistory(BevelMetric.activeKcal);
      expect(history.map((point) => point.value), [
        closeTo(25.5, 1e-9),
        closeTo(51, 1e-9),
        isNull,
      ]);
      app.lastRecordAt = DateTime.now().subtract(const Duration(hours: 13));
      await app.updateProfile({'weight_kg': 60});
      await t.pumpAndSettle();
      expect(dashboard().readings[BevelMetric.activeKcal], closeTo(20.4, 1e-9));
      expect(dashboard().stale, {BevelMetric.steps, BevelMetric.activeKcal});
      final stamp = dayLabelOf(app.lastRecordAt!) == todayLabel()
          ? app.lastRecordAt
          : null;
      expect(dashboard().staleAt[BevelMetric.steps], stamp);
      expect(dashboard().staleAt[BevelMetric.activeKcal], stamp);
      expect(dashboard().staleAt[BevelMetric.restingKcal], isNull);
      await _tap(t, find.byType(RelayAlarmEntry));
      expect(find.byType(AlarmScreen), findsOneWidget);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      await _tap(t, find.bySemanticsLabel('Settings'));
      expect(find.byType(RelaySettings), findsOneWidget);
      expect(app.healthSyncEnabled, isFalse);
      await t.pumpWidget(const SizedBox.shrink());
    },
    variant: ios,
  );
}
