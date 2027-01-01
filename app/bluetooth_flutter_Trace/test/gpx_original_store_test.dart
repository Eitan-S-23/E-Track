import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ble_monitor/models/gpx_original.dart';
import 'package:ble_monitor/services/gpx_original_files.dart';
import 'package:ble_monitor/services/gpx_original_store.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Deliberately a validator test double. These tests establish storage
/// behavior at the B1.2 boundary, not XML parser correctness.
class _Admission implements GpxAdmission {
  _Admission({
    this.reject,
    this.points = 2,
    this.depth = 4,
    this.valid = 2,
  });

  final String? reject;
  final int points;
  final int depth;
  final int valid;
  int received = 0;

  @override
  void add(List<int> bytes) {
    received += bytes.length;
  }

  @override
  Future<GpxCounts> finish() async {
    if (reject != null) throw GpxRejected(reject!);
    return GpxCounts(
      rawPoints: points,
      validPoints: received == 0 ? 0 : valid,
      maxDepth: depth,
    );
  }
}

/// A host-only simulation with observable injection points.
/// It makes no claim about native directory durability.
class _Persistence implements GpxPersistence {
  final events = <String>[];

  bool failDirectory = false;
  bool failStageFile = false;
  bool failAfterPublish = false;
  bool failAfterIsolation = false;
  bool corruptOnFormalSync = false;
  bool emptyReceipt = false;

  @override
  Future<String> syncFile(File file) async {
    events.add('file:${p.basename(file.path)}');
    if (failStageFile && file.path.endsWith('.tmp')) {
      throw FileSystemException('Simulated file flush failure', file.path);
    }
    if (corruptOnFormalSync && file.path.endsWith('.gpx')) {
      corruptOnFormalSync = false;
      final bytes = await file.readAsBytes();
      bytes[bytes.length - 1] ^= 1;
      await file.writeAsBytes(bytes);
    }
    return 'test-file:${file.path}';
  }

  @override
  Future<String> syncDirectory(Directory directory) async {
    events.add('directory:${p.basename(directory.path)}');
    if (failDirectory) {
      throw FileSystemException('Missing directory proof', directory.path);
    }
    return emptyReceipt ? '' : 'test-directory:${directory.path}';
  }

