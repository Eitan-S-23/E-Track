import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ble_monitor/models/gpx_original.dart';
import 'package:ble_monitor/services/gpx_import_queue.dart';
import 'package:ble_monitor/services/gpx_original_files.dart';
import 'package:ble_monitor/services/gpx_original_store.dart';
import 'package:ble_monitor/services/gpx_parser.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

final _valid = Uint8List.fromList([
  0xef, 0xbb, 0xbf,
  ...utf8.encode(
    '<gpx xmlns="http://www.topografix.com/GPX/1/1" version="1.1" creator="test">\r\n'
    '<trk><trkseg><trkpt lat="30" lon="120"/><trkpt lat="31" lon="121"/>'
    '</trkseg></trk>\r\n</gpx>',
  ),
]);

class _Persistence extends NativeGpxPersistence {
  _Persistence()
      : super(windowsDirectoryBarrier: (dir) async => 'test-only:${dir.path}');

  bool interruptAfterRename = false;

  @override
  Future<String> moveExclusive(File from, File to) async {
    final receipt = await super.moveExclusive(from, to);
    if (interruptAfterRename) {
      interruptAfterRename = false;
      throw const FileSystemException('interrupted after rename');
    }
    return receipt;
  }
}

/// Shared with the channel test. Only the Windows directory barrier is
/// simulated; the files, SQLite transactions, parser and source index are real.
class GpxQueueFixture {
  late final Directory _owned;
  late final Directory root;
  late Database db;
  late GpxOriginalStore store;
  final _persistence = _Persistence();

  Future<void> create() async {
    sqfliteFfiInit();
    final project = Directory.current.absolute;
    await GpxFiles.requireDirectory(project);
    if (!await File(p.join(project.path, 'pubspec.yaml')).exists()) {
      throw StateError('Run from the package root');
    }
    final build = Directory(p.join(project.path, 'build'));
    await build.create();
    await GpxFiles.requireDirectory(build);
    _owned = await build.createTemp('gpx-inbox-');
    await GpxFiles.requireDirectory(_owned);
    addTearDown(() async {
      await GpxFiles.requireDirectory(build);
      await GpxFiles.requireDirectory(_owned);
      if (!p.equals(_owned.parent.path, build.path) ||
          !p.basename(_owned.path).startsWith('gpx-inbox-')) {
        throw StateError('Unexpected GPX queue fixture');
      }
      await _owned.delete(recursive: true);
    });
    root = Directory(p.join(_owned.path, 'originals'));
    await _open();
  }

  Future<void> _open() async {
    db = await databaseFactoryFfiNoIsolate.openDatabase(
      p.join(_owned.path, 'store.sqlite'),
      options: OpenDatabaseOptions(
        singleInstance: false,
        onConfigure: (db) async {
          await db.execute('PRAGMA synchronous = FULL');
          await db.execute('PRAGMA foreign_keys = ON');
          await db.execute('PRAGMA temp_store = MEMORY');
        },
      ),
    );
    final opened = db;
    addTearDown(() async {
      if (opened.isOpen) await opened.close();
    });
    store = await GpxOriginalStore.open(
      database: db,
      root: root,
      admission: GpxParser.new,
      persistence: _persistence,
    );
  }

  Future<void> restart() async {
    await db.close();
    await _open();
    final rows = await db.rawQuery('PRAGMA integrity_check');
    expect(rows.single.values.single, 'ok');
  }

  /// Simulated v2 prior process, with a real stage, witness and released
  /// lock file. Active and unknown owners are exercised separately below.
  Future<File> priorWriter(String id, String epoch, Uint8List bytes) async {
    final token = _id(710);
    final leaseId = _id(711);
    await store.bindDelivery(
      id,
      GpxOrigin.ephemeral('android', 'same', 'share'),
      allowCreate: true,
    );
    final stage = File(p.join(root.path, '.staging', '$id.tmp'));
    final witness = File(p.join(root.path, '.staging', '.$id.$token.owner'));
    await stage.writeAsBytes(bytes, flush: true);
    expect(NativeGpxPersistence.pinStage(stage, witness), isTrue);
    await File('${witness.path}.lease').writeAsString(leaseId, flush: true);
    await db.insert('gpx_stage_claims', {
      'opId': id, 'token': token, 'state': 'WRITING',
    });
    await db.insert('gpx_delivery_writers', {
      'opId': id, 'token': token, 'leaseId': leaseId,
      'writerPid': pid + 1, 'processEpoch': epoch,
    });
    return stage;
  }
}

