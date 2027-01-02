import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/health/apple_sync_history.dart';
import 'package:openstrap_edge/health/health_export.dart';
import 'package:openstrap_edge/health/health_permission_status.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/sync/background_sync.dart';
import 'package:openstrap_edge/sync/paired_device.dart';
import 'package:openstrap_edge/ui2/onboarding/relay_setup.dart';
import 'package:openstrap_edge/ui2/ui2.dart' show buildTheme;
import 'package:openstrap_protocol/openstrap_protocol.dart' show PacketType, kGen5V26InnerLen;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sqflite/sqflite.dart';

import 'support/ed2a_recalc_fixture.dart' show edInit, edFresh, edDrop;
import 'support/failing_preferences_store.dart';
import 'support/gen5_history_link.dart';
import 'support/oxygen_night.dart';

void main() {
  edInit();
  const channel = MethodChannel('openstrap/health_auth');
  const key = 'health_oxygen_saturation_from_ms';
  const type = 'oxygen_saturation';
  late OxygenFixture f;
  late String status;
  String? oxygenStatus;
  late String reply;
  List<List<int>>? legacyOxygen;
  late Completer<void> firstWrite;
  final writes = <Map<String, Object?>>[];
  final sdnn = <Map<String, Object?>>[];
  final requests = <List<Object?>>[];
  setUp(() async {
    await edFresh('apple_oxygen_test.db');
    SharedPreferences.setMockInitialValues({
      'health_sync': true,
      Prefs.appleCoreTypes: '',
      key: 1,
      'health_direct_oxygen_scope': 'retired',
    });
    await Prefs.reload();
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    writes.clear();
    sdnn.clear();
    firstWrite = Completer<void>();
    requests.clear();
    status = 'authorized';
    oxygenStatus = null;
    reply = 'written';
    legacyOxygen = null;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      final args = call.arguments as Map;
      switch (call.method) {
        case 'legacyIntervals':
          expect(args['types'], [type]);
          return {type: ?legacyOxygen};
        case 'requestWrite':
          requests.add(args['types'] as List<Object?>);
          if (oxygenStatus == 'notDetermined' && requests.last.contains(type)) {
            oxygenStatus = 'authorized';
          }
          return true;
        case 'writeStatus':
          return [
            for (final t in args['types'] as List)
              {'type': t, 'status': t == type ? oxygenStatus ?? status : status},
          ];
        case 'saveOxygenSaturation':
          writes.add(Map<String, Object?>.from(args));
          if (!firstWrite.isCompleted) firstWrite.complete();
          if (reply == 'lost') throw PlatformException(code: 'interrupted');
          return reply;
        case 'saveHrvWindow':
          sdnn.add(Map<String, Object?>.from(args));
          return 'written';
        default:
          fail('Unexpected Health call ${call.method}');
      }
    });
    addTearDown(
      () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    f = OxygenFixture(
      apple: true,
      seconds: 3660,
      date: dayLabelBefore(todayLabel(), 1),
    );
    await f.open(
      identity: Gen5HistoryLink.helloBody()..setAll(91, [50, 43, 2]),
    );
    f.app.healthSyncEnabled = true;
    expect(f.app.oxygen.sharing, isFalse);
  });
  tearDown(edDrop);

  Future<void> resetSetup() async {
    final prefs = await SharedPreferences.getInstance();
    for (final name in [key, kHealthSyncPref, Prefs.appleCoreTypes]) {
      await prefs.remove(name);
    }
    f.app.healthSyncEnabled = false;
    status = 'notDetermined';
  }

  for (final includeOxygen in [true, false]) {
    testWidgets('setup requests exactly the confirmed measurements once, oxygen: $includeOxygen', (t) async {
      await resetSetup();
      await t.pumpWidget(ChangeNotifierProvider<AppState>.value(
        value: f.app,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: buildTheme(Brightness.light),
          home: RelaySetup(initial: RelaySetupStep.health, onDone: () {}),
        ),
      ));
      await t.pumpAndSettle();
      Future<void> tap(String label) async {
        await t.ensureVisible(find.text(label));
        await t.pumpAndSettle();
        await t.tap(find.text(label));
      }
      if (!includeOxygen) await tap('Blood Oxygen');
      await tap('Review and share');
      await t.pumpAndSettle();
      expect(requests, isEmpty);
      expect(writes, isEmpty);
      expect(f.app.healthSyncEnabled, isFalse);
      expect(f.app.oxygen.sharing, isFalse);
      await tap('Confirm');
      // The paired grant is persisted in the real synthetic SQLite archive.
      for (var i = 0; i < 300 && f.app.healthPermissions.isEmpty; i++) {
        await t.pump(const Duration(milliseconds: 50));
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      }
      await t.pumpAndSettle();
      final selected = {
        ...appleCoreTypes,
        ...appleOptionalPrefs.keys,
        if (includeOxygen) HealthPermType.oxygenSaturation,
      };
      expect(f.app.healthSyncEnabled, isTrue);
      expect(f.app.healthCore, appleCoreTypes);
      expect(f.app.healthOptional, appleOptionalPrefs.keys.toSet());
      expect(f.app.oxygen.sharing, includeOxygen);
      final keys = selected.map((t) => t.key);
      expect(requests.single, unorderedEquals(keys));
      expect(f.app.healthPermissions.keys, unorderedEquals(keys));
      expect(writes, isEmpty);
      await t.pumpWidget(const SizedBox.shrink());
    });
  }

  test('setup allows oxygen alone and never prompts again after denial', () async {
    await resetSetup();
    expect(await f.app.saveAppleSelection({HealthPermType.oxygenSaturation}), isTrue);
    expect(requests.single, [type]);
    expect(f.app.healthCore, isEmpty);
    expect(f.app.healthOptional, isEmpty);
    status = 'denied';
    await f.app.requestHealth();
    expect(requests, hasLength(1));
    expect(f.app.healthPermissions, {type: HealthWriteAuth.denied});
    expect(writes, isEmpty);
  });

  test('setup rolls back a refused oxygen timestamp before a narrower retry', () async {
    await resetSetup();
    final original = SharedPreferencesStorePlatform.instance;
    SharedPreferencesStorePlatform.instance = FailingPreferencesStore(original, key: key);
    addTearDown(() => SharedPreferencesStorePlatform.instance = original);
    final before = await Prefs.readStored();
    expect(await f.app.saveAppleSelection({
      HealthPermType.sleep, HealthPermType.hrv, HealthPermType.oxygenSaturation,
    }), isFalse);
    expect(await Prefs.readStored(), before);
    expect(f.app.healthSyncEnabled, isFalse);
    expect(f.app.oxygen.sharing, isFalse);
    expect(requests, isEmpty);
    expect(await f.app.saveAppleSelection({HealthPermType.steps}), isTrue);
    expect(requests.single, ['steps']);
    await f.restartApple();
    expect(f.app.oxygen.sharing, isFalse);
  });

  test('setup cannot revive a refused oxygen stop in a combined sheet', () async {
    status = 'notDetermined';
    await LocalDb.setCursor(LocalDb.kOxygenShareDenied, '1');
    await f.app.oxygen.refresh();
    expect(f.app.oxygen.stopPending, isTrue);
    await f.app.requestHealth();
    status = 'authorized';
    await f.app.checkHealth();
    expect(f.app.healthState, HealthLinkState.needsPermission);
    expect(writes, isEmpty);
    expect(requests, isEmpty);
    expect(f.app.oxygen.sharing, isFalse);
    expect(await LocalDb.getCursor(LocalDb.kOxygenShareDenied), '1');
  });

  Future<void> allow() async {
    final start = DateTime.fromMillisecondsSinceEpoch(f.start * 1000 - 1);
    expect(
      await withClock(Clock.fixed(start), () => f.app.setOxygenSharing(true)),
      isTrue,
    );
    expect(requests, isEmpty);
  }

  Future<void> night({
    int spacing = 1200,
    bool awake = false,
    bool missingWindow = false,
    bool imported = false,
    int? backgroundEnd,
    Gen5HistoryLink? headless,
  }) async {
    var link = headless ?? f.link;
    link.engine.setBackground(backgroundEnd != null);
    link.engine.debugClaimHistoryTask();
    for (var page = 0; page < f.seconds;) {
      if (page == backgroundEnd) {
        await link.complete();
        expect(writes, isEmpty);
        expect(link.acknowledgements.last.$2, link.acknowledgements.last.$1);
        if (headless != null) {
          await link.engine.debugDropLink();
          expect(await link.engine.settleShutdownBanks(), isTrue);
          final archive = await openDatabase(
            '${f.folder.path}/local-readings.db',
            readOnly: true,
          );
          final prefixReceipts = await archive.query(
            'receipt',
            columns: ['start', 'end'],
          );
          await archive.close();
          final prefix = await (await LocalDb.instance).rawQuery(
            'SELECT device_family, count(*) AS n FROM decoded_onehz GROUP BY device_family',
          );
          expect(prefix, [
            {'device_family': 'gen5', 'n': page},
          ]);
          await LocalDb.close();
          // App startup opens the store to resolve the primary before any
          // foreground transfer. Opening it during a drain invalidates proof.
          f.app.paired = await PairedDevice.load();
          await f.app.oxygen.restoreForSync();
          expect(prefixReceipts, [
            {'start': f.start, 'end': f.start + page - 1},
          ], reason: 'headless receipt before foreground');
          f.link.page = link.page;
          link = f.link;
        }
        link.engine.setBackground(false);
        link.engine.debugClaimHistoryTask();
      }
      final edge = backgroundEnd != null && page < backgroundEnd
          ? backgroundEnd
          : f.seconds;
      final end = (page + 610).clamp(page, edge);
      final rows = <Uint8List>[];
      for (var i = page; i < end; i++) {
        final offset = i - 10;
        final window = offset ~/ spacing;
        final t = offset % spacing;
        final raw =
            offset < 0 ||
                t >= 30 ||
                window > 2 ||
                (missingWindow && window == 1)
            ? 0
            : window == 1
            ? 225
            : window == 2
            ? 98
            : t < 5
            ? 95
            : 128;
        final frame = f.frame(i, raw);
        if (awake && i == 11) frame[73] = 8;
        rows.add(frame);
      }
      link.burst(rows);
      await link.settle();
      page = end;
    }
    await f.link.complete();
    await f.saveNight(imported: imported);
    expect(f.app.oxygen.value.nights[f.day]?.value, imported ? isNull : 96.5);
  }

  for (final (revision, reordered) in [(1, false), (1, true), (3, true)]) {
    test('50.44.1.0 mixed V18/V26, hello $revision, reordered: $reordered, exports once across replay and restart', () async {
      await f.link.engine.debugDropLink();
      final identity = revision == 1
          ? Gen5HistoryLink.helloBody()
          : Gen5HistoryLink.shiftedHello();
      identity.setAll(revision == 1 ? 91 : 96, [50, 44, 1, 0]);
      await f.link.connect(identity: identity);
      await f.app.oxygen.restoreForSync();
      expect(f.app.oxygen.value.enabled, isTrue);
      await allow();
      Uint8List optical(int i) {
        final row = Uint8List(kGen5V26InnerLen)..setAll(0, [PacketType.historicalData, 26, 0x80]);
        ByteData.sublistView(row)
          ..setUint32(3, 100 + i, Endian.little)
          ..setUint32(7, f.start + i, Endian.little)
          ..setInt32(15, 1200, Endian.little);
        return row;
      }

      Future<void> transfer() async {
        f.link.engine.debugClaimHistoryTask();
        for (var page = 0; page < f.seconds; page += 610) {
          final rows = <Uint8List>[];
          for (var i = page; i < page + 610; i++) {
            final j = reordered && i == 12 ? 13 : reordered && i == 13 ? 12 : i;
            rows.add(f.frame(j, j >= 10 && j < 15 ? 97 : 0));
            if (j == page + 12) rows.add(optical(j));
          }
          f.link.burst(rows);
          await f.link.settle();
        }
        await f.link.complete();
        await f.saveNight();
        expect(f.link.acknowledgements, [
          for (final token in f.link.commits) (token, token),
        ]);
        expect(f.app.oxygen.value.nights[f.day]?.value, 97);
      }

      await transfer();
      expect(f.link.commits, hasLength(6));
      final db = await LocalDb.instance;
      expect(await db.query('decoded_onehz', columns: ['rec_ts']), hasLength(f.seconds));
      expect(await db.rawQuery("SELECT counter FROM ${LocalDb.rawArchiveView} "
          "WHERE reason='undecodable_rec_v26'"), hasLength(6));
      await firstWrite.future.timeout(const Duration(seconds: 10));
      await f.app.healthSyncNow();
      expect(writes.single['value'], 97);
      expect(writes.single['day'], f.day);
      await transfer();
      await f.app.healthSyncNow();
      await f.restartApple();
      expect(f.app.oxygen.value.nights[f.day]?.value, 97);
      expect(await f.app.healthSyncNow(), 0);
      expect(writes, hasLength(1));
      expect(requests, isEmpty);
    });
  }

  for (final preauthorized in [false, true]) {
    test('combined setup delivers when only oxygen is granted, preauthorized: $preauthorized', () async {
      await resetSetup();
      await night();
      status = 'denied';
      oxygenStatus = preauthorized ? 'authorized' : 'notDetermined';
      final selected = {...appleCoreTypes, ...appleOptionalPrefs.keys, HealthPermType.oxygenSaturation};
      expect(await f.app.saveAppleSelection(selected), isTrue);
      expect(requests.single, unorderedEquals([
        for (final t in selected)
          if (!preauthorized || t.key != type) t.key,
      ]));
      expect(f.app.healthPermissions[type], HealthWriteAuth.authorized);
      expect(f.app.healthState, HealthLinkState.ready);
      await firstWrite.future.timeout(const Duration(seconds: 4));
      expect(writes, hasLength(1));
      await f.app.resumeAppleHealth();
      await f.app.healthSyncNow();
      expect(writes, hasLength(1));
      expect(requests, hasLength(1));
    });
  }

  test(
    'combined daytime SDNN and oxygen keep distinct grants and receipts on retry',
    () async {
      await allow();
      reply = 'pending';
      await night();
      await firstWrite.future.timeout(const Duration(seconds: 10));
      await f.app.healthSyncNow();
      expect(sdnn, isEmpty);
      final pending = writes.first;
      final start = localDayStartSec(f.day)! + 600;
      await f.link.sync([
        for (var second = 0; second < 300; second++)
          f.frame(start - f.start + second, 0)..[73] = 8,
      ]);
      await Prefs.setIntAcked('health_hrv_from_ms', start * 1000 - 1000);
      reply = 'written';
      final before = writes.length;
      expect(await f.app.healthSyncNow(), 1);
      // New daytime inputs invalidate the existing sleep proof. SDNN can
      // proceed, but the pending oxygen attempt must wait for re-derivation.
      expect(writes, hasLength(before));
      expect(
        (await AppleSyncHistory.load(f.day)).entries.single.type.key,
        'hrv',
      );
      expect(sdnn.single['type'], 'hrv');
      expect(sdnn.single['startTime'], start * 1000);
      expect(sdnn.single['endTime'], (start + 300) * 1000);
      expect(sdnn.single['nnCount'], greaterThanOrEqualTo(21));
      await f.saveNight();
      await f.app.healthSyncNow();
      expect(writes, hasLength(before + 1));
      expect(writes.last, pending);
      final history = await AppleSyncHistory.load(f.day);
      expect(
        history.entries.map((e) => e.type.key),
        unorderedEquals([type, 'hrv']),
      );
      expect(
        history.entries.every((e) => e.status == AppleSyncStatus.sent),
        isTrue,
      );
      final sent = writes.length;
      await LocalDb.close();
      expect(await f.app.healthSyncNow(), 0);
      expect(writes, hasLength(sent));
      expect(sdnn, hasLength(1));
    },
  );

  for (final state in [
    'connected',
    'shifted',
    'offline',
    'offline without serial',
  ]) {
    test('Steps and oxygen choices persist with $state pairing', () async {
      if (state != 'connected') {
        await f.link.engine.debugDropLink();
        f.app.device.connection = 'disconnected';
        if (state == 'offline without serial') {
          await PairedDevice.clear();
          await PairedDevice.save(
            OxygenFixture.remote,
            null,
            generation: 'gen5',
          );
          await f.restartApple();
          expect(f.app.paired!.serial, isNull);
        }
        if (state == 'shifted') {
          await f.link.connect(identity: Gen5HistoryLink.shiftedHello());
          f.app.device.connection = 'connected';
        }
      }
      expect(await f.app.saveAppleSelection({HealthPermType.steps}), isTrue);
      expect(f.app.healthCore, {HealthPermType.steps});
      expect(f.app.oxygen.value.enabled, isTrue);
      expect(f.app.oxygen.sharing, isFalse);
      final from = DateTime.fromMillisecondsSinceEpoch(f.start * 1000 - 1);
      expect(
        await withClock(Clock.fixed(from), () => f.app.setOxygenSharing(true)),
        isTrue,
      );
      await f.app.healthSyncNow();
      expect(writes, isEmpty);
      await f.restartApple();
      expect(f.app.healthCore, {HealthPermType.steps});
      expect(f.app.oxygen.sharing, isTrue);
      if (state == 'offline without serial') {
        await f.link.connect(
          id: 'AA:BB:CC:DD:EE:02',
          identity: Gen5HistoryLink.shiftedHello(),
        );
        await f.app.oxygen.refresh();
        await f.link.sync(f.rows);
        await f.saveNight();
        expect(f.app.oxygen.value.nights, isEmpty);
        expect(writes, isEmpty);
        await f.link.engine.debugDropLink();
      }
      await f.link.connect(identity: Gen5HistoryLink.shiftedHello());
      await f.link.sync(f.rows);
      await f.saveNight();
      expect(f.app.oxygen.reading(f.day)?.percent, 94.5);
      await firstWrite.future.timeout(const Duration(seconds: 10));
      await f.app.healthSyncNow();
      expect(writes.single['value'], 94.5);
    });
  }

  test(
    'unrelated HELLO cannot bind the saved primary or contribute after restart',
    () async {
      await f.link.engine.debugDropLink();
      await f.link.connect(
        id: 'AA:BB:CC:DD:EE:02',
        identity: Gen5HistoryLink.helloBody()..[49] = 2,
      );
      await allow();
      await f.app.healthSyncNow();
      await f.restartApple();
      expect(f.app.oxygen.sharing, isTrue);
      await f.link.connect(id: 'AA:BB:CC:DD:EE:02', hello: false);
      await f.link.sync(f.rows);
      await f.saveNight();
      await f.app.healthSyncNow();
      expect(writes, isEmpty);
      final archive = await openDatabase(
        '${f.folder.path}/local-readings.db',
        readOnly: true,
      );
      try {
        expect(
          (await archive.query('permission')).single['hardware'],
          isNotNull,
        );
        expect(await archive.query('receipt'), isEmpty);
      } finally {
        await archive.close();
      }
      expect(f.link.acknowledgements.single.$2, f.link.commits.single);
      await f.link.engine.debugDropLink();
      await f.link.connect();
      await f.link.sync(f.rows);
      await f.saveNight();
      await firstWrite.future.timeout(const Duration(seconds: 10));
      await f.app.healthSyncNow();
      expect(writes.single['value'], 94.5);
      expect(requests, isEmpty);
    },
  );

  test(
    'replacement before Home opens revokes the restored oxygen grant',
    () async {
      await allow();
      await f.app.healthSyncNow();
      final next = Gen5HistoryLink();
      final fresh = AppState.forTesting(engine: next.engine)
        ..paired = await PairedDevice.load();
      addTearDown(fresh.dispose);
      await fresh.oxygen.restoreForSync();
      expect(fresh.oxygen.sharing, isTrue);
      await PairedDevice.save('another', 'OTHER', generation: 'gen5');
      fresh.paired = await PairedDevice.load();
      expect(fresh.oxygen.sharing, isFalse);
      expect(next.engine.oxygenReceiver, isNull);
      await fresh.oxygen.restoreForSync();
      expect(fresh.oxygen.value.enabled, isTrue);
      expect(fresh.oxygen.sharing, isFalse);
      expect(fresh.oxygen.value.nights, isEmpty);
      await f.app.oxygen.refresh();
      expect(f.app.oxygen.sharing, isFalse);
      expect(writes, isEmpty);
    },
  );

  test(
    'serialless paired Gen5 restores background capture and sends once across restart',
    () async {
      await f.link.engine.debugDropLink();
      await PairedDevice.clear();
      await PairedDevice.save(
        OxygenFixture.remote.toLowerCase(),
        null,
        generation: 'gen5',
      );
      f.app.paired = await PairedDevice.load();
      expect(f.app.paired!.serial, isNull);
      await f.link.connect(identity: Gen5HistoryLink.shiftedHello());
      await allow();
      final paired = f.app.paired!;
      final engine = createHeadlessSyncEngine(
        paired: paired,
        relayHistoryChecks: true,
      );
      final link = Gen5HistoryLink(engine: engine);
      await connectHeadless(engine, () async {
        await link.connect(identity: Gen5HistoryLink.shiftedHello()..[49] = 22);
        return true;
      }, paired: paired);
      await night(backgroundEnd: 1830, headless: link);
      await firstWrite.future.timeout(const Duration(seconds: 10));
      await f.app.healthSyncNow();
      expect(writes.single['value'], 96.5);
      await LocalDb.close();
      await PairedDevice.save(OxygenFixture.remote, null, generation: 'gen5');
      final next = Gen5HistoryLink();
      final fresh =
          AppState.forTesting(
              engine: next.engine,
              healthExporter: HealthExporter(isApple: true),
            )
            ..paired = await PairedDevice.load()
            ..healthSyncEnabled = true;
      addTearDown(next.engine.debugDropLink);
      addTearDown(fresh.dispose);
      await fresh.oxygen.restoreForSync();
      await next.connect(hello: false);
      await fresh.oxygen.refresh();
      expect(fresh.oxygen.reading(f.day)?.percent, 96.5);
      await fresh.healthSyncNow();
      expect(writes, hasLength(1));
      expect(requests, isEmpty);
    },
  );

  test(
    'headless oxygen prefix is durable before a foreground tail without replay',
    () async {
      await allow();
      final paired = f.app.paired!;
      final engine = createHeadlessSyncEngine(
        paired: paired,
        relayHistoryChecks: true,
      );
      final link = Gen5HistoryLink(engine: engine);
      await connectHeadless(engine, () async {
        await link.connect(
          identity: Gen5HistoryLink.helloBody()..setAll(91, [50, 43, 2]),
        );
        return true;
      }, paired: paired);
      expect(engine.oxygenReceiver, isNotNull);
      await night(backgroundEnd: 1830, headless: link);
      await f.app.healthSyncNow();
      expect(writes.single['value'], 96.5);
      expect(link.acknowledgements, hasLength(3));
      expect(f.link.acknowledgements, hasLength(3));
      for (final ack in [
        ...link.acknowledgements,
        ...f.link.acknowledgements,
      ]) {
        expect(ack.$1, ack.$2);
      }
      expect(await LocalDb.getCursor('strap_trim'), f.link.commits.last);
      expect(
        await (await LocalDb.instance).query('decoded_onehz'),
        hasLength(f.seconds),
      );
    },
  );

  test('headless capture works without sharing and never prompts', () async {
    final paired = f.app.paired!;
    final engine = createHeadlessSyncEngine(
      paired: paired,
      relayHistoryChecks: true,
    );
    await connectHeadless(engine, () async {
      expect(engine.oxygenReceiver, isNotNull);
      return false;
    }, paired: paired);
    expect(writes, isEmpty);
    expect(requests, isEmpty);
  });

  test(
    'headless withdrawal during a page keeps local evidence and ACK only',
    () async {
      await allow();
      final paired = f.app.paired!;
      final engine = createHeadlessSyncEngine(
        paired: paired,
        relayHistoryChecks: true,
      );
      final link = Gen5HistoryLink(engine: engine);
      await connectHeadless(engine, () async {
        await link.connect(
          identity: Gen5HistoryLink.helloBody()..setAll(91, [50, 43, 2]),
        );
        return true;
      }, paired: paired);
      engine.debugClaimHistoryTask();
      link.burst([for (var i = 0; i < 30; i++) f.frame(i, 95)]);
      await link.settle();
      expect(await f.app.setOxygenSharing(false), isTrue);
      await link.complete();
      await engine.debugDropLink();
      expect(await engine.settleShutdownBanks(), isTrue);
      final archive = await openDatabase(
        '${f.folder.path}/local-readings.db',
        readOnly: true,
      );
      expect(await archive.query('receipt'), hasLength(1));
      await archive.close();
      expect(link.acknowledgements.single.$2, link.commits.single);
      expect(
        await (await LocalDb.instance).query('decoded_onehz'),
        hasLength(30),
      );
      expect(writes, isEmpty);
    },
  );

  for (final (length, old, next, expected) in [
    (1, 97, 0, 97),
    (5, 97, 0, 97),
    (5, 97, 1, 97),
    (5, 97, 96, 97),
    (5, 0, 96, 96),
    (5, 1, 96, 96),
  ]) {
    test(
      'owned boundary overlap ($length seconds, $old then $next) survives replay and exports once',
      () async {
        await allow();
        const offset = 1800;
        final t = f.start + offset;
        final db = await LocalDb.instance;
        Future<Map<String, Object?>> boundary() async => (await db.rawQuery(
          'SELECT rowid, counter, ts_subsec FROM decoded_onehz WHERE rec_ts = ?',
          [t],
        )).single;
        var record = 0;
        Uint8List frame(int i, int raw, int ticks) {
          final row = f.frame(offset + i, raw, record: record++);
          ByteData.sublistView(row).setUint16(11, ticks, Endian.little);
          return row;
        }

        await f.link.sync([
          if (length > 1) ...[
            frame(-4, 94, 0),
            frame(-3, 94, 0),
            frame(-2, 99, 0),
            frame(-2, 99, 100),
            frame(-1, 99, 0),
            frame(0, old, 0),
          ],
          frame(0, old, 0),
        ]);
        final before = await boundary();
        expect(before['ts_subsec'], 0);
        final path = '${f.folder.path}/local-readings.db';
        final archive = await openDatabase(path);
        final original = (await archive.query('receipt')).single;
        final breaks = jsonDecode(original['row_breaks'] as String) as List;
        if (length > 1) {
          expect(breaks.map((run) => run[0]), [t - 2, t]);
        }
        final data = jsonDecode(original['bursts'] as String) as Map;
        await archive.update('receipt', {
          'bursts': jsonEncode({...data, 'from': 123}),
        });
        await archive.close();

        final tail = [
          frame(0, next, 32440),
          for (var i = 1; i <= 4; i++) frame(i, i <= 2 ? 94 : 99, 32440),
        ];
        await f.link.sync(tail);
        final after = await boundary();
        expect(after['counter'], (before['counter'] as int) + 1);
        expect(after['ts_subsec'], 32440);
        expect(after['rowid'], isNot(before['rowid']));
        expect(f.link.acknowledgements, hasLength(2));
        await f.saveNight();
        expect(f.app.oxygen.value.nights[f.day]?.value, expected);
        await f.app.healthSyncNow();
        expect(writes.single['value'], expected);

        await f.link.sync(tail);
        expect(f.app.oxygen.value.failed, isFalse);
        final replay = await boundary();
        expect(replay['rowid'], isNot(after['rowid']));
        final reopened = await openDatabase(path);
        final spans = await reopened.query('receipt', orderBy: 'start');
        await reopened.close();
        expect(spans, hasLength(length == 1 ? 1 : 2));
        if (length > 1) {
          final prefix = spans.first;
          expect([prefix['start'], prefix['end']], [t - 4, t - 1]);
          expect(prefix['first_row'], original['first_row']);
          expect(jsonDecode(prefix['row_breaks'] as String), [breaks.first]);
          expect(jsonDecode(prefix['bursts'] as String), {
            'from': 123,
            'points': (data['points'] as List).take(4).toList(),
          });
        }
        expect([spans.last['start'], spans.last['end']], [t, t + 4]);
        expect(spans.last['first_row'], replay['rowid']);
        await f.saveNight();
        expect(await f.app.healthSyncNow(), 0);
        await f.restartApple();
        final night = f.app.oxygen.value.nights[f.day]!;
        expect(night.value, expected);
        expect(night.legacyDigestGrants, contains(123));
        await f.app.healthSyncNow();
        expect(writes, hasLength(1));
      },
    );
  }

  test('unowned boundary replacement invalidates the night', () async {
    await f.link.sync([for (var i = 0; i < 6; i++) f.frame(i, 97)]);
    await f.saveNight();
    expect(f.app.oxygen.value.nights[f.day]?.value, 97);
    final db = await LocalDb.instance;
    await db.rawInsert(
      'INSERT OR REPLACE INTO decoded_onehz SELECT * FROM decoded_onehz WHERE rec_ts = ?',
      [f.start + 5],
    );
    await f.saveNight();
    final night = f.app.oxygen.value.nights[f.day]!;
    expect(night.pending, isFalse);
    expect(night.value, isNull);
  });

  for (final legacy in [false, true]) {
    final shape = legacy ? 'aggregate boundary' : 'interior';
    test('refuse $shape overlap', () async {
      await f.link.sync([for (var i = 0; i < 5; i++) f.frame(i, 97)]);
      if (legacy) {
        await f.reopenV3([f.start, f.start + 4, 5, 97.0], consent: 1);
      }
      await f.link.sync([
        for (var i = 0; i < 5; i++)
          f.frame((legacy ? 4 : 2) + i, 96, record: 5 + i),
      ]);
      expect(f.link.acknowledgements, hasLength(2));
      expect(f.app.oxygen.value.failed, isTrue);
      await f.saveNight();
      expect(f.app.oxygen.value.nights[f.day]?.value, isNull);
      expect(writes, isEmpty);
    });
  }

  for (final split in [null, 1830, 1220, 13]) {
    test(
      'new eligible R18 night schedules a single percentage and a dated receipt (background end $split)',
      () async {
        await allow();
        await night(backgroundEnd: split);
        expect(f.link.acknowledgements, [
          for (final token in f.link.commits) (token, token),
        ]);
        expect(await LocalDb.getCursor('strap_trim'), f.link.commits.last);
        expect(
          await (await LocalDb.instance).query('decoded_onehz'),
          hasLength(f.seconds),
        );
        await firstWrite.future.timeout(const Duration(seconds: 10));
        await f.app.healthSyncNow();
        expect(writes, hasLength(1));
        final sample = writes.single;
        final wakeMs = (f.start + f.seconds - 1) * 1000;
        // This fixture's midpoint is yesterday; stay on the wake day.
        expect(sample, {
          'type': type,
          'day': f.day,
          'startTime': wakeMs - 1000,
          'endTime': wakeMs - 1000,
          'value': 96.5,
          'source': 'band',
          'deviceFamily': 'gen5',
          'method': 'overnight_spo2_v2',
          'consentFrom': f.start * 1000 - 1,
          'version': isPositive,
        });
        expect(sample['value'], isA<double>());
        expect(sample['version'], isA<int>());
        final entry = (await AppleSyncHistory.load(f.day)).entries.single;
        expect(entry.status, AppleSyncStatus.sent);
        expect(entry.start, entry.end);
        expect(dayLabelOf(entry.start!), f.day);
        expect(entry.value, 96.5);
        expect(entry.unit, '%');
        expect(await f.app.healthSyncNow(), 0);
        expect(writes, hasLength(1));
      },
    );
  }

  // Keep the manual sleep window fixed and bind the current input proof
  // to the edge at which the night was derived.
  Future<void> deriveAt(
    int edge, {
    bool finalized = true,
    bool confirmed = false,
  }) async {
    final db = await LocalDb.instance;
    final row = (await LocalDb.dayResult(f.day))!;
    final bundle = jsonDecode(row['payload_json'] as String) as Map;
    if (confirmed) {
      await LocalDb.putSleepOverride(
        dayId: f.day,
        onsetTs: f.start,
        offsetTs: f.start + f.seconds - 1,
        source: 'confirmed',
      );
      bundle['sleep_source'] = 'confirmed';
    }
    bundle['data_edge_sec'] = bundle['health_primary_edge_sec'] = edge;
    bundle['health_sleep_proof'] = LocalDb.healthSleepProof(
      await LocalDb.healthSleepInputs(db, f.day),
      bundle,
    );
    await db.update(
      'day_result',
      {'payload_json': jsonEncode(bundle), 'finalized': finalized ? 1 : 0},
      where: 'day_id = ?',
      whereArgs: [f.day],
    );
    await f.app.oxygen.refresh();
  }

  test(
    'confirmed oxygen survives a saved +5s burst but not unread history',
    () async {
      await allow();
      status = 'denied';
      final edge = f.start + f.seconds - 1 + 90;
      final newest = edge + 5;
      final now = DateTime.fromMillisecondsSinceEpoch((newest + 1000) * 1000);
      await withClock(Clock.fixed(now), () async {
        await f.link.sync([
          ...f.rows.take(30),
          f.frame(edge - f.start, 0, record: 30),
        ]);
        await f.saveNight();
        await deriveAt(edge, finalized: false, confirmed: true);
        expect(f.app.oxygen.reading(f.day)?.percent, 94.5);
        await f.link.sync([f.frame(newest - f.start, 0, record: 31)]);
        Future<void> report(int gap) => LocalDb.upsertSyncLedgerEntry(
          status: 'complete',
          metaPatch: {'strap_history_newest_ts': newest + gap},
        );
        await report(0);
        await deriveAt(edge, finalized: false);
        await f.app.healthSyncNow();
        expect(f.app.oxygen.reading(f.day)?.percent, 94.5);
        await f.restartApple();
        await f.app.oxygen.refresh();
        expect(f.app.oxygen.reading(f.day)?.percent, 94.5);
        status = 'authorized';
        for (final gap in [120, 600]) {
          await report(gap);
          await f.app.healthSyncNow();
          expect(f.app.oxygen.value.nights[f.day]?.pending, isTrue);
          expect(writes, isEmpty);
        }
        await report(0);
        await f.app.oxygen.refresh();
        await f.app.healthSyncNow();
        await f.app.healthSyncNow();
        expect(writes.single['value'], 94.5);
      });
    },
  );

  for (final nextDay in [true, false]) {
    test(
      'oxygen retries once after fully saved ${nextDay ? 'next day 00:10' : 'settled daytime +5s'}',
      () async {
        await allow();
        status = 'denied';
        await night();
        final edge = f.start + f.seconds - 1 + 3600;
        final newest = nextDay ? localDayEndSec(f.day)! + 600 : edge + 5;
        final now = DateTime.fromMillisecondsSinceEpoch((newest + 60) * 1000);
        await withClock(Clock.fixed(now), () async {
          await f.link.sync([f.frame(edge - f.start, 0, record: f.seconds)]);
          await deriveAt(edge, finalized: nextDay);
          await f.app.healthSyncNow();
          expect(f.app.oxygen.reading(f.day)?.percent, 96.5);
          expect(writes, isEmpty);
          final frozen = await LocalDb.dayResult(f.day);

          await f.link.sync([
            f.frame(newest - f.start, 0, record: f.seconds + 1),
          ]);
          expect(
            await LocalDb.healthPrimaryEdge(await LocalDb.instance),
            newest,
          );
          await LocalDb.upsertSyncLedgerEntry(
            status: 'complete',
            metaPatch: {'strap_history_newest_ts': newest},
          );
          if (nextDay) {
            await f.app.oxygen.refresh();
            expect(await LocalDb.dayResult(f.day), frozen);
          } else {
            // Same-day records change the input proof, not the settled edge.
            await deriveAt(edge, finalized: false);
          }
          final initial = f.app.oxygen.reading(f.day)?.percent;
          await f.restartApple();
          await f.app.oxygen.refresh();
          await f.app.healthSyncNow();
          final reopened = f.app.oxygen.reading(f.day)?.percent;
          expect(writes, isEmpty);
          status = 'authorized';
          final retry = await f.app.healthSyncNow();
          final replay = await f.app.healthSyncNow();
          expect(
            (initial, reopened, retry, replay, writes.length),
            (96.5, 96.5, 1, 0, 1),
          );
          expect(writes.single['value'], 96.5);
        });
      },
    );
  }

  for (final gap in [120, 600]) {
    test(
      'oxygen waits for $gap seconds of strap backlog across reopen',
      () async {
        await allow();
        final wake = f.start + f.seconds - 1;
        final saved = wake + 90;
        final newest = saved + gap;
        final now = DateTime.fromMillisecondsSinceEpoch((wake + 1000) * 1000);
        Future<void> complete() => LocalDb.upsertSyncLedgerEntry(
          status: 'complete',
          metaPatch: {'strap_history_newest_ts': newest},
        );

        await withClock(Clock.fixed(now), () async {
          await f.link.sync([
            ...f.rows.take(30),
            f.frame(saved - f.start, 0, record: 30),
          ]);
          await LocalDb.upsertSyncLedgerEntry(status: 'running');
          await f.saveNight();
          await complete();
          await deriveAt(saved);
          await f.app.healthSyncNow();
          final initial = f.app.oxygen.value.nights[f.day]!;
          await f.restartApple();
          await f.app.oxygen.refresh();
          await f.app.healthSyncNow();
          final reopened = f.app.oxygen.value.nights[f.day]!;
          expect(
            (reopened.pending, reopened.value, writes.length),
            (true, null, 0),
          );
          expect((initial.pending, initial.value), (true, null));

          await deriveAt(newest);
          expect(f.app.oxygen.value.nights[f.day]?.pending, isTrue);
          await deriveAt(saved);
          await f.link.connect();
          await f.link.sync([
            for (var i = 1; i <= gap; i++)
              f.frame(saved + i - f.start, 0, record: 30 + i),
          ]);
          await complete();
          expect(
            await LocalDb.healthPrimaryEdge(await LocalDb.instance),
            newest,
          );
          await deriveAt(saved, finalized: false);
          expect(f.app.oxygen.value.nights[f.day]?.pending, isTrue);
          expect(writes, isEmpty);
          await deriveAt(newest, finalized: false);
          await firstWrite.future.timeout(const Duration(seconds: 10));
          await f.app.healthSyncNow();
          expect(writes.single['value'], 94.5);
          await f.restartApple();
          await f.app.oxygen.refresh();
          expect(f.app.oxygen.reading(f.day)?.percent, 94.5);
          expect(await f.app.healthSyncNow(), 0);
          expect(writes, hasLength(1));
        });
      },
    );
  }

  test('oxygen rechecks strap backlog before dispatch', () async {
    await allow();
    status = 'denied';
    await f.link.sync(f.rows.take(30).toList());
    await f.saveNight();
    await f.app.healthSyncNow();
    expect(f.app.oxygen.reading(f.day)?.percent, 94.5);
    await LocalDb.upsertSyncLedgerEntry(
      status: 'complete',
      metaPatch: {'strap_history_newest_ts': f.start + f.seconds + 120},
    );
    status = 'authorized';
    await f.app.healthSyncNow();
    expect(f.app.oxygen.value.nights[f.day]?.pending, isTrue);
    expect(writes, isEmpty);
    expect(
      await LocalDb.getCursor('health_apple_digest:$type:${f.day}'),
      isNull,
    );
  });

  test('invalid capture metadata keeps oxygen pending', () async {
    await allow();
    await f.link.sync(f.rows.take(30).toList());
    final db = await LocalDb.instance;
    for (final raw in ['{', '[]', '{"strap_history_newest_ts":"1"}']) {
      await db.update('sync_ledger', {
        'meta_json': raw,
      }, where: "chunk_id = 'capture'");
      await f.saveNight();
      await f.app.healthSyncNow();
      expect(f.app.oxygen.value.nights[f.day]?.pending, isTrue, reason: raw);
      expect(writes, isEmpty);
    }
  });

  test(
    'a complete early drain and extended sleep replace one wake-day point',
    () async {
      await allow();
      final wake = f.start + f.seconds - 1;
      await f.link.sync([
        ...f.rows.take(30),
        f.frame(f.seconds, 0, record: 30),
      ]);
      await withClock(
        Clock.fixed(DateTime.fromMillisecondsSinceEpoch((wake + 1) * 1000)),
        f.saveNight,
      );
      expect(f.app.oxygen.reading(f.day)?.percent, 94.5);
      await firstWrite.future.timeout(const Duration(seconds: 10));
      await f.app.healthSyncNow();
      final first = writes.single;
      expect(first['startTime'], (wake - 1) * 1000);
      const extension = 3600;
      await f.link.sync([
        for (var i = 0; i < 5; i++)
          f.frame(f.seconds + 10 + i, 96, record: 31 + i),
        f.frame(f.seconds + extension, 0, record: 36),
      ]);
      await f.saveNight(extend: extension);
      await f.app.healthSyncNow();
      final mid = (f.start + wake + extension) * 500;
      expect(writes, hasLength(2));
      expect(writes.last['day'], first['day']);
      expect(writes.last['version'], greaterThan(first['version'] as int));
      expect(writes.last['value'], isNot(first['value']));
      expect(writes.last['startTime'], mid);
      expect(writes.last['endTime'], mid);
      expect(mid, lessThan((wake + extension) * 1000));
      expect(dayLabelOf(DateTime.fromMillisecondsSinceEpoch(mid)), f.day);
      await f.saveNight(extend: extension);
      await f.app.healthSyncNow();
      expect(writes, hasLength(2));
      expect(
        (await AppleSyncHistory.load(
          f.day,
        )).entries.single.start?.millisecondsSinceEpoch,
        mid,
      );
    },
  );

  for (final overlap in ['none', 'resume', 'second derive', 'withdrawal']) {
    test(
      'sync immediately after a derive waits for oxygen: $overlap',
      () async {
        await allow();
        status = 'denied';
        const extension = 3600;
        await f.link.sync([
          ...f.rows.take(30),
          f.frame(f.seconds + extension, 0, record: 30),
        ]);
        await f.saveNight(extend: extension);
        await f.app.healthSyncNow();
        expect(writes, isEmpty);
        status = 'authorized';

        var reads = 0;
        Future<void>? resumed;
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(
          const MethodChannel('openstrap/storage'),
          (call) async {
            expect(call.method, 'oxygenMeasurementsDirectory');
            // The first read is the derive's, the second is the exporter's.
            if (++reads == 2) {
              switch (overlap) {
                case 'resume':
                  resumed = f.app.oxygen.refresh();
                case 'second derive':
                  f.app.insightsRevision.value++;
                case 'withdrawal':
                  expect(await Prefs.setIntAcked(key, 0), isTrue);
              }
            }
            return f.folder.path;
          },
        );
        f.app.insightsRevision.value++;
        expect(f.app.oxygen.value.busy, isTrue);
        expect(f.app.oxygen.value.nights, isEmpty);
        final result = await f.app.healthSyncNow();
        await resumed;
        expect(reads, greaterThanOrEqualTo(2));
        if (overlap == 'withdrawal') {
          expect(result, 0);
          expect(f.app.oxygen.sharing, isFalse);
          expect(writes, isEmpty);
          expect(
            await LocalDb.getCursor('health_apple_digest:$type:${f.day}'),
            isNull,
          );
          return;
        }
        expect(result, 1);
        final mid = (2 * f.start + f.seconds - 1 + extension) * 500;
        expect(writes.single['startTime'], mid);
        expect(writes.single['endTime'], mid);
        expect(writes.single['day'], f.day);
        f.app.insightsRevision.value++;
        expect(await f.app.healthSyncNow(), 0);
        expect(writes, hasLength(1));
      },
    );
  }

  test(
    'cold start retries a background night without Home or a manual sync',
    () async {
      await allow();
      status = 'denied';
      await night(backgroundEnd: 1830);
      await f.app.healthSyncNow();
      expect(writes, isEmpty);
      status = 'authorized';
      await f.restartApple();
      await firstWrite.future.timeout(const Duration(seconds: 10));
      await f.app.healthSyncNow();
      expect(writes.single['day'], f.day);
      expect(writes.single['startTime'], writes.single['endTime']);
      expect(
        (await AppleSyncHistory.load(f.day)).entries.single.status,
        AppleSyncStatus.sent,
      );
      expect(requests, isEmpty);
    },
  );

  test(
    'midnight wake cannot supply a strictly earlier point on that day',
    () async {
      await allow();
      await f.link.sync(f.rows);
      await f.saveNight(extend: -59);
      expect(f.app.oxygen.value.nights[f.day]?.value, 94.5);
      await f.app.healthSyncNow();
      expect(writes, isEmpty);
    },
  );

  test(
    'a night spanning the sharing choice keeps its full sleep window',
    () async {
      final late = DateTime.fromMillisecondsSinceEpoch(f.start * 1000 + 1);
      expect(
        await withClock(Clock.fixed(late), () => f.app.setOxygenSharing(true)),
        isTrue,
      );
      await night();
      await f.app.healthSyncNow();
      expect(writes.single['value'], 96.5);
    },
  );

  test(
    'oxygen lost reply survives restart and corrections and undo advance the version',
    () async {
      await allow();
      reply = 'lost';
      await night();
      await firstWrite.future.timeout(const Duration(seconds: 10));
      await f.app.healthSyncNow();
      final first = writes.first;
      expect(writes, everyElement(equals(first)));
      final pending = (await AppleSyncHistory.load(f.day)).summaries.single;
      expect(pending.pendingCount, 1);
      expect(pending.sentCount, 0);
      await LocalDb.close();
      final restarted = AppState.forTesting(
        engine: Gen5HistoryLink().engine,
        healthExporter: HealthExporter(isApple: true),
      )..paired = f.app.paired;
      addTearDown(restarted.dispose);
      await restarted.oxygen.restoreForSync();
      expect(restarted.oxygen.reading(f.day)?.percent, 96.5);
      reply = 'written';
      expect(await restarted.healthSyncNow(), 1);
      expect(writes.last, first);
      expect(await restarted.healthSyncNow(), 0);
      final before = writes.length;
      await f.saveNight(shift: 1);
      await f.app.healthSyncNow();
      expect(writes, hasLength(before + 1));
      final correction = writes.last;
      // The onset changed but the pre-midnight midpoint still falls back
      // to the same second. The correction must still advance the version.
      expect(correction['startTime'], first['startTime']);
      expect(correction['version'], greaterThan(first['version'] as int));
      await f.saveNight();
      await f.app.healthSyncNow();
      expect(writes, hasLength(before + 2));
      expect(writes.last['version'], greaterThan(correction['version'] as int));
      expect(writes.last['startTime'], first['startTime']);
      expect(
        (await AppleSyncHistory.load(
          f.day,
        )).entries.single.start?.millisecondsSinceEpoch,
        first['startTime'],
      );
      expect(
        await (await LocalDb.instance).query('decoded_onehz'),
        hasLength(f.seconds),
      );
    },
  );

  test(
    'oxygen denied, failed, retry and withdrawal never claim an unconfirmed send',
    () async {
      status = 'denied';
      await allow();
      await night();
      await f.app.healthSyncNow();
      expect(writes, isEmpty);
      final denial = await AppleSyncHistory.load(todayLabel());
      expect(denial.summaries.single.deniedCount, 1);
      expect(denial.entries, isEmpty);
      status = 'authorized';
      reply = 'failed';
      await f.app.healthSyncNow();
      expect(
        (await AppleSyncHistory.load(f.day)).entries.single.status,
        AppleSyncStatus.failed,
      );
      reply = 'written';
      await f.app.healthSyncNow();
      expect(writes.last, writes.first);
      expect(
        (await AppleSyncHistory.load(f.day)).entries.single.status,
        AppleSyncStatus.sent,
      );
      final before = writes.length;
      expect(await f.app.setOxygenSharing(false), isTrue);
      await f.saveNight(shift: 1);
      await f.app.healthSyncNow();
      expect(writes, hasLength(before));
      expect(f.app.oxygen.value.enabled, isTrue);
      expect((await Prefs.readStored([key]))[key], 0);
    },
  );

  test(
    'oxygen upgrade never shares a local-only prefix with a new tail',
    () async {
      await f.link.sync([for (var i = 0; i < 4; i++) f.frame(i, 90)]);
      await f.app.oxygen.refresh();
      await f.reopenV3([
        f.start,
        f.start + 3,
        4,
        null,
      ], consent: f.start * 1000 - 1);
      await f.link.sync([
        for (var i = 0; i < 5; i++) f.frame(4 + i, 94 + i),
        f.frame(f.seconds - 1, 0, record: 9),
      ]);
      await f.saveNight();
      await f.app.healthSyncNow();
      expect(f.link.acknowledgements, hasLength(2));
      expect(f.app.oxygen.value.nights[f.day]?.value, 96);
      expect(f.app.oxygen.reading(f.day), isNull);
      expect(writes, isEmpty);
      expect((await AppleSyncHistory.load(f.day)).entries, isEmpty);
    },
  );

  for (final gap in [1, 2, 3]) {
    test(
      'oxygen upgrade joins a consented v3 prefix across a ${gap}s gap',
      () async {
        await allow();
        await f.link.sync([for (var i = 0; i < 4; i++) f.frame(i, 90)]);
        await f.app.oxygen.refresh();
        final bins = List<int>.filled(31, 0)..[20] = 4;
        await f.reopenV3([
          f.start,
          f.start + 3,
          4,
          null,
          bins,
        ], consent: f.start * 1000 - 1);
        await f.link.sync([
          for (var i = 0; i < 5; i++)
            f.frame(3 + gap + i, 94 + i, record: 4 + i),
          f.frame(f.seconds - 1, 0, record: 9),
        ]);
        await f.saveNight();
        await firstWrite.future.timeout(const Duration(seconds: 10));
        await f.app.healthSyncNow();
        final expected = gap <= 2 ? 94.0 : 96.0;
        final receipt = (await AppleSyncHistory.load(f.day)).entries.single;
        expect(f.link.acknowledgements, hasLength(2));
        expect(receipt.status, AppleSyncStatus.sent);
        expect([
          f.app.oxygen.value.nights[f.day]?.value,
          f.app.oxygen.reading(f.day)?.percent,
          writes.single['value'],
          receipt.value,
        ], List.filled(4, expected));
        await LocalDb.close();
        await f.app.oxygen.refresh();
        expect(await f.app.healthSyncNow(), 0);
        expect(writes, hasLength(1));
      },
    );
  }

  for (final scenario in [
    'irregular cadence',
    'missing window',
    'state byte',
  ]) {
    test('staged primary oxygen still shares with $scenario', () async {
      await allow();
      await night(
        awake: scenario == 'state byte',
        spacing: scenario == 'irregular cadence' ? 1190 : 1200,
        missingWindow: scenario == 'missing window',
      );
      await firstWrite.future.timeout(const Duration(seconds: 10));
      await f.app.healthSyncNow();
      expect(writes.single['value'], f.app.oxygen.value.nights[f.day]?.value);
    });
  }

  String build37Digest() {
    final wake = (f.start + f.seconds - 1) * 1000;
    return sha256
        .convert(
          utf8.encode(
            jsonEncode({
              'type': type,
              'day': f.day,
              'value': 96.5,
              'startTime': wake - 1000,
              'endTime': wake - 1000,
              'method': 'overnight_spo2_v2',
              'source': 'band',
              'deviceFamily': 'gen5',
              'consentFrom': f.start * 1000 - 1,
              'onsetMs': f.start * 1000,
              'wakeMs': wake,
            }),
          ),
        )
        .toString();
  }

  test(
    'Build 37 saved point survives upgrade and a new sharing grant',
    () async {
      await allow();
      final cursor = 'health_apple_digest:$type:${f.day}';
      await LocalDb.setCursor(cursor, 'saved:123:${build37Digest()}');
      await night();
      await f.app.healthSyncNow();
      expect(await LocalDb.getCursor(cursor), startsWith('saved:123:'));
      expect(writes, isEmpty);
      expect(await f.app.setOxygenSharing(false), isTrue);
      await f.restartApple();
      expect(await f.app.setOxygenSharing(true), isTrue);
      await f.app.healthSyncNow();
      expect(writes, isEmpty);
    },
  );

  for (final state in ['saved', 'pending']) {
    test('Build 37 $state point survives upgrade while sharing is off', () async {
      await night();
      final oldGrant = f.start * 1000 - 1;
      final archive = await openDatabase('${f.folder.path}/local-readings.db');
      try {
        // After withdrawal, only the archived points retain the original grant.
        final rows = await archive.query('receipt');
        expect(rows, isNotEmpty);
        for (final row in rows) {
          final data = jsonDecode(row['bursts'] as String) as Map;
          await archive.update(
            'receipt',
            {
              'bursts': jsonEncode({
                'from': oldGrant,
                'points': data['points'],
              }),
            },
            where: 'start = ?',
            whereArgs: [row['start']],
          );
        }
      } finally {
        await archive.close();
      }
      await Prefs.setIntAcked(key, 0);
      final wake = (f.start + f.seconds - 1) * 1000;
      final digest = build37Digest();
      final cursor = 'health_apple_digest:$type:${f.day}';
      await LocalDb.setCursor(cursor, '$state:123:$digest');
      await f.restartApple();
      expect(f.app.oxygen.sharing, isFalse);
      expect(f.app.oxygen.value.nights[f.day]?.value, 96.5);
      await f.app.healthSyncNow();
      expect(await LocalDb.getCursor(cursor), '$state:123:$digest');
      expect(writes, isEmpty);
      status = 'denied';
      expect(await f.app.setOxygenSharing(true), isTrue);
      await f.app.healthSyncNow();
      expect(writes, isEmpty);
      status = 'authorized';
      await f.app.healthSyncNow();
      await f.restartApple();
      await f.app.healthSyncNow();
      expect(await LocalDb.getCursor(cursor), startsWith('saved:123:'));
      final retries = state == 'saved' ? 0 : 1;
      expect(writes, hasLength(retries));
      if (state == 'pending') {
        expect(writes.single['version'], 123);
        expect(writes.single['consentFrom'], (await Prefs.readStored())[key]);
        expect(writes.single['consentFrom'], isNot(oldGrant));
      }
      await f.saveNight(shift: 1);
      await f.app.healthSyncNow();
      await f.app.healthSyncNow();
      expect(writes, hasLength(retries + 1));
      expect(writes.last['startTime'], wake - 1000);
      expect(writes.last['version'], greaterThan(123));
    });
  }

  test(
    'a legacy interval is corrected once with a newer wake-day point',
    () async {
      await allow();
      final sample = {
        'type': type,
        'day': f.day,
        'value': 96.5,
        'startTime': f.start * 1000,
        'endTime': (f.start + f.seconds - 1) * 1000,
        'method': 'overnight_spo2_experimental_v1',
        'source': 'band',
        'deviceFamily': 'gen5',
        'consentFrom': f.start * 1000 - 1,
      };
      final digest = sha256.convert(utf8.encode(jsonEncode(sample)));
      final cursor = 'health_apple_digest:$type:${f.day}';
      await LocalDb.setCursor(cursor, 'saved:123:$digest');
      await night();
      await f.app.healthSyncNow();
      expect(writes.single['version'], greaterThan(123));
      expect(writes.single['startTime'], (f.start + f.seconds - 2) * 1000);
      expect(writes.single['endTime'], writes.single['startTime']);
      await f.app.healthSyncNow();
      expect(writes.single['method'], 'overnight_spo2_v2');
    },
  );

  test(
    'local-only headless prefix joins foreground before granting sharing',
    () async {
      final paired = f.app.paired!;
      final engine = createHeadlessSyncEngine(
        paired: paired,
        relayHistoryChecks: true,
      );
      final link = Gen5HistoryLink(engine: engine);
      await connectHeadless(engine, () async {
        await link.connect();
        return true;
      }, paired: paired);
      await night(backgroundEnd: 1830, headless: link);
      expect(writes, isEmpty);
      expect(requests, isEmpty);
      expect(f.app.oxygen.reading(f.day), isNull);
      expect(await f.app.setOxygenSharing(true), isTrue);
      await firstWrite.future.timeout(const Duration(seconds: 10));
      await f.app.healthSyncNow();
      expect(writes.single['value'], 96.5);
      expect(
        writes.single['startTime'] as int,
        lessThan(writes.single['consentFrom'] as int),
      );
    },
  );

  test('1.x oxygen point protects the night even when its midpoint moves', () async {
    final older = dayLabelBefore(f.day, 1)!;
    final delta = localDayStartSec(older)! - localDayStartSec(f.day)!;
    await f.link.sync([
      for (var i = 0; i < 6; i++) f.frame(delta + i, 95, record: i),
      f.frame(delta + f.seconds - 1, 0, record: 6),
    ]);
    await night();
    await f.saveNight(wakeDay: older);
    await f.restartApple(checkLegacyWrites: true);
    expect(await f.app.setOxygenSharing(true), isTrue);
    await f.app.healthSyncNow();
    expect(writes, isEmpty, reason: 'an incomplete legacy reply is not clearance');
    final oldPoint = (f.start + delta + 1800) * 1000;
    legacyOxygen = [[oldPoint, oldPoint]];
    await f.restartApple(checkLegacyWrites: true);
    await f.app.healthSyncNow();
    await f.app.healthSyncNow();
    expect(writes.single['day'], f.day);
    expect(await LocalDb.getCursor('health_apple_digest:$type:$older'), isNull);
    expect((await AppleSyncHistory.load(older)).entries, isEmpty);
    expect(f.app.oxygen.value.nights[older]?.value, 95);
    expect(requests, isEmpty);
  });

  test(
    'upgrade without local choice backfills every eligible date once across toggles',
    () async {
      final older = dayLabelBefore(f.day, 1)!;
      final delta = localDayStartSec(older)! - localDayStartSec(f.day)!;
      await f.link.sync([
        for (var i = 0; i < 6; i++) f.frame(delta + i, 95, record: i),
        f.frame(delta + f.seconds - 1, 0, record: 6),
      ]);
      await night();
      await f.saveNight(wakeDay: older);
      expect(f.app.oxygen.value.nights[older]?.value, 95);
      expect((await Prefs.readStored())['local_oxygen_v1'], isNull);
      expect(writes, isEmpty);
      await f.restartApple();
      expect(f.app.oxygen.sharing, isFalse);
      expect(f.app.oxygen.value.nights[f.day]?.value, 96.5);
      expect(f.app.oxygen.value.nights[older]?.value, 95);
      expect(await f.app.setOxygenSharing(true), isTrue);
      await firstWrite.future.timeout(const Duration(seconds: 10));
      await f.app.healthSyncNow();
      expect(writes.map((w) => w['day']), unorderedEquals([older, f.day]));
      for (final w in writes) {
        final wake = localDayStartSec(w['day'] as String)! + 59;
        expect(w['startTime'], (wake - 1) * 1000);
        expect(w['endTime'], w['startTime']);
      }
      await f.restartApple();
      await f.saveNight();
      await f.app.healthSyncNow();
      for (final master in [false, true]) {
        expect(
          await (master
              ? f.app.setHealthSync(false)
              : f.app.setOxygenSharing(false)),
          isTrue,
        );
        expect(f.app.oxygen.sharing, isFalse);
        await f.app.healthSyncNow();
        expect(f.app.oxygen.value.nights[older]?.value, 95);
        expect(f.app.oxygen.value.nights[f.day]?.value, 96.5);
        if (master) expect(await f.app.setHealthSync(true), isTrue);
        expect(await f.app.setOxygenSharing(true), isTrue);
        await f.app.healthSyncNow();
        expect(writes, hasLength(2));
      }
      await f.saveNight(shift: 1);
      await f.app.healthSyncNow();
      await f.app.healthSyncNow();
      expect(writes, hasLength(3));
      expect(writes.last['day'], f.day);
    },
  );

  test(
    'an undecided grant requests only oxygen and cannot dispatch until authorized',
    () async {
      await night();
      status = 'notDetermined';
      expect(await f.app.setOxygenSharing(true), isTrue);
      expect(requests, [
        [type],
      ]);
      await f.app.healthSyncNow();
      expect(writes, isEmpty);
      status = 'authorized';
      await f.app.healthSyncNow();
      expect(writes, hasLength(1));
      status = 'denied';
      await f.saveNight(shift: 1);
      await f.app.healthSyncNow();
      expect(writes, hasLength(1));
      expect(requests, hasLength(1));
    },
  );

  test(
    'oxygen import and then deleted supporting record never dispatch',
    () async {
      await allow();
      await night(imported: true);
      await f.app.healthSyncNow();
      expect(writes, isEmpty);
      await (await LocalDb.instance).delete(
        'decoded_onehz',
        where: 'rec_ts = ?',
        whereArgs: [f.start + 50],
      );
      await f.saveNight();
      await f.app.healthSyncNow();
      expect(writes, isEmpty);
      expect((await AppleSyncHistory.load(f.day)).summaries, isEmpty);
    },
  );

  test(
    'oxygen invalidated while permission is pending cannot reach Apple',
    () async {
      await allow();
      status = 'denied';
      await night();
      await f.app.healthSyncNow();
      final binding = TestWidgetsFlutterBinding.ensureInitialized();
      final hold = Completer<void>();
      final entered = Completer<void>();
      var reads = 0;
      binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        if (call.method == 'saveOxygenSaturation') fail('revoked write');
        if (++reads == 2) {
          entered.complete();
          await hold.future;
        }
        return [
          {'type': type, 'status': 'authorized'},
        ];
      });
      final pass = f.app.healthSyncNow();
      await entered.future.timeout(const Duration(seconds: 5));
      expect(await f.app.setOxygenSharing(false), isTrue);
      hold.complete();
      await pass;
      expect((await AppleSyncHistory.load(f.day)).summaries, isEmpty);
      expect(
        await LocalDb.getCursor('health_apple_digest:$type:${f.day}'),
        isNull,
      );
    },
  );

  test(
    'a stale refresh cannot undo a refused stop or turn its retry into a grant',
    () async {
      status = 'denied';
      await allow();
      await night();
      await f.app.healthSyncNow();
      final original = SharedPreferencesStorePlatform.instance;
      refuseOxygenStop();
      late Future<void> refresh;
      late Future<bool> stop;
      final db = await LocalDb.instance;
      await db.transaction((tx) async {
        // Queue a read of the absent marker ahead of the withdrawal write,
        // but hold both until the in-memory stop has taken effect.
        refresh = f.app.oxygen.refresh();
        await Future<void>.delayed(Duration.zero);
        stop = f.app.setOxygenSharing(false);
        expect(f.app.oxygen.sharing, isFalse);
      });
      await refresh;
      expect(await stop, isFalse);
      expect(await LocalDb.getCursor(LocalDb.kOxygenShareDenied), '1');
      expect(f.app.oxygen.stopPending, isTrue);
      expect(f.app.oxygen.sharing, isFalse);
      expect(f.app.oxygen.value.nights[f.day]?.value, 96.5);
      SharedPreferencesStorePlatform.instance = original;
      status = 'authorized';
      expect(await f.app.setOxygenSharing(true), isFalse);
      expect(await f.app.setOxygenSharing(false), isTrue);
      await f.app.healthSyncNow();
      expect(f.app.oxygen.stopPending, isFalse);
      expect(f.app.oxygen.sharing, isFalse);
      expect((await Prefs.readStored())[key], 0);
      expect(await LocalDb.getCursor(LocalDb.kOxygenShareDenied), isNull);
      expect(f.app.oxygen.value.nights[f.day]?.value, 96.5);
      expect(writes, isEmpty);
      expect(requests, isEmpty);
    },
  );

  test(
    'a persisted denial discovered on enable requires an off-only retry',
    () async {
      await night();
      expect(f.app.oxygen.stopPending, isFalse);
      await LocalDb.setCursor(LocalDb.kOxygenShareDenied, '1');
      status = 'notDetermined';
      expect(await f.app.setOxygenSharing(true), isFalse);
      expect(f.app.oxygen.stopPending, isTrue);
      expect(f.app.oxygen.sharing, isFalse);
      expect(f.app.oxygen.value.busy, isFalse);
      expect(f.app.oxygen.value.nights[f.day]?.value, 96.5);
      expect(await LocalDb.getCursor(LocalDb.kOxygenShareDenied), '1');
      expect((await Prefs.readStored())[key], 1);
      expect(await f.app.setOxygenSharing(false), isTrue);
      await f.restartApple();
      await f.app.healthSyncNow();
      expect(f.app.oxygen.sharing, isFalse);
      expect(f.app.oxygen.value.nights[f.day]?.value, 96.5);
      expect(requests, isEmpty);
      expect(writes, isEmpty);
    },
  );

  for (final (master, unavailable) in [
    (false, false),
    (true, false),
    (false, true),
  ]) {
    test(
      'combined oxygen refused timestamp reset blocks sharing after restart master=$master unavailable=$unavailable',
      () async {
        await allow();
        reply = 'pending';
        await night();
        await firstWrite.future.timeout(const Duration(seconds: 10));
        await f.app.healthSyncNow();
        final before = writes.length;
        refuseOxygenStop();
        f.failNextDirectory = unavailable;
        if (master) {
          await f.app.setHealthSync(false);
          expect(
            (await Prefs.readStored(['health_sync']))['health_sync'],
            isFalse,
          );
        } else {
          await f.app.setOxygenSharing(false);
        }
        expect((await Prefs.readStored([key]))[key], greaterThan(0));
        if (master) await f.app.setHealthSync(true);
        await f.app.oxygen.refresh();
        expect(f.app.oxygen.sharing, isFalse);
        expect(f.app.oxygen.value.nights[f.day]?.value, 96.5);
        await LocalDb.close();
        final fresh = AppState.forTesting(
          engine: Gen5HistoryLink().engine,
          healthExporter: HealthExporter(isApple: true),
        )..paired = await PairedDevice.load();
        addTearDown(fresh.dispose);
        await fresh.oxygen.restoreForSync();
        await fresh.oxygen.refresh();
        expect(fresh.oxygen.sharing, isFalse);
        expect(fresh.oxygen.value.nights[f.day]?.value, 96.5);
        final engine = createHeadlessSyncEngine(
          paired: fresh.paired!,
          relayHistoryChecks: true,
        );
        await connectHeadless(engine, () async {
          expect(engine.oxygenReceiver, isNotNull);
          return false;
        }, paired: fresh.paired);
        reply = 'written';
        await fresh.healthSyncNow();
        expect(writes, hasLength(before));
        expect(
          await (await LocalDb.instance).query('decoded_onehz'),
          hasLength(f.seconds),
        );
      },
    );
  }

  test(
    'combined oxygen Health-only stop retry never grants or removes sent data',
    () async {
      await allow();
      await night();
      await f.app.healthSyncNow();
      final sent = (await AppleSyncHistory.load(f.day)).entries.single;
      expect(sent.status, AppleSyncStatus.sent);
      final original = SharedPreferencesStorePlatform.instance;
      refuseOxygenStop();
      expect(await f.app.setOxygenSharing(false), isFalse);
      await f.app.oxygen.refresh();
      await f.saveNight(shift: 1);
      expect(f.app.oxygen.value.nights[f.day]?.value, 96.5);
      expect(f.app.oxygen.sharing, isFalse);
      await f.app.healthSyncNow();
      expect(writes, hasLength(1));
      await LocalDb.close();
      final fresh = AppState.forTesting(
        engine: Gen5HistoryLink().engine,
        healthExporter: HealthExporter(isApple: true),
      )..paired = await PairedDevice.load();
      addTearDown(fresh.dispose);
      await fresh.oxygen.restoreForSync();
      await fresh.oxygen.refresh();
      expect(fresh.oxygen.sharing, isFalse);
      expect(fresh.oxygen.stopPending, isTrue);
      expect(await f.app.setOxygenSharing(true), isFalse);
      expect(fresh.oxygen.value.nights[f.day]?.value, 96.5);
      await fresh.healthSyncNow();
      expect(writes, hasLength(1));
      SharedPreferencesStorePlatform.instance = original;
      expect(await fresh.oxygen.setSharing(false), isTrue);
      expect(fresh.oxygen.stopPending, isFalse);
      expect((await Prefs.readStored([key]))[key], 0);
      expect(await LocalDb.getCursor(LocalDb.kOxygenShareDenied), isNull);
      await fresh.oxygen.refresh();
      await fresh.healthSyncNow();
      expect(writes, hasLength(1));
      expect(requests, isEmpty);
      expect(fresh.oxygen.value.nights[f.day]?.value, 96.5);
      final prior = (await AppleSyncHistory.load(f.day)).entries.single;
      expect(
        (prior.value, prior.start, prior.status),
        (sent.value, sent.start, sent.status),
      );
    },
  );

  for (final fallback in [false, true]) {
    test(
      'interrupted old clear keeps local history but not sharing: fallback=$fallback',
      () async {
        status = 'denied';
        await allow();
        await night();
        await f.app.healthSyncNow();
        if (fallback) {
          await Prefs.setStringUncached('local_oxygen_v1', 'clear-pending');
        } else {
          await LocalDb.setCursor(LocalDb.kOxygenClearPending, '1');
        }
        status = 'authorized';
        await f.restartApple();
        expect(f.app.oxygen.sharing, isFalse);
        expect(f.app.oxygen.value.nights[f.day]?.value, 96.5);
        await f.app.healthSyncNow();
        expect(writes, isEmpty);
        expect(await f.app.setOxygenSharing(true), isTrue);
        await firstWrite.future.timeout(const Duration(seconds: 10));
        await f.app.healthSyncNow();
        expect(writes, hasLength(1));
      },
    );
  }

  test('oxygen master off cannot revive a grant on re-enable', () async {
    await allow();
    expect(await f.app.setHealthSync(false), isTrue);
    expect(await f.app.setHealthSync(true), isTrue);
    await f.app.oxygen.refresh();
    expect(f.app.oxygen.sharing, isFalse);
    expect(requests, isEmpty);
    await night();
    await f.app.healthSyncNow();
    expect(writes, isEmpty);
  });
}
