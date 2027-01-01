import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/derive_prepare.dart'
    show substrateFromDecodedPage;
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/health/health_export.dart';
import 'package:openstrap_edge/health/health_permission_status.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/theme/theme_controller.dart';
import 'package:openstrap_edge/ui2/profile/health_store.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/failing_preferences_store.dart';
import 'support/periodic_hrv_fixture.dart';

class _WriteOutage extends FailingPreferencesStore {
  _WriteOutage(super.delegate) : super(key: 'unused');
  var count = 0;

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (++count >= 2) return false;
    return delegate.setValue(valueType, key, value);
  }
}

class _Settings extends AppState {
  _Settings(HealthExporter exporter)
    : super.forTesting(healthExporter: exporter);

  @override
  bool get healthIsApple => true;
  @override
  String get healthStoreName => 'Apple Health';
  @override
  Future<void> requestHealth({HealthPermType? measurement}) =>
      refreshHealthPermissions();
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('openstrap/health_auth');
  const action = 'Sync past HRV readings';
  const block = 300000;
  final start = DateTime.utc(2026, 7, 1, 2).millisecondsSinceEpoch;
  final now = start + 4 * block;
  final grants = <String, String>{};
  final writes = <Map>[];
  late _Settings app;
  late SharedPreferences prefs;
  late HealthExporter exporter;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    LocalDb.dbName = 'health_hrv_backfill_test.db';
    FlutterSecureStorage.setMockInitialValues({});
  });

  setUp(() async {
    await databaseFactory.deleteDatabase(
      p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
    );
    SharedPreferences.setMockInitialValues({
      kHealthSyncPref: true,
      for (final key in appleHrvPrefs.values) key: now,
    });
    await Prefs.reload();
    prefs = await SharedPreferences.getInstance();
    writes.clear();
    grants
      ..clear()
      ..addAll({
        'hrv': 'authorized',
        'rmssd': 'authorized',
        'steps': 'authorized',
      });
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      if (call.method == 'writeStatus') {
        return [
          for (final e in grants.entries) {'type': e.key, 'status': e.value},
        ];
      }
      expect(call.method, 'saveHrvWindow');
      writes.add(call.arguments as Map);
      return 'written';
    });
    await LocalDb.instance;
  });

  Future<void> openSettings({bool checkLegacyWrites = false}) async {
    exporter = HealthExporter(
      isApple: true,
      checkLegacyWrites: checkLegacyWrites,
      now: () => DateTime.fromMillisecondsSinceEpoch(now),
    );
    app = _Settings(exporter)
      ..healthSyncEnabled = true
      ..healthOptional = appleOptionalChoices(prefs);
    addTearDown(app.dispose);
    await app.refreshHealthPermissions();
  }

  tearDown(() async {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    await LocalDb.close();
  });

  Future<void> drain() => exporter.debugRunLocked(() async {});

  test('1.x HRV overlap is checked per type on backfill and cold retry', () async {
    await prefs.setString(Prefs.appleCoreTypes, '');
    grants.remove('steps');
    await recordHrvBlock(start);
    await recordHrvBlock(start + block);
    var locked = true;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'writeStatus') {
        return [for (final key in grants.keys) {'type': key, 'status': 'authorized'}];
      }
      if (call.method == 'legacyIntervals') {
        final types = (call.arguments['types'] as List).cast<String>();
        if (locked) throw PlatformException(code: 'locked');
        return {
          if (types.contains('hrv')) 'hrv': [[start + 1, start + block]],
          if (types.contains('rmssd')) 'rmssd': [[start + block, start + block]],
        };
      }
      expect(call.method, 'saveHrvWindow');
      writes.add(call.arguments as Map);
      return 'written';
    });
    await openSettings(checkLegacyWrites: true);
    final offer = (await app.pastHrvOffer())!;
    expect(await app.syncPastHrv(offer), HrvBackfillOutcome.synced);
    await drain();
    expect(writes, isEmpty);
    locked = false;
    await LocalDb.close();
    await openSettings(checkLegacyWrites: true);
    await exporter.exportAll(forceRetry: true);
    expect(writes.map((w) => (w['type'], w['startTime'])),
        unorderedEquals([('rmssd', start), ('hrv', start + block)]));
    expect(await LocalDb.getCursor('health_apple_hrv_window:hrv:$start'), isNull);
    expect(await LocalDb.getCursor('health_apple_hrv_window:rmssd:${start + block}'), isNull);
    await exporter.exportAll(forceRetry: true);
    expect(writes, hasLength(2));
  });

  for (final withdraw in [false, true]) {
    test(
      'storage outage survives reload without publishing a draft (withdraw: $withdraw)',
      () async {
        grants.remove('steps');
        await openSettings();
        await recordHrvBlock(start);
        final offer = (await app.pastHrvOffer())!;
        final storage = SharedPreferencesStorePlatform.instance;
        SharedPreferencesStorePlatform.instance = _WriteOutage(storage);
        try {
          expect(await app.syncPastHrv(offer), HrvBackfillOutcome.saveFailed);
          // A retry while rollback is still blocked is also a storage failure.
          expect(await app.syncPastHrv(offer), HrvBackfillOutcome.saveFailed);
          await drain();
          await exporter.exportAll();
          expect(writes, isEmpty);
        } finally {
          SharedPreferencesStorePlatform.instance = storage;
        }
        await LocalDb.close();
        await Prefs.reload();
        if (withdraw) {
          expect(
            await app.setHealthOptional(HealthPermType.rmssd, false),
            isTrue,
          );
        }
        await openSettings();
        await exporter.exportAll();
        expect(writes, isEmpty);
        final stored = await Prefs.readStored(appleHrvPrefs.values);
        expect(stored['health_rmssd_from_ms'], withdraw ? 0 : now);
        expect(stored['health_hrv_from_ms'], now);
        final retry = (await app.pastHrvOffer())!;
        expect(await app.syncPastHrv(retry), HrvBackfillOutcome.synced);
        await drain();
        expect(
          writes.map((w) => w['type']),
          unorderedEquals(['hrv', if (!withdraw) 'rmssd']),
        );
      },
    );
  }

  test(
    'per-type cutoffs exclude newer unsent blocks from the backfill',
    () async {
      await openSettings();
      await prefs.setInt('health_hrv_from_ms', start + block);
      await prefs.setInt('health_rmssd_from_ms', start + 2 * block);
      for (var i = 0; i < 3; ++i) {
        await recordHrvBlock(start + i * block);
      }
      final offer = (await app.pastHrvOffer())!;
      expect(await app.syncPastHrv(offer), HrvBackfillOutcome.synced);
      await drain();
      expect(
        writes.map((w) => (w['type'], w['startTime'])),
        unorderedEquals([
          ('hrv', start),
          ('rmssd', start),
          ('rmssd', start + block),
        ]),
      );
    },
  );

  test(
    'Gen4 first interval can cross the retained block edge, not the consent floor',
    () async {
      await openSettings();
      await recordHrvBlock(start - block);
      await recordHrvBlock(start);
      await LocalDb.setCursor(
        LocalDb.kDecodedPrunedBeforeCursor,
        '${start ~/ 1000}',
      );
      final db = await LocalDb.instance;
      for (final table in ['decoded_rr', 'decoded_onehz']) {
        await db.update(table, {'device_family': 'gen4'});
      }
      await db.rawUpdate(
        'UPDATE decoded_rr SET beat_ts_ms = beat_ts_ms - 100 WHERE ts_ms >= ?',
        [start],
      );
      await prefs.setInt('health_hrv_from_ms', start);
      final offer = (await app.pastHrvOffer())!;
      expect(offer.types, [HealthPermType.rmssd]);
      expect(await app.syncPastHrv(offer), HrvBackfillOutcome.synced);
      await drain();
      expect(prefs.getInt('health_hrv_from_ms'), start);
      final w = writes.single;
      expect(w['type'], 'rmssd');
      expect(w['startTime'], start);
      expect(w['firstIntervalStart'], start - 100);
      expect(w['consentFrom'], inInclusiveRange(1, start - 100));
      expect(await app.pastHrvOffer(), isNull);
    },
  );

  test('persisted master withdrawal invalidates an open offer', () async {
    await openSettings();
    await recordHrvBlock(start);
    final offer = (await app.pastHrvOffer())!;
    await prefs.setBool(kHealthSyncPref, false);
    final before = await Prefs.readStored();
    expect(await app.syncPastHrv(offer), HrvBackfillOutcome.accessChanged);
    await drain();
    expect(await Prefs.readStored(), before);
    expect(writes, isEmpty);
  });

  test(
    'backfills retained sleep and daytime bins once, preserving receipts and non-HRV cursors',
    () async {
      await openSettings();
      final day = start + 2 * block;
      await recordHrvBlock(start);
      await recordHrvBlock(day);
      await recordHrvBlock(day + block);
      final db = await LocalDb.instance;
      final sub = substrateFromDecodedPage(
        await db.query('decoded_onehz', orderBy: 'rec_ts'),
        await db.query('decoded_rr', orderBy: 'rec_ts, beat_index'),
      );
      final stock = DerivationEngine.daytimeHrv(
        sub,
        start ~/ 1000,
        (start + block) ~/ 1000,
      );
      await LocalDb.putDayResult(
        dayId: dayLabelOf(DateTime.fromMillisecondsSinceEpoch(start)),
        algoVersion: kAlgoVersion,
        payloadJson: jsonEncode({'daytime_hrv': stock}),
        windowJson: jsonEncode({
          'onset_ms': start,
          'offset_ms': start + block - 1000,
        }),
        source: 'band',
        deviceFamily: 'gen5',
        coverageDevices: '',
        series: const {'nap_min': 0},
      );
      final held = {
        'health_export_through': '2026-06-27',
        'health_apple_scope': 'steps',
        'health_apple_digest:steps:2026-06-27': 'unchanged',
        for (final type in appleHrvPrefs.keys)
          'health_apple_hrv_window:${type.key}:${day + block}':
              'saved:1:prior:${day + block}:$block',
      };
      for (final e in held.entries) {
        await LocalDb.setCursor(e.key, e.value);
      }
      final offer = (await app.pastHrvOffer())!;
      expect(await app.syncPastHrv(offer), HrvBackfillOutcome.synced);
      await drain();
      expect(
        writes.map((w) => (w['type'], w['startTime'])),
        unorderedEquals([
          for (final type in ['hrv', 'rmssd']) ...[(type, start), (type, day)],
        ]),
      );
      for (final w in writes) {
        final consent = prefs.getInt('health_${w['type']}_from_ms')!;
        expect(consent, inInclusiveRange(1, start));
        expect(w['consentFrom'], consent);
        expect(w['firstIntervalStart'], greaterThanOrEqualTo(consent));
        expect(w['endTime'] - w['startTime'], block);
      }
      for (final e in held.entries) {
        expect(await LocalDb.getCursor(e.key), e.value);
      }
      expect(await app.pastHrvOffer(), isNull);
      expect(await app.syncPastHrv(offer), HrvBackfillOutcome.accessChanged);
      await drain();
      expect(writes, hasLength(4));
    },
  );

  for (final status in [
    'denied',
    'unsupported',
    'notDetermined',
    'unknown',
    'unchecked',
  ]) {
    test(
      'confirm rechecks $status and only exports the still-authorized type',
      () async {
        await openSettings();
        await recordHrvBlock(start);
        final offer = (await app.pastHrvOffer())!;
        if (status == 'unchecked') {
          await app.setHealthOptional(HealthPermType.rmssd, false);
        } else {
          grants['rmssd'] = status;
        }
        expect(await app.syncPastHrv(offer), HrvBackfillOutcome.synced);
        await drain();
        expect(writes.single['type'], 'hrv');
        expect(
          prefs.getInt('health_rmssd_from_ms'),
          status == 'unchecked' ? 0 : now,
        );
      },
    );
  }

  test(
    'no new grants or renewed opt-ins are added to an open confirmation',
    () async {
      await openSettings();
      await recordHrvBlock(start);
      grants['hrv'] = 'denied';
      await app.refreshHealthPermissions();
      final offer = (await app.pastHrvOffer())!;
      grants['hrv'] = 'authorized';
      await app.setHealthOptional(HealthPermType.rmssd, false);
      await app.setHealthOptional(HealthPermType.rmssd, true);
      final before = await Prefs.readStored();
      expect(await app.syncPastHrv(offer), HrvBackfillOutcome.accessChanged);
      await drain();
      expect(await Prefs.readStored(), before);
      expect(writes, isEmpty);
    },
  );

  test(
    'second rejected acknowledgement restores even a committed write',
    () async {
      await openSettings();
      await recordHrvBlock(start);
      final offer = (await app.pastHrvOffer())!;
      final before = await Prefs.readStored();
      SharedPreferencesStorePlatform.instance = FailingPreferencesStore(
        SharedPreferencesStorePlatform.instance,
        key: appleHrvPrefs.values.last,
        throws: false,
      );
      expect(await app.syncPastHrv(offer), HrvBackfillOutcome.saveFailed);
      await drain();
      expect(await Prefs.readStored(), before);
      for (final key in appleHrvPrefs.values) {
        expect(prefs.getInt(key), now);
      }
      expect(writes, isEmpty);
    },
  );

  Future<void> pump(
    WidgetTester t, {
    Locale? locale,
    Size size = const Size(390, 8000 / 3),
    TextScaler textScaler = TextScaler.noScaling,
  }) async {
    t.view.devicePixelRatio = 3;
    t.view.physicalSize = size * t.view.devicePixelRatio;
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider(
            create: (_) =>
                ThemeController.seed(AppThemeChoice.light, Brightness.light),
          ),
          ChangeNotifierProvider<AppState>.value(value: app),
        ],
        child: MaterialApp(
          locale: locale,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: textScaler),
            child: child!,
          ),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: buildTheme(Brightness.light),
          home: const HealthStoreScreen(),
        ),
      ),
    );
    await t.pumpAndSettle();
  }

  test(
    'HRV opt-in, individual re-enable and master re-enable are forward-only',
    () async {
      await openSettings();
      await recordHrvBlock(start);
      for (final type in appleHrvPrefs.keys) {
        final key = appleHrvPrefs[type]!;
        expect(await app.setHealthOptional(type, false), isTrue);
        expect(prefs.getInt(key), 0);
        final before = DateTime.now().millisecondsSinceEpoch;
        expect(await app.setHealthOptional(type, true), isTrue);
        expect(
          prefs.getInt(key),
          inInclusiveRange(before, DateTime.now().millisecondsSinceEpoch),
        );
        await prefs.setInt(key, start);
      }
      expect(await app.setHealthSync(false), isTrue);
      final before = DateTime.now().millisecondsSinceEpoch;
      expect(await app.setHealthSync(true), isTrue);
      for (final key in appleHrvPrefs.values) {
        expect(
          prefs.getInt(key),
          inInclusiveRange(before, DateTime.now().millisecondsSinceEpoch),
        );
      }
      expect(writes, isEmpty);
    },
  );

  testWidgets(
    'only earlier retained primary data with an active grant offers backfill',
    (t) async {
      await openSettings();
      await recordHrvBlock(start, id: 'second');
      await recordHrvBlock(start + block, source: 'import');
      await pump(t);
      expect(find.text(action), findsNothing);
      await recordHrvBlock(start + 2 * block);
      await LocalDb.setCursor(
        LocalDb.kDecodedPrunedBeforeCursor,
        '${(start + 3 * block) ~/ 1000}',
      );
      await t.pumpWidget(const SizedBox());
      await pump(t);
      expect(find.text(action), findsNothing);
      await LocalDb.setCursor(
        LocalDb.kDecodedPrunedBeforeCursor,
        '${(start + 2 * block) ~/ 1000}',
      );
      grants['hrv'] = grants['rmssd'] = 'denied';
      await app.refreshHealthPermissions();
      await t.pumpAndSettle();
      expect(find.text(action), findsNothing);
      grants['hrv'] = 'authorized';
      await app.refreshHealthPermissions();
      await t.pumpAndSettle();
      expect(find.text(action), findsOneWidget);
      await app.setHealthOptional(HealthPermType.hrv, false);
      await t.pumpAndSettle();
      expect(find.text(action), findsNothing);
      await app.setHealthOptional(HealthPermType.hrv, true);
      await app.setHealthSync(false);
      await t.pumpAndSettle();
      expect(find.text(action), findsNothing);
    },
  );

  for (final (language, sync) in [
    ('en', 'Sync'),
    ('de', 'Synchronisieren'),
    ('fr', 'Synchroniser'),
  ]) {
    testWidgets('HRV consent above the fold at 320x568 200% ($language)', (
      t,
    ) async {
      await openSettings();
      await recordHrvBlock(start);
      await pump(
        t,
        locale: Locale(language),
        size: const Size(320, 568),
        textScaler: const TextScaler.linear(2.0),
      );
      final l = AppLocalizations.of(t.element(find.byType(HealthStoreScreen)))!;
      final row = find.text(l.healthApplePastHrv);
      await t.scrollUntilVisible(
        row,
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await t.pumpAndSettle();
      await t.tap(row);
      await t.pumpAndSettle();

      final dialog = find.byType(AlertDialog);
      Finder inside(Finder match) =>
          find.descendant(of: dialog, matching: match);
      final scroll = inside(find.byType(Scrollable));
      expect(t.state<ScrollableState>(scroll).position.pixels, 0);
      final viewport = t.getRect(scroll);
      for (final label in ['Apple Health', 'RMSSD', 'SDNN']) {
        final text = inside(find.textContaining(label));
        expect(MediaQuery.textScalerOf(t.element(text)).scale(16), 32);
        final bounds = t.getRect(text);
        expect(
          viewport.intersect(bounds),
          bounds,
          reason: '$label in $viewport',
        );
      }
      expect(
        inside(find.bySemanticsLabel(l.healthAppleRecoveryHrv)),
        findsOneWidget,
      );
      expect(inside(find.text(l.activityConfirm)), findsNothing);
      for (final label in [l.actionCancel, sync]) {
        final button = inside(find.widgetWithText(TextButton, label));
        expect(button.hitTestable(), findsOneWidget);
        final size = t.getSize(button);
        expect(size.width, greaterThanOrEqualTo(44));
        expect(size.height, greaterThanOrEqualTo(44));
      }
      await t.tap(inside(find.text(l.actionCancel)));
      await t.pumpAndSettle();
      expect(dialog, findsNothing);
      expect(writes, isEmpty);
    });
  }

  testWidgets(
    'revoking both grants during confirmation directs users to Apple Health permissions',
    (t) async {
      await openSettings();
      await recordHrvBlock(start);
      await pump(t);
      final before = await Prefs.readStored();
      await t.tap(find.text(action));
      await t.pumpAndSettle();
      grants['hrv'] = grants['rmssd'] = 'denied';
      await t.tap(find.text('Sync'));
      await t.pumpAndSettle();
      await drain();
      expect(writes, isEmpty);
      expect(await Prefs.readStored(), before);
      expect(find.text(action), findsNothing);
      expect(find.textContaining('Apple Health permissions'), findsOneWidget);
      expect(find.textContaining('storage'), findsNothing);

      grants['hrv'] = 'authorized';
      await app.refreshHealthPermissions();
      await t.pumpAndSettle();
      await t.tap(find.text(action));
      await t.pumpAndSettle();
      expect(find.textContaining('SDNN'), findsOneWidget);
      expect(find.textContaining('RMSSD'), findsNothing);
    },
  );

  testWidgets(
    'accessible scoped confirmation: cancel, refused save, retry and hide',
    (t) async {
      await openSettings();
      await recordHrvBlock(start);
      grants['rmssd'] = 'unsupported';
      await pump(t);
      expect(find.semantics.byLabel(action), findsOneWidget);
      expect(
        t.getSemantics(find.text(action)),
        isSemantics(
          label: action,
          isButton: true,
          hasTapAction: true,
          isFocusable: true,
        ),
      );
      final before = await Prefs.readStored();
      await t.tap(find.text(action));
      await t.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('SDNN'), findsOneWidget);
      expect(find.bySemanticsLabel('HRV (SDNN)'), findsOneWidget);
      expect(find.textContaining('RMSSD'), findsNothing);
      expect(find.textContaining('5-minute'), findsOneWidget);
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
      expect(await Prefs.readStored(), before);
      expect(writes, isEmpty);
      SharedPreferencesStorePlatform.instance = FailingPreferencesStore(
        SharedPreferencesStorePlatform.instance,
        key: 'health_hrv_from_ms',
        throws: false,
      );
      await t.tap(find.text(action));
      await t.pumpAndSettle();
      await t.tap(find.text('Sync'));
      await t.pumpAndSettle();
      await drain();
      final l = AppLocalizations.of(t.element(find.byType(HealthStoreScreen)))!;
      expect(find.text(l.journalComposeSaveFailed), findsOneWidget);
      expect(find.textContaining('Apple Health permissions'), findsNothing);
      expect(await Prefs.readStored(), before);
      expect(writes, isEmpty);
      await t.pump(const Duration(seconds: 5));
      await t.pumpAndSettle();
      await t.tap(find.text(action));
      await t.pumpAndSettle();
      await t.tap(find.text('Sync'));
      await t.pumpAndSettle();
      expect(prefs.getInt('health_hrv_from_ms'), inInclusiveRange(1, start));
      expect(prefs.getInt('health_rmssd_from_ms'), now);
      expect(find.text(action), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
    },
  );
}
