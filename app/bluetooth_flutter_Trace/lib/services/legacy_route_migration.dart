import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart'
    show Database, DatabaseException, Transaction;

import '../models/legacy_route_preview.dart';

enum LegacyMigrationState {
  notStarted('NOT_STARTED'),
  inProgress('IN_PROGRESS'),
  completed('COMPLETED');

  const LegacyMigrationState(this.value);
  final String value;
}

/// Fault injection points. A throw inside a transaction rolls back that
/// entire boundary. No callbacks are required for production use.
enum LegacyMigrationBoundary {
  beforeSchemaCommit,
  schemaCommitted,
  preferencesRead,
  chunkWritten,
  beforeFreezeCommit,
  snapshotCommitted,
  entryWritten,
  completionMarked,
  beforePublishCommit,
  published,
  verified,
}

final class LegacyRouteMigrationResult {
  const LegacyRouteMigrationResult._(
    this.manifest,
    this.snapshotSha256,
    this.entryState,
  );

  final LegacyRouteManifest manifest;
  final String snapshotSha256;
  final LegacyMigrationState entryState;

  int get migrationSchemaVersion => LegacyRouteMigration.schemaVersion;
  LegacyMigrationState get migrationState => LegacyMigrationState.completed;
}

typedef _Row = Map<String, Object?>;

const _state = 'legacy_route_migration';
const _chunks = 'legacy_route_snapshot';
const _items = 'legacy_route_entries';
const _chunkSize = 64 * 1024;

/// Independent of SQLite user_version and of the live ride/original tables.
/// The tables below are an immutable import ledger, not mutable UI state.
final class LegacyRouteMigration {
  const LegacyRouteMigration({
    required this.database,
    required this.readSnapshot,
    this.onBoundary,
  });

  static const schemaVersion = 1;
  final Database database;
  final Future<LegacyRouteSnapshot> Function() readSnapshot;
  final void Function(LegacyMigrationBoundary boundary, int? index)? onBoundary;

  Future<LegacyRouteMigrationResult> migrate() async {
    await _exclusive(_initialize);
    onBoundary?.call(LegacyMigrationBoundary.schemaCommitted, null);
    final (entryState, digest) = await _exclusive(_freeze);
    if (entryState == LegacyMigrationState.notStarted) {
      onBoundary?.call(LegacyMigrationBoundary.snapshotCommitted, null);
    }

    final result = await _exclusive<LegacyRouteManifest?>((tx) async {
      final marker = await _marker(tx);
      final manifest = await _restore(tx, marker, digest);
      if (_phase(marker) == LegacyMigrationState.completed) {
        await _verify(tx, manifest, digest);
        return manifest;
      }
      await _requireEmpty(tx, _items);
      for (final entry in manifest.entries) {
        await tx.insert(_items, _entryRow(entry));
        onBoundary?.call(LegacyMigrationBoundary.entryWritten, entry.legacyIndex);
      }
      final changed = await tx.update(
        _state,
        _completion(manifest),
        where: "singleton = 1 AND migrationState = 'IN_PROGRESS'",
      );
      if (changed != 1) throw StateError('Lost legacy publication');
      onBoundary?.call(LegacyMigrationBoundary.completionMarked, null);
      await _verify(tx, manifest, digest);
      onBoundary?.call(LegacyMigrationBoundary.beforePublishCommit, null);
      return null;
    });

    // A lost return after COMMIT must take the same read-only path on replay.
    if (result == null) onBoundary?.call(LegacyMigrationBoundary.published, null);
    final committed = result ??
        await _exclusive<LegacyRouteManifest>((tx) async {
          final manifest = await _restore(tx, await _marker(tx), digest);
          await _verify(tx, manifest, digest);
          return manifest;
        });
    onBoundary?.call(LegacyMigrationBoundary.verified, null);
    return LegacyRouteMigrationResult._(committed, digest, entryState);
  }

  /// Separate connections may contend at BEGIN. Only retry a busy BEGIN,
  /// never a preference read, a transaction body or an uncertain commit.
  Future<T> _exclusive<T>(Future<T> Function(Transaction) body) async {
    for (var attempt = 0;; attempt++) {
      var entered = false;
      try {
        return await database.transaction((tx) async {
          entered = true;
          final sync = (await tx.rawQuery('PRAGMA synchronous'))
              .single.values.single;
          final journal = (await tx.rawQuery('PRAGMA journal_mode'))
              .single.values.single.toString().toLowerCase();
          if (sync is! int ||
              sync < 2 ||
              !const ['delete', 'truncate', 'persist', 'wal'].contains(journal)) {
            throw StateError('Durable SQLite configuration required');
          }
          return body(tx);
        }, exclusive: true);
      } on DatabaseException catch (error) {
        final code = (error.getResultCode() ?? 0) & 0xff;
        if (entered || (code != 5 && code != 6) || attempt >= 10) rethrow;
        await Future<void>.delayed(
          Duration(milliseconds: math.min(200, 5 << attempt)),
        );
      }
    }
  }

