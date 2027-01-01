import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/sync/background_sync.dart';
import 'package:openstrap_edge/sync/paired_device.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart' show Gen5HelloInfo;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'gen5_spo2_candidate_test.dart' show v18Inner;
import 'support/app_state_sync_harness.dart';
import 'support/gen5_history_link.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const name = 'relay_retired_overnight_test.db';
  const remote = 'AA:BB:CC:DD:EE:01';
  const first = 1780916150;
  const storage = MethodChannel('openstrap/storage');
  setUp(() => deriveDbSetUp(name));
  tearDown(() => deriveDbTearDown(name));

  for (final scenario in ['fresh', 'upgrade', 'restored']) {
    test(
      'ordinary sync never opens retired storage on launch or in background ($scenario)',
      () async {
        final upgrade = scenario != 'fresh';
        final folder = await Directory.systemTemp.createTemp('retired-night-');
        final file = File('${folder.path}/overnight.db');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        var opens = 0;
        messenger.setMockMethodCallHandler(storage, (call) async {
          if (call.method != 'comparisonDirectory') return null;
          opens++;
          return folder.path;
        });
        addTearDown(() async {
          messenger.setMockMethodCallHandler(storage, null);
          await folder.delete(recursive: true);
        });
        await PairedDevice.save(remote, 'SYNTH5', generation: 'gen5');
        await LocalDb.setCursor('unrelated', 'preserved');
        final db = await LocalDb.instance;
        if (upgrade) {
          // Bind the prior grant to the actual synthetic store and HELLO, so
          // the test cannot pass because a different strap was paired.
          String digest(List<Object> values) =>
              sha256.convert(utf8.encode(jsonEncode(values))).toString();
          final hello = Gen5HelloInfo.parse(Gen5HistoryLink.helloBody())!;
          final owner = digest([
            await LocalDb.storeIdentity(),
            remote,
            hello.serial,
          ]);
          final hardware = digest([
            hello.cpuHex,
            hello.opticalDiscriminator,
            hello.firmwareVersion,
            hello.signalProcessorVersion,
            hello.commitHex,
          ]);
          final old = await openDatabase(
            file.path,
            version: scenario == 'upgrade' ? 4 : 5,
            onCreate: (archive, version) async {
              await archive.execute(
                'CREATE TABLE consent (id INTEGER PRIMARY KEY, owner TEXT, hardware TEXT, token TEXT)',
              );
              await archive.rawInsert(
                "INSERT INTO consent VALUES (1, ?, ?, 'local')",
                [owner, hardware],
              );
              if (version == 5) {
                await archive.execute(
                  'CREATE TABLE signal_display (token TEXT PRIMARY KEY)',
                );
                await archive.execute(
                  "INSERT INTO signal_display VALUES ('local')",
                );
              }
              await archive.execute(
                'CREATE TABLE night (day TEXT PRIMARY KEY, score REAL)',
              );
              await archive.execute(
                "INSERT INTO night VALUES ('2026-06-08', 94.5)",
              );
            },
          );
          await old.close();
          await db.execute(
            'CREATE TABLE IF NOT EXISTS input_window_rev '
            '(day TEXT PRIMARY KEY, lo INTEGER, hi INTEGER, rev INTEGER DEFAULT 0)',
          );
          await db.insert('input_window_rev', {
            'day': '2026-06-08',
            'lo': first,
            'hi': first + 99,
            'rev': 17,
          });
          for (final table in ['decoded_onehz', 'decoded_rr']) {
            for (final op in ['INSERT', 'UPDATE']) {
              await db.execute(
                'CREATE TRIGGER IF NOT EXISTS ${table}_window_$op AFTER $op ON $table '
                'BEGIN UPDATE input_window_rev SET rev = rev + 1; END',
              );
            }
          }
        }
        final bytes = upgrade ? await file.readAsBytes() : null;
        await LocalDb.close();
        for (final background in [false, true]) {
          if (background && scenario == 'restored') {
            final backup = await openDatabase('${folder.path}/backup.db');
            await backup.execute(
              'CREATE TABLE sync_cursor (name TEXT PRIMARY KEY, value TEXT, updated_at INTEGER)',
            );
            await backup.execute(
              "INSERT INTO sync_cursor VALUES ('restored_bookmark', '42', 1)",
            );
            await backup.execute(
              "INSERT INTO sync_cursor VALUES ('overnight_erase_pending', '1', 1)",
            );
            await backup.execute(
              "INSERT INTO sync_cursor VALUES ('local_oxygen_clear_pending', '1', 1)",
            );
            await backup.execute(
              "INSERT INTO sync_cursor VALUES ('local_oxygen_share_denied', '1', 1)",
            );
            await backup.close();
            await LocalDb.importFromDbFile(backup.path);
            expect(await LocalDb.getCursor('restored_bookmark'), '42');
            expect(await LocalDb.getCursor('overnight_erase_pending'), isNull);
            expect(await LocalDb.getCursor(LocalDb.kOxygenShareDenied), isNull);
            expect(
              await LocalDb.getCursor(LocalDb.kOxygenClearPending),
              isNull,
            );
            await LocalDb.close();
          }
          final timers = SyncTimers();
          await timers.run(() async {
            final rig = SyncRig(paired: false, timers: timers);
            try {
              if (background) await rig.app.pauseForBackground();
              await rig.app.debugInit();
              expect(rig.app.initialized, isTrue, reason: rig.app.initError);
              expect(rig.app.paired?.remoteId, remote);
              await rig.waitFor(() => rig.engine.only('connect').isNotEmpty);
            } finally {
              await rig.close();
            }
          });
          final pair = (await PairedDevice.load())!;
          final link = Gen5HistoryLink(
            engine: background ? createHeadlessSyncEngine(paired: pair) : null,
          )..page = background ? 1 : 0;
          try {
            await link.connect();
            await link.sync([
              for (var i = 0; i < 6; i++)
                v18Inner(spo2Candidate: 94)
                  ..[2] = 0x82
                  ..[14] = 65
                  ..[15] = 1
                  ..setRange(
                    3,
                    11,
                    (ByteData(8)
                          ..setUint32(
                            0,
                            100 + i + (background ? 6 : 0),
                            Endian.little,
                          )
                          ..setUint32(
                            4,
                            first + i + (background ? 6 : 0),
                            Endian.little,
                          ))
                        .buffer
                        .asUint8List(),
                  ),
            ]);
            final ack = link.acknowledgements.single;
            expect(ack.$2, ack.$1);
          } finally {
            await link.engine.debugDropLink();
            await link.engine.settleShutdownBanks();
          }
          await LocalDb.close();
        }
        final live = await LocalDb.instance;
        expect((await PairedDevice.load())?.serial, 'SYNTH5');
        expect(await LocalDb.getCursor('unrelated'), 'preserved');
        expect(
          await live.query(
            'decoded_onehz',
            where: 'rec_ts >= ?',
            whereArgs: [first],
          ),
          hasLength(12),
        );
        expect(opens, 0);
        expect(
          await live.rawQuery(
            "SELECT name FROM sqlite_master WHERE type='trigger' "
            "AND sql LIKE '%input_window_rev%'",
          ),
          isEmpty,
        );
        if (upgrade) {
          expect(await file.readAsBytes(), bytes);
          expect((await live.query('input_window_rev')).single['rev'], 17);
        } else {
          expect(await file.exists(), isFalse);
          expect(
            await live.rawQuery(
              "SELECT name FROM sqlite_master WHERE name='input_window_rev'",
            ),
            isEmpty,
          );
        }
      },
    );
  }
}
