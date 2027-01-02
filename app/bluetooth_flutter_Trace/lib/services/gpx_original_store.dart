import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart'
    show ConflictAlgorithm, Database, DatabaseExecutor;

import '../models/gpx_original.dart';
import 'gpx_original_files.dart';

typedef _Row = Map<String, Object?>;

/// A transport failure is not a content rejection. Keep the original
/// delivery's failure code when the stream fails while a writer owns it.
final class GpxReadAborted implements Exception {
  const GpxReadAborted(this.code);

  final String code;
}

class _Fingerprint {
  const _Fingerprint(this.length, this.sha);

  final int length;
  final String sha;

  bool matches(int expectedLength, String expectedSha) =>
      length == expectedLength && sha == expectedSha;
}

class _DigestSink implements Sink<Digest> {
  Digest? result;

  @override
  void add(Digest data) {
    if (result != null) {
      throw StateError('Multiple digest results');
    }
    result = data;
  }

  @override
  void close() {}
}

class _Binding {
  _Binding(this.row, GpxFiles files)
      : opId = row['opId'] as String,
        sha = row['blobSha256'] as String,
        length = row['byteLength'] as int,
        key = row['sourceKey'] as String {
    GpxFiles.checkOp(opId);
    GpxFiles.checkSha(sha);
    if (length <= 0 ||
        length > gpxMaxBytes ||
        row['stagePath'] != files.stagePath(opId) ||
        row['storageRelPath'] != files.blobPath(sha) ||
        row['quarantinePath'] != files.quarantinePath(opId, sha) ||
        key != GpxOrigin.sourceKey(row['originMeta'] as String, sha)) {
      throw StateError('Inconsistent GPX binding');
    }

    final identity = jsonDecode(row['originMeta'] as String);
    if (identity is! List ||
        identity.isEmpty ||
        identity.first != row['sourceType']) {
      throw StateError('Inconsistent GPX source');
    }
    if (identity.first == 'curated') {
      if (identity.length != 3 || row['deliveryId'] != null) {
        throw StateError('Invalid curated binding');
      }
    } else if (identity.first == 'local_import') {
      if (identity.length != 4 ||
          !['android', 'windows'].contains(identity[1]) ||
          !['STABLE', 'EPHEMERAL'].contains(identity[2])) {
        throw StateError('Invalid local source binding');
      }
      if (identity[2] == 'EPHEMERAL') {
        if (identity[3] != opId || row['deliveryId'] != opId) {
          throw StateError('Inconsistent delivery identity');
        }
      } else if (row['deliveryId'] != null) {
        throw StateError('Unexpected delivery identity');
      }
    } else {
      throw StateError('Unsupported GPX source');
    }
  }

  final _Row row;
  final String opId;
  final String sha;
  final int length;
  final String key;
}

/// L1 immutable originals and L2 source index only.
///
/// Use a dedicated, persistent SQLite database or a database configured by
/// its owner with durable journaling and synchronous FULL or EXTRA.
/// Every instance for the same root must use the same SQLite database.
/// The caller owns database lifetime and supplies a B1.2 admission factory.
///
/// No legacy preferences, route records, ride records or device state are
/// read or modified by this store.
class GpxOriginalStore {
  GpxOriginalStore._(this._db, this._files, this._admission);

  final Database _db;
  final GpxFiles _files;
  final GpxAdmissionFactory _admission;

  static final Random _random = Random.secure();

  static int get _now => DateTime.now().toUtc().millisecondsSinceEpoch;

