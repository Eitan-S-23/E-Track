import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ble_monitor/models/gpx_original.dart';
import 'package:ble_monitor/services/gpx_original_files.dart';
import 'package:ble_monitor/services/windows_gpx_queue.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'windows_gpx_files_test.dart' show windowsGpxFixture;

Uint8List _route([int lat = 30]) => Uint8List.fromList([
      0xef, 0xbb, 0xbf,
      ...utf8.encode(
        '<gpx xmlns="http://www.topografix.com/GPX/1/1" version="1.1" '
        'creator="windows">\r\n<rte><rtept lat="$lat" lon="120"/>'
        '<rtept lat="31" lon="121"/></rte>\r\n</gpx>',
      ),
    ]);

void main() {
  late Directory root;
  late Directory support;

  setUp(() async {
    sqfliteFfiInit();
    root = await windowsGpxFixture();
    support = await Directory(p.join(root.path, 'private')).create();
    await GpxFiles.requireDirectory(support);
  });

  Future<File> input(String name, [List<int>? bytes]) =>
      File(p.join(root.path, name)).writeAsBytes(bytes ?? _route(), flush: true);

  // SQLite, OS locks, regular file flush, move, admission and export are real.
  // Only the explicitly injected Windows directory barrier is simulated.
  Future<WindowsGpxQueue> open({bool simulate = true}) async {
    final queue = await WindowsGpxQueue.open(
      directory: support,
      factory: databaseFactoryFfiNoIsolate,
      windowsDirectoryBarrier:
          simulate ? (dir) async => 'test-only:${dir.path}' : null,
    );
    addTearDown(queue.close);
    return queue;
  }

  WindowsGpxRequest argv(List<String> paths, {String? id}) => WindowsGpxRequest(
        paths,
        workingDirectory: root.path,
        channel: WindowsGpxChannel.argv,
        deliveryId: id,
      );

  Future<Database> connection(String name) async {
    final db = await databaseFactoryFfiNoIsolate.openDatabase(
      p.join(support.path, name),
      options: OpenDatabaseOptions(singleInstance: false),
    );
    addTearDown(() async {
      if (db.isOpen) await db.close();
    });
    await db.execute('PRAGMA temp_store = MEMORY');
    return db;
  }

  test('one id retains order and opIds; changed argv is not a retry', () async {
    final queue = await open();
    expect(queue.isPrimary, isTrue);
    final a = await input('a one.gpx');
    final b = await input('\u7b2c 2 \u6bb5.gpx');
    final request = argv([p.basename(b.path), a.path, b.path]);
    final replies = await Future.wait([queue.submit(request), queue.submit(request)]);
    final first = replies.first;
    expect(first.acknowledged && first.allCommitted, isTrue);
    expect(first.receiverPid, pid);
    expect(first.items.map((i) => i.file!.path), [b.path, a.path, b.path]);
    final ids = first.items.map((i) => i.opId).toList();
    expect(ids.toSet(), hasLength(3));
    expect(replies.last.items.map((i) => i.opId), ids);
    expect(first.items[0].sourceKey, first.items[2].sourceKey);
    expect(first.items[0].sourceKey, isNot(first.items[1].sourceKey));
    await expectLater(queue.submit(argv([a.path], id: request.deliveryId)),
        throwsStateError);
    await a.delete();
    await b.delete();
    await queue.close();
    final reopened = await open();
    final replay = await reopened.submit(request);
    expect(replay.items.map((i) => i.opId), ids);
    expect(await reopened.store.operations(), hasLength(3));
    expect(await reopened.store.sources(), hasLength(2));
    expect(await reopened.store.exportBytes(replay.items.last.sourceKey), _route());
    expect(await Directory(p.join(support.path, 'gpx-originals', 'blobs'))
        .list().length, 1);
  }, skip: !Platform.isWindows);

  test('picker, association and argv share one source until bytes change',
      () async {
    final queue = await open();
    final file = await input('Route.gpx');
    final first = await queue.submit(argv([file.path]));
    final key = first.items.single.sourceKey!;
    for (final channel in [WindowsGpxChannel.picker, WindowsGpxChannel.association]) {
      final result = await queue.submit(WindowsGpxRequest(
        [p.join(root.path, 'route.GPX')],
        channel: channel,
      ));
      expect(result.items.single.sourceKey, key);
      expect(result.deliveryId, isNot(first.deliveryId));
      expect((await queue.store.sources()).single.intakeChannel, channel.name);
    }
    await input('Route.gpx', _route(32));
    final second = await queue.submit(argv([file.path]));
    final key2 = second.items.single.sourceKey!;
    expect(key2, isNot(key));
    expect(await queue.store.exportBytes(key), _route());
    expect(await queue.store.exportBytes(key2), _route(32));
    final old = (await queue.receipt(first.deliveryId))!;
    expect(old.items.single.sourceKey, key);
    expect(await queue.store.sources(), hasLength(2));
    expect((await queue.store.sources()).map((s) => s.originMeta).toSet(),
        hasLength(1));
  }, skip: !Platform.isWindows);

  test('missing, private, unsafe, malformed and oversized inputs cannot block B',
      () async {
    final queue = await open();
    final huge = await input('huge.gpx', []);
    final handle = await huge.open(mode: FileMode.write);
    try {
      await handle.truncate(gpxMaxBytes + 1);
    } finally {
      await handle.close();
    }
    final list = [
      'gone.gpx',
      support.path,
      r'D:\NUL.gpx',
      (await input('unsafe.gpx', utf8.encode('<!DOCTYPE gpx><gpx/>'))).path,
      (await input('bad.gpx', utf8.encode('<other/>'))).path,
      (await input('coord.gpx', _route(91))).path,
      (await input('encoding.gpx', [255, 254, 0])).path,
      huge.path,
      (await input('healthy.gpx')).path,
    ];
    final request = argv(list);
    final result = await queue.submit(request);
    expect(result.acknowledged, isTrue);
    expect(result.allCommitted, isFalse);
    expect(result.items.map((i) => i.argument), list);
    expect(result.items.map((i) => i.reason), [
      'ERR_FILE_NOT_FOUND', 'ERR_NOT_REGULAR_FILE', 'ERR_WINDOWS_PATH',
      'ERR_XML_UNSAFE_ENTITY', 'ERR_INVALID_GPX', 'ERR_INVALID_COORD',
      'ERR_UNSUPPORTED_ENCODING', 'ERR_FILE_TOO_LARGE', null,
    ]);
    for (final item in result.items.skip(3).take(5)) {
      expect(item.status, WindowsGpxStatus.rejected);
      final op = await queue.store.operation(item.opId);
      expect(op.phase, 'REJECTED');
      expect(op.reason, item.reason);
      expect(op.sourceKey, isNull);
    }
    expect(result.items.last.status, WindowsGpxStatus.committed);
    expect(await huge.length(), gpxMaxBytes + 1);
    await queue.close();
    final reopened = await open();
    expect((await reopened.submit(request)).items.map((i) => i.reason),
        result.items.map((i) => i.reason));
    expect(await reopened.store.operations(), hasLength(6));
    expect((await reopened.store.sources()).single.blobSha256,
        sha256.convert(_route()).toString());
  }, skip: !Platform.isWindows);

  test('without a directory receipt, retain binding and never report success',
      () async {
    final queue = await open(simulate: false);
    final file = await input('later.gpx');
    final request = argv([file.path]);
    final first = await queue.submit(request);
    final item = first.items.single;
    expect(first.acknowledged, isTrue);
    expect(first.allCommitted, isFalse);
    expect(item.status, WindowsGpxStatus.pending);
    expect(item.reason, 'ERR_PERSISTENCE_UNCONFIRMED');
    expect((await queue.store.operation(item.opId)).phase, 'PUBLISHING');
    expect(await queue.store.sources(), isEmpty);
    await file.delete();
    await queue.close();
    final recovered = await open();
    final result = (await recovered.receipt(request.deliveryId))!;
    expect(result.allCommitted, isTrue);
    expect(result.items.single.opId, item.opId);
    expect(await recovered.store.exportBytes(result.items.single.sourceKey), _route());
    await recovered.resume();
    expect(await recovered.store.operations(), hasLength(1));
  }, skip: !Platform.isWindows);

  test('unconfirmed binding protects WRITING without starving the next item',
      () async {
    final queue = await open();
    final db = await connection('gpx-originals.sqlite');
    await db.execute('''
      CREATE TRIGGER stop_bind BEFORE UPDATE ON gpx_operations
      WHEN NEW.phase='BOUND' AND NEW.displayFileName='incomplete.gpx'
      BEGIN SELECT RAISE(ABORT,'no binding'); END
    ''');
    final a = await input('incomplete.gpx');
    final b = await input('healthy.gpx', _route(34));
    final result = await queue.submit(argv([a.path, b.path]));
    final item = result.items.first;
    expect(item.status, WindowsGpxStatus.pending);
    expect(result.items.last.status, WindowsGpxStatus.committed);
    final stage = File(p.join(support.path, 'gpx-originals', '.staging',
        '${item.opId}.tmp'));
    expect(await stage.readAsBytes(), _route());
    await db.execute('DROP TRIGGER stop_bind');
    await db.close();
    await queue.close();
    await a.delete();
    final next = await open();
    await next.resume();
    expect((await next.store.operation(item.opId)).phase, 'STAGING');
    expect(await stage.readAsBytes(), _route());
    expect(await next.store.sources(), hasLength(1));
    expect((await next.receipt(result.deliveryId))!.items.first.status,
        WindowsGpxStatus.pending);
  }, skip: !Platform.isWindows);

  test('lost inbox write after commit replays without touching the source',
      () async {
    final queue = await open();
    final db = await connection('windows-gpx.sqlite');
    await db.execute('''
      CREATE TRIGGER lose_receipt BEFORE UPDATE ON windows_gpx_items
      WHEN NEW.status='committed'
      BEGIN SELECT RAISE(ABORT,'lost receipt'); END
    ''');
    final file = await input('once.gpx');
    final request = argv([file.path]);
    await expectLater(
        queue.submit(request), throwsA(isA<DatabaseException>()));
    final before = (await queue.receipt(request.deliveryId))!;
    expect(before.acknowledged, isFalse);
    final id = before.items.single.opId;
    expect((await queue.store.operation(id)).phase, 'COMMITTED');
    await queue.close();
    await db.execute('DROP TRIGGER lose_receipt');
    await db.close();
    await file.delete();
    for (var pass = 0; pass < 2; pass++) {
      final next = await open();
      final after = await next.submit(request);
      expect(after.allCommitted, isTrue);
      expect(after.items.single.opId, id);
      expect(await next.store.operations(), hasLength(1));
      expect(await next.store.sources(), hasLength(1));
      await next.close();
    }
  }, skip: !Platform.isWindows);

  test('lost final ACK rolls back the batch and rechecks each store proof',
      () async {
    final queue = await open();
    final mailbox = await connection('windows-gpx.sqlite');
    await mailbox.execute('''
      CREATE TRIGGER lose_ack BEFORE UPDATE OF receiverPid ON windows_gpx_batches
      BEGIN SELECT RAISE(ABORT,'lost ACK'); END
    ''');
    final a = await input('a.gpx');
    final b = await input('b.gpx', _route(34));
    final request = argv([a.path, b.path]);
    await expectLater(queue.submit(request), throwsA(isA<DatabaseException>()));
    final before = (await queue.receipt(request.deliveryId))!;
    expect(before.acknowledged, isFalse);
    expect(before.items.every((i) => i.status == WindowsGpxStatus.queued),
        isTrue);
    expect(await queue.store.sources(), hasLength(2));
    await queue.close();
    await mailbox.execute('DROP TRIGGER lose_ack');
    await mailbox.close();
    await a.delete();
    await b.delete();

    // Lose the first op's proof between processes. Even though the store
    // committed both rows, replay must not reconstruct a success from a hash.
    final db = await connection('gpx-originals.sqlite');
    final id = before.items.first.opId;
    final proof = (await db.query(
      'gpx_operations',
      columns: ['persistenceEvidence'],
      where: 'opId=?',
      whereArgs: [id],
    )).single;
    await db.update('gpx_operations', {'persistenceEvidence': null},
        where: 'opId=?', whereArgs: [id]);
    final recovered = await open();
    final partial = (await recovered.history()).single;
    expect(partial.acknowledged, isTrue);
    expect(partial.allCommitted, isFalse);
    expect(partial.items.first.status, WindowsGpxStatus.pending);
    expect(partial.items.last.status, WindowsGpxStatus.committed);
    await db.update('gpx_operations', proof, where: 'opId=?', whereArgs: [id]);
    await recovered.resume();
    final verified = (await recovered.history()).single;
    expect(verified.allCommitted, isTrue);
    expect(verified.items.map((i) => i.opId), before.items.map((i) => i.opId));
    expect(await recovered.store.operations(), hasLength(2));
  }, skip: !Platform.isWindows);

  test('history pages are stable and private files are not inputs', () async {
    final queue = await open();
    final private = File(p.join(support.path, 'internal.gpx'));
    await private.writeAsBytes(_route(), flush: true);
    final bad = await queue.submit(argv([private.path]));
    expect(bad.items.single.reason, 'ERR_PRIVATE_FILE');
    expect(await queue.store.operations(), isEmpty);
    final good = await queue.submit(argv([(await input('a.gpx')).path]));
    await queue.close();
    final reopened = await open();
    final latest = (await reopened.history(limit: 1)).single;
    expect(latest.deliveryId, good.deliveryId);
    await reopened.submit(argv(['missing.gpx']));
    final older = await reopened.history(beforeSequence: latest.sequence);
    expect(older.single.deliveryId, bad.deliveryId);
    expect(older.single.items.single.status, WindowsGpxStatus.aborted);
    expect(() => reopened.history(limit: 0), throwsRangeError);
    expect(await private.readAsBytes(), _route());
  }, skip: !Platform.isWindows);

  test('only the primary imports; a secondary observes its durable response',
      () async {
    final owner = await open();
    final peer = await open();
    expect(owner.isPrimary, isTrue);
    expect(peer.isPrimary, isFalse);
    expect(() => peer.store, throwsStateError);
    expect(peer.resume, throwsStateError);
    final file = await input('hot.gpx');
    final request = argv([file.path]);
    final received = owner.delivered.first;
    final handoff = await peer.submit(request);
    expect(handoff.allCommitted, isTrue);
    expect((await received).deliveryId, request.deliveryId);
    expect(await owner.store.sources(), hasLength(1));
    expect((await owner.receipt(request.deliveryId))!.items.single.opId,
        handoff.items.single.opId);
  }, skip: !Platform.isWindows);

  test('missing receiver times out; changed and missing files fail independently',
      () async {
    final owner = await open();
    final peer = await open();
    await owner.close();
    final gone = await input('gone.gpx');
    final old = await input('replaced.gpx');
    final b = await input('kept.gpx', _route(33));
    final request = argv([gone.path, old.path, b.path]);
    await expectLater(
      peer.submit(request, timeout: const Duration(milliseconds: 120)),
      throwsA(isA<TimeoutException>()),
    );
    final queued = (await peer.receipt(request.deliveryId))!;
    expect(queued.acknowledged, isFalse);
    expect(queued.allCommitted, isFalse);
    await gone.delete();
    await old.rename(p.join(root.path, 'preserved.gpx'));
    await input('replaced.gpx', _route(35));
    final restarted = await open();
    expect(restarted.isPrimary, isTrue);
    final result = await peer.submit(request);
    expect(result.acknowledged, isTrue);
    expect(result.items.map((i) => i.opId), queued.items.map((i) => i.opId));
    expect(result.items.map((i) => i.reason),
        ['ERR_FILE_NOT_FOUND', 'ERR_FILE_CHANGED', null]);
    expect(result.items.last.status, WindowsGpxStatus.committed);
    expect(await restarted.store.sources(), hasLength(1));
    expect(await restarted.store.exportBytes(result.items.last.sourceKey),
        _route(33));
  }, skip: !Platform.isWindows);
}
