import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';

import '../models/gpx_original.dart';
import 'gpx_original_files.dart';

typedef _Row = Map<String, Object?>;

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
    }, exclusive: true);

    return GpxOriginalStore._(database, files, admission);
  }

  /// Persist intake identity before requesting any bytes.
  ///
  /// A new call creates a distinct delivery. A proven retry must retain
  /// and reuse this operation ID instead of calling begin() again.
  Future<String> begin(GpxOrigin origin) async {
    final id = _newId();
    final now = _now;

    await _db.insert('gpx_operations', {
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
    });
    return id;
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

  /// Receives the stream once. Existing partial staging files are never
  /// overwritten or accepted as complete after an interrupted intake.
  Future<GpxOriginal> receive(String id, Stream<List<int>> input) async {
    final row = await _operation(_db, id);
    if (row['phase'] != 'STAGING') {
      return replay(id);
    }

    if (row['stagePath'] != _files.stagePath(id)) {
      throw StateError('Invalid staging path');
    }

    await _files.checkParents();
    final stage = _files.stage(id);

    // File.create(exclusive:true) is also the duplicate callback guard.
    // A second callback must not abort the active writer.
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
      await _transition(_db, id, 'STAGING', 'ABORTED', {
        'reason': 'ERR_STAGE_CREATE',
      });
      rethrow;
    }

    late final _Fingerprint captured;
    try {
      await GpxFiles.requireFile(stage);
      final output = await stage.open(mode: FileMode.writeOnlyAppend);
      try {
        final validator = _admission();
        final digest = _DigestSink();
        final hash = sha256.startChunkedConversion(digest);
        var length = 0;

        await for (final incoming in input) {
          if (incoming.length > gpxMaxBytes - length) {
            throw const GpxRejected('ERR_FILE_TOO_LARGE');
          }
          if (incoming.isEmpty) continue;

          // Retain a private snapshot even if the producer recycles buffers.
          final chunk = Uint8List.fromList(incoming);
          validator.add(UnmodifiableListView<int>(chunk));
          hash.add(chunk);
          await output.writeFrom(chunk);
          length += chunk.length;
        }

        hash.close();
        if (length == 0) {
          throw const GpxRejected('ERR_NO_VALID_POINTS');
        }
        (await validator.finish()).check();
        await output.flush();
        captured = _Fingerprint(length, digest.result!.toString());
      } finally {
        await output.close();
      }
    } on GpxRejected catch (error) {
      await _transition(_db, id, 'STAGING', 'REJECTED', {
        'reason': error.code,
      });
      rethrow;
    } catch (_) {
      await _transition(_db, id, 'STAGING', 'ABORTED', {
        'reason': 'ERR_INTAKE_INCOMPLETE',
      });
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

  Future<List<String>> _publishFiles(_Binding binding) async {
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
      final receipts = await _publishFiles(binding);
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

  Future<GpxOriginal> _source(DatabaseExecutor tx, String key) async {
    final rows = await tx.rawQuery('''
      SELECT s.*, b.byteLength, b.storageRelPath, b.persistenceEvidence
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
    final evidence = jsonDecode(row['persistenceEvidence'] as String);
    if (row['storageRelPath'] != _files.blobPath(sha) ||
        length <= 0 ||
        length > gpxMaxBytes ||
        GpxOrigin.sourceKey(row['originMeta'] as String, sha) != key ||
        evidence is! Map ||
        evidence['sha256'] != sha ||
        evidence['byteLength'] != length ||
        evidence['receipts'] is! List ||
        (evidence['receipts'] as List).isEmpty) {
      throw StateError('Incomplete GPX original evidence');
    }

    final publishing = await tx.query(
      'gpx_operations',
      columns: ['opId'],
      where: "blobSha256 = ? AND phase = 'PUBLISHING'",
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
    if (original.blobSha256 != binding.sha ||
        original.byteLength != binding.length ||
        row['persistenceEvidence'] == null) {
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

  /// Retry complete bindings first. Incomplete copies remain visible for
  /// intake reconciliation. One damaged operation cannot suppress the rest.
  Future<Map<String, Object>> reconcile() async {
    await _files.checkParents();
    final rows = await _db.rawQuery('''
      SELECT opId, phase FROM gpx_operations
      WHERE phase IN ('STAGING','BOUND','PUBLISHING','COMMITTED')
      ORDER BY CASE phase
        WHEN 'PUBLISHING' THEN 0
        WHEN 'BOUND' THEN 1
        WHEN 'COMMITTED' THEN 2
        ELSE 3 END,
        createdAtUtcMs, opId
    ''');
    final results = <String, Object>{};

    for (final row in rows) {
      final id = row['opId'] as String;
      try {
        results[id] = await replay(id);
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
    final operations = await _db.query('gpx_operations');
    for (final row in operations) {
      final id = row['opId'] as String;
      if (row['stagePath'] == _files.stagePath(id)) {
        known.add(_files.stage(id).path);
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

  /// Optional, bounded post-commit cleanup. Never deletes a formal original,
  /// quarantine file, partially copied input or unbound staging file.
  /// A failed cleanup can be retried with the same operation ID.
  Future<bool> cleanCommittedStage(String id) async {
    return _db.transaction<bool>((tx) async {
      final row = await _operation(tx, id);
      if (row['phase'] != 'COMMITTED') return false;
      final binding = _Binding(row, _files);
      await _committed(tx, row);

      final stage = _files.stage(id);
      final type = await FileSystemEntity.type(stage.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) return true;
      if (type != FileSystemEntityType.file) return false;

      final references = await tx.query(
        'gpx_operations',
        columns: ['opId'],
        where: 'stagePath = ?',
        whereArgs: [_files.stagePath(id)],
      );
      if (references.length != 1 || references.single['opId'] != id) {
        return false;
      }

      await _verify(stage, binding, validate: false);
      await stage.delete();
      _receipt(await _files.persistence.syncDirectory(_files.staging));
      return true;
    }, exclusive: true);
  }
}