  @override
  Future<String> moveExclusive(File from, File to) async {
    events.add('move:${p.basename(to.path)}');
    if (await FileSystemEntity.type(to.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw FileSystemException('Destination collision', to.path);
    }

    await from.rename(to.path);
    if (to.path.endsWith('.bad') && failAfterIsolation) {
      failAfterIsolation = false;
      throw FileSystemException('Interrupted after isolation', to.path);
    }
    if (to.path.endsWith('.gpx') && failAfterPublish) {
      failAfterPublish = false;
      throw FileSystemException('Interrupted after publication', to.path);
    }
    return 'test-move:${from.path}->${to.path}';
  }
}

void main() {
  sqfliteFfiInit();

  late Directory fixture;
  late Directory root;
  late Database db;
  late _Persistence persistence;
  late GpxOriginalStore store;
  late GpxAdmissionFactory admission;

  final first = Uint8List.fromList([
    0xef,
    0xbb,
    0xbf,
    ...utf8.encode(
      '<gpx>\r\n<trk><trkseg><trkpt lat="1" lon="2"/>'
      '<trkpt lat="3" lon="4"/></trkseg></trk>\r\n</gpx>',
    ),
  ]);
  final second = Uint8List.fromList(first);
  second[second.indexOf(0x31)] = 0x35;

  GpxOrigin local([String channel = 'picker']) => GpxOrigin.windows(
        r'C:\routes\example.gpx',
        'example.gpx',
        channel,
      );

  GpxOrigin share() =>
      GpxOrigin.ephemeral('android', 'example.gpx', 'share');

  Stream<List<int>> chunks(List<int> data) async* {
    final middle = data.length ~/ 2;
    yield data.sublist(0, middle);
    yield data.sublist(middle);
  }

  Future<void> reopen() async {
    db = await databaseFactoryFfi.openDatabase(
      p.join(fixture.path, 'originals.sqlite'),
      options: OpenDatabaseOptions(
        singleInstance: false,
        onConfigure: (database) async {
          await database.execute('PRAGMA synchronous = FULL');
          await database.execute('PRAGMA foreign_keys = ON');
        },
      ),
    );

    store = await GpxOriginalStore.open(
      database: db,
      root: root,
      admission: () => admission(),
      persistence: persistence,
    );
  }

  Future<int> count(String table) async {
    final values = await db.rawQuery('SELECT COUNT(*) AS n FROM $table');
    return values.single['n'] as int;
  }

  Future<void> expectCounts(int blobs, int sources) async {
    expect(await count('raw_blobs'), blobs);
    expect(await count('data_sources'), sources);
  }

  Future<GpxOriginal> ingest(GpxOrigin origin, List<int> bytes) async {
    final id = await store.begin(origin);
    return store.receive(id, chunks(bytes));
  }

  File formal(String sha) => File(p.join(root.path, 'blobs', '$sha.gpx'));

  Future<List<FileSystemEntity>> isolated() =>
      Directory(p.join(root.path, '.quarantine')).list().toList();

  setUp(() async {
    final project = Directory.current.absolute;
    if (!await File(p.join(project.path, 'pubspec.yaml')).exists()) {
      throw StateError('Run tests from the Flutter package root');
    }

    final parent = Directory(p.join(project.path, '.gpx-store-tests'));
    await parent.create();
    await GpxFiles.requireDirectory(parent);
    fixture = await parent.createTemp('b11-');
    root = Directory(p.join(fixture.path, 'originals'));
    persistence = _Persistence();
    admission = () => _Admission();
    await reopen();
  });

  tearDown(() async {
    if (db.isOpen) await db.close();
    // The harness retains the project-local fixture for inspection.
    // No system temporary directory or user data is used.
  });

  test('C-01 shares physical original and preserves independent sources',
      () async {
    final a = await ingest(local(), first);
    final b = await ingest(
      GpxOrigin.curated('catalog-A', '1', 'example.gpx'),
      first,
    );
    final c = await ingest(local('open'), first);

    expect(a.sourceKey, isNot(b.sourceKey));
    expect(c.sourceKey, a.sourceKey);
    expect(c.importedAtUtcMs, a.importedAtUtcMs);
    expect(c.intakeChannel, 'open');
    expect(a.blobSha256, sha256.convert(first).toString());
    expect(a.byteLength, first.length);
    await expectCounts(1, 2);

    final files = await Directory(p.join(root.path, 'blobs')).list().toList();
    expect(files, hasLength(1));
    expect(await store.exportBytes(a.sourceKey), orderedEquals(first));
    expect(await store.exportBytes(b.sourceKey), orderedEquals(first));
  });

  test('C-02 stable origin content change keeps both exact versions',
      () async {
    final a = await ingest(local(), first);
    final b = await ingest(local('open'), second);
    expect(a.displayFileName, b.displayFileName);
    expect(a.byteLength, b.byteLength);
    expect(a.blobSha256, isNot(b.blobSha256));
    expect(a.sourceKey, isNot(b.sourceKey));
    await expectCounts(2, 2);
    expect(await store.exportBytes(a.sourceKey), orderedEquals(first));
    expect(await store.exportBytes(b.sourceKey), orderedEquals(second));
  });

  test('C-03 null and unknown original references cannot export', () async {
    await expectLater(store.exportBytes(null), throwsStateError);
    await expectLater(store.exportBytes('LEGACY_PREVIEW_ONLY'), throwsStateError);
    await expectCounts(0, 0);
  });

  test('C-16 independent deliveries and proven replay keep two sources',
      () async {
    final id1 = await store.begin(share());
    final id2 = await store.begin(share());
    final a = await store.receive(id1, chunks(first));
    final b = await store.receive(id2, chunks(first));

    expect(id1, isNot(id2));
    expect((await store.operation(id1)).deliveryId, id1);
    expect((await store.operation(id2)).deliveryId, id2);
    expect(a.sourceKey, isNot(b.sourceKey));

    await db.close();
    await reopen();
    final replay = await store.replay(id1);
    expect(replay.sourceKey, a.sourceKey);
    await expectCounts(1, 2);
    expect(await store.exportBytes(b.sourceKey), orderedEquals(first));
  });

  test('persistent Android authority and document ID remain distinct',
      () async {
    final a = await ingest(
      GpxOrigin.persistentAndroidDocument('a', 'b:c', 'same', 'picker'),
      first,
    );
    final b = await ingest(
      GpxOrigin.persistentAndroidDocument('a:b', 'c', 'same', 'open'),
      first,
    );
    final c = await ingest(
      GpxOrigin.persistentAndroidDocument('a', 'b:c', 'renamed', 'open'),
      first,
    );
    expect(a.sourceKey, isNot(b.sourceKey));
    expect(a.sourceKey, c.sourceKey);
    await expectCounts(1, 2);
  });

  test('Windows path normalization preserves identity across channels',
      () async {
    final a = await ingest(local(), first);
    final b = await ingest(
      GpxOrigin.windows(
        r'c:\routes\sub\..\example.gpx',
        'different display name',
        'argv',
      ),
      first,
    );
    expect(a.sourceKey, b.sourceKey);
    await expectCounts(1, 1);
    expect(
      () => GpxOrigin.windows('relative.gpx', 'relative.gpx', 'argv'),
      throwsArgumentError,
    );
  });

  test('concurrent same digest intake converges under SQLite reservation',
      () async {
    final ids = await Future.wait([
      store.begin(local()),
      store.begin(local('open')),
      store.begin(share()),
    ]);

    final results = await Future.wait(
      ids.map((id) async {
        try {
          return await store.receive(id, chunks(first));
        } on GpxPending {
          return null;
        }
      }),
    );

    expect(results, hasLength(3));
    await store.reconcile();
    for (final id in ids) {
      expect((await store.operation(id)).phase, 'COMMITTED');
    }
    await expectCounts(1, 2);
    expect(
      await Directory(p.join(root.path, 'blobs')).list().toList(),
      hasLength(1),
    );
  });

  test('C-04 exact byte budget accepted, plus one rejected persistently',
      () async {
    final data = Uint8List(gpxMaxBytes);
    data[0] = 1;

    final firstId = await store.begin(share());
    final accepted = await store.receive(firstId, Stream.value(data));
    expect(accepted.byteLength, gpxMaxBytes);

    final id = await store.begin(share());
    await expectLater(
      store.receive(
        id,
        Stream<List<int>>.fromIterable([
          data,
          [1],
        ]),
      ),
      throwsA(
        isA<GpxRejected>().having(
          (error) => error.code,
          'code',
          'ERR_FILE_TOO_LARGE',
        ),
      ),
    );

    await db.close();
    await reopen();
    final operation = await store.operation(id);
    expect(operation.phase, 'REJECTED');
    expect(operation.reason, 'ERR_FILE_TOO_LARGE');
    expect(operation.blobSha256, isNull);
    await expectCounts(1, 1);
    expect(await store.exportBytes(accepted.sourceKey), orderedEquals(data));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('C-04 exact point and depth budgets accepted', () async {
    admission = () => _Admission(
          points: gpxMaxPoints,
          depth: gpxMaxDepth,
        );
    await ingest(local(), first);
    await expectCounts(1, 1);
  });

  for (final pair in <String, GpxAdmissionFactory>{
    'ERR_POINT_LIMIT_EXCEEDED': () => _Admission(
          points: gpxMaxPoints + 1,
        ),
    'ERR_XML_DEPTH_EXCEEDED': () => _Admission(
          depth: gpxMaxDepth + 1,
        ),
    'ERR_NO_VALID_POINTS': () => _Admission(valid: 0),
    'ERR_UNSUPPORTED_ENCODING': () => _Admission(
          reject: 'ERR_UNSUPPORTED_ENCODING',
        ),
    'ERR_XML_UNSAFE_ENTITY': () => _Admission(
          reject: 'ERR_XML_UNSAFE_ENTITY',
        ),
    'ERR_INVALID_COORD': () => _Admission(
          reject: 'ERR_INVALID_COORD',
        ),
    'ERR_BAD_XML': () => _Admission(reject: 'ERR_BAD_XML'),
    'ERR_INVALID_SEQUENCE': () => _Admission(
          reject: 'ERR_INVALID_SEQUENCE',
        ),
  }.entries) {
    test('C-04/C-21 persistent admission rejection ${pair.key}', () async {
      admission = pair.value;
      final id = await store.begin(share());
      await expectLater(
        store.receive(id, chunks(first)),
        throwsA(isA<GpxRejected>()),
      );

      await db.close();
      await reopen();
      final op = await store.operation(id);
      expect(op.phase, 'REJECTED');
      expect(op.reason, pair.key);
      await expectLater(store.replay(id), throwsA(isA<GpxRejected>()));
      await expectCounts(0, 0);
      expect(
        await Directory(p.join(root.path, 'blobs')).list().toList(),
        isEmpty,
      );
    });
  }

  test('C-04 rejected local intake cannot adopt an existing digest',
      () async {
    final original = await ingest(local(), first);
    admission = () => _Admission(reject: 'ERR_BAD_XML');
    final id = await store.begin(share());
    await expectLater(
      store.receive(id, chunks(first)),
      throwsA(isA<GpxRejected>()),
    );
    await expectCounts(1, 1);
    expect(await store.exportBytes(original.sourceKey), orderedEquals(first));
  });

  test('C-12 lost grant during copy records an aborted operation', () async {
    Stream<List<int>> interrupted() async* {
      yield first.sublist(0, 12);
      throw const FileSystemException('Grant revoked');
    }

    final id = await store.begin(share());
    await expectLater(
      store.receive(id, interrupted()),
      throwsA(isA<FileSystemException>()),
    );
    await db.close();
    await reopen();
    expect((await store.operation(id)).phase, 'ABORTED');
    await expectLater(store.replay(id), throwsA(isA<GpxPending>()));
    await expectCounts(0, 0);
  });

  test('C-12 incomplete staging cannot be silently rebound after restart',
      () async {
    final id = await store.begin(share());
    final unfinished = File(p.join(root.path, '.staging', '$id.tmp'));
    await unfinished.writeAsBytes(first.sublist(0, 10));

    await db.close();
    await reopen();
    await expectLater(store.replay(id), throwsA(isA<GpxPending>()));
    await expectLater(
      store.receive(id, chunks(first)),
      throwsA(isA<GpxPending>()),
    );
    expect(await unfinished.length(), 10);
    expect((await store.operation(id)).phase, 'STAGING');
    await expectCounts(0, 0);
  });

  test('C-12 interrupted publication reopens by original key without URI',
      () async {
    persistence.failAfterPublish = true;
    final id = await store.begin(share());

    await expectLater(
      store.receive(id, chunks(first)),
      throwsA(isA<FileSystemException>()),
    );

    final pending = await store.operation(id);
    expect(pending.phase, 'PUBLISHING');
    expect(await formal(pending.blobSha256!).exists(), isTrue);
    await expectCounts(0, 0);

    await db.close();
    await reopen();
    final a = await store.replay(id);
    expect(a.sourceKey, pending.sourceKey);
    expect(await store.exportBytes(a.sourceKey), orderedEquals(first));

    await db.close();
    await reopen();
    expect((await store.replay(id)).sourceKey, a.sourceKey);
    await expectCounts(1, 1);
  });

  test('C-12 transaction failure rolls back both indexes and terminal state',
      () async {
    await db.execute('''
      CREATE TRIGGER reject_gpx_source BEFORE INSERT ON data_sources
      BEGIN
        SELECT RAISE(ABORT, 'injected transaction failure');
      END
    ''');

    final id = await store.begin(share());
    await expectLater(
      store.receive(id, chunks(first)),
      throwsA(isA<DatabaseException>()),
    );

    await expectCounts(0, 0);
    expect((await store.operation(id)).phase, 'PUBLISHING');
    await db.execute('DROP TRIGGER reject_gpx_source');

    await db.close();
    await reopen();

    final result = await store.replay(id);
    await expectCounts(1, 1);
    expect(await store.exportBytes(result.sourceKey), orderedEquals(first));
    await store.replay(id);
    await expectCounts(1, 1);
  });

  test('C-12 binding failure permits no publication', () async {
    await db.execute('''
      CREATE TRIGGER reject_gpx_binding BEFORE UPDATE ON gpx_operations
      WHEN NEW.phase = 'BOUND'
      BEGIN
        SELECT RAISE(ABORT, 'injected binding failure');
      END
    ''');

    final id = await store.begin(share());
    await expectLater(
      store.receive(id, chunks(first)),
      throwsA(isA<DatabaseException>()),
    );

    expect((await store.operation(id)).phase, 'STAGING');
    expect(persistence.events.where((s) => s.startsWith('move:')), isEmpty);
    await expectCounts(0, 0);
    expect(await File(p.join(root.path, '.staging', '$id.tmp')).exists(),
        isTrue);
  });

  test('C-15 missing directory proof is never accepted as success', () async {
    persistence.failDirectory = true;
    final id = await store.begin(share());
    await expectLater(
      store.receive(id, chunks(first)),
      throwsA(isA<FileSystemException>()),
    );

    expect((await store.operation(id)).phase, 'PUBLISHING');
    await expectCounts(0, 0);
    persistence.failDirectory = false;

    await db.close();
    await reopen();
    await store.replay(id);
    await expectCounts(1, 1);
  });

  test('C-15 empty receipt also fails closed', () async {
    persistence.emptyReceipt = true;
    final id = await store.begin(local());
    await expectLater(
      store.receive(id, chunks(first)),
      throwsStateError,
    );
    await expectCounts(0, 0);
    expect((await store.operation(id)).phase, 'PUBLISHING');
  });

  test('C-15 mismatch during final reopen leaves no committed source',
      () async {
    persistence.corruptOnFormalSync = true;
    final id = await store.begin(share());
    await expectLater(
      store.receive(id, chunks(first)),
      throwsA(isA<GpxPending>()),
    );

    await expectCounts(0, 0);
    expect((await store.operation(id)).phase, 'PUBLISHING');
    await expectLater(store.replay(id), throwsA(isA<GpxPending>()));
    await expectCounts(0, 0);
  });

  test('C-19 damaged original cannot export or move before replacement sync',
      () async {
    final a = await ingest(local(), first);
    final file = formal(a.blobSha256);
    await file.writeAsBytes(second);
    await expectLater(store.exportBytes(a.sourceKey), throwsStateError);

    persistence.failStageFile = true;
    final id = await store.begin(share());
    await expectLater(
      store.receive(id, chunks(first)),
      throwsA(isA<FileSystemException>()),
    );

    expect(await file.readAsBytes(), orderedEquals(second));
    expect(await isolated(), isEmpty);
    await expectCounts(1, 1);

    persistence.failStageFile = false;
    await db.close();
    await reopen();
    final b = await store.replay(id);

    expect(await isolated(), hasLength(1));
    final damaged = (await isolated()).single as File;
    expect(await damaged.readAsBytes(), orderedEquals(second));
    expect(await store.exportBytes(a.sourceKey), orderedEquals(first));
    expect(await store.exportBytes(b.sourceKey), orderedEquals(first));
    await expectCounts(1, 2);
  });

  test('C-12/C-19 interrupted isolation retains the validated replacement',
      () async {
    final a = await ingest(local(), first);
    await formal(a.blobSha256).writeAsBytes(second);

    persistence.failAfterIsolation = true;
    final id = await store.begin(share());

    await expectLater(
      store.receive(id, chunks(first)),
      throwsA(isA<FileSystemException>()),
    );
    expect(await isolated(), hasLength(1));
    expect(await formal(a.blobSha256).exists(), isFalse);
    expect(
      await File(p.join(root.path, '.staging', '$id.tmp')).exists(),
      isTrue,
    );

    await db.close();
    await reopen();
    final b = await store.replay(id);
    expect(await store.exportBytes(a.sourceKey), orderedEquals(first));
    expect(await store.exportBytes(b.sourceKey), orderedEquals(first));
    await expectCounts(1, 2);
  });

  test('same-length damage and truncation both refuse verified export',
      () async {
    final a = await ingest(local(), first);
    final file = formal(a.blobSha256);

    await file.writeAsBytes(second);
    await expectLater(store.exportBytes(a.sourceKey), throwsStateError);

    await file.writeAsBytes(first.sublist(0, first.length - 1));
    await expectLater(store.exportBytes(a.sourceKey), throwsStateError);
    await expectCounts(1, 1);
  });

  test('foreign formal file cannot be adopted, replaced or deleted',
      () async {
    final sha = sha256.convert(first).toString();
    final unknown = formal(sha);
    await unknown.writeAsBytes(second);

    final id = await store.begin(share());
    await expectLater(
      store.receive(id, chunks(first)),
      throwsA(isA<GpxPending>()),
    );
    expect(await unknown.readAsBytes(), orderedEquals(second));
    expect(await store.unclaimedPaths(), contains(unknown.path));
    await expectCounts(0, 0);
  });

  test('C-12 committed stage cleanup is idempotent and preserves sharing',
      () async {
    final a = await ingest(local(), first);
    final id = await store.begin(share());
    final b = await store.receive(id, chunks(first));

    final stage = File(p.join(root.path, '.staging', '$id.tmp'));
    expect(await stage.exists(), isTrue);
    expect(await store.cleanCommittedStage(id), isTrue);
    expect(await store.cleanCommittedStage(id), isTrue);
    expect(await stage.exists(), isFalse);

    expect(await store.exportBytes(a.sourceKey), orderedEquals(first));
    expect(await store.exportBytes(b.sourceKey), orderedEquals(first));
    await expectCounts(1, 2);
  });

  test('native exclusive move refuses collisions without overwriting',
      () async {
    final native = NativeGpxPersistence();
    final a = File(p.join(fixture.path, 'move-a'));
    final b = File(p.join(fixture.path, 'move-b'));
    await a.writeAsBytes(first);
    await b.writeAsBytes(second);

    await expectLater(
      native.moveExclusive(a, b),
      throwsA(isA<FileSystemException>()),
    );
    expect(await a.readAsBytes(), orderedEquals(first));
    expect(await b.readAsBytes(), orderedEquals(second));
  });

  test('Windows default rejects unsupported directory persistence',
      () async {
    final native = NativeGpxPersistence();
    await expectLater(
      native.syncDirectory(root),
      throwsA(isA<UnsupportedError>()),
    );
  }, skip: !Platform.isWindows);

  test('Linux native file sync, directory sync and exclusive publication',
      () async {
    final native = NativeGpxPersistence();
    final from = File(p.join(fixture.path, 'native-stage'));
    final to = File(p.join(fixture.path, 'native-final'));
    await from.writeAsBytes(first, flush: true);

    expect(await native.syncFile(from), isNotEmpty);
    expect(await native.syncDirectory(fixture), isNotEmpty);
    expect(await native.moveExclusive(from, to), isNotEmpty);
    expect(await native.syncDirectory(fixture), isNotEmpty);
    expect(await to.readAsBytes(), orderedEquals(first));
    expect(await from.exists(), isFalse);
  }, skip: !Platform.isLinux);
}