  static String _newId() => List.generate(
        16,
        (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();

  static Future<GpxOriginalStore> open({
    required Database database,
    required Directory root,
    required GpxAdmissionFactory admission,
    GpxPersistence? persistence,
  }) async {
    final synchronous =
        (await database.rawQuery('PRAGMA synchronous')).single.values.single;
    final journal = (await database.rawQuery('PRAGMA journal_mode'))
        .single
        .values
        .single
        .toString()
        .toLowerCase();

    if (synchronous is! int ||
        synchronous < 2 ||
        !['delete', 'truncate', 'persist', 'wal'].contains(journal)) {
      throw StateError('Durable SQLite configuration required');
    }

    final files = await GpxFiles.open(
      root,
      persistence ?? NativeGpxPersistence(),
    );

    await database.transaction((tx) async {
      await tx.execute('''
        CREATE TABLE IF NOT EXISTS gpx_store_identity(
          singleton INTEGER PRIMARY KEY CHECK(singleton = 1),
          rootPath TEXT NOT NULL
        )
      ''');
      await tx.insert(
        'gpx_store_identity',
        {'singleton': 1, 'rootPath': files.root.path},
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      final identity = (await tx.query('gpx_store_identity')).single;
      if (identity['rootPath'] != files.root.path) {
        throw StateError('GPX database belongs to a different root');
      }

      await tx.execute('''
        CREATE TABLE IF NOT EXISTS raw_blobs(
          blobSha256 TEXT PRIMARY KEY NOT NULL,
          byteLength INTEGER NOT NULL CHECK(byteLength BETWEEN 1 AND 16777216),
          storageRelPath TEXT NOT NULL UNIQUE,
          mediaKind TEXT NOT NULL CHECK(mediaKind = 'gpx'),
          verifiedAtUtcMs INTEGER NOT NULL,
          persistenceEvidence TEXT NOT NULL
        )
      ''');

      await tx.execute('''
        CREATE TABLE IF NOT EXISTS data_sources(
          sourceKey TEXT PRIMARY KEY NOT NULL,
          sourceType TEXT NOT NULL
            CHECK(sourceType IN ('curated','local_import')),
          displayFileName TEXT NOT NULL,
          originMeta TEXT NOT NULL,
          intakeChannel TEXT NOT NULL,
          blobSha256 TEXT NOT NULL REFERENCES raw_blobs(blobSha256),
          importedAtUtcMs INTEGER NOT NULL
        )
      ''');

      await tx.execute('''
        CREATE INDEX IF NOT EXISTS gpx_sources_by_blob
        ON data_sources(blobSha256)
      ''');

      await tx.execute('''
        CREATE TABLE IF NOT EXISTS gpx_operations(
          opId TEXT PRIMARY KEY NOT NULL,
          sourceType TEXT NOT NULL,
          displayFileName TEXT NOT NULL,
          originMeta TEXT NOT NULL,
          intakeChannel TEXT NOT NULL,
          deliveryId TEXT UNIQUE,
          stagePath TEXT NOT NULL UNIQUE,
          storageRelPath TEXT,
          quarantinePath TEXT UNIQUE,
          sourceKey TEXT,
          byteLength INTEGER,
          blobSha256 TEXT,
          phase TEXT NOT NULL CHECK(phase IN (
            'STAGING','BOUND','PUBLISHING','COMMITTED','REJECTED','ABORTED'
          )),
          reason TEXT,
          publishMode TEXT CHECK(publishMode IN ('NEW','REUSE','REPLACE')),
          previousSha TEXT,
          previousLength INTEGER,
          persistenceEvidence TEXT,
          createdAtUtcMs INTEGER NOT NULL,
          updatedAtUtcMs INTEGER NOT NULL
        )
      ''');

      // The durable reservation survives process death and is shared by
      // independent SQLite connections using the same database.
      await tx.execute('''
        CREATE UNIQUE INDEX IF NOT EXISTS gpx_one_publisher
        ON gpx_operations(blobSha256) WHERE phase = 'PUBLISHING'
      ''');

      // A claim is never reassigned, even if a crash left no staging file.
      // Existing operations without a claim acquire no cleanup authority.
      await tx.execute('''
        CREATE TABLE IF NOT EXISTS gpx_stage_claims(
          opId TEXT PRIMARY KEY NOT NULL REFERENCES gpx_operations(opId),
          token TEXT NOT NULL UNIQUE,
          state TEXT NOT NULL CHECK(state IN (
            'WRITING','BOUND','CLEAN','DONE','REVIEW'
          )),
          partialLength INTEGER,
          partialSha TEXT
        )
      ''');
      await tx.execute('''
        CREATE INDEX IF NOT EXISTS gpx_pending_cleanup
        ON gpx_stage_claims(state) WHERE state = 'CLEAN'
      ''');
      // Additive upgrade. An older WRITING claim has no owner proof and
      // must never be inferred to be abandoned just because we reopened.
      await tx.execute('''
        CREATE TABLE IF NOT EXISTS gpx_delivery_writers(
          opId TEXT PRIMARY KEY NOT NULL REFERENCES gpx_stage_claims(opId),
          token TEXT NOT NULL UNIQUE,
          writerPid INTEGER NOT NULL CHECK(writerPid > 0),
          processEpoch TEXT,
          leaseId TEXT NOT NULL UNIQUE
        )
      ''');
    }, exclusive: true);

    return GpxOriginalStore._(database, files, admission);
  }

  /// Persist intake identity before requesting any bytes.
  ///
  /// A new call creates a distinct delivery. A proven retry must retain
  /// and reuse this operation ID instead of calling begin() again.
  Future<String> begin(GpxOrigin origin) async {
    final id = _newId();
    await _db.insert('gpx_operations', _initial(id, origin));
    return id;
  }

  _Row _initial(String id, GpxOrigin origin) {
    final now = _now;
    return {
      'opId': id,
      'sourceType': origin.sourceType,
      'displayFileName': origin.displayFileName,
      'originMeta': origin.originMeta(id),
      'intakeChannel': origin.intakeChannel,
      'deliveryId': origin.temporary ? id : null,
      'stagePath': _files.stagePath(id),
      'phase': 'STAGING',
      'createdAtUtcMs': now,
      'updatedAtUtcMs': now,
    };
  }

  /// The inbox supplies a durable opId, not a path. Only temporary sources
  /// include that id in their source key; stable documents retain their token.
  /// A replay may inspect an existing writer, never take over its claim.
  Future<GpxOperation> bindDelivery(
    String id,
    GpxOrigin origin, {
    required bool allowCreate,
    int? byteLength,
    ({String phase, String reason})? failure,
    ({String status, String? epoch})? idleHead,
  }) async {
    GpxFiles.checkOp(id);
    if (failure != null &&
        (!const ['ABORTED', 'REJECTED'].contains(failure.phase) ||
            !RegExp(r'^ERR_[A-Z0-9_]{1,80}$').hasMatch(failure.reason))) {
      throw const FormatException('Invalid delivery failure');
    }
    final initial = _initial(id, origin);
    return _db.transaction((tx) async {
      final rows = await tx.query(
        'gpx_operations',
        where: 'opId = ?',
        whereArgs: [id],
      );
      if (rows.isEmpty) {
        if (!allowCreate) throw GpxPending(id, 'Missing delivery binding');
        await tx.insert('gpx_operations', initial);
      }
      final row = rows.isEmpty ? initial : rows.single;
      for (final field in const [
        'sourceType',
        'originMeta',
        'deliveryId',
        'stagePath',
        'displayFileName',
        'intakeChannel',
      ]) {
        if (row[field] != initial[field]) {
          throw GpxPending(id, 'Conflicting delivery binding');
        }
      }
      if (row['byteLength'] != null &&
          byteLength != null &&
          row['byteLength'] != byteLength) {
        throw GpxPending(id, 'Conflicting delivery length');
      }
      if (row['phase'] == 'STAGING' && failure != null) {
        // The native failure is durable independently of this DB. Only
        // the writer may finalize its own claim or authorize its cleanup.
        if (await _stageClaim(tx, id) != null) return _describe(row);
        await _transition(tx, id, 'STAGING', failure.phase, {
          'reason': failure.reason,
        });
        return _describe(await _operation(tx, id));
      }
      if (row['phase'] == 'STAGING' && rows.isNotEmpty && idleHead != null) {
        await _reviewInterrupted(tx, row, idleHead);
        return _describe(await _operation(tx, id));
      }
      return _describe(row);
    }, exclusive: true);
  }

  File _leaseFile(String id, String token) =>
      File('${_files.witness(id, token).path}.lease');

  /// Called under the same exclusive transaction as delivery identity checks.
  /// Neither PID change, a lost Dart isolate, nor EOF alone proves death.
  Future<void> _reviewInterrupted(
    DatabaseExecutor tx,
    _Row row,
    ({String status, String? epoch}) head,
  ) async {
    final id = row['opId'] as String;
    if (head.status != 'READY' && head.status != 'EOF') return;
    final claim = await _stageClaim(tx, id);
    if (claim == null || claim['state'] != 'WRITING') return;
    final owners = await tx.query(
      'gpx_delivery_writers',
      where: 'opId = ? AND token = ?',
      whereArgs: [id, claim['token']],
    );
    if (owners.isEmpty) return;
    final owner = owners.single;
    final epoch = owner['processEpoch'] as String?;
    final writer = owner['writerPid'];
    if (writer is! int || writer <= 0 || writer == pid ||
        (epoch == null) != (head.epoch == null) ||
        (epoch != null && epoch == head.epoch)) {
      return;
    }
    if (epoch != null) {
      GpxFiles.checkOp(epoch);
      GpxFiles.checkOp(head.epoch!);
    }
    for (final key in const [
      'sourceKey', 'blobSha256', 'byteLength', 'storageRelPath',
      'quarantinePath', 'publishMode', 'persistenceEvidence', 'reason',
    ]) {
      if (row[key] != null) throw GpxPending(id, 'Partial delivery binding');
    }
    if (claim['partialLength'] != null || claim['partialSha'] != null) return;
    final token = claim['token'] as String;
    final leaseId = owner['leaseId'] as String;
    GpxFiles.checkOp(leaseId);
    final file = _leaseFile(id, token);
    await _files.checkParents();
    try {
      // Read-only, nonblocking. A live writer in another process holds the
      // exclusive lock until it finishes publishing or leaves intake.
      await GpxFiles.requireFile(file);
      final probe = await file.open();
      try {
        await probe.lock(FileLock.shared, 0, 1);
        if (await probe.length() != leaseId.length ||
            ascii.decode(await probe.read(leaseId.length)) != leaseId) {
          throw GpxPending(id, 'Changed writer lease');
        }
      } finally {
        await probe.close();
      }
    } on FileSystemException {
      throw GpxPending(id, 'Writer live or lease unavailable');
    }
    // No file operation follows this decision. Retain the stage, witness,
    // lease, original token and owner record; REVIEW never authorizes cleanup.
    await _finishWriter(tx, id, token, 'REVIEW');
    await _transition(tx, id, 'STAGING', 'ABORTED', {
      'reason': 'ERR_INTAKE_UNBOUND',
    });
  }

  Future<_Row> _operation(DatabaseExecutor executor, String id) async {
    GpxFiles.checkOp(id);
    final rows = await executor.query(
      'gpx_operations',
      where: 'opId = ?',
      whereArgs: [id],
    );
    if (rows.length != 1) {
      throw StateError('Unknown GPX operation');
    }
    return rows.single;
  }

  static GpxOperation _describe(_Row row) => GpxOperation(
        opId: row['opId'] as String,
        phase: row['phase'] as String,
        deliveryId: row['deliveryId'] as String?,
        reason: row['reason'] as String?,
        sourceKey: row['sourceKey'] as String?,
        blobSha256: row['blobSha256'] as String?,
      );

  Future<GpxOperation> operation(String id) async =>
      _describe(await _operation(_db, id));

  Future<List<GpxOperation>> operations() async {
    final rows = await _db.query(
      'gpx_operations',
      orderBy: 'createdAtUtcMs, opId',
    );
    return rows.map(_describe).toList(growable: false);
  }

  Future<void> _transition(
    DatabaseExecutor executor,
    String id,
    String from,
    String to, [
    _Row values = const {},
  ]) async {
    final changed = await executor.update(
      'gpx_operations',
      {
        ...values,
        'phase': to,
        'updatedAtUtcMs': _now,
      },
      where: 'opId = ? AND phase = ?',
      whereArgs: [id, from],
    );
    if (changed != 1) {
      throw GpxPending(id, 'Operation phase changed');
    }
  }

  Future<_Row?> _stageClaim(DatabaseExecutor tx, String id) async {
    final rows = await tx.query(
      'gpx_stage_claims',
      where: 'opId = ?',
      whereArgs: [id],
    );
    return rows.isEmpty ? null : rows.single;
  }

  Future<void> _finishWriter(
    DatabaseExecutor tx,
    String id,
    String token,
    String state, {
    _Fingerprint? partial,
  }) async {
    final changed = await tx.update(
      'gpx_stage_claims',
      {
        'state': state,
        'partialLength': partial?.length,
        'partialSha': partial?.sha,
      },
      where: "opId = ? AND token = ? AND state = 'WRITING'",
      whereArgs: [id, token],
    );
    if (changed != 1) {
      throw GpxPending(id, 'Intake writer identity changed');
    }
  }

  /// Claim before creating a file or subscribing to the input stream.
  /// A stale callback cannot recreate a consumed staging path.
  Future<GpxOriginal> receive(String id, Stream<List<int>> input) =>
      _receive(id, input);

  /// Only the Android inbox can supply a matching idle head after restart.
  /// Use a separate inode: closing the data or witness descriptor can
  /// release POSIX process locks on the same file.
  Future<GpxOriginal> receiveDelivery(
    String id,
    Stream<List<int>> input, {
    required String? processEpoch,
  }) async {
    if (processEpoch != null) GpxFiles.checkOp(processEpoch);
    final leaseId = _newId();
    RandomAccessFile? lease;
    late File file;
    try {
      return await _receive(id, input, (tx, token) async {
        await _files.checkParents();
        file = _leaseFile(id, token);
        await file.create(exclusive: true);
        final handle = await file.open(mode: FileMode.writeOnlyAppend);
        lease = handle;
        await handle.lock(FileLock.exclusive, 0, 1);
        await handle.writeFrom(ascii.encode(leaseId));
        await handle.flush();
        // Publish proof and WRITING together, before the first read.
        await tx.insert('gpx_delivery_writers', {
          'opId': id,
          'token': token,
          'writerPid': pid,
          'processEpoch': processEpoch,
          'leaseId': leaseId,
        });
      });
    } finally {
      final handle = lease;
      if (handle != null) {
        await handle.close();
        // A failed binding deliberately keeps its lease. Never remove an
        // earlier process's marker or any file with an unproven identity.
        final claim = await _stageClaim(_db, id);
        if (claim != null && claim['state'] != 'WRITING' &&
            claim['state'] != 'REVIEW') {
          await _files.checkParents();
          await GpxFiles.requireFile(file);
          if (await file.length() == leaseId.length &&
              await file.readAsString() == leaseId) {
            await file.delete();
          }
        }
      }
    }
  }

  Future<GpxOriginal> _receive(
    String id,
    Stream<List<int>> input, [
    Future<void> Function(DatabaseExecutor tx, String token)? onClaim,
  ]) async {
    final token = _newId();
    final row = await _db.transaction<_Row?>((tx) async {
      final current = await _operation(tx, id);
      if (current['phase'] != 'STAGING') return null;
      if (current['stagePath'] != _files.stagePath(id)) {
        throw StateError('Invalid staging path');
      }
      if (await _stageClaim(tx, id) != null) {
        throw GpxPending(id, 'Writer active or interrupted');
      }
      await tx.insert('gpx_stage_claims', {
        'opId': id,
        'token': token,
        'state': 'WRITING',
      });
      if (onClaim != null) await onClaim(tx, token);
      return current;
    }, exclusive: true);
    if (row == null) return replay(id);

    await _files.checkParents();
    final stage = _files.stage(id);
    final witness = _files.witness(id, token);

    // Exclusive creation also protects pre-existing unbound files.
    try {
      await stage.create(exclusive: true);
    } on FileSystemException {
      final type = await FileSystemEntity.type(
        stage.path,
        followLinks: false,
      );
      if (type != FileSystemEntityType.notFound) {
        throw GpxPending(id, 'Existing or active staging file');
      }
      await _db.transaction((tx) async {
        await _finishWriter(tx, id, token, 'REVIEW');
        await _transition(tx, id, 'STAGING', 'ABORTED', {
          'reason': 'ERR_STAGE_CREATE',
        });
      }, exclusive: true);
      rethrow;
    }

    late final _Fingerprint captured;
    final digest = _DigestSink();
    final hash = sha256.startChunkedConversion(digest);
    var length = 0;
    var pinned = false;
    var closed = false;
    var flushed = false;
    try {
      await GpxFiles.requireFile(stage);
      pinned = NativeGpxPersistence.pinStage(stage, witness);
      if (pinned && !GpxFiles.sameRegularFile(stage, witness)) {
        throw GpxPending(id, 'Staging identity changed');
      }
      final output = await stage.open(mode: FileMode.writeOnlyAppend);
      try {
        final validator = _admission();

        await for (final incoming in input) {
          if (incoming.length > gpxMaxBytes - length) {
            throw const GpxRejected('ERR_FILE_TOO_LARGE');
          }
          if (incoming.isEmpty) continue;

          // Retain a private snapshot even if the producer recycles buffers.
          final chunk = Uint8List.fromList(incoming);
          validator.add(UnmodifiableListView<int>(chunk));
          await output.writeFrom(chunk);
          hash.add(chunk);
          length += chunk.length;
        }

        hash.close();
        if (length == 0) {
          throw const GpxRejected('ERR_NO_VALID_POINTS');
        }
        (await validator.finish()).check();
        await output.flush();
        flushed = true;
        captured = _Fingerprint(length, digest.result!.toString());
      } finally {
        try {
          await output.close();
          closed = true;
        } catch (_) {
          // Preserve an earlier admission or input error.
          if (flushed) rethrow;
        }
      }
      if (pinned && !GpxFiles.sameRegularFile(stage, witness)) {
        throw GpxPending(id, 'Staging identity changed after intake');
      }
    } catch (error) {
      final rejected = error is GpxRejected;
      final eligible = pinned && closed;
      if (digest.result == null) hash.close();
      final partial = eligible
          ? _Fingerprint(length, digest.result!.toString())
          : null;

      await _db.transaction((tx) async {
        final current = await _operation(tx, id);
        if (current['stagePath'] != _files.stagePath(id) ||
            current['originMeta'] != row['originMeta'] ||
            current['deliveryId'] != row['deliveryId']) {
          throw GpxPending(id, 'Intake identity changed');
        }
        await _finishWriter(
          tx,
          id,
          token,
          eligible ? 'CLEAN' : 'REVIEW',
          partial: partial,
        );
        await _transition(
          tx,
          id,
          'STAGING',
          rejected ? 'REJECTED' : 'ABORTED',
          {
            'reason': switch (error) {
              GpxRejected() => error.code,
              GpxReadAborted() => error.code,
              _ => 'ERR_INTAKE_INCOMPLETE',
            },
          },
        );
      }, exclusive: true);

      if (eligible) {
        try {
          await _cleanStage(id, committedOnly: false);
        } catch (_) {
          // The durable cleanup intent survives. Preserve the intake error.
        }
      }
      rethrow;
    }

    // A failed binding must leave the file under STAGING. No rename,
    // isolation, deletion or publication has occurred at this point.
    await _db.transaction((tx) async {
      final current = await _operation(tx, id);
      if (current['stagePath'] != _files.stagePath(id) ||
          current['originMeta'] != row['originMeta'] ||
          current['deliveryId'] != row['deliveryId']) {
        throw StateError('Intake identity changed');
      }
      await _finishWriter(tx, id, token, pinned ? 'BOUND' : 'REVIEW');
      await _transition(tx, id, 'STAGING', 'BOUND', {
        'byteLength': captured.length,
        'blobSha256': captured.sha,
        'sourceKey': GpxOrigin.sourceKey(
          row['originMeta'] as String,
          captured.sha,
        ),
        'storageRelPath': _files.blobPath(captured.sha),
        'quarantinePath': _files.quarantinePath(id, captured.sha),
      });
    }, exclusive: true);

    return replay(id);
  }

  Future<_Fingerprint?> _fingerprint(
    File file, {
    bool validate = false,
    bool permitOversizedDamage = false,
    BytesBuilder? output,
  }) async {
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return null;
    await GpxFiles.requireFile(file);

    final validator = validate ? _admission() : null;
    final digest = _DigestSink();
    final hash = sha256.startChunkedConversion(digest);
    var length = 0;

    await for (final chunk in file.openRead()) {
      if (!permitOversizedDamage && chunk.length > gpxMaxBytes - length) {
        throw const GpxRejected('ERR_FILE_TOO_LARGE');
      }
      length += chunk.length;
      hash.add(chunk);
      validator?.add(UnmodifiableListView<int>(chunk));
      output?.add(chunk);
    }

    hash.close();
    if (validator != null) {
      (await validator.finish()).check();
    }
    await GpxFiles.requireFile(file);
    return _Fingerprint(length, digest.result!.toString());
  }

  Future<void> _verify(
    File file,
    _Binding binding, {
    bool validate = true,
  }) async {
    final actual = await _fingerprint(file, validate: validate);
    if (actual == null || !actual.matches(binding.length, binding.sha)) {
      throw GpxPending(binding.opId, 'Original length or digest mismatch');
    }
  }

  Future<_Row?> _blobRow(DatabaseExecutor tx, String sha) async {
    final rows = await tx.query(
      'raw_blobs',
      where: 'blobSha256 = ?',
      whereArgs: [sha],
    );
    return rows.isEmpty ? null : rows.single;
  }

  static String _receipt(String value) {
    if (value.trim().isEmpty) {
      throw StateError('Missing native persistence receipt');
    }
    return value;
  }

  /// Reserve the digest before any filesystem mutation. A committed
  /// reservation also prevents another source from exporting a replacement
  /// whose directory evidence has not yet been established.
  Future<String?> _reserve(String id) async {
    return _db.transaction<String?>((tx) async {
      final row = await _operation(tx, id);
      if (row['phase'] != 'BOUND') return null;
      final binding = _Binding(row, _files);

      final owners = await tx.query(
        'gpx_operations',
        columns: ['opId'],
        where: "blobSha256 = ? AND phase = 'PUBLISHING'",
        whereArgs: [binding.sha],
      );
      if (owners.isNotEmpty) return owners.single['opId'] as String;

      await _files.checkParents();
      final formal = _files.blob(binding.sha);
      final stage = _files.stage(id);
      final isolated = _files.isolated(id, binding.sha);

      if (await FileSystemEntity.type(isolated.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw GpxPending(id, 'Unexpected quarantine destination');
      }

      // Verify the disk bytes separately from the stream digest.
      await _verify(stage, binding);

      final existing = await _fingerprint(
        formal,
        permitOversizedDamage: true,
      );
      final metadata = await _blobRow(tx, binding.sha);
      if (metadata != null &&
          (metadata['storageRelPath'] != row['storageRelPath'] ||
              metadata['byteLength'] != binding.length ||
              metadata['mediaKind'] != 'gpx')) {
        throw GpxPending(id, 'Conflicting original metadata');
      }

      String mode;
      if (existing == null) {
        mode = 'NEW';
      } else if (existing.matches(binding.length, binding.sha)) {
        if (metadata == null) {
          // A foreign or orphan file cannot be adopted from its name.
          throw GpxPending(id, 'Unowned formal original');
        }
        mode = 'REUSE';
      } else {
        if (metadata == null) {
          throw GpxPending(id, 'Damaged original has no proven owner');
        }
        mode = 'REPLACE';
      }

      await _transition(tx, id, 'BOUND', 'PUBLISHING', {
        'publishMode': mode,
        'previousLength': existing?.length,
        'previousSha': existing?.sha,
      });
      return null;
    }, exclusive: true);
  }

  Future<void> _syncReplacement(
    File stage,
    _Binding binding,
    List<String> receipts,
  ) async {
    receipts.add(_receipt(await _files.persistence.syncFile(stage)));
    receipts.addAll(await _files.directoryBarrier());
    await _verify(stage, binding);
  }

  Future<void> _confirmPrevious(File file, _Binding binding) async {
    final actual = await _fingerprint(
      file,
      permitOversizedDamage: true,
    );
    final length = binding.row['previousLength'];
    final sha = binding.row['previousSha'];
    if (length is! int ||
        sha is! String ||
        actual == null ||
        !actual.matches(length, sha)) {
      throw GpxPending(binding.opId, 'Damaged original changed');
    }
  }

  Future<List<String>> _publishFiles(
    _Binding binding,
    _Row? claim,
  ) async {
    final id = binding.opId;
    final stage = _files.stage(id);
    final formal = _files.blob(binding.sha);
    final isolated = _files.isolated(id, binding.sha);
    final mode = binding.row['publishMode'] as String;
    final receipts = <String>[];

    await _files.checkParents();

    var current = await _fingerprint(
      formal,
      permitOversizedDamage: true,
    );
    final stageType = await FileSystemEntity.type(
      stage.path,
      followLinks: false,
    );
    final isolatedType = await FileSystemEntity.type(
      isolated.path,
      followLinks: false,
    );

    final witness = claim != null && claim['state'] == 'BOUND'
        ? _files.witness(id, claim['token'] as String)
        : null;
    if (witness != null &&
        stageType == FileSystemEntityType.file &&
        !GpxFiles.sameRegularFile(stage, witness)) {
      throw GpxPending(id, 'Staging object no longer belongs to intake');
    }

    if (mode == 'REUSE') {
      if (isolatedType != FileSystemEntityType.notFound ||
          stageType != FileSystemEntityType.file ||
          current == null ||
          !current.matches(binding.length, binding.sha)) {
        throw GpxPending(id, 'Reused original changed');
      }
      // Keep the staging copy until the database transaction commits.
      await _verify(stage, binding);
      receipts.add('REUSE:${binding.sha}');
    } else if (mode == 'NEW' || mode == 'REPLACE') {
      if (mode == 'NEW' && isolatedType != FileSystemEntityType.notFound) {
        throw GpxPending(id, 'Unexpected isolation entry');
      }

      if (mode == 'REPLACE' &&
          isolatedType != FileSystemEntityType.notFound) {
        // A previous run may have stopped immediately after isolation.
        await _confirmPrevious(isolated, binding);
        receipts.add('ISOLATION_REOPENED:$id');
      }

      if (current != null &&
          current.matches(binding.length, binding.sha)) {
        // Only a fully bound, already reserved operation can reach this
        // recovery branch. A remaining stage indicates an unexpected target.
        if (stageType != FileSystemEntityType.notFound ||
            (mode == 'REPLACE' &&
                isolatedType != FileSystemEntityType.file)) {
          throw GpxPending(id, 'Ambiguous publication state');
        }
        receipts.add('PUBLICATION_REOPENED:$id');
      } else {
        if (stageType != FileSystemEntityType.file) {
          throw GpxPending(id, 'Verified replacement unavailable');
        }

        await _syncReplacement(stage, binding, receipts);

        if (mode == 'REPLACE') {
          if (isolatedType == FileSystemEntityType.notFound) {
            await _confirmPrevious(formal, binding);
            receipts.add(_receipt(
              await _files.persistence.moveExclusive(formal, isolated),
            ));
            await _confirmPrevious(isolated, binding);
            receipts.addAll(await _files.directoryBarrier());
          } else if (current != null) {
            throw GpxPending(id, 'Unexpected object after isolation');
          }
        } else if (current != null) {
          throw GpxPending(id, 'Unexpected new original destination');
        }

        current = await _fingerprint(
          formal,
          permitOversizedDamage: true,
        );
        if (current != null) {
          throw GpxPending(id, 'Publication destination occupied');
        }

        // Recheck the exact staged replacement after any isolation.
        await _verify(stage, binding);
        if (witness != null &&
            !GpxFiles.sameRegularFile(stage, witness)) {
          throw GpxPending(id, 'Staging object changed before move');
        }
        receipts.add(_receipt(
          await _files.persistence.moveExclusive(stage, formal),
        ));

        if (await FileSystemEntity.type(stage.path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          throw GpxPending(id, 'Move did not consume staging path');
        }
      }

      if (mode == 'REPLACE') {
        await _confirmPrevious(isolated, binding);
      }

      // NEW and REPLACE consumed the stage. Release only its private
      // witness, never a file found later at the original staging path.
      if (witness != null &&
          FileSystemEntity.typeSync(witness.path, followLinks: false) !=
              FileSystemEntityType.notFound) {
        await GpxFiles.requireFile(formal);
        await GpxFiles.requireFile(witness);
        if (!GpxFiles.sameRegularFile(formal, witness)) {
          throw GpxPending(id, 'Published object lost its staging identity');
        }
        witness.deleteSync();
      }
    } else {
      throw GpxPending(id, 'Invalid publication mode');
    }

    // A successful immediate reopen cannot substitute for these barriers.
    receipts.add(_receipt(await _files.persistence.syncFile(formal)));
    receipts.addAll(await _files.directoryBarrier());

    // All content and bounded parsing checks are repeated from the actual
    // formal path. This also handles loss of the original Android URI grant.
    await _verify(formal, binding);
    return receipts;
  }

  Future<GpxOriginal> _commit(String id) async {
    return _db.transaction<GpxOriginal>((tx) async {
      final row = await _operation(tx, id);
      if (row['phase'] == 'COMMITTED') {
        return _committed(tx, row);
      }
      if (row['phase'] != 'PUBLISHING') {
        throw GpxPending(id, 'Publication reservation unavailable');
      }

      final binding = _Binding(row, _files);
      final claim = await _stageClaim(tx, id);
      final receipts = await _publishFiles(binding, claim);
      final now = _now;
      final evidence = jsonEncode({
        'opId': id,
        'sha256': binding.sha,
        'byteLength': binding.length,
        'verifiedAtUtcMs': now,
        'receipts': receipts,
      });

      final previous = await _blobRow(tx, binding.sha);
      if (previous == null) {
        await tx.insert('raw_blobs', {
          'blobSha256': binding.sha,
          'byteLength': binding.length,
          'storageRelPath': row['storageRelPath'],
          'mediaKind': 'gpx',
          'verifiedAtUtcMs': now,
          'persistenceEvidence': evidence,
        });
      } else {
        if (previous['byteLength'] != binding.length ||
            previous['storageRelPath'] != row['storageRelPath'] ||
            previous['mediaKind'] != 'gpx') {
          throw GpxPending(id, 'Original index changed');
        }
        final updated = await tx.update(
          'raw_blobs',
          {
            'verifiedAtUtcMs': now,
            'persistenceEvidence': evidence,
          },
          where: 'blobSha256 = ?',
          whereArgs: [binding.sha],
        );
        if (updated != 1) throw StateError('Original index update failed');
      }

      final existing = await tx.query(
        'data_sources',
        where: 'sourceKey = ?',
        whereArgs: [binding.key],
      );

      if (existing.isEmpty) {
        await tx.insert('data_sources', {
          'sourceKey': binding.key,
          'sourceType': row['sourceType'],
          'displayFileName': row['displayFileName'],
          'originMeta': row['originMeta'],
          'intakeChannel': row['intakeChannel'],
          'blobSha256': binding.sha,
          'importedAtUtcMs': now,
        });
      } else {
        final original = existing.single;
        if (original['blobSha256'] != binding.sha ||
            original['originMeta'] != row['originMeta'] ||
            original['sourceType'] != row['sourceType']) {
          throw StateError('Source identity conflict');
        }
        // Preserve the original import time and key.
        await tx.update(
          'data_sources',
          {
            'intakeChannel': row['intakeChannel'],
            'displayFileName': row['displayFileName'],
          },
          where: 'sourceKey = ?',
          whereArgs: [binding.key],
        );
      }

      await _transition(tx, id, 'PUBLISHING', 'COMMITTED', {
        'persistenceEvidence': evidence,
      });

      if (claim != null && claim['state'] == 'BOUND') {
        final changed = await tx.update(
          'gpx_stage_claims',
          {'state': row['publishMode'] == 'REUSE' ? 'CLEAN' : 'DONE'},
          where: "opId = ? AND token = ? AND state = 'BOUND'",
          whereArgs: [id, claim['token']],
        );
        if (changed != 1) {
          throw GpxPending(id, 'Staging claim changed before commit');
        }
      }

      return _source(tx, binding.key);
    }, exclusive: true);
  }

  static GpxOriginal _original(_Row row) => GpxOriginal(
        sourceKey: row['sourceKey'] as String,
        blobSha256: row['blobSha256'] as String,
        byteLength: row['byteLength'] as int,
        displayFileName: row['displayFileName'] as String,
        importedAtUtcMs: row['importedAtUtcMs'] as int,
        originMeta: row['originMeta'] as String,
        intakeChannel: row['intakeChannel'] as String,
      );

  static Map<String, dynamic> _evidence(
    Object? encoded,
    String sha,
    int length,
  ) {
    if (encoded is! String || encoded.trim().isEmpty) {
      throw StateError('Missing GPX persistence evidence');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(encoded);
    } on FormatException {
      throw StateError('Malformed GPX persistence evidence');
    }
    if (decoded is! Map<String, dynamic>) {
      throw StateError('Invalid GPX persistence evidence');
    }
    final id = decoded['opId'];
    final verified = decoded['verifiedAtUtcMs'];
    final receipts = decoded['receipts'];
    if (id is! String ||
        !RegExp(r'^[0-9a-f]{32}$').hasMatch(id) ||
        id.length != 32 ||
        verified is! int ||
        verified <= 0 ||
        decoded['sha256'] != sha ||
        decoded['byteLength'] is! int ||
        decoded['byteLength'] != length ||
        receipts is! List ||
        receipts.length < 7 ||
        receipts.any((item) => item is! String || item.trim().isEmpty)) {
      throw StateError('Incomplete GPX persistence evidence');
    }
    return decoded;
  }

  static void _checkReceiptSequence(
    _Row operation,
    Map<String, dynamic> evidence,
  ) {
    final receipts = evidence['receipts'] as List;
    final id = operation['opId'];
    final sha = operation['blobSha256'];
    final reopened = 'PUBLICATION_REOPENED:$id';
    final isolated = 'ISOLATION_REOPENED:$id';
    final mode = operation['publishMode'];
    final valid = switch (mode) {
      'REUSE' => receipts.length == 7 && receipts.first == 'REUSE:$sha',
      'NEW' => receipts.length == 13 ||
          (receipts.length == 7 && receipts.first == reopened),
      'REPLACE' => receipts.length == 19 ||
          (receipts.length == 14 && receipts.first == isolated) ||
          (receipts.length == 8 &&
              receipts.first == isolated &&
              receipts[1] == reopened),
      _ => false,
    };
    if (!valid ||
        operation['phase'] != 'COMMITTED' ||
        evidence['opId'] != id ||
        evidence['sha256'] != sha ||
        evidence['byteLength'] != operation['byteLength']) {
      throw StateError('Inconsistent GPX publication receipts');
    }
  }

  Future<GpxOriginal> _source(DatabaseExecutor tx, String key) async {
    final rows = await tx.rawQuery('''
      SELECT s.*, b.byteLength, b.storageRelPath, b.persistenceEvidence,
             b.verifiedAtUtcMs
      FROM data_sources s
      JOIN raw_blobs b ON b.blobSha256 = s.blobSha256
      WHERE s.sourceKey = ? AND b.mediaKind = 'gpx'
    ''', [key]);

    if (rows.length != 1) {
      throw StateError('No committed GPX original for this source');
    }

    final row = rows.single;
    final sha = row['blobSha256'] as String;
    final length = row['byteLength'] as int;
    final evidence = _evidence(row['persistenceEvidence'], sha, length);
    if (row['storageRelPath'] != _files.blobPath(sha) ||
        length <= 0 ||
        length > gpxMaxBytes ||
        GpxOrigin.sourceKey(row['originMeta'] as String, sha) != key ||
        row['verifiedAtUtcMs'] is! int ||
        evidence['verifiedAtUtcMs'] != row['verifiedAtUtcMs']) {
      throw StateError('Incomplete GPX original evidence');
    }

    // The latest successful verification may belong to a different source
    // sharing this blob. Check its original transaction evidence as well.
    final owner = await _operation(tx, evidence['opId'] as String);
    final binding = _Binding(owner, _files);
    if (binding.sha != sha ||
        binding.length != length ||
        owner['persistenceEvidence'] != row['persistenceEvidence']) {
      throw StateError('GPX evidence does not match its operation');
    }
    _checkReceiptSequence(owner, evidence);

    final publishing = await tx.query(
      'gpx_operations',
      columns: ['opId'],
      // REUSE never replaces the original. A failed additional source
      // must leave the previously verified snapshot available for export.
      where: "blobSha256 = ? AND phase = 'PUBLISHING' "
          "AND (publishMode IS NULL OR publishMode <> 'REUSE')",
      whereArgs: [sha],
      limit: 1,
    );
    if (publishing.isNotEmpty) {
      throw GpxPending(
        publishing.single['opId'] as String,
        'Original publication still pending',
      );
    }

    return _original(row);
  }

  Future<GpxOriginal> _committed(DatabaseExecutor tx, _Row row) async {
    final binding = _Binding(row, _files);
    final original = await _source(tx, binding.key);
    final evidence = _evidence(
      row['persistenceEvidence'],
      binding.sha,
      binding.length,
    );
    _checkReceiptSequence(row, evidence);
    if (original.blobSha256 != binding.sha ||
        original.byteLength != binding.length) {
      throw StateError('Committed operation identity mismatch');
    }
    await _files.checkParents();
    await _verify(_files.blob(binding.sha), binding, validate: false);
    return original;
  }

  /// Replays only a proven operation. No external URI or file is reopened.
  Future<GpxOriginal> replay(String id) async {
    final row = await _operation(_db, id);
    switch (row['phase']) {
      case 'COMMITTED':
        return _db.transaction(
          (tx) => _committed(tx, row),
          exclusive: true,
        );
      case 'REJECTED':
        throw GpxRejected(row['reason'] as String);
      case 'ABORTED':
        throw GpxPending(id, row['reason'] as String);
      case 'STAGING':
        throw GpxPending(id, 'Intake has no complete durable binding');
      case 'BOUND':
        final owner = await _reserve(id);
        if (owner != null) {
          // Converge the earlier publisher before attempting this source.
          await _commit(owner);
          final secondOwner = await _reserve(id);
          if (secondOwner != null) {
            throw GpxPending(id, 'Another publisher owns this digest');
          }
        }
        return _commit(id);
      case 'PUBLISHING':
        return _commit(id);
      default:
        throw StateError('Unknown GPX operation phase');
    }
  }

  /// Returns only attempted work. A successful cleanup yields true.
  /// A recovered publication yields its GpxOriginal. Unresolved operations
  /// yield their error. Historical commits are verified on replay or export.
  Future<Map<String, Object>> reconcile() async {
    await _files.checkParents();
    final rows = await _db.rawQuery('''
      SELECT o.opId, o.phase, c.state AS claimState
      FROM gpx_operations o
      LEFT JOIN gpx_stage_claims c ON c.opId = o.opId
      WHERE o.phase IN ('STAGING','BOUND','PUBLISHING')
         OR (o.phase IN ('COMMITTED','REJECTED','ABORTED')
             AND c.state = 'CLEAN')
      ORDER BY CASE o.phase
        WHEN 'PUBLISHING' THEN 0
        WHEN 'BOUND' THEN 1
        WHEN 'STAGING' THEN 3
        ELSE 2 END,
        o.createdAtUtcMs, o.opId
    ''');
    final results = <String, Object>{};

    for (final row in rows) {
      final id = row['opId'] as String;
      try {
        if (row['claimState'] == 'CLEAN') {
          final cleaned = await _cleanStage(id, committedOnly: false);
          results[id] = cleaned
              ? true
              : GpxPending(id, 'Staging ownership requires review');
        } else {
          results[id] = await replay(id);
        }
      } catch (error) {
        results[id] = error;
      }
    }
    return results;
  }

  /// Inventory does not infer ownership from a filename or digest.
  /// Unknown paths are retained for review.
  Future<List<String>> unclaimedPaths() async {
    await _files.checkParents();
    final known = <String>{};
    final operations = await _db.rawQuery('''
      SELECT o.*, c.token AS claimToken, c.state AS claimState
      FROM gpx_operations o
      LEFT JOIN gpx_stage_claims c ON c.opId = o.opId
    ''');
    for (final row in operations) {
      final id = row['opId'] as String;
      final token = row['claimToken'];
      if (row['stagePath'] == _files.stagePath(id) &&
          token is String &&
          ['WRITING', 'BOUND', 'CLEAN'].contains(row['claimState'])) {
        final stage = _files.stage(id);
        final witness = _files.witness(id, token);
        if (GpxFiles.sameRegularFile(stage, witness)) {
          known.add(stage.path);
          known.add(witness.path);
        }
      }
      if (row['blobSha256'] != null) {
        final binding = _Binding(row, _files);
        if (row['phase'] == 'PUBLISHING' ||
            row['phase'] == 'COMMITTED') {
          known.add(_files.blob(binding.sha).path);
        }
        if (row['publishMode'] == 'REPLACE') {
          known.add(_files.isolated(id, binding.sha).path);
        }
      }
    }

    final unknown = <String>[];
    for (final directory in [
      _files.staging,
      _files.blobs,
      _files.quarantine,
    ]) {
      await for (final entry in directory.list(followLinks: false)) {
        if (!known.contains(entry.path) ||
            await FileSystemEntity.type(entry.path, followLinks: false) !=
                FileSystemEntityType.file) {
          unknown.add(entry.path);
        }
      }
    }
    unknown.sort();
    return unknown;
  }

  Future<List<GpxOriginal>> sources() async {
    final rows = await _db.rawQuery('''
      SELECT s.*, b.byteLength FROM data_sources s
      JOIN raw_blobs b ON b.blobSha256 = s.blobSha256
      ORDER BY s.importedAtUtcMs, s.sourceKey
    ''');
    return rows.map(_original).toList(growable: false);
  }

  /// Returns a private snapshot only after the entire reopened file passes
  /// its length and digest checks. No bytes escape on a failed verification.
  Future<Uint8List> exportBytes(String? sourceKey) async {
    if (sourceKey == null || sourceKey.isEmpty) {
      throw StateError('An original is required for GPX export');
    }

    return _db.transaction<Uint8List>((tx) async {
      final original = await _source(tx, sourceKey);
      await _files.checkParents();

      final output = BytesBuilder(copy: true);
      final result = await _fingerprint(
        _files.blob(original.blobSha256),
        output: output,
      );

      if (result == null ||
          !result.matches(original.byteLength, original.blobSha256)) {
        throw StateError('Original failed GPX export verification');
      }
      return output.takeBytes();
    }, exclusive: true);
  }

  /// Only a committed REUSE can retain a stage eligible for this API.
  /// A repeated call succeeds only while the cleaned path remains absent.
  Future<bool> cleanCommittedStage(String id) =>
      _cleanStage(id, committedOnly: true);

  Future<bool> _cleanStage(String id, {required bool committedOnly}) async {
    return _db.transaction<bool>((tx) async {
      final row = await _operation(tx, id);
      final committed = row['phase'] == 'COMMITTED';
      if (committed) {
        if (row['publishMode'] != 'REUSE') return false;
      } else if (committedOnly ||
          !['REJECTED', 'ABORTED'].contains(row['phase']) ||
          row['publishMode'] != null ||
          row['sourceKey'] != null ||
          row['blobSha256'] != null ||
          row['reason'] is! String ||
          (row['reason'] as String).trim().isEmpty) {
        return false;
      }

      final claim = await _stageClaim(tx, id);
      if (claim == null || row['stagePath'] != _files.stagePath(id)) {
        return false;
      }
      await _files.checkParents();
      final stage = _files.stage(id);
      final witness = _files.witness(id, claim['token'] as String);
      final stageType = FileSystemEntity.typeSync(
        stage.path,
        followLinks: false,
      );
      final witnessType = FileSystemEntity.typeSync(
        witness.path,
        followLinks: false,
      );
      final absent = stageType == FileSystemEntityType.notFound &&
          witnessType == FileSystemEntityType.notFound;
      if (claim['state'] == 'DONE') return absent;
      if (claim['state'] != 'CLEAN') return false;

      if (!absent) {
        // Missing either name loses the proof. In particular a recreated
        // stage after an interrupted directory sync cannot be removed.
        if (!GpxFiles.sameRegularFile(stage, witness)) return false;
        await GpxFiles.requireFile(witness);
        if (committed) {
          final binding = _Binding(row, _files);
          await _committed(tx, row);
          await _verify(stage, binding, validate: false);
        } else {
          final length = claim['partialLength'];
          final sha = claim['partialSha'];
          if (length is! int ||
              length < 0 ||
              length > gpxMaxBytes ||
              sha is! String) {
            return false;
          }
          GpxFiles.checkSha(sha);
          final actual = await _fingerprint(stage);
          if (actual == null || !actual.matches(length, sha)) return false;
        }

        // Keep the SQLite writer lock. No asynchronous gap between the
        // final identity comparison and unlinking the two private names.
        await _files.checkParents();
        if (!GpxFiles.sameRegularFile(stage, witness)) return false;
        witness.deleteSync();
        stage.deleteSync();
      }

      // A failed barrier leaves CLEAN durable. If both names are absent,
      // retry the barrier alone, without touching any other file.
      _receipt(await _files.persistence.syncDirectory(_files.staging));
      final changed = await tx.update(
        'gpx_stage_claims',
        {'state': 'DONE'},
        where: "opId = ? AND token = ? AND state = 'CLEAN'",
        whereArgs: [id, claim['token']],
      );
      if (changed != 1) {
        throw GpxPending(id, 'Cleanup intent changed');
      }
      return true;
    }, exclusive: true);
  }
}