  Future<void> _initialize(Transaction tx) async {
    final existing = await tx.rawQuery('''
      SELECT name, type FROM sqlite_master
      WHERE name COLLATE NOCASE IN (?, ?, ?)
    ''', [_state, _chunks, _items]);
    if (existing.isNotEmpty) {
      final tables = existing.where((r) => r['type'] == 'table');
      final names = tables.map((r) => r['name']).toSet();
      if (!names.containsAll(const [_state, _chunks, _items])) {
        throw StateError('Incomplete legacy migration schema');
      }
      await _marker(tx);
      return;
    }

    await tx.execute('''
      CREATE TABLE $_state(
        singleton INTEGER PRIMARY KEY CHECK(singleton = 1),
        migrationSchemaVersion INTEGER NOT NULL,
        migrationState TEXT NOT NULL
          CHECK(migrationState IN ('NOT_STARTED','IN_PROGRESS','COMPLETED')),
        snapshotSha256 TEXT,
        byteLength INTEGER,
        entryCount INTEGER,
        validCount INTEGER,
        selectedLegacyIndex INTEGER,
        selectedRouteUid TEXT,
        missingFavoriteCount INTEGER,
        missingSelection INTEGER,
        ambiguousTitleCount INTEGER
      )
    ''');
    await tx.execute('''
      CREATE TABLE $_chunks(
        chunkIndex INTEGER PRIMARY KEY CHECK(chunkIndex >= 0),
        content BLOB NOT NULL CHECK(length(content) BETWEEN 1 AND $_chunkSize)
      )
    ''');
    await tx.execute('''
      CREATE TABLE $_items(
        legacyIndex INTEGER PRIMARY KEY CHECK(legacyIndex >= 0),
        legacyJsonSha256 TEXT NOT NULL CHECK(length(legacyJsonSha256) = 64),
        valid INTEGER NOT NULL CHECK(valid IN (0,1)),
        favorite INTEGER NOT NULL CHECK(favorite IN (0,1)),
        routeUid TEXT UNIQUE,
        dataCompleteness TEXT,
        blobSha256 TEXT CHECK(blobSha256 IS NULL),
        invalidReason TEXT,
        CHECK((valid = 1 AND routeUid IS NOT NULL AND invalidReason IS NULL
               AND dataCompleteness IS 'LEGACY_PREVIEW_ONLY')
           OR (valid = 0 AND routeUid IS NULL AND invalidReason IS NOT NULL
               AND dataCompleteness IS NULL AND favorite = 0))
      )
    ''');
    await tx.insert(_state, {
      'singleton': 1,
      'migrationSchemaVersion': schemaVersion,
      'migrationState': LegacyMigrationState.notStarted.value,
    });
    onBoundary?.call(LegacyMigrationBoundary.beforeSchemaCommit, null);
  }

  Future<(LegacyMigrationState, String)> _freeze(Transaction tx) async {
    final marker = await _marker(tx);
    final phase = _phase(marker);
    if (phase != LegacyMigrationState.notStarted) {
      return (phase, marker['snapshotSha256'] as String);
    }
    await _requireEmpty(tx, _chunks);
    await _requireEmpty(tx, _items);
    final snapshot = await readSnapshot();
    onBoundary?.call(LegacyMigrationBoundary.preferencesRead, null);
    final bytes = utf8.encode(snapshot.encode());
    final digest = sha256.convert(bytes).toString();

    // A long preference list need not fit in a single Android CursorWindow
    // row. Split bytes, not strings, and only decode after full verification.
    for (var start = 0; start < bytes.length; start += _chunkSize) {
      final index = start ~/ _chunkSize;
      final end = math.min(bytes.length, start + _chunkSize);
      await tx.insert(_chunks, {
        'chunkIndex': index,
        'content': Uint8List.sublistView(bytes, start, end),
      });
      onBoundary?.call(LegacyMigrationBoundary.chunkWritten, index);
    }
    final changed = await tx.update(
      _state,
      {
        'snapshotSha256': digest,
        'byteLength': bytes.length,
        'migrationState': LegacyMigrationState.inProgress.value,
      },
      where: "singleton = 1 AND migrationState = 'NOT_STARTED'",
    );
    if (changed != 1) throw StateError('Lost legacy snapshot');
    onBoundary?.call(LegacyMigrationBoundary.beforeFreezeCommit, null);
    return (phase, digest);
  }
}

