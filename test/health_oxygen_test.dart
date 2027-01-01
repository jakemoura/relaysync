import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clock/clock.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/health/apple_sync_history.dart';
import 'package:openstrap_edge/health/health_export.dart';
import 'package:openstrap_edge/health/health_permission_status.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/sync/background_sync.dart';
import 'package:openstrap_edge/sync/paired_device.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sqflite/sqflite.dart';

import 'support/ed2a_recalc_fixture.dart' show edInit, edFresh, edDrop;
import 'support/gen5_history_link.dart';
import 'support/oxygen_night.dart';

void main() {
  edInit();
  const channel = MethodChannel('openstrap/health_auth');
  const key = 'health_oxygen_saturation_from_ms';
  const type = 'oxygen_saturation';
  late OxygenFixture f;
  late String status;
  late String reply;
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
    reply = 'written';
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      final args = call.arguments as Map;
      switch (call.method) {
        case 'requestWrite':
          requests.add(args['types'] as List<Object?>);
          return true;
        case 'writeStatus':
          return [
            for (final t in args['types'] as List)
              {'type': t, 'status': status},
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
    await f.app.oxygen.enable();
    expect(f.app.oxygen.sharing, isFalse);
  });
  tearDown(edDrop);

  Future<void> allow() async {
    final start = DateTime.fromMillisecondsSinceEpoch(f.start * 1000 - 1);
    expect(
      await withClock(Clock.fixed(start), () => f.app.setOxygenSharing(true)),
      isTrue,
    );
    expect(requests, [
      [type],
    ]);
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
          expect(
            prefixReceipts,
            [
              {'start': f.start, 'end': f.start + page - 1},
            ],
            reason:
                'headless receipt before foreground, sharing=${link.engine.oxygenReceiver?.backgroundFrom != null}',
          );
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
    'offline local already on',
  ]) {
    test('Steps and oxygen choices persist with $state pairing', () async {
      if (state != 'offline local already on') await f.app.oxygen.disable();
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
      if (state != 'offline local already on') await f.app.oxygen.enable();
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
      await f.app.oxygen.disable();
      await f.link.engine.debugDropLink();
      await f.link.connect(
        id: 'AA:BB:CC:DD:EE:02',
        identity: Gen5HistoryLink.helloBody()..[49] = 2,
      );
      await f.app.oxygen.enable();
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
        expect((await archive.query('permission')).single['hardware'], isNull);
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
      expect(requests, [
        [type],
      ]);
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
      fresh.paired = PairedDevice('another', null, generation: 'gen5');
      expect(fresh.oxygen.sharing, isFalse);
      expect(next.engine.oxygenReceiver, isNull);
      await f.app.oxygen.refresh();
      expect(f.app.oxygen.sharing, isFalse);
      expect(writes, isEmpty);
    },
  );

  test(
    'serialless paired Gen5 restores background capture and sends once across restart',
    () async {
      await f.app.oxygen.disable();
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
      await f.app.oxygen.enable();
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
      expect(requests, hasLength(1));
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
      expect(engine.oxygenReceiver?.backgroundFrom, f.start * 1000 - 1);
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

  test(
    'headless oxygen cannot inherit local-only consent or a restored timestamp',
    () async {
      final paired = f.app.paired!;
      final engine = createHeadlessSyncEngine(
        paired: paired,
        relayHistoryChecks: true,
      );
      await connectHeadless(engine, () async {
        expect(engine.oxygenReceiver, isNull);
        return false;
      }, paired: paired);
      expect(writes, isEmpty);
      expect(requests, isEmpty);
    },
  );

  test(
    'headless oxygen withdrawal during a page keeps the ACK but no evidence',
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
      expect(await archive.query('receipt'), isEmpty);
      await archive.close();
      expect(link.acknowledgements.single.$2, link.commits.single);
      expect(
        await (await LocalDb.instance).query('decoded_onehz'),
        hasLength(30),
      );
      expect(writes, isEmpty);
    },
  );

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
        expect(sample, {
          'type': type,
          'day': f.day,
          'startTime': f.start * 1000,
          'endTime': (f.start + f.seconds - 1) * 1000,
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
        expect(entry.value, 96.5);
        expect(entry.unit, '%');
        expect(await f.app.healthSyncNow(), 0);
        expect(writes, hasLength(1));
      },
    );
  }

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
      await restarted.oxygen.refresh();
      reply = 'written';
      expect(await restarted.healthSyncNow(), 1);
      expect(writes.last, first);
      expect(await restarted.healthSyncNow(), 0);
      final before = writes.length;
      await f.saveNight(shift: 1);
      await f.app.healthSyncNow();
      expect(writes, hasLength(before + 1));
      final correction = writes.last;
      expect(correction['startTime'], (first['startTime'] as int) + 1000);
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

  test(
    'a method rename never repeats a saved oxygen sample or renumbers a retry',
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
      expect(writes, isEmpty);
      await LocalDb.setCursor(cursor, 'pending:123:$digest');
      await f.app.healthSyncNow();
      expect(writes.single['version'], 123);
      expect(writes.single['method'], 'overnight_spo2_v2');
    },
  );

  for (final scenario in ['no consent', 'previous night']) {
    test(
      'oxygen rejects $scenario even with a plausible local estimate',
      () async {
        if (scenario == 'previous night') {
          expect(await f.app.setOxygenSharing(true), isTrue);
        }
        await night();
        await f.app.healthSyncNow();
        expect(writes, isEmpty);
        expect((await AppleSyncHistory.load(f.day)).summaries, isEmpty);
      },
    );
  }

  test(
    'local-only transfer stays private after consent, duplicate transfer and reopen',
    () async {
      await night();
      await allow();
      await night();
      await LocalDb.close();
      await f.app.oxygen.refresh();
      expect(f.app.oxygen.value.nights[f.day]?.value, 96.5);
      expect(f.app.oxygen.reading(f.day), isNull);
      await f.app.healthSyncNow();
      expect(writes, isEmpty);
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
    'oxygen clear retry stops sharing but keeps sent history and strap data',
    () async {
      await allow();
      await night();
      await f.app.healthSyncNow();
      expect(writes, hasLength(1));
      f.failNextDirectory = true;
      await f.app.oxygen.disable();
      await f.app.oxygen.restoreForSync();
      await f.app.oxygen.refresh();
      expect(f.app.oxygen.value.clearing, isTrue);
      expect(f.app.oxygen.sharing, isFalse);
      expect(f.link.engine.oxygenReceiver, isNull);
      expect((await Prefs.readStored([key]))[key], 0);
      await f.app.oxygen.disable();
      await f.app.healthSyncNow();
      expect(writes, hasLength(1));
      expect(f.app.oxygen.value.clearing, isFalse);
      expect(
        (await AppleSyncHistory.load(f.day)).entries.single.status,
        AppleSyncStatus.sent,
      );
      expect(
        await (await LocalDb.instance).query('decoded_onehz'),
        hasLength(f.seconds),
      );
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
          expect(engine.oxygenReceiver, isNull);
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
      expect(requests, [
        [type],
      ]);
      expect(fresh.oxygen.value.nights[f.day]?.value, 96.5);
      final prior = (await AppleSyncHistory.load(f.day)).entries.single;
      expect(
        (prior.value, prior.start, prior.status),
        (sent.value, sent.start, sent.status),
      );
    },
  );

  test(
    'combined oxygen clear marker and archive failure hold the denial across reopen',
    () async {
      await allow();
      await night();
      await f.app.healthSyncNow();
      await (await LocalDb.instance).execute(
        "CREATE TEMP TRIGGER reject_marker BEFORE INSERT ON sync_cursor "
        "WHEN NEW.name = 'local_oxygen_clear_pending' BEGIN SELECT RAISE(ABORT, 'refused'); END",
      );
      f.failNextDirectory = true;
      await f.app.oxygen.disable();
      expect(f.app.oxygen.value.clearing, isTrue);
      await LocalDb.close();
      final fresh = AppState.forTesting(engine: Gen5HistoryLink().engine)
        ..paired = await PairedDevice.load();
      addTearDown(fresh.dispose);
      await fresh.oxygen.restoreForSync();
      await fresh.oxygen.refresh();
      expect(fresh.oxygen.value.clearing, isTrue);
      expect(fresh.engine.oxygenReceiver, isNull);
      expect(fresh.oxygen.sharing, isFalse);
      await fresh.oxygen.disable();
      expect(fresh.oxygen.value.clearing, isFalse);
      expect(
        await File('${f.folder.path}/local-readings.db').exists(),
        isFalse,
      );
    },
  );

  test(
    'combined oxygen clear marker failure still revokes both grants and deletes estimates',
    () async {
      await allow();
      await night();
      await f.app.healthSyncNow();
      final db = await LocalDb.instance;
      await db.execute(
        "CREATE TEMP TRIGGER reject_marker BEFORE INSERT ON sync_cursor "
        "WHEN NEW.name = 'local_oxygen_clear_pending' BEGIN SELECT RAISE(ABORT, 'refused'); END",
      );
      await f.app.oxygen.disable();
      final prefs = await Prefs.readStored();
      expect(prefs[key], 0);
      expect(prefs['local_oxygen_v1'], '');
      expect(
        await File('${f.folder.path}/local-readings.db').exists(),
        isFalse,
      );
      expect(f.app.oxygen.value.failed, isFalse);
      expect(await db.query('decoded_onehz'), hasLength(f.seconds));
      await LocalDb.close();
      final fresh = AppState.forTesting(engine: Gen5HistoryLink().engine)
        ..paired = await PairedDevice.load();
      addTearDown(fresh.dispose);
      await fresh.oxygen.restoreForSync();
      await fresh.oxygen.refresh();
      expect(fresh.engine.oxygenReceiver, isNull);
      expect(fresh.oxygen.sharing, isFalse);
    },
  );

  test('oxygen master off cannot revive a grant on re-enable', () async {
    await allow();
    expect(await f.app.setHealthSync(false), isTrue);
    expect(await f.app.setHealthSync(true), isTrue);
    await f.app.oxygen.refresh();
    expect(f.app.oxygen.sharing, isFalse);
    expect(requests, [
      [type],
    ]);
    await night();
    await f.app.healthSyncNow();
    expect(writes, isEmpty);
  });
}
