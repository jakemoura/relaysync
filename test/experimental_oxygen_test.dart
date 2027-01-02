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
import 'package:openstrap_edge/sync/reset_gate.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart'
    show BandProfile, Cmd, PacketType, buildFrame;
import 'package:shared_preferences/shared_preferences.dart';

import 'support/ed2a_recalc_fixture.dart' show edInit, edFresh, edDrop;
import 'support/gen5_history_link.dart';
import 'support/oxygen_night.dart';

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

  Future<void> resetArchive() async {
    ResetGate.enter();
    try {
      await f.app.oxygen.clearForReset();
    } finally {
      ResetGate.leave();
    }
    await f.app.oxygen.refresh();
  }

  test('a padded command response does not poison later drains on the same link', () async {
    final reply = buildFrame(
      [PacketType.commandResponse, 1, Cmd.getBatteryLevel, 0, 1, 80, 0],
      profile: BandProfile.gen5,
    );
    f.link.engine.debugReceiveChunk([...reply, 0, 0, ...reply, 0], role: 'cmd_from');
    await f.link.sync(f.rows);
    await f.saveNight();
    expect(f.app.oxygen.value.nights[f.day]?.value, 94.5);
  });

  for (final beforeRequest in [true, false]) {
    test('incomplete packet at ${beforeRequest ? 'request' : 'COMPLETE'} cannot contribute', () async {
      final link = f.link;
      final packet = buildFrame(f.frame(61, 97), profile: BandProfile.gen5);
      void split() => link.engine.debugReceiveChunk(packet.sublist(0, 17), role: 'events');
      if (beforeRequest) split();
      link.engine.debugClaimHistoryTask();
      link.burst(f.rows);
      await link.settle();
      if (!beforeRequest) split();
      await link.complete();
      await f.saveNight();
      expect(f.app.oxygen.value.nights[f.day]?.value, isNull);
    });
  }

  test('metadata on events during a split reading does not lose the night', () async {
    final link = f.link;
    link.engine.debugClaimHistoryTask();
    link.start();
    for (final (i, row) in f.rows.indexed) {
      final frame = buildFrame(row, profile: BandProfile.gen5);
      link.engine.debugReceiveChunk(frame.sublist(0, 17));
      if (i == 2) {
        link.engine.debugReceiveChunk(
          buildFrame([PacketType.metadata, 7, 99], profile: BandProfile.gen5),
          role: 'events',
        );
      }
      link.engine.debugReceiveChunk(frame.sublist(17));
    }
    link.end(f.seconds);
    await link.complete();
    await f.saveNight();
    expect(link.acknowledgements.single.$2, link.commits.single);
    expect(f.app.oxygen.value.nights[f.day]?.value, 94.5);
  });

  test('a split command reply across a history END is not a lost reading', () async {
    final link = f.link;
    link.engine.debugClaimHistoryTask();
    link.start();
    for (final row in f.rows) {
      link.engine.debugReceiveChunk(buildFrame(row, profile: BandProfile.gen5));
    }
    final reply = buildFrame(
      [PacketType.commandResponse, 1, Cmd.getBatteryLevel, 0, 1, 80, 0],
      profile: BandProfile.gen5,
    );
    link.engine.debugReceiveChunk(reply.sublist(0, 10), role: 'cmd_from');
    link.end(f.seconds);
    link.engine.debugReceiveChunk(reply.sublist(10), role: 'cmd_from');
    await link.complete();
    await f.saveNight();
    expect(f.app.oxygen.value.nights[f.day]?.value, 94.5);
  });

  test('a counter hole quarantines its own page, not clean pages on either side', () async {
    final link = f.link;
    link.engine.debugClaimHistoryTask();
    for (final page in [
      [for (var i = 0; i < 5; i++) f.frame(i, 94)],
      [for (var i = 10; i < 18; i++) if (i != 13) f.frame(i, 72)],
      [for (var i = 25; i < 30; i++) f.frame(i, 98)],
    ]) {
      link.burst(page);
      await link.settle();
    }
    await link.complete();
    await f.saveNight();
    expect(link.acknowledgements, hasLength(3));
    expect(f.app.oxygen.value.nights[f.day]?.value, 96);
  });

  test('an exact same-token re-offer after a short page recovers evidence once', () async {
    final link = f.link;
    link.engine.debugClaimHistoryTask();
    link.burst(f.rows.take(8).toList());
    await link.settle();
    link.burst(f.rows.skip(8).take(12).toList(), expected: f.seconds - 8);
    await link.settle();
    expect(link.acknowledgements, hasLength(1));
    link.page--;
    link.burst(f.rows.skip(8).toList());
    await link.complete();
    await f.saveNight();
    expect(link.acknowledgements, hasLength(2));
    expect(f.app.oxygen.value.nights[f.day]?.value, 94.5);
  });

  test(
    'a reset during a transfer drops old evidence without losing the ACK',
    () async {
      f.link.engine.debugClaimHistoryTask();
      f.link.burst(f.rows);
      await f.link.settle();
      await resetArchive();
      await f.link.complete();
      await f.saveNight();
      expect(f.link.acknowledgements.single.$2, f.link.commits.single);
      expect(f.app.oxygen.value.nights, isEmpty);
    },
  );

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
      await f.link.sync([
        for (final (i, raw) in [94, 95, 96, 128, 97, 98].indexed)
          f.frame(i < 3 ? i : i - 1, raw, record: i),
      ]);
      await f.saveNight();
      expect(f.link.acknowledgements, hasLength(1));
      expect(f.app.oxygen.value.nights[f.day]?.value, 96);
    },
  );

  test('same-second replay must restore both record numbers before trim', () async {
    final rows = [
      for (final (i, raw) in [94, 95, 96, 128, 97, 98].indexed)
        f.frame(i < 3 ? i : i - 1, raw, record: i),
    ];
    Future<void> reopen() async {
      await f.link.engine.debugDropLink();
      await f.link.engine.settleShutdownBanks();
      await LocalDb.close();
      await f.link.connect();
      f.link.page = 0;
      await f.app.oxygen.restoreForSync();
    }

    f.link.engine.debugClaimHistoryTask();
    f.link.burst(rows.take(5).toList(), expected: 6);
    await f.link.settle();
    await reopen();
    // Six distinct records, but one of the two at second 2 is still missing.
    await f.link.sync([rows[0], rows[1], ...rows.skip(3), f.frame(5, 0, record: 6)]);
    expect(f.link.acknowledgements, isEmpty);
    expect(await LocalDb.getCursor('strap_trim'), isNull);
    await reopen();
    await f.link.sync(rows);
    expect(f.link.acknowledgements.single.$2, f.link.commits.single);
    await f.saveNight();
    expect(f.app.oxygen.value.nights[f.day]?.value, 96);
  });

  test(
    'only a complete primary drain past wake releases preliminary oxygen',
    () async {
      final wake = f.start + f.seconds - 1;
      final o = f.app.oxygen;
      await f.link.sync([...f.rows, f.frame(f.seconds, 0)]);
      Future<void> at(int delta, Future<void> Function() action) => withClock(
        Clock.fixed(DateTime.fromMillisecondsSinceEpoch((wake + delta) * 1000)),
        action,
      );
      await at(-1, f.saveNight);
      expect(o.value.nights[f.day]?.pending, isTrue);
      await at(0, o.refresh);
      expect(o.value.nights[f.day]?.pending, isTrue);
      final db = await LocalDb.instance;
      await db.update('sync_ledger', {
        'status': 'running',
      }, where: "chunk_id = 'capture'");
      await at(1, o.refresh);
      expect(o.value.nights[f.day]?.pending, isTrue);
      await db.update('sync_ledger', {
        'status': 'complete',
      }, where: "chunk_id = 'capture'");
      await at(1, o.refresh);
      expect(o.value.nights[f.day]?.value, 94.5);
      await db.update('sync_ledger', {
        'status': 'commit_failed',
      }, where: "kind = 'historical_batch'");
      await at(2, o.refresh);
      expect(o.value.nights[f.day]?.pending, isTrue);
      expect(o.value.nights[f.day]?.value, isNull);
    },
  );

  test(
    'primary HR at twenty minutes completes a night with no wake sample',
    () async {
      final wake = f.start + f.seconds - 1;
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

  test(
    'duplicate HELLO after READY and during V18 does not cancel owned capture',
    () async {
      f.link.replayHello(Gen5HistoryLink.helloBody());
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
      expect(f.link.engine.oxygenReceiver, isNotNull);
      expect(f.app.oxygen.reading(f.day), isNull);
    },
  );

  test(
    'missing metadata cannot weaken a bound CPU or grant a different primary',
    () async {
      final o = f.app.oxygen;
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
      expect(o.setupPair, isNotNull);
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
    'short and conflicted bursts fail but a gap outside a burst is harmless',
    () async {
      final o = f.app.oxygen;
      await f.link.sync([
        for (var i = 0; i < 60; i++) f.frame(i, i < 4 ? 91 : 0),
      ]);
      await f.saveNight();
      expect(o.value.nights[f.day]?.value, isNull);
      await resetArchive();
      await f.link.sync(f.rows..removeAt(26));
      await f.saveNight();
      expect(f.link.acknowledgements, hasLength(1));
      expect(o.value.nights[f.day]?.value, isNull);
      // A missing record is not the same as a gap in sample timestamps.
      await f.link.engine.debugDropLink();
      await f.link.connect();
      await o.refresh();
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
      await resetArchive();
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
    'background collects locally and a replacement cannot inherit a reading',
    () async {
      final o = f.app.oxygen;
      expect(f.link.commands, [Cmd.getHello]);
      f.link.engine.setBackground(true);
      await f.link.sync(f.rows);
      f.link.engine.setBackground(false);
      await f.saveNight();
      expect(o.value.nights[f.day]?.value, 94.5);
      await f.link.sync(f.rows);
      await f.saveNight();
      expect(o.value.nights[f.day]?.value, 94.5);
      f.app.paired = PairedDevice('other', 'OTHER', generation: 'gen5');
      expect(o.value.nights, isEmpty);
      await o.refresh();
      expect(o.value.enabled, isFalse);
      expect(o.value.pairingIssue, isTrue);
      expect(f.link.engine.oxygenReceiver, isNull);
      expect(
        await (await LocalDb.instance).query('decoded_onehz'),
        hasLength(60),
      );
    },
  );

  test(
    'automatic unequal burst mean, dated reopen, edit, reset and no Health history',
    () async {
      final o = f.app.oxygen;
      expect(o.value.enabled, isTrue);
      expect(f.archiveRequests, greaterThan(0));
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const health = MethodChannel('openstrap/health_auth');
      final healthCalls = <String>[];
      messenger.setMockMethodCallHandler(health, (call) async {
        healthCalls.add(call.method);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(health, null));
      final legacy = File('${f.folder.path}/overnight.db');
      await legacy.writeAsString('older private data');
      final commands = f.link.commands.length;
      expect(o.value.enabled, isTrue);
      expect(o.value.nights, isEmpty);
      expect(f.link.commands, hasLength(commands));
      await f.link.sync(f.rows);
      await f.saveNight();
      expect(o.value.nights[f.day]?.value, 94.5);
      expect(f.link.acknowledgements, hasLength(1));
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
      final withdrawal = resetArchive();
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