LegacyMigrationState _phase(_Row marker) =>
    LegacyMigrationState.values.singleWhere(
      (s) => s.value == marker['migrationState'],
      orElse: () => throw StateError('Invalid legacy migration state'),
    );

Future<_Row> _marker(Transaction tx) async {
  final rows = await tx.query(_state);
  if (rows.length != 1 ||
      rows.single['singleton'] != 1 ||
      rows.single['migrationSchemaVersion'] != LegacyRouteMigration.schemaVersion) {
    throw StateError('Missing or unsupported legacy migration marker');
  }
  final row = rows.single;
  final phase = _phase(row);
  final hash = row['snapshotSha256'];
  final length = row['byteLength'];
  if (phase == LegacyMigrationState.notStarted) {
    if (hash != null || length != null) {
      throw StateError('Unexpected snapshot on an unstarted migration');
    }
  } else if (hash is! String || hash.length != 64 || length is! int || length < 1) {
    throw StateError('Missing legacy snapshot identity');
  }
  if (phase != LegacyMigrationState.completed) {
    for (final field in const [
      'entryCount', 'validCount', 'selectedLegacyIndex', 'selectedRouteUid',
      'missingFavoriteCount', 'missingSelection', 'ambiguousTitleCount',
    ]) {
      if (row[field] != null) throw StateError('Premature legacy $field');
    }
  }
  return row;
}

Future<void> _requireEmpty(Transaction tx, String table) async {
  if ((await tx.query(table, limit: 1)).isNotEmpty) {
    throw StateError('Unexpected existing legacy rows: $table');
  }
}

Future<LegacyRouteManifest> _restore(
  Transaction tx,
  _Row marker,
  String digest,
) async {
  if (marker['snapshotSha256'] != digest) {
    throw StateError('Legacy snapshot changed');
  }
  final length = marker['byteLength'] as int;
  final bytes = BytesBuilder(copy: false);
  final rows = await tx.query(_chunks, orderBy: 'chunkIndex');
  for (var i = 0; i < rows.length; i++) {
    final row = rows[i];
    final chunk = row['content'];
    if (row['chunkIndex'] != i ||
        chunk is! Uint8List ||
        chunk.length != math.min(_chunkSize, length - bytes.length)) {
      throw StateError('Invalid legacy snapshot chunk $i');
    }
    bytes.add(chunk);
  }
  final raw = bytes.takeBytes();
  if (raw.length != length || sha256.convert(raw).toString() != digest) {
    throw StateError('Legacy snapshot length or digest mismatch');
  }
  final snapshot = LegacyRouteSnapshot.decode(utf8.decode(raw));
  return LegacyRouteManifest.fromSnapshot(snapshot);
}

_Row _completion(LegacyRouteManifest manifest) => {
      'migrationState': LegacyMigrationState.completed.value,
      'entryCount': manifest.entries.length,
      'validCount': manifest.validEntries.length,
      'selectedLegacyIndex': manifest.selectedLegacyIndex,
      'selectedRouteUid': manifest.selectedRouteUid,
      'missingFavoriteCount': manifest.missingFavorites.length,
      'missingSelection': manifest.missingSelection == null ? 0 : 1,
      'ambiguousTitleCount': manifest.ambiguousTitles.length,
    };

_Row _entryRow(LegacyRouteEntry entry) => {
      'legacyIndex': entry.legacyIndex,
      'legacyJsonSha256': entry.legacyJsonSha256,
      'valid': entry.valid ? 1 : 0,
      'favorite': entry.favorite ? 1 : 0,
      'routeUid': entry.routeUid,
      'dataCompleteness': entry.preview?.dataCompleteness,
      'blobSha256': null,
      'invalidReason': entry.invalidReason,
    };

void _compare(_Row actual, _Row expected, String label) {
  for (final field in expected.entries) {
    if (!actual.containsKey(field.key) || actual[field.key] != field.value) {
      throw StateError('Legacy $label mismatch: ${field.key}');
    }
  }
}

Future<void> _verify(
  Transaction tx,
  LegacyRouteManifest manifest,
  String digest,
) async {
  final marker = await _marker(tx);
  _compare(marker, {
    ..._completion(manifest),
    'snapshotSha256': digest,
  }, 'summary');
  final rows = await tx.query(_items, orderBy: 'legacyIndex');
  if (rows.length != manifest.entries.length) {
    throw StateError('Legacy entry count mismatch');
  }
  for (var i = 0; i < rows.length; i++) {
    _compare(rows[i], _entryRow(manifest.entries[i]), 'entry $i');
  }
}
