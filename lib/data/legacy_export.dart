import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart' show ZipFileEncoder;
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:path/path.dart' as p;

const _store = 'whoop_bevel_sync.sqlite';

Future<bool> hasLegacyStore(Directory documents) async =>
    await FileSystemEntity.type(p.join(documents.path, _store), followLinks: false) ==
    FileSystemEntityType.file;

// Do not even open SQLite read-only: it can create a shared-memory sidecar.
// A directory listing distinguishes an absent WAL from an unreadable one.
Future<Map<String, (int, DateTime)>> _snapshot(Directory documents) async {
  final files = <String, (int, DateTime)>{};
  await for (final entry in documents.list(followLinks: false)) {
    final name = p.basename(entry.path);
    if (!const {_store, '$_store-wal', '$_store-shm'}.contains(name)) continue;
    if (entry is! File) throw const FileSystemException('Unexpected legacy file');
    final stat = await entry.stat();
    if (stat.type != FileSystemEntityType.file) throw const FileSystemException('Legacy file unavailable');
    files[name] = (stat.size, stat.modified);
  }
  if (!files.containsKey(_store)) throw const FileSystemException('No legacy store');
  return files;
}

Future<void> _archive(Directory documents, File zip, String passphrase) async {
  final before = await _snapshot(documents);
  // archive 4.0.9 takes one byte per code unit. Preserve UTF-8 passphrases.
  final encoder = ZipFileEncoder(password: String.fromCharCodes(utf8.encode(passphrase)))..create(zip.path);
  try {
    for (final name in before.keys) {
      await encoder.addFile(File(p.join(documents.path, name)), name);
    }
  } finally {
    await encoder.close();
  }
  if (!mapEquals(before, await _snapshot(documents))) {
    throw const FileSystemException('Legacy files changed');
  }
}

Future<T> withLegacyExport<T>(
  Directory documents,
  Directory temp,
  String passphrase,
  Future<T> Function(File zip) share,
) async {
  if (passphrase.isEmpty) throw ArgumentError('A passphrase is required');
  final staging = await temp.createTemp('relay-export-');
  final zip = File(p.join(staging.path, 'RelaySync-1.x.zip'));
  try {
    await Isolate.run(() => _archive(documents, zip, passphrase));
    return await share(zip);
  } finally {
    if (await zip.exists()) await zip.delete();
    await staging.delete();
  }
}
