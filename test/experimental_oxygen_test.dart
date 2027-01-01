import 'dart:io';

import 'package:clock/clock.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/ble_engine.dart' show OxygenLink;
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/spo2_bursts.dart';
import 'package:openstrap_edge/sync/paired_device.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart' show Cmd;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'support/ed2a_recalc_fixture.dart' show edInit, edFresh, edDrop;
import 'support/failing_preferences_store.dart';
import 'support/gen5_history_link.dart';
import 'support/oxygen_night.dart';

class _WithdrawalStore extends InMemorySharedPreferencesStore {
  _WithdrawalStore(super.data) : super.withData();
  bool refuse = true;

  @override
  Future<bool> setValue(String type, String key, Object value) {
    if (refuse && key == 'flutter.local_oxygen_v1' && value == '') {
      refuse = false;
      throw PlatformException(code: 'grant_write_refused');
    }
    return super.setValue(type, key, value);
  }
}

void main() {
  edInit();
  late OxygenFixture f;
  setUp(() async {
    await edFresh('experimental_oxygen_fixture.db');
    SharedPreferences.setMockInitialValues({
      'health_direct_oxygen_scope': 'old',
      'health_sync': true,
    });
    await Prefs.reload();
    f = OxygenFixture();
    await f.open();
  });
  tearDown(edDrop);

  test('uneven burst medians round once and missing time is not a veto', () {
    final result = summarizeBursts({
      0: 96,
      1: 97,
      2: 3,
      3: 97,
      4: 128,
      5: 98,
      6: 72,
      9: 95,
      10: 96,
      11: 0,
      12: 96,
      13: 97,
      14: 97,
      15: 98,
    }, missing: 2);
    expect(result.oxygenEstimate, 96.8);
  });

  test(
    'distinct records in the same second contribute one value, not a status',
    () async {
      await f.app.oxygen.enable();
      await f.link.sync([
        for (final (i, raw) in [94, 95, 96, 128, 97, 98].indexed)
          f.frame(i < 3 ? i : i - 1, raw, record: i),
      ]);
      await f.saveNight();
      expect(f.link.acknowledgements, hasLength(1));
      expect(f.app.oxygen.value.nights[f.day]?.value, 96);
    },
  );

  test(
    'primary HR at twenty minutes completes a night with no wake sample',
    () async {
      final wake = f.start + f.seconds - 1;
      await f.app.oxygen.enable();
      await f.link.sync([
        for (var i = 0; i < 5; i++) f.frame(i, 94),
        f.frame(f.seconds - 1 + 1200, 0, record: 5),
      ]);
      await withClock(
        Clock.fixed(DateTime.fromMillisecondsSinceEpoch((wake + 1199) * 1000)),
        () async {
          await f.saveNight();
          expect(f.app.oxygen.value.nights[f.day]?.pending, isTrue);
        },
      );
      await withClock(
        Clock.fixed(DateTime.fromMillisecondsSinceEpoch((wake + 1200) * 1000)),
        f.app.oxygen.refresh,
      );
      expect(f.app.oxygen.value.nights[f.day]?.value, 94);
    },
  );

  test(
    'legacy grant migrates on the original strap without promoting local receipts',
    () async {
      final o = f.app.oxygen;
      await o.enable();
      await f.link.sync(f.rows);
      await f.saveNight();
      await f.reopenV3([f.start, f.start + 4, 5, 90.0], consent: 1);
      await f.link.engine.debugDropLink();
      await f.link.connect(
        identity: Gen5HistoryLink.helloBody()
          ..[91] = 0
          ..[98] = 0,
      );
      await o.refresh();
      expect(o.sharing, isTrue);
      expect(o.value.nights[f.day]?.value, 90);
      expect(o.reading(f.day), isNull);
      await f.link.sync(f.rows);
      await f.saveNight();
      expect(o.value.nights[f.day]?.value, 90);
      expect(o.reading(f.day), isNull);
    },
  );

  for (final failure in ['directory', 'grant', 'unacknowledged grant']) {
    test(
      'oxygen withdrawal survives $failure failure, refresh and relaunch until retry',
      () async {
        final o = f.app.oxygen;
        await o.enable();
        await f.link.sync(f.rows);
        await f.saveNight();
        expect(o.value.nights[f.day]?.value, 94.5);
        expect(f.link.acknowledgements.single.$2, f.link.commits.single);
        final archive = File('${f.folder.path}/local-readings.db');
        expect(await archive.exists(), isTrue);
        if (failure == 'directory') {
          f.failNextDirectory = true;
        } else {
          final previous = SharedPreferencesStorePlatform.instance;
          SharedPreferencesStorePlatform.instance = failure == 'grant'
              ? _WithdrawalStore(await previous.getAll())
              : FailingPreferencesStore(
                  previous,
                  key: 'local_oxygen_v1',
                  throws: false,
                );
          addTearDown(() => SharedPreferencesStorePlatform.instance = previous);
        }
        await o.disable();
        expect(o.value.failed, isTrue);
        expect(o.value.nights, isEmpty);
        expect(await archive.exists(), failure == 'directory');
        final afterFailure = await Prefs.readStored();
        expect(afterFailure['health_oxygen_saturation_from_ms'], 0);
        if (failure == 'directory') expect(afterFailure['local_oxygen_v1'], '');
        await o.refresh();
        expect(o.value.failed, isTrue);
        expect(f.link.engine.oxygenReceiver, isNull);
        expect(await archive.exists(), failure == 'directory');
        await LocalDb.close();
        final fresh = AppState.forTesting(engine: Gen5HistoryLink().engine)
          ..paired = await PairedDevice.load();
        addTearDown(fresh.dispose);
        await fresh.oxygen.refresh();
        expect(fresh.oxygen.value.failed, isTrue);
        expect(fresh.engine.oxygenReceiver, isNull);
        expect(fresh.oxygen.value.nights, isEmpty);
        await fresh.oxygen.disable();
        await fresh.oxygen.refresh();
        expect(fresh.oxygen.value.failed, isFalse);
        expect(fresh.oxygen.value.enabled, isFalse);
        expect(await archive.exists(), isFalse);
        final prefs = await Prefs.readStored();
        expect(prefs['local_oxygen_v1'], '');
        expect(prefs['health_oxygen_saturation_from_ms'], 0);
        expect(
          await (await LocalDb.instance).query('decoded_onehz'),
          hasLength(60),
        );
      },
    );
  }

  test(
    'duplicate HELLO after READY and during V18 does not cancel owned capture',
    () async {
      f.link.replayHello(Gen5HistoryLink.helloBody());
      await f.app.oxygen.enable();
      expect(f.app.oxygen.value.enabled, isTrue);
      f.link.engine.debugClaimHistoryTask();
      f.link.burst(f.rows);
      await f.link.settle();
      f.link.replayHello(Gen5HistoryLink.helloBody());
      await f.link.complete();
      await f.saveNight();
      expect(f.app.oxygen.value.nights[f.day]?.value, 94.5);
      expect(f.link.acknowledgements.single.$2, f.link.commits.single);
    },
  );

  test(
    'conflicting unrequested HELLO neither authorizes nor feeds another transfer',
    () async {
      await f.app.oxygen.enable();
      f.link.engine.debugClaimHistoryTask();
      f.link.burst(f.rows);
      await f.link.settle();
      f.link.replayHello(Gen5HistoryLink.helloBody()..[49] = 2);
      await f.link.complete();
      await f.link.sync(f.rows);
      await f.saveNight();
      expect(f.app.oxygen.value.nights, isEmpty);
      expect(f.link.acknowledgements, hasLength(2));
    },
  );

  test(
    'paired WHOOP keeps consent and history across software updates but not a CPU change',
    () async {
      await f.app.oxygen.enable();
      expect(f.app.oxygen.value.enabled, isTrue);
      expect(await f.app.oxygen.setSharing(true), isTrue);
      await f.link.sync(f.rows);
      await f.saveNight();
      await f.link.engine.debugDropLink();
      final updated = Gen5HistoryLink.helloBody()
        ..[25] = 42
        ..[92] = 55
        ..[98] = 12;
      await f.link.connect(identity: updated);
      await f.app.oxygen.refresh();
      expect(f.app.oxygen.sharing, isTrue);
      expect(f.app.oxygen.value.nights[f.day]?.value, 94.5);
      await f.link.engine.debugDropLink();
      await f.link.connect(identity: updated..[49] = 2);
      await f.app.oxygen.refresh();
      expect(f.app.oxygen.sharing, isFalse);
      expect(f.link.engine.oxygenReceiver, isNull);
      expect(f.app.oxygen.reading(f.day), isNull);
    },
  );

  test(
    'missing metadata cannot weaken a bound CPU or grant a different primary',
    () async {
      final o = f.app.oxygen;
      await o.enable();
      expect(await o.setSharing(true), isTrue);
      await f.link.engine.debugDropLink();
      await f.link.connect(identity: Gen5HistoryLink.shiftedHello());
      f.app.paired = PairedDevice(
        OxygenFixture.remote.toLowerCase(),
        null,
        generation: 'gen5',
      );
      await o.refresh();
      expect(o.sharing, isTrue);
      await f.link.sync(f.rows);
      await f.saveNight();
      expect(o.value.nights[f.day]?.value, 94.5);
      await f.link.engine.debugDropLink();
      await f.link.connect(identity: Gen5HistoryLink.helloBody()..[49] = 2);
      await o.refresh();
      expect(o.sharing, isFalse);
      expect(o.value.nights, isEmpty);
      await f.link.engine.debugDropLink();
      await f.link.connect(id: 'AA:BB:CC:DD:EE:02', hello: false);
      await o.refresh();
      expect(o.canEnable, isTrue);
      expect(o.reading(f.day), isNull);
      expect(
        o.permit(f.link.engine.oxygenSource('AA:BB:CC:DD:EE:02')!),
        isNull,
      );
      await f.link.engine.debugDropLink();
      await f.link.connect(hello: false);
      await LocalDb.upsertDevice(remoteId: 'AA:BB:CC:DD:EE:02');
      await o.refresh();
      expect(o.value.failed, isTrue);
      expect(o.sharing, isFalse);
      expect(f.link.engine.oxygenReceiver, isNull);
    },
  );

  test(
    'a second controller re-enrolling cannot adopt a prior in-flight transfer',
    () async {
      final o = f.app.oxygen;
      await o.enable();
      f.link.engine.debugClaimHistoryTask();
      f.link.burst(f.rows);
      await f.link.settle();
      final next = Gen5HistoryLink();
      final fresh = AppState.forTesting(engine: next.engine)
        ..paired = await PairedDevice.load();
      addTearDown(next.engine.debugDropLink);
      addTearDown(fresh.dispose);
      await next.connect(identity: Gen5HistoryLink.shiftedHello());
      await fresh.oxygen.refresh();
      await fresh.oxygen.disable();
      await fresh.oxygen.enable();
      expect(fresh.oxygen.value.enabled, isTrue);
      await f.link.complete();
      await f.saveNight();
      await fresh.oxygen.refresh();
      expect(fresh.oxygen.value.nights, isEmpty);
      expect(f.link.acknowledgements.single.$2, f.link.commits.single);
      expect(
        await (await LocalDb.instance).query('decoded_onehz'),
        hasLength(60),
      );
    },
  );

  test(
    'revocation during a transfer prevents storage without interrupting the ACK',
    () async {
      final o = f.app.oxygen;
      await o.enable();
      f.link.engine.debugClaimHistoryTask();
      f.link.burst(f.rows);
      await f.link.settle();
      await o.disable();
      await f.link.complete();
      await f.saveNight();
      expect(f.link.acknowledgements.single.$2, f.link.commits.single);
      expect(o.value.enabled, isFalse);
      expect(o.value.nights, isEmpty);
      await o.enable();
      expect(o.value.nights, isEmpty);
      expect(
        await (await LocalDb.instance).query('decoded_onehz'),
        hasLength(60),
      );
    },
  );

  test(
    'short and conflicted bursts fail but a gap outside a burst is harmless',
    () async {
      final o = f.app.oxygen;
      await o.enable();
      await f.link.sync([
        for (var i = 0; i < 60; i++) f.frame(i, i < 4 ? 91 : 0),
      ]);
      await f.saveNight();
      expect(o.value.nights[f.day]?.value, isNull);
      await o.disable();
      await o.enable();
      await f.link.sync(f.rows..removeAt(26));
      await f.saveNight();
      expect(f.link.acknowledgements, hasLength(1));
      expect(o.value.nights[f.day]?.value, isNull);
      // A missing record is not the same as a gap in sample timestamps.
      await f.link.sync([
        for (var i = 0; i < 59; i++)
          f.frame(
            i < 26 ? i : i + 1,
            i < 5
                ? 90
                : i >= 10 && i < 21
                ? 99
                : 0,
            record: i,
          ),
      ]);
      await f.saveNight();
      expect(f.link.acknowledgements, hasLength(2));
      expect(o.value.failed, isFalse);
      expect(o.value.nights[f.day]?.value, 94.5);
      await o.disable();
      await o.enable();
      f.link.engine.debugClaimHistoryTask();
      f.link.burst(f.rows.take(6).toList());
      await f.link.settle();
      f.link.burst([f.frame(5, 98), ...f.rows.skip(6)]);
      await f.link.complete();
      await f.saveNight();
      expect(o.value.nights[f.day]?.value, isNull);
    },
  );

  test(
    'background sync and a replacement cannot inherit a fresh grant',
    () async {
      final o = f.app.oxygen;
      expect(f.link.commands, [Cmd.getHello]);
      await o.enable();
      f.link.engine.setBackground(true);
      await f.link.sync(f.rows);
      f.link.engine.setBackground(false);
      await f.saveNight();
      expect(o.value.nights[f.day]?.value, isNull);
      await f.link.sync(f.rows);
      await f.saveNight();
      expect(o.value.nights[f.day]?.value, 94.5);
      f.app.paired = PairedDevice('other', 'OTHER', generation: 'gen5');
      expect(o.value.nights, isEmpty);
      await o.refresh();
      expect(o.value.enabled, isFalse);
      expect(o.canEnable, isFalse);
      expect(f.link.engine.oxygenReceiver, isNull);
      expect(
        await (await LocalDb.instance).query('decoded_onehz'),
        hasLength(60),
      );
    },
  );

  test(
    'fresh grant only, unequal burst mean, dated reopen, edit, withdrawal and no Health history',
    () async {
      final o = f.app.oxygen;
      expect(o.value.enabled, isFalse);
      expect(f.archiveRequests, 0);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const health = MethodChannel('openstrap/health_auth');
      final healthCalls = <String>[];
      messenger.setMockMethodCallHandler(health, (call) async {
        healthCalls.add(call.method);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(health, null));
      await f.link.sync(f.rows);
      await f.saveNight();
      expect(o.value.nights, isEmpty);
      expect(f.archiveRequests, 0);
      final legacy = File('${f.folder.path}/overnight.db');
      await legacy.writeAsString('older private data');
      final commands = f.link.commands.length;
      await o.enable();
      expect(o.value.enabled, isTrue);
      expect(o.value.nights, isEmpty);
      expect(f.link.commands, hasLength(commands));
      await f.link.sync(f.rows);
      await f.saveNight();
      expect(o.value.nights[f.day]?.value, 94.5);
      expect(f.link.acknowledgements, hasLength(2));
      expect(
        await (await LocalDb.instance).query('apple_sync_history'),
        isEmpty,
      );
      await LocalDb.close();
      final fresh = AppState.forTesting(engine: Gen5HistoryLink().engine)
        ..paired = f.app.paired;
      addTearDown(fresh.dispose);
      await fresh.oxygen.refresh();
      expect(fresh.oxygen.value.nights[f.day]?.value, 94.5);
      await f.saveNight(shift: 1);
      expect(o.value.nights[f.day]?.value, 99);
      await f.saveNight(shift: 7);
      expect(o.value.nights[f.day]?.value, 99);
      await f.saveNight(imported: true);
      expect(o.value.nights[f.day]?.value, isNull);
      await f.saveNight();
      expect(o.value.nights[f.day]?.value, 94.5);
      final withdrawal = o.disable();
      expect(o.value.nights, isEmpty);
      await withdrawal;
      await fresh.oxygen.refresh();
      expect(fresh.oxygen.value.nights, isEmpty);
      expect(await legacy.readAsString(), 'older private data');
      expect(healthCalls, isEmpty);
      expect(
        await (await LocalDb.instance).query('decoded_onehz'),
        hasLength(60),
      );
    },
  );

  test(
    'wake check, missing seconds, replay and withdrawal do not fabricate readings',
    () async {
      final o = f.app.oxygen;
      await o.enable();
      await f.link.sync(f.rows);
      final wake = f.start + 59;
      await withClock(
        Clock.fixed(DateTime.fromMillisecondsSinceEpoch((wake + 7199) * 1000)),
        () async {
          await f.saveNight();
          expect(o.value.nights[f.day]?.pending, isTrue);
          expect(o.value.nights[f.day]?.value, isNull);
        },
      );
      await withClock(
        Clock.fixed(DateTime.fromMillisecondsSinceEpoch((wake + 7200) * 1000)),
        o.refresh,
      );
      expect(o.value.nights[f.day]?.value, 94.5);
      await f.link.sync(f.rows);
      await f.saveNight();
      expect(o.value.nights[f.day]?.value, 94.5);
      await (await LocalDb.instance).delete(
        'decoded_onehz',
        where: 'rec_ts = ?',
        whereArgs: [f.start + 25],
      );
      await f.saveNight();
      expect(o.value.nights[f.day]?.value, isNull);
    },
  );
}
