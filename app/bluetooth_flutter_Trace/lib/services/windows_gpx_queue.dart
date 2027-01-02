import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../models/gpx_original.dart';
import 'gpx_original_files.dart';
import 'gpx_original_store.dart';
import 'gpx_parser.dart';
import 'windows_gpx_files.dart';

typedef _Row = Map<String, Object?>;

final _random = Random.secure();

String _newId() => List.generate(
      16,
      (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();

enum WindowsGpxChannel { argv, association, picker }

/// Paths are already separate arguments, not a shell command. Construct once
/// per callback; keep the id for an uncertain handoff. Never parse ids from argv.
final class WindowsGpxRequest {
  WindowsGpxRequest(
    List<String> paths, {
    required this.channel,
    String? workingDirectory,
    String? deliveryId,
  })  : deliveryId = deliveryId ?? _newId(),
        workingDirectory = workingDirectory ?? Directory.current.path,
        paths = List.unmodifiable(paths) {
    GpxFiles.checkOp(this.deliveryId);
    if (paths.isEmpty ||
        paths.length > 256 ||
        paths.fold<int>(0, (n, path) => n + path.length) > 262144 ||
        this.workingDirectory.length > 32760) {
      throw ArgumentError('Invalid GPX batch size');
    }
  }

  final String deliveryId;
  final WindowsGpxChannel channel;
  final String workingDirectory;
  final List<String> paths;

  String get _arguments => jsonEncode([
        paths.every(p.windows.isAbsolute) ? null : workingDirectory,
        paths,
      ]);
}

enum WindowsGpxStatus { queued, pending, aborted, rejected, committed }

final class WindowsGpxItem {
  WindowsGpxItem._(this.argument, _Row row)
      : opId = row['opId'] as String,
        file = row['canonicalPath'] == null
            ? null
            : WindowsGpxFile(
                path: row['canonicalPath'] as String,
                stamp: row['stamp'] as String,
                byteLength: row['byteLength'] as int,
              ),
        status = WindowsGpxStatus.values.byName(row['status'] as String),
        reason = row['reason'] as String?,
        sourceKey = row['sourceKey'] as String?;

  final String argument;
  final String opId;
  final WindowsGpxFile? file;
  final WindowsGpxStatus status;
  final String? reason;
  final String? sourceKey;
}

/// Acknowledged = the primary processed every item at least once. Only
/// committed means the original store actually verified and published it.
final class WindowsGpxReceipt {
  WindowsGpxReceipt._(_Row row, List<_Row> entries)
      : sequence = row['seq'] as int,
        deliveryId = row['deliveryId'] as String,
        channel = WindowsGpxChannel.values.byName(row['channel'] as String),
        submittedAtUtcMs = row['submittedAtUtcMs'] as int,
        senderPid = row['senderPid'] as int,
        receiverPid = row['receiverPid'] as int?,
        items = _items(row, entries);

  final int sequence;
  final String deliveryId;
  final WindowsGpxChannel channel;
  final int submittedAtUtcMs;
  final int senderPid;
  final int? receiverPid;
  final List<WindowsGpxItem> items;

  bool get acknowledged => receiverPid != null;
  bool get allCommitted =>
      acknowledged &&
      items.every((item) => item.status == WindowsGpxStatus.committed);

  static List<WindowsGpxItem> _items(_Row row, List<_Row> entries) {
    final args = jsonDecode(row['arguments'] as String) as List;
    final paths = args[1] as List;
    if (paths.isEmpty || paths.length != entries.length) {
      throw StateError('Incomplete GPX batch');
    }
    return List.unmodifiable(List.generate(paths.length, (i) {
      if (entries[i]['position'] != i ||
          (row['receiverPid'] != null && entries[i]['status'] == 'queued')) {
        throw StateError('Inconsistent GPX receipt');
      }
      return WindowsGpxItem._(paths[i] as String, entries[i]);
    }));
  }
}

const _batches = 'windows_gpx_batches';
const _items = 'windows_gpx_items';

/// A private durable mailbox, not an open port. All instances use the same
/// existing app-private directory. Only the OS lock owner opens the store.
/// After sqfliteFfiInit(), open even with no launch paths and retain the
/// primary until shutdown. A secondary must await submit(), not just open().
final class WindowsGpxQueue {
  WindowsGpxQueue._(this._directory, this._db, this._lock, this._storeDb,
      this._store);

  final String _directory;
  final Database _db;
  final RandomAccessFile? _lock;
  final Database? _storeDb;
  final GpxOriginalStore? _store;
  final _events = StreamController<WindowsGpxReceipt>.broadcast();
  Future<void> _tail = Future.value();
  Future<void>? _closing;
  Timer? _timer;

  bool get isPrimary => _lock != null;
  Stream<WindowsGpxReceipt> get delivered => _events.stream;

  /// The primary also uses this store for source queries and verified export.
  GpxOriginalStore get store =>
      _store ?? (throw StateError('Secondary GPX instance'));

  static Future<WindowsGpxQueue> open({
    required Directory directory,
    DatabaseFactory? factory,
    WindowsDirectoryBarrier? windowsDirectoryBarrier,
  }) async {
    if (!Platform.isWindows) throw UnsupportedError('Windows GPX only');
    await GpxFiles.requireDirectory(directory);
    final base = WindowsGpxFile.absolute(await directory.resolveSymbolicLinks());
    final dbFactory = factory ?? databaseFactoryFfi;
    final guard = File(p.join(base, 'windows-gpx.lock'));
    RandomAccessFile? lock;
    Database? inbox;
    Database? originals;
    try {
      lock = await _acquire(guard);
      inbox = await _openDb(dbFactory, base, 'windows-gpx.sqlite');
      await _initialize(inbox);
      GpxOriginalStore? store;
      if (lock != null) {
        originals = await _openDb(dbFactory, base, 'gpx-originals.sqlite');
        store = await GpxOriginalStore.open(
          database: originals,
          root: Directory(p.join(base, 'gpx-originals')),
          admission: GpxParser.new,
          persistence: NativeGpxPersistence(
            windowsDirectoryBarrier: windowsDirectoryBarrier,
          ),
        );
      }
      final queue = WindowsGpxQueue._(base, inbox, lock, originals, store);
      if (queue.isPrimary) {
        await queue.resume();
        queue._listen();
      }
      return queue;
    } catch (_) {
      await _release(inbox, originals, lock);
      rethrow;
    }
  }

  static Future<RandomAccessFile?> _acquire(File file) async {
    await _checkFile(file);
    final lock = await file.open(mode: FileMode.writeOnlyAppend);
    try {
      await lock.lock(FileLock.exclusive, 0, 1);
      return lock;
    } on FileSystemException catch (e) {
      await lock.close();
      // Only ERROR_LOCK_VIOLATION identifies a running primary. A denied
      // directory or broken filesystem must not masquerade as a handoff.
      if (e.osError?.errorCode != 33) rethrow;
      return null;
    }
  }

  static Future<void> _checkFile(File file, {bool transient = false}) async {
    Future<FileSystemEntityType> type() =>
        FileSystemEntity.type(file.path, followLinks: false);
    final observed = await type();
    if (observed == FileSystemEntityType.notFound) return;
    try {
      await GpxFiles.requireFile(file);
    } on FileSystemException {
      // A concurrent SQLite commit can unlink its own journal between
      // type() and realpath. Never ignore a link, or a missing main file.
      if (!transient ||
          observed != FileSystemEntityType.file ||
          await type() != FileSystemEntityType.notFound) {
        rethrow;
      }
    }
  }

  static Future<Database> _openDb(
    DatabaseFactory factory,
    String base,
    String name,
  ) async {
    final path = p.join(base, name);
    for (final suffix in const ['', '-journal', '-wal', '-shm']) {
      await _checkFile(File('$path$suffix'), transient: suffix.isNotEmpty);
    }
    return factory.openDatabase(
      path,
      options: OpenDatabaseOptions(
        singleInstance: false,
        onConfigure: (db) async {
          await db.rawQuery('PRAGMA busy_timeout = 1500');
          await db.execute('PRAGMA foreign_keys = ON');
          await db.execute('PRAGMA temp_store = MEMORY');
          await db.execute('PRAGMA synchronous = FULL');
          final level = (await db.rawQuery('PRAGMA synchronous')).single;
          final mode = (await db.rawQuery('PRAGMA journal_mode')).single;
          if ((level.values.single as int) < 2 ||
              !const ['delete', 'truncate', 'persist', 'wal']
                  .contains(mode.values.single)) {
            throw StateError('Durable GPX inbox required');
          }
        },
      ),
    );
  }

  static Future<void> _initialize(Database db) =>
      db.transaction((tx) async {
        await tx.execute('''
          CREATE TABLE IF NOT EXISTS $_batches(
            seq INTEGER PRIMARY KEY,
            deliveryId TEXT NOT NULL UNIQUE,
            channel TEXT NOT NULL,
            arguments TEXT NOT NULL,
            submittedAtUtcMs INTEGER NOT NULL,
            senderPid INTEGER NOT NULL,
            receiverPid INTEGER
          )
        ''');
        await tx.execute('''
          CREATE TABLE IF NOT EXISTS $_items(
            deliveryId TEXT NOT NULL REFERENCES $_batches(deliveryId),
            position INTEGER NOT NULL,
            opId TEXT NOT NULL UNIQUE,
            canonicalPath TEXT,
            stamp TEXT,
            byteLength INTEGER,
            status TEXT NOT NULL CHECK(status IN
              ('queued','pending','aborted','rejected','committed')),
            reason TEXT,
            sourceKey TEXT,
            PRIMARY KEY(deliveryId, position),
            CHECK((status='committed') = (sourceKey IS NOT NULL)),
            CHECK((status IN ('aborted','rejected','pending')) =
                  (reason IS NOT NULL)),
            CHECK(status='aborted' OR (canonicalPath IS NOT NULL AND
                  stamp IS NOT NULL AND byteLength IS NOT NULL AND byteLength >= 0))
          )
        ''');
        await tx.execute('''
          CREATE INDEX IF NOT EXISTS windows_gpx_unseen
          ON $_batches(seq) WHERE receiverPid IS NULL
        ''');
      }, exclusive: true);

  Future<T> _serial<T>(Future<T> Function() action) {
    if (_closing != null) throw StateError('GPX inbox closed');
    final result = _tail.then((_) => action());
    // Fail the individual call, never poison the subsequent work queue.
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  static Future<void> _release(
    Database? db,
    Database? originals,
    RandomAccessFile? lock,
  ) async {
    try {
      await originals?.close();
    } finally {
      try {
        await db?.close();
      } finally {
        await lock?.close();
      }
    }
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _timer?.cancel();
    await _tail;
    try {
      await _release(_db, _storeDb, _lock);
    } finally {
      unawaited(_events.close());
    }
  }

  void _listen() {
    // No sender-supplied endpoint, ports, or process-local wakeup assumption.
    // A bounded indexed poll also sees commits made while we were importing.
    if (_closing != null) return;
    _timer = Timer(const Duration(milliseconds: 250), () async {
      try {
        await _serial(() => _drain(recover: false));
      } catch (error, stack) {
        _events.addError(error, stack);
      } finally {
        _listen();
      }
    });
  }

  /// Retry incomplete work once at startup or after a prerequisite changes.
  /// Pending items do not block newer files or spin on each timer tick.
  Future<void> resume() {
    if (!isPrimary) throw StateError('Only the primary may drain the inbox');
    return _serial(() => _drain(recover: true));
  }

  Future<WindowsGpxReceipt?> receipt(String deliveryId) {
    GpxFiles.checkOp(deliveryId);
    return _serial(() => _read(deliveryId));
  }

  /// Cold-start receipts may predate the first listener. Page backwards
  /// using the last sequence, unaffected by concurrent new deliveries.
  Future<List<WindowsGpxReceipt>> history({
    int? beforeSequence,
    int limit = 10,
  }) {
    if (limit < 1 || limit > 32) throw RangeError.range(limit, 1, 32);
    return _serial(() async {
      final rows = await _db.query(
        _batches,
        where: beforeSequence == null ? null : 'seq<?',
        whereArgs: beforeSequence == null ? null : [beforeSequence],
        orderBy: 'seq DESC',
        limit: limit,
      );
      return [for (final row in rows) await _receipt(row)];
    });
  }

  Future<WindowsGpxReceipt?> _read(String id) async {
    // Immutable arguments are stored once, not expanded per path. Reading
    // the monotonic acknowledgment first cannot acknowledge a partial batch.
    final batches = await _db.query(
      _batches,
      where: 'deliveryId=?',
      whereArgs: [id],
    );
    if (batches.isEmpty) return null;
    return _receipt(batches.single);
  }

  Future<WindowsGpxReceipt> _receipt(_Row batch) async {
    final rows = await _db.query(
      _items,
      where: 'deliveryId=?',
      whereArgs: [batch['deliveryId']],
      orderBy: 'position',
    );
    return WindowsGpxReceipt._(batch, rows);
  }

  /// After enqueue, secondaries wait up to [timeout] for the primary. A timeout is
  /// inconclusive: call receipt(request.deliveryId) or resubmit the same
  /// request. Never exit successfully on timeout or I/O failure.
  Future<WindowsGpxReceipt> submit(
    WindowsGpxRequest request, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    if (timeout <= Duration.zero) throw ArgumentError.value(timeout);
    await _serial(() async {
      await _post(request);
      if (isPrimary) await _drain(recover: false);
    });
    final elapsed = Stopwatch()..start();
    while (true) {
      final result = await receipt(request.deliveryId);
      if (result == null) throw StateError('Missing GPX delivery');
      if (result.acknowledged) return result;
      final left = timeout - elapsed.elapsed;
      if (left <= Duration.zero) {
        throw TimeoutException('Unconfirmed GPX handoff: ${request.deliveryId}');
      }
      await Future<void>.delayed(
        Duration(milliseconds: min(100, left.inMilliseconds)),
      );
    }
  }

  Future<bool> _known(DatabaseExecutor db, WindowsGpxRequest request) async {
    final rows = await db.query(
      _batches,
      where: 'deliveryId=?',
      whereArgs: [request.deliveryId],
    );
    if (rows.isEmpty) return false;
    final row = rows.single;
    if (row['channel'] != request.channel.name ||
        row['arguments'] != request._arguments) {
      throw StateError('Conflicting GPX delivery id');
    }
    return true;
  }

  Future<void> _post(WindowsGpxRequest request) async {
    // A duplicate callback must not stat a vanished or changed source again.
    if (await _known(_db, request)) return;
    final entries = await _capture(request, _directory);
    await _db.transaction((tx) async {
      // Two senders may have raced between the first lookup and BEGIN.
      if (await _known(tx, request)) return;
      await tx.insert(_batches, {
        'deliveryId': request.deliveryId,
        'arguments': request._arguments,
        'channel': request.channel.name,
        'submittedAtUtcMs': DateTime.now().toUtc().millisecondsSinceEpoch,
        'senderPid': pid,
      });
      for (final entry in entries) {
        await tx.insert(_items, entry);
      }
    }, exclusive: true);
  }

  static Future<List<_Row>> _capture(WindowsGpxRequest request, String base) =>
      Isolate.run(() {
        final entries = <_Row>[];
        for (final argument in request.paths) {
          final row = <String, Object?>{
            'deliveryId': request.deliveryId,
            'position': entries.length,
            'opId': _newId(),
          };
          try {
            final name = WindowsGpxFile.absolute(
              argument,
              workingDirectory: request.workingDirectory,
            );
            final file = WindowsGpxFile.inspect(name);
            if (p.windows.isWithin(base, file.path)) {
              throw const GpxReadAborted('ERR_PRIVATE_FILE');
            }
            row.addAll({
              'canonicalPath': file.path,
              'stamp': file.stamp,
              'byteLength': file.byteLength,
              'status': 'queued',
            });
          } on GpxReadAborted catch (e) {
            // No canonical identity: keep the failed argument in the inbox,
            // without inventing a source or an original store binding.
            row.addAll({'status': 'aborted', 'reason': e.code});
          }
          entries.add(row);
        }
        return entries;
      });

  Future<void> _drain({required bool recover}) async {
    final high = (await _db.rawQuery(
      'SELECT MAX(seq) FROM $_batches',
    )).single.values.single as int?;
    if (high == null) return;
    var cursor = 0;
    final retry = recover
        ? "OR EXISTS (SELECT 1 FROM $_items i "
            "WHERE i.deliveryId=b.deliveryId AND i.status='pending')"
        : '';
    while (cursor < high) {
      final rows = await _db.rawQuery('''
        SELECT seq,deliveryId FROM $_batches b
        WHERE seq>? AND seq<=? AND (receiverPid IS NULL $retry)
        ORDER BY seq LIMIT 1
      ''', [cursor, high]);
      if (rows.isEmpty) break;
      cursor = rows.single['seq'] as int;
      final id = rows.single['deliveryId'] as String;
      final request = (await _read(id))!;
      final results = <WindowsGpxItem, _Row>{};
      for (final item in request.items) {
        if (item.status != WindowsGpxStatus.queued &&
            item.status != WindowsGpxStatus.pending) {
          continue;
        }
        results[item] = await _consume(item, request.channel);
      }
      // No file I/O under the mailbox write lock. Publish every result and
      // the ACK together: a lost commit re-verifies the original store ops.
      await _db.transaction((tx) async {
        for (final entry in results.entries) {
          final item = entry.key;
          final changed = await tx.update(
            _items,
            entry.value,
            where: 'deliveryId=? AND opId=? AND status=?',
            whereArgs: [id, item.opId, item.status.name],
          );
          if (changed != 1) throw StateError('GPX item changed');
        }
        if (request.acknowledged) return;
        final changed = await tx.update(
          _batches,
          {'receiverPid': pid},
          where: 'deliveryId=? AND receiverPid IS NULL',
          whereArgs: [id],
        );
        if (changed != 1) throw StateError('GPX acknowledgment changed');
      }, exclusive: true);
      _events.add((await _read(id))!);
    }
  }

  Future<_Row> _consume(
    WindowsGpxItem item,
    WindowsGpxChannel channel,
  ) async {
    final id = item.opId;
    final file = item.file!;
    try {
      final origin = file.origin(channel.name);
      final op = await store.bindDelivery(
        id,
        origin,
        allowCreate: item.status == WindowsGpxStatus.queued,
        byteLength: file.byteLength,
        failure: file.byteLength > gpxMaxBytes
            ? (phase: 'REJECTED', reason: 'ERR_FILE_TOO_LARGE')
            : null,
      );
      if (op.phase == 'ABORTED' || op.phase == 'REJECTED') {
        return _failed(op);
      }
      // receive() claims STAGING before subscribing. Never adopt an existing
      // writer. Once bound, replay exclusively from the store, not the path.
      final GpxOriginal original;
      try {
        original = op.phase == 'STAGING'
            ? await store.receive(id, file.read())
            : await store.replay(id);
      } catch (_) {
        final result = await store.operation(id);
        if (result.phase == 'ABORTED' || result.phase == 'REJECTED') {
          return _failed(result);
        }
        rethrow;
      }
      if (original.originMeta != origin.originMeta(id) ||
          original.byteLength != file.byteLength) {
        throw StateError('GPX delivery mismatch');
      }
      await store.cleanCommittedStage(id);
      return {
        'status': 'committed',
        'reason': null,
        'sourceKey': original.sourceKey,
      };
    } on UnsupportedError {
      return {'status': 'pending', 'reason': 'ERR_PERSISTENCE_UNCONFIRMED'};
    } on GpxPending {
      return {'status': 'pending', 'reason': 'ERR_GPX_PENDING'};
    } catch (_) {
      // Unknown commit, damaged evidence or I/O failure. Do not infer an
      // abort, retry a read, clean a stage, or suppress the rest of the batch.
      return {'status': 'pending', 'reason': 'ERR_STORE_UNCONFIRMED'};
    }
  }

  static _Row _failed(GpxOperation op) => {
        'status': op.phase == 'REJECTED' ? 'rejected' : 'aborted',
        'reason': op.reason,
      };
}
