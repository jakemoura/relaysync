import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/legacy_export.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  late Directory docs;
  late Directory temp;
  const name = 'whoop_bevel_sync.sqlite';
  const pass = 'synthetic test passphrase';
  File file(String leaf) => File('${docs.path}/$leaf');

  setUp(() async {
    docs = await Directory.systemTemp.createTemp('legacy-docs-');
    temp = await Directory.systemTemp.createTemp('legacy-temp-');
    addTearDown(() => docs.delete(recursive: true));
    addTearDown(() => temp.delete(recursive: true));
  });

  test('fresh install and orphan WAL never offer a partial archive', () async {
    expect(await hasLegacyStore(docs), isFalse);
    await file('$name-wal').writeAsString('orphan');
    expect(await hasLegacyStore(docs), isFalse);
    await expectLater(
      withLegacyExport(docs, temp, pass, (_) async => fail('shared')),
      throwsA(isA<FileSystemException>()),
    );
    expect(temp.listSync(), isEmpty);
  });

  test('only the 1.x store and sidecars travel, encrypted, without modifying originals', () async {
    final names = [name, '$name-wal', '$name-shm'];
    for (final leaf in [...names, 'openstrap.db', '$name.bak']) {
      await file(leaf).writeAsString('synthetic contents $leaf');
    }
    expect(await hasLegacyStore(docs), isTrue);
    final before = [for (final leaf in names) file(leaf).lastModifiedSync()];
    await withLegacyExport(docs, temp, pass, (zip) async {
      expect(zip.parent.parent.path, temp.path);
      final bytes = await zip.readAsBytes();
      final archive = ZipDecoder().decodeBytes(bytes, password: pass);
      expect(archive.files.map((f) => f.name), unorderedEquals(names));
      for (final entry in archive.files) {
        expect(entry.content, file(entry.name).readAsBytesSync());
      }
      expect(() => ZipDecoder().decodeBytes(bytes).files.first.content, throwsA(anything));
    });
    expect(temp.listSync(), isEmpty);
    expect([for (final leaf in names) file(leaf).lastModifiedSync()], before);
    for (final leaf in [...names, 'openstrap.db', '$name.bak']) {
      expect(file(leaf).readAsStringSync(), 'synthetic contents $leaf');
    }
  });

  test('a UTF-8 ZIP reader recovers a committed row present only in the WAL', () async {
    sqfliteFfiInit();
    const phrase = 'synthétique-测试';
    final db = await databaseFactoryFfi.openDatabase(file(name).path);
    addTearDown(db.close);
    await db.rawQuery('PRAGMA journal_mode=WAL');
    await db.execute('CREATE TABLE fixture (id INTEGER PRIMARY KEY)');
    await db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
    final original = file(name).readAsBytesSync();
    await db.insert('fixture', {'id': 42});
    expect(file(name).readAsBytesSync(), original);
    expect(file('$name-wal').lengthSync(), greaterThan(0));
    await withLegacyExport(docs, temp, phrase, (zip) async {
      final archive = ZipDecoder().decodeBytes(
        await zip.readAsBytes(),
        password: String.fromCharCodes(utf8.encode(phrase)),
      );
      for (final entry in archive.files) {
        await File('${temp.path}/${entry.name}').writeAsBytes(entry.content);
      }
    });
    final recovered = await databaseFactoryFfi.openDatabase('${temp.path}/$name');
    addTearDown(recovered.close);
    expect(await recovered.query('fixture'), [
      {'id': 42},
    ]);
    expect(file(name).readAsBytesSync(), original);
  });

  test('share rejection cleans the staged file; a linked sidecar blocks export', () async {
    await file(name).writeAsString('fixture');
    await expectLater(
      withLegacyExport(docs, temp, pass, (_) async => throw StateError('cancelled')),
      throwsStateError,
    );
    expect(temp.listSync(), isEmpty);
    await Link(file('$name-wal').path).create(file(name).path);
    await expectLater(
      withLegacyExport(docs, temp, pass, (_) async => fail('shared')),
      throwsA(isA<FileSystemException>()),
    );
    expect(temp.listSync(), isEmpty);
    expect(file(name).readAsStringSync(), 'fixture');
  });
}