String _id(int index) => index.toRadixString(16).padLeft(32, '0');

class _Item {
  _Item(int index, {String channel = 'share', bool stable = false, Uint8List? data})
      : bytes = data ?? _valid,
        row = {
          'deliveryId': _id(index),
          'intakeChannel': channel,
          'callback': channel == 'picker' ? 'onActivityResult' : 'onNewIntent',
          'receivedAtUtcMs': 100,
          'displayFileName': 'same',
          'mimeType': 'application/octet-stream',
          'authority': stable ? 'provider' : null,
          'documentId': stable ? 'docs:7' : null,
          'byteLength': null,
          'status': 'READY',
          'reason': null,
          'acknowledged': false,
        };

  final Uint8List bytes;
  final Map<String, Object?> row;
  String get id => row['deliveryId']! as String;
  final offsets = <int>[];
  int offset = 0;
  bool revoke = false;
  bool shortEof = false;
  bool zeroChunk = false;

  void terminal(String phase, String reason) {
    row['status'] = phase;
    row['reason'] = reason;
  }
}

/// A deterministic peer for the inbox protocol, not a fake store.
class _Inbox {
  _Inbox(this.items);

  final List<_Item> items;
  int queries = 0;
  int acks = 0;
  int cursor = 0;
  bool loseBeforeAck = false;
  bool loseAfterAck = false;
  bool repeatHead = false;
  bool crossReceipts = false;
  Future<void> Function(_Item)? beforeFirstRead;
  void Function()? duringQuery;

  Future<Object?> call(String method, Map<String, Object?>? args) async {
    if (method == 'next') {
      if (++queries > 30) fail('unbounded polling');
      final snapshot = cursor < items.length ? {...items[cursor].row} : null;
      duringQuery?.call();
      return snapshot;
    }
    final item = items.singleWhere((e) => e.id == args!['deliveryId']);
    final row = item.row;
    if (method == 'receipt') {
      if (crossReceipts && row['acknowledged'] == true) {
        return {...row, 'deliveryId': _id(256)};
      }
      return {...row};
    }
    expect(items[cursor], same(item));
    if (method == 'read') {
      if (item.offsets.isEmpty) await beforeFirstRead?.call(item);
      expect(['READY', 'READING'], contains(row['status']));
      expect(args!['offset'], item.offset);
      item.offsets.add(item.offset);
      if (item.revoke && item.offset > 0) {
        item.terminal('ABORTED', 'ERR_PERMISSION_LOST');
        throw StateError('untrusted provider detail');
      }
      if (item.offset == item.bytes.length) {
        row['status'] = 'EOF';
        row['byteLength'] = item.offset + (item.shortEof ? 1 : 0);
        return null;
      }
      row['status'] = 'READING';
      if (item.zeroChunk) return Uint8List(0);
      final start = item.offset;
      item.offset = (start + 17).clamp(0, item.bytes.length);
      return Uint8List.sublistView(item.bytes, start, item.offset);
    }
    expect(method, 'ack');
    acks++;
    if (args!['reason'] == 'ERR_INTAKE_UNBOUND') {
      expect(args['status'], 'ABORTED');
      expect(args['processEpoch'], row['processEpoch']);
      expect(row['canReview'], isTrue);
      expect(['READY', 'EOF'], contains(row['status']));
    }
    if (loseBeforeAck) {
      loseBeforeAck = false;
      throw StateError('not committed');
    }
    if (args['status'] == 'COMMITTED') expect(row['status'], 'EOF');
    if (row['reason'] != null) {
      expect(args['status'], row['status']);
      expect(args['reason'], row['reason']);
    }
    final ack = {
      ...row, ...args, 'acknowledged': true,
      if (row.containsKey('canReview')) 'canReview': false,
    };
    if (!repeatHead) {
      row.addAll(ack);
      cursor++;
    }
    if (loseAfterAck) {
      loseAfterAck = false;
      throw StateError('response lost');
    }
    return ack;
  }
}

