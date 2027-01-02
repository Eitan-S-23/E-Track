import 'dart:convert';
import 'dart:io';

import 'package:ble_monitor/services/gpx_original_files.dart';
import 'package:ble_monitor/services/windows_gpx_directory_barrier.dart';
import 'package:ble_monitor/services/windows_gpx_queue.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'windows_gpx_files_test.dart' show windowsGpxFixture;

final _input = [
  0xef, 0xbb, 0xbf,
  ...utf8.encode(
    '<gpx xmlns="http://www.topografix.com/GPX/1/1" version="1.1" '
    'creator="barrier">\r\n<rte><rtept lat="30" lon="120"/>'
    '<rtept lat="31" lon="121"/></rte>\r\n</gpx>',
  ),
];

void main() {
  if (!Platform.isWindows) {
    test('no Windows directory receipt on another platform', () async {
      await expectLater(WindowsGpxDirectoryBarrier.bind(Directory.current),
          throwsUnsupportedError);
    });
    return;
  }

  late Directory sandbox;
  late Directory support;
  late Directory originals;
  late List<Directory> directories;

  setUp(() async {
    sqfliteFfiInit();
    sandbox = await windowsGpxFixture();
    support = await Directory(p.join(sandbox.path, 'GPX \u79c1\u6709')).create();
    await GpxFiles.requireDirectory(support);
    originals = Directory(p.join(support.path, 'gpx-originals'));
    directories = [
      for (final name in ['.staging', 'blobs', '.quarantine'])
        Directory(p.join(originals.path, name)),
      originals,
      support,
    ];
  });

  Future<WindowsGpxQueue> open(WindowsDirectoryBarrier? callback) async {
    final queue = await WindowsGpxQueue.open(
      directory: support,
      factory: databaseFactoryFfiNoIsolate,
      windowsDirectoryBarrier: callback,
    );
    addTearDown(queue.close);
    expect(queue.isPrimary, isTrue);
    return queue;
  }

  Future<File> input(String name) =>
      File(p.join(sandbox.path, name)).writeAsBytes(_input, flush: true);

  Future<List<String>> receipts(String opId) async {
    final db = await databaseFactoryFfiNoIsolate.openDatabase(
      p.join(support.path, 'gpx-originals.sqlite'),
      options: OpenDatabaseOptions(singleInstance: false, readOnly: true),
    );
    try {
      final row = (await db.query(
        'gpx_operations',
        where: 'opId=?',
        whereArgs: [opId],
      )).single;
      expect(row['phase'], 'COMMITTED');
      final evidence =
          jsonDecode(row['persistenceEvidence'] as String) as Map;
      expect(evidence['opId'], opId);
      expect(evidence['sha256'], sha256.convert(_input).toString());
      return (evidence['receipts'] as List).cast<String>();
    } finally {
      await db.close();
    }
  }

  List<String> checkGroup(List<String> receipts) {
    expect(receipts, hasLength(5));
    final group = receipts.map((s) => jsonDecode(s) as Map).toList();
    expect(group.map((r) => r['path']), directories.map((d) => d.path));
    final ids = <String>[];
    for (final row in group) {
      expect(row['kind'], 'win32-gpx-directory-v1');
      expect(row['api'], 'FlushFileBuffers');
      expect(row['fs'], 'NTFS');
      expect(row['driveType'], 3);
      expect(row['access'], 0x40000000);
      expect(row['flags'], 0x02200000);
      expect(row['flush'], isTrue);
      expect(row['closed'], isTrue);
      expect(row['serial'], matches(RegExp(r'^[0-9a-f]{8}$')));
      expect(row['serial'], group.last['serial']);
      expect(row['serial64'], matches(RegExp(r'^[0-9a-f]{16}$')));
      expect(row['serial64'], endsWith(row['serial'] as String));
      expect(row['serial64'], group.last['serial64']);
      expect(row['supportId'], group.last['fileId']);
      expect(row['fileId'], matches(RegExp(r'^[0-9a-f]{16}$')));
      expect(row['fileId128'], matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(row['fileId128'], endsWith(row['fileId'] as String));
      expect(row['creationTime'], matches(RegExp(r'^[0-9a-f]{16}$')));
      expect(row['completedAtUtcUs'], greaterThan(0));
      ids.add(row['fileId'] as String);
    }
    expect(ids.toSet(), hasLength(5));
    return ids;
  }

  test('all five native directories are independently pinned and flushed',
      () async {
    final flush = await WindowsGpxDirectoryBarrier.bind(support);
    expect(await support.list().toList(), isEmpty);
    final files = await GpxFiles.open(
      originals,
      NativeGpxPersistence(windowsDirectoryBarrier: flush),
    );
    final ids = checkGroup(await files.directoryBarrier());
    expect(checkGroup(await Future.wait(directories.map(flush))), ids);
    // Renaming succeeds only after the callback relinquishes its guards.
    final moved = await originals.rename(p.join(support.path, 'held'));
    await expectLater(flush(originals), throwsA(isA<FileSystemException>()));
    await moved.rename(originals.path);
    expect(checkGroup(await files.directoryBarrier()), ids);
  });

  test('siblings, descendants, traversal and non-directories get no proof',
      () async {
    final flush = await WindowsGpxDirectoryBarrier.bind(support);
    final sibling = await Directory('${support.path}-other').create();
    await originals.create();
    for (final path in [
      sandbox.path,
      sibling.path,
      p.join(support.path, 'blobs'),
      p.join(originals.path, 'extra'),
      p.join(originals.path, 'blobs', 'nested'),
      '${support.path}\\gpx-originals\\..\\gpx-originals',
      'gpx-originals',
      '\\\\?\\${support.path}',
    ]) {
      await expectLater(flush(Directory(path)), throwsArgumentError);
    }
    await File(directories[1].path).writeAsBytes([1]);
    await expectLater(flush(directories[1]),
        throwsA(isA<FileSystemException>()));
    await expectLater(WindowsGpxDirectoryBarrier.bind(support),
        throwsA(isA<FileSystemException>()));
  });

  test('a reparse point to another private test directory is not trusted',
      () async {
    final flush = await WindowsGpxDirectoryBarrier.bind(support);
    await originals.create();
    final other = await Directory(p.join(sandbox.path, 'elsewhere')).create();
    await GpxFiles.requireDirectory(other);
    final link = Link(directories[1].path);
    await link.create(other.path);
    try {
      expect(await FileSystemEntity.type(link.path, followLinks: false),
          FileSystemEntityType.link);
      await expectLater(flush(directories[1]),
          throwsA(isA<FileSystemException>()));
      await expectLater(WindowsGpxDirectoryBarrier.bind(support),
          throwsA(isA<FileSystemException>()));
    } finally {
      await link.delete();
    }
    expect(await other.list().toList(), isEmpty);
  });

  test('same spelling with a different support identity is refused', () async {
    final flush = await WindowsGpxDirectoryBarrier.bind(support);
    await support.rename(p.join(sandbox.path, 'old'));
    await support.create();
    await expectLater(flush(support), throwsA(isA<FileSystemException>()));
  });

  test('native NEW and REUSE receipts persist and both sources export',
      () async {
    final a = await input('a.gpx');
    final b = await input('b.gpx');
    final queue = await open(await WindowsGpxDirectoryBarrier.bind(support));
    final batch = await queue.submit(WindowsGpxRequest(
      [a.path, b.path],
      channel: WindowsGpxChannel.argv,
    ));
    expect(batch.allCommitted, isTrue,
        reason: batch.items.map((i) => i.reason).join(','));
    final first = await receipts(batch.items.first.opId);
    final second = await receipts(batch.items.last.opId);
    expect(first, hasLength(13));
    expect(first[0], startsWith('FlushFileBuffers:'));
    final ids = checkGroup(first.sublist(1, 6));
    expect(first[6], startsWith('MoveFileExW:'));
    expect(first[7], startsWith('FlushFileBuffers:'));
    expect(checkGroup(first.sublist(8)), ids);
    expect(second, hasLength(7));
    expect(second[0], 'REUSE:${sha256.convert(_input)}');
    expect(second[1], startsWith('FlushFileBuffers:'));
    expect(checkGroup(second.sublist(2)), ids);
    await queue.close();
    await a.rename(p.join(sandbox.path, 'a.saved'));
    await b.rename(p.join(sandbox.path, 'b.saved'));
    final next = await open(await WindowsGpxDirectoryBarrier.bind(support));
    expect(await next.store.sources(), hasLength(2));
    final blobs = await directories[1].list().toList();
    expect(blobs, hasLength(1));
    for (final entry in batch.items) {
      expect(await next.store.exportBytes(entry.sourceKey), _input);
    }
    expect(await receipts(batch.items.first.opId), first);
    expect(await receipts(batch.items.last.opId), second);
  });

  test('missing callback leaves PUBLISHING until a native restart', () async {
    final a = await input('deferred.gpx');
    final queue = await open(null);
    final batch = await queue.submit(WindowsGpxRequest(
      [a.path],
      channel: WindowsGpxChannel.picker,
    ));
    final first = batch.items.single;
    expect(first.status, WindowsGpxStatus.pending);
    expect(first.reason, 'ERR_PERSISTENCE_UNCONFIRMED');
    expect(first.sourceKey, isNull);
    expect((await queue.store.operation(first.opId)).phase, 'PUBLISHING');
    expect(await queue.store.sources(), isEmpty);
    expect(await directories[1].list().toList(), isEmpty);
    await queue.close();
    await a.rename(p.join(sandbox.path, 'deferred.saved'));
    final next = await open(await WindowsGpxDirectoryBarrier.bind(support));
    final result = (await next.receipt(batch.deliveryId))!;
    expect(result.allCommitted, isTrue);
    expect(result.items.single.opId, first.opId);
    checkGroup((await receipts(first.opId)).sublist(8));
    expect(await next.store.exportBytes(result.items.single.sourceKey), _input);
  });

  test('a changed directory after move blocks success until proven recovery',
      () async {
    final a = await input('interrupted.gpx');
    final flush = await WindowsGpxDirectoryBarrier.bind(support);
    final formal = File(p.join(directories[1].path,
        '${sha256.convert(_input)}.gpx'));
    Directory? saved;
    final queue = await open((dir) async {
      // Replace a sibling after the first five real receipts. The actual
      // native barrier, not a simulated callback error, must stop publication.
      if (saved == null && await formal.exists()) {
        saved = await directories[2].rename(p.join(support.path, 'pinned'));
        await directories[2].create();
      }
      return flush(dir);
    });
    final batch = await queue.submit(WindowsGpxRequest(
      [a.path],
      channel: WindowsGpxChannel.association,
    ));
    expect(saved, isNotNull);
    final item = batch.items.single;
    expect(item.status, WindowsGpxStatus.pending);
    expect(item.sourceKey, isNull);
    expect(await formal.readAsBytes(), _input);
    final op = await queue.store.operation(item.opId);
    expect(op.phase, 'PUBLISHING');
    expect(await queue.store.sources(), isEmpty);
    await expectLater(queue.store.exportBytes(op.sourceKey), throwsStateError);
    await expectLater(flush(directories[2]),
        throwsA(isA<FileSystemException>()));
    await queue.close();

    await a.rename(p.join(sandbox.path, 'interrupted.saved'));
    await directories[2].rename(p.join(support.path, 'replacement'));
    await saved!.rename(directories[2].path);
    for (var i = 0; i < 2; i++) {
      final next = await open(flush);
      final restored = (await next.receipt(batch.deliveryId))!;
      expect(restored.allCommitted, isTrue);
      expect(restored.items.single.opId, item.opId);
      final stored = await receipts(item.opId);
      expect(stored, hasLength(7));
      expect(stored.first, 'PUBLICATION_REOPENED:${item.opId}');
      checkGroup(stored.sublist(2));
      expect(await next.store.operations(), hasLength(1));
      expect(await next.store.sources(), hasLength(1));
      expect(await next.store.exportBytes(op.sourceKey), _input);
      await next.close();
    }
  });
}