void main() {
  late GpxQueueFixture fixture;

  setUp(() async {
    fixture = GpxQueueFixture();
    await fixture.create();
  });

  GpxImportQueue consumer(_Inbox inbox) => GpxImportQueue(
        call: inbox.call,
        openStore: () async => fixture.store,
      );

  Future<void> counts(int blobs, int sources, int operations) async {
    expect(await fixture.db.query('raw_blobs'), hasLength(blobs));
    expect(await fixture.store.sources(), hasLength(sources));
    expect(await fixture.store.operations(), hasLength(operations));
  }

  test('binds before reading; two equal temporary sends are distinct sources',
      () async {
    final items = [_Item(1), _Item(2)];
    final inbox = _Inbox(items);
    final queue = consumer(inbox);
    inbox.beforeFirstRead = (item) async {
      final op = await fixture.store.operation(item.id);
      expect(op.deliveryId, item.id);
      expect(op.phase, 'STAGING');
      final claim = (await fixture.db.query(
        'gpx_stage_claims',
        where: 'opId = ?',
        whereArgs: [item.id],
      )).single;
      expect(claim['state'], 'WRITING');
      unawaited(queue.wake());
    };
    await Future.wait([queue.wake(), queue.wake(), queue.wake()]);
    expect(inbox.queries, 3);
    expect(inbox.acks, 2);
    await fixture.restart();
    await counts(1, 2, 2);
    final sources = await fixture.store.sources();
    expect(sources.map((s) => jsonDecode(s.originMeta).last).toSet(),
        {_id(1), _id(2)});
    for (final source in sources) {
      expect(source.blobSha256, sha256.convert(_valid).toString());
      expect(await fixture.store.exportBytes(source.sourceKey), _valid);
    }
    for (final item in items) {
      expect(item.offsets, [
        for (var start = 0; start < _valid.length; start += 17) start,
        _valid.length,
      ]);
      expect(item.row['acknowledged'], isTrue);
      expect(item.row['status'], 'COMMITTED');
    }
  });

  test('stable documents across picker and view share a key until bytes change',
      () async {
    final changed = Uint8List.fromList([..._valid, 10]);
    final inbox = _Inbox([
      _Item(3, stable: true, channel: 'picker'),
      _Item(4, stable: true, channel: 'view'),
      _Item(5, stable: true, channel: 'view', data: changed),
    ]);
    await consumer(inbox).wake();
    await counts(2, 2, 3);
    final a = await fixture.store.operation(_id(3));
    final b = await fixture.store.operation(_id(4));
    final c = await fixture.store.operation(_id(5));
    expect(a.deliveryId, isNull);
    expect(a.sourceKey, b.sourceKey);
    expect(c.sourceKey, isNot(b.sourceKey));
    expect(jsonDecode(a.sourceKey!), [
      'local_import', 'android', 'STABLE', '["provider","docs:7"]',
      sha256.convert(_valid).toString(),
    ]);
  });

  test('pre-read cancellation, denied grant and a declared oversize echo exactly',
      () async {
    final cancel = _Item(6, channel: 'picker')
      ..terminal('ABORTED', 'ERR_PICK_CANCELLED');
    cancel.row['displayFileName'] = null;
    final lost = _Item(7)..terminal('ABORTED', 'ERR_PERMISSION_LOST');
    final large = _Item(8)..terminal('REJECTED', 'ERR_FILE_TOO_LARGE');
    large.row['byteLength'] = gpxMaxBytes + 1;
    final inbox = _Inbox([cancel, lost, large]);
    await consumer(inbox).wake();
    expect(inbox.acks, 3);
    await fixture.restart();
    await counts(0, 0, 3);
    for (final item in inbox.items) {
      expect(item.offsets, isEmpty);
      final op = await fixture.store.operation(item.id);
      expect(item.row['acknowledged'], isTrue);
      expect(op.phase, item.row['status']);
      expect(op.reason, item.row['reason']);
      expect(op.blobSha256, isNull);
    }
  });

  test('permission loss after one chunk aborts without publishing partial data',
      () async {
    final revoked = _Item(9)..revoke = true;
    final inbox = _Inbox([revoked, _Item(10)]);
    await consumer(inbox).wake();
    expect(revoked.offsets, [0, 17]);
    expect(revoked.row['status'], 'ABORTED');
    expect(revoked.row['reason'], 'ERR_PERMISSION_LOST');
    expect(inbox.acks, 2);
    await fixture.restart();
    final op = await fixture.store.operation(revoked.id);
    expect(op.phase, 'ABORTED');
    expect(op.reason, 'ERR_PERMISSION_LOST');
    expect(op.sourceKey, isNull);
    await counts(1, 1, 2);
    expect((await fixture.store.sources()).single.originMeta, contains(_id(10)));
  });

  test('XML entity, wrong root, bad coordinates and encoding are rejected',
      () async {
    final invalid = [
      (utf8.encode('<!DOCTYPE gpx><gpx/>'), 'ERR_XML_UNSAFE_ENTITY'),
      (utf8.encode('<other/>'), 'ERR_INVALID_GPX'),
      (utf8.encode(utf8.decode(_valid).replaceFirst('lat="30"', 'lat="91"')),
          'ERR_INVALID_COORD'),
      (<int>[0xff, 0xfe, 0x01], 'ERR_UNSUPPORTED_ENCODING'),
    ];
    final inbox = _Inbox([
      for (var i = 0; i < invalid.length; i++)
        _Item(11 + i, data: Uint8List.fromList(invalid[i].$1)),
    ]);
    await consumer(inbox).wake();
    await fixture.restart();
    await counts(0, 0, invalid.length);
    for (var i = 0; i < invalid.length; i++) {
      final item = inbox.items[i];
      final op = await fixture.store.operation(item.id);
      expect(op.phase, 'REJECTED');
      expect(item.row['status'], op.phase);
      expect(item.row['reason'], invalid[i].$2);
      expect(op.reason, invalid[i].$2);
    }
  });

  test('zero-sized chunk and conflicting EOF length cannot commit', () async {
    final zero = _Item(15)..zeroChunk = true;
    final incomplete = _Item(16)..shortEof = true;
    await consumer(_Inbox([zero, incomplete])).wake();
    expect(zero.offsets, [0]);
    expect(zero.row['reason'], 'ERR_INVALID_CHUNK');
    expect(incomplete.row['reason'], 'ERR_INTAKE_INCOMPLETE');
    expect(incomplete.row['status'], 'ABORTED');
    await counts(0, 0, 2);
  });

  test('a lost ACK response uses the receipt and drains the following head',
      () async {
    final inbox = _Inbox([_Item(17), _Item(18)])..loseAfterAck = true;
    await consumer(inbox).wake();
    expect(inbox.acks, 2);
    expect(inbox.queries, 3);
    await counts(1, 2, 2);
  });

  test('uncommitted ACK parks and replays the committed op without new reads',
      () async {
    final item = _Item(19);
    final inbox = _Inbox([item])..loseBeforeAck = true;
    await expectLater(consumer(inbox).wake(), throwsA(isA<GpxPending>()));
    expect(inbox.queries, 1);
    expect(inbox.acks, 1);
    expect(item.row['status'], 'EOF');
    expect((await fixture.store.operation(item.id)).phase, 'COMMITTED');
    final reads = [...item.offsets];
    for (var pass = 0; pass < 2; pass++) {
      await fixture.restart();
      await consumer(inbox).wake();
      await counts(1, 1, 1);
      expect(item.offsets, reads);
      expect(inbox.acks, 2);
    }
  });

  for (final phase in ['BOUND', 'PUBLISHING']) {
    test('$phase resumes by the original op without URI permission', () async {
      final item = _Item(20);
      final inbox = _Inbox([item]);
      if (phase == 'BOUND') {
        await fixture.db.execute('''
          CREATE TEMP TRIGGER stop_publish BEFORE UPDATE ON gpx_operations
          WHEN NEW.phase = 'PUBLISHING'
          BEGIN SELECT RAISE(ABORT, 'stop'); END
        ''');
      } else {
        fixture._persistence.interruptAfterRename = true;
      }
      await expectLater(
        consumer(inbox).wake(),
        throwsA(phase == 'BOUND'
            ? isA<DatabaseException>()
            : isA<FileSystemException>()),
      );
      expect(item.row['status'], 'EOF');
      expect(inbox.acks, 0);
      final before = await fixture.store.operation(item.id);
      expect(before.phase, phase);
      expect(before.blobSha256, sha256.convert(_valid).toString());
      final reads = [...item.offsets];
      item.revoke = true;
      for (var pass = 0; pass < 2; pass++) {
        await fixture.restart();
        await consumer(inbox).wake();
        final after = await fixture.store.operation(item.id);
        expect(after.phase, 'COMMITTED');
        expect(after.sourceKey, before.sourceKey);
        expect(await fixture.store.exportBytes(after.sourceKey!), _valid);
        expect(item.offsets, reads);
        expect(inbox.acks, 1);
        await counts(1, 1, 1);
      }
    });
  }

  test('unknown writer and its bytes survive reopens without new reads or ACK',
      () async {
    final item = _Item(21);
    final inbox = _Inbox([item]);
    await fixture.store.bindDelivery(
      item.id,
      GpxOrigin.ephemeral('android', 'same', 'share'),
      allowCreate: true,
    );
    final stage = File(p.join(fixture.root.path, '.staging', '${item.id}.tmp'));
    final evidence = _valid.sublist(0, 24);
    await stage.writeAsBytes(evidence, flush: true);
    for (var pass = 0; pass < 2; pass++) {
      await fixture.restart();
      await expectLater(consumer(inbox).wake(), throwsA(isA<GpxPending>()));
      expect((await fixture.store.operation(item.id)).phase, 'STAGING');
      expect((await fixture.db.query('gpx_stage_claims')).single['state'],
          'WRITING');
      expect(await stage.readAsBytes(), evidence);
      expect(item.offsets, isEmpty);
      expect(inbox.acks, 0);
      await counts(0, 0, 1);
    }
  });

  test('EOF and READING without a binding are never an invitation to begin',
      () async {
    for (final phase in ['READING', 'EOF']) {
      final item = _Item(22);
      item.row['status'] = phase;
      item.row['byteLength'] = _valid.length;
      final inbox = _Inbox([item]);
      await expectLater(consumer(inbox).wake(), throwsA(isA<GpxPending>()));
      expect(item.offsets, isEmpty);
      expect(inbox.acks, 0);
      expect(inbox.queries, 1);
      await counts(0, 0, 0);
    }
  });

  test('an id cannot be rebound to another document or malformed identity',
      () async {
    final item = _Item(23, stable: true);
    final origin = GpxOrigin.persistentAndroidDocument(
        'provider', 'another', 'same', 'share');
    final bound = await fixture.store.bindDelivery(
      item.id, origin, allowCreate: true,
    );
    final inbox = _Inbox([item]);
    await expectLater(consumer(inbox).wake(), throwsA(isA<GpxPending>()));
    expect(bound.phase, 'STAGING');
    item.row['documentId'] = null;
    await expectLater(consumer(inbox).wake(), throwsFormatException);
    item.row['authority'] = null;
    item.row['deliveryId'] = 'A' * 32;
    await expectLater(consumer(inbox).wake(), throwsFormatException);
    expect(item.offsets, isEmpty);
    expect(inbox.acks, 0);
    await counts(0, 0, 1);
  });

  test('a wake racing an empty next is observed; a repeated head stops',
      () async {
    final inbox = _Inbox([])..repeatHead = true;
    final queue = consumer(inbox);
    inbox.duringQuery = () {
      inbox.duringQuery = null;
      inbox.items.add(_Item(24));
      unawaited(queue.wake());
    };
    await expectLater(queue.wake(), throwsA(isA<GpxPending>()));
    expect(inbox.queries, 3);
    expect(inbox.acks, 1);
    await counts(1, 1, 1);
  });

  test('repeated empty reentrant wakeups cannot poll forever', () async {
    final inbox = _Inbox([]);
    final queue = consumer(inbox);
    inbox.duringQuery = () => unawaited(queue.wake());
    await expectLater(queue.wake(), throwsStateError);
    expect(inbox.queries, 4);
    inbox.duringQuery = null;
    inbox.items.add(_Item(25));
    await queue.wake();
    expect(inbox.acks, 1);
  });

  test('a crossed receipt cannot confirm a lost ACK', () async {
    final inbox = _Inbox([_Item(26), _Item(27)])
      ..loseAfterAck = true
      ..crossReceipts = true;
    await expectLater(consumer(inbox).wake(), throwsA(isA<GpxPending>()));
    expect(inbox.acks, 1);
    expect(inbox.items.last.offsets, isEmpty);
    await counts(1, 1, 1);
  });

  test('after a lost ACK even a committed op must reverify the original',
      () async {
    final item = _Item(28);
    final inbox = _Inbox([item])..loseBeforeAck = true;
    await expectLater(consumer(inbox).wake(), throwsA(isA<GpxPending>()));
    final reads = [...item.offsets];
    final digest = sha256.convert(_valid).toString();
    final blob = File(p.join(fixture.root.path, 'blobs', '$digest.gpx'));
    final damaged = Uint8List.fromList(_valid);
    damaged.last ^= 1;
    await blob.writeAsBytes(damaged, flush: true);
    await fixture.restart();
    await expectLater(consumer(inbox).wake(), throwsA(isA<GpxPending>()));
    expect(await blob.readAsBytes(), damaged);
    expect(item.offsets, reads);
    expect(item.row['acknowledged'], isFalse);
    expect(inbox.acks, 1);
  });

  test('failure to bind an EOF retains WRITING without re-reading or success',
      () async {
    final item = _Item(29);
    final inbox = _Inbox([item]);
    await fixture.db.execute('''
      CREATE TEMP TRIGGER stop_bind BEFORE UPDATE ON gpx_operations
      WHEN NEW.phase = 'BOUND'
      BEGIN SELECT RAISE(ABORT, 'stop'); END
    ''');
    await expectLater(consumer(inbox).wake(), throwsA(isA<DatabaseException>()));
    final reads = [...item.offsets];
    final stage = File(p.join(fixture.root.path, '.staging', '${item.id}.tmp'));
    expect(item.row['status'], 'EOF');
    for (var pass = 0; pass < 2; pass++) {
      await fixture.restart();
      await expectLater(consumer(inbox).wake(), throwsA(isA<GpxPending>()));
      expect((await fixture.store.operation(item.id)).phase, 'STAGING');
      expect(await stage.readAsBytes(), _valid);
      expect(item.offsets, reads);
      expect(inbox.acks, 0);
      await counts(0, 0, 1);
    }
  });

  test('a native process-death abort never takes over an unknown writer',
      () async {
    final item = _Item(30)..terminal('ABORTED', 'ERR_INTAKE_INTERRUPTED');
    final inbox = _Inbox([item, _Item(31)]);
    await fixture.store.bindDelivery(
      item.id,
      GpxOrigin.ephemeral('android', 'same', 'share'),
      allowCreate: true,
    );
    await fixture.db.insert('gpx_stage_claims', {
      'opId': item.id, 'token': _id(99), 'state': 'WRITING',
    });
    final stage = File(p.join(fixture.root.path, '.staging', '${item.id}.tmp'));
    final partial = _valid.sublist(0, 10);
    await stage.writeAsBytes(partial, flush: true);
    final claim = (await fixture.db.query('gpx_stage_claims')).single;
    await fixture.restart();
    await consumer(inbox).wake();
    expect(item.offsets, isEmpty);
    expect(item.row['acknowledged'], isTrue);
    expect(item.row['status'], 'ABORTED');
    expect(item.row['reason'], 'ERR_INTAKE_INTERRUPTED');
    expect((await fixture.store.operation(item.id)).phase, 'STAGING');
    expect(await fixture.db.query('gpx_stage_claims'), contains(equals(claim)));
    expect(await stage.readAsBytes(), partial);
    expect(inbox.acks, 2);
    await counts(1, 1, 2);
  });

  for (final status in ['READY', 'EOF']) {
    test('$status interrupted writer retains evidence and releases B once',
        () async {
      final a = _Item(40);
      final b = _Item(41);
      final inbox = _Inbox([a, b]);
      final interrupted = <String>[];
      final contents = status == 'READY' ? Uint8List(0) : _valid;
      final stage = await fixture.priorWriter(a.id, _id(72), contents);
      final owner = (await fixture.db.query('gpx_delivery_writers')).single;
      final witness = File(p.join(stage.parent.path,
          '.${a.id}.${owner['token']}.owner'));
      final lease = File('${witness.path}.lease');
      a.row.addAll({
        'status': status,
        'byteLength': status == 'EOF' ? contents.length : null,
        'processEpoch': _id(73),
        'canReview': true,
      });
      b.row.addAll({'processEpoch': _id(73), 'canReview': false});
      inbox.loseBeforeAck = status == 'READY';
      inbox.loseAfterAck = status == 'EOF';

      GpxImportQueue open() => GpxImportQueue(
            call: inbox.call,
            openStore: () async => fixture.store,
            onInterrupted: interrupted.add,
          );
      await fixture.restart();
      if (inbox.loseBeforeAck) {
        await expectLater(open().wake(), throwsA(isA<GpxPending>()));
        expect(b.offsets, isEmpty);
        expect(interrupted, isEmpty);
        expect((await fixture.store.operation(a.id)).phase, 'ABORTED');
        a.row['processEpoch'] = b.row['processEpoch'] = _id(74);
      }
      for (var i = 0; i < 2; i++) {
        await fixture.restart();
        final queue = open();
        await Future.wait([queue.wake(), queue.wake()]);
        expect(interrupted, [a.id]);
        expect(a.offsets, isEmpty);
        expect(a.row['status'], 'ABORTED');
        expect(a.row['reason'], 'ERR_INTAKE_UNBOUND');
        expect(a.row['acknowledged'], isTrue);
        expect(b.row['status'], 'COMMITTED');
        expect(b.offsets.where((n) => n == 0), hasLength(1));
        final op = await fixture.store.operation(a.id);
        expect(op.phase, 'ABORTED');
        expect(op.reason, 'ERR_INTAKE_UNBOUND');
        expect(op.sourceKey, isNull);
        expect(op.blobSha256, isNull);
        final claim = (await fixture.db.query('gpx_stage_claims',
            where: 'opId = ?', whereArgs: [a.id])).single;
        expect(claim['state'], 'REVIEW');
        expect(claim['token'], owner['token']);
        expect(await fixture.store.cleanCommittedStage(a.id), isFalse);
        expect(await fixture.store.reconcile(), isEmpty);
        expect(await stage.readAsBytes(), contents);
        expect(GpxFiles.sameRegularFile(stage, witness), isTrue);
        expect(await lease.readAsString(), owner['leaseId']);
        await counts(1, 1, 2);
        final source = (await fixture.store.sources()).single;
        expect(source.originMeta, contains(b.id));
        expect(await fixture.store.exportBytes(source.sourceKey), _valid);
      }
    });
  }

  test('review and abort are atomic across an interrupted transaction', () async {
    final a = _Item(42);
    final stage = await fixture.priorWriter(a.id, _id(81), _valid);
    a.row.addAll({'processEpoch': _id(82), 'canReview': true});
    final inbox = _Inbox([a, _Item(43)]);
    await fixture.db.execute('''
      CREATE TEMP TRIGGER cut_abort BEFORE UPDATE ON gpx_operations
      WHEN NEW.phase = 'ABORTED'
      BEGIN SELECT RAISE(ABORT, 'stop'); END
    ''');
    await expectLater(consumer(inbox).wake(), throwsA(isA<DatabaseException>()));
    expect((await fixture.store.operation(a.id)).phase, 'STAGING');
    expect((await fixture.db.query('gpx_stage_claims')).single['state'],
        'WRITING');
    expect(inbox.acks, 0);
    await fixture.restart();
    await consumer(inbox).wake();
    expect(inbox.acks, 2);
    expect(await stage.readAsBytes(), _valid);
    await counts(1, 1, 2);
  });

  test('legacy WRITING has no synthetic owner after the additive upgrade',
      () async {
    final a = _Item(44);
    a.row.addAll({'processEpoch': _id(83), 'canReview': true});
    await fixture.store.bindDelivery(
      a.id,
      GpxOrigin.ephemeral('android', 'same', 'share'),
      allowCreate: true,
    );
    await fixture.db.execute('DROP TABLE gpx_delivery_writers');
    await fixture.db.insert('gpx_stage_claims', {
      'opId': a.id, 'token': _id(85), 'state': 'WRITING',
    });
    final inbox = _Inbox([a]);
    for (var i = 0; i < 2; i++) {
      await fixture.restart();
      await expectLater(consumer(inbox).wake(), throwsA(isA<GpxPending>()));
      expect(await fixture.db.query('gpx_delivery_writers'), isEmpty);
      expect((await fixture.store.operation(a.id)).phase, 'STAGING');
      expect(inbox.acks, 0);
      expect(a.offsets, isEmpty);
    }
  });

  test('same epoch, active peer or replaced lease cannot authorize review',
      () async {
    final a = _Item(45);
    final inbox = _Inbox([a]);
    final stage = await fixture.priorWriter(a.id, _id(123), _valid);
    a.row.addAll({'processEpoch': _id(123), 'canReview': true});
    await expectLater(consumer(inbox).wake(), throwsA(isA<GpxPending>()));
    a.row.addAll({'processEpoch': _id(124), 'canReview': false});
    await expectLater(consumer(inbox).wake(), throwsA(isA<GpxPending>()));
    final lease = (await stage.parent.list().toList())
        .whereType<File>().singleWhere((f) => f.path.endsWith('.lease'));
    await lease.writeAsString(_id(712), flush: true);
    a.row['canReview'] = true;
    await expectLater(consumer(inbox).wake(), throwsA(isA<GpxPending>()));
    expect((await fixture.store.operation(a.id)).phase, 'STAGING');
    expect(await stage.readAsBytes(), _valid);
    expect(a.offsets, isEmpty);
    expect(inbox.acks, 0);
  });

  test('a second consumer cannot displace the actual live writer', () async {
    final a = _Item(46);
    a.row.addAll({'processEpoch': _id(88), 'canReview': true});
    final primary = _Inbox([a]);
    final entered = Completer<void>();
    final release = Completer<void>();
    primary.beforeFirstRead = (_) async {
      entered.complete();
      await release.future;
    };
    final running = consumer(primary).wake();
    await entered.future;
    try {
      final other = _Item(46);
      other.row.addAll({'processEpoch': _id(89), 'canReview': true});
      final second = _Inbox([other]);
      await expectLater(consumer(second).wake(), throwsA(isA<GpxPending>()));
      expect(second.acks, 0);
      expect(other.offsets, isEmpty);
      expect((await fixture.store.operation(a.id)).phase, 'STAGING');
    } finally {
      release.complete();
    }
    await running;
    expect(a.row['status'], 'COMMITTED');
    await counts(1, 1, 1);
  });
}
