import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:ble_monitor/models/legacy_route_preview.dart';
import 'package:ble_monitor/services/legacy_route_migration.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fixtures/legacy_route_data.dart';

const _header = 'legacy_route_migration';
const _items = 'legacy_route_entries';
const _chunks = 'legacy_route_snapshot';

Future<LegacyRouteMigrationResult> _run(
  Database db, {
  Future<LegacyRouteSnapshot> Function()? read,
  void Function(LegacyMigrationBoundary, int?)? observe,
}) =>
    LegacyRouteMigration(
      database: db,
      readSnapshot: read ?? () async => duplicates(),
      onBoundary: observe,
    ).migrate();

Future<LegacyRouteSnapshot> _mustNotRead() async =>
    throw StateError('Preferences were reopened after the freeze');

Future<Map<String, Object?>> _state(Database db) async =>
    (await db.query(_header)).single;

Future<List<String?>> _verify(
  Database db,
  LegacyRouteMigrationResult result,
) async {
  final m = result.manifest;
  expect(result.migrationState, LegacyMigrationState.completed);
  expect(result.migrationSchemaVersion, 1);
  expect(m.snapshot.importedRoutes, originalRows);
  expect(m.snapshot.favoriteTitles, originalFavorites);
  expect(m.snapshot.selectedTitle, 'Twin');
  expect(m.entries.map((e) => e.legacyJsonSha256), originalDigests);
  expect(m.entries.map((e) => e.favorite), expectedFavorites);
  expect(m.validEntries.map((e) => e.legacyIndex), expectedValidIndices);
  expect(m.missingFavorites, ['missing']);
  expect(m.missingSelection, isNull);
  expect(m.ambiguousTitles, {
    'Twin': [1, 3, 4],
    '\u5bfc\u5165\u8def\u7ebf': [6, 7],
  });
  expect(m.selectedLegacyIndex, 1);
  expect(m.selectedRouteUid, m.entries[1].routeUid);
  expect(m.entries[0].invalidReason, 'malformedJson');
  expect(m.entries[5].invalidReason, 'notObject');
  expect(m.entries[8].invalidReason, 'invalidInteger');
  expect(m.entries[2].preview!.title, ' Twin ');
  expect(m.entries[1].preview!.distance, '1.00');
  expect(m.entries[4].preview!.distance, '2.00');
  expect(m.entries[1].preview!.track.single.lat, 1);
  expect(m.entries[4].preview!.track.single.lat, 3);
  final uids = m.entries.map((e) => e.routeUid).toList();
  expect(uids.whereType<String>().toSet().length, 6);
  expect(m.favoriteRouteUids, [uids[1], uids[3], uids[4], uids[6], uids[7]]);
  final state = await _state(db);
  expect(state['migrationSchemaVersion'], 1);
  expect(state['migrationState'], 'COMPLETED');
  expect(state['selectedRouteUid'], uids[1]);
  expect(state['selectedLegacyIndex'], 1);
  expect(state['snapshotSha256'], result.snapshotSha256);
  expect(state['entryCount'], 9);
  expect(state['validCount'], 6);
  expect(state['missingFavoriteCount'], 1);
  expect(state['missingSelection'], 0);
  expect(state['ambiguousTitleCount'], 2);
  final rows = await db.query(_items, orderBy: 'legacyIndex');
  expect(rows.length, originalRows.length);
  for (var i = 0; i < rows.length; i++) {
    final valid = expectedValidIndices.contains(i);
    final row = rows[i];
    expect(row['legacyIndex'], i);
    expect(row['legacyJsonSha256'], originalDigests[i]);
    expect(row['routeUid'], uids[i]);
    expect(row['valid'], valid ? 1 : 0);
    expect(row['favorite'], expectedFavorites[i] ? 1 : 0);
    expect(row['blobSha256'], isNull);
    expect(row['dataCompleteness'], valid ? 'LEGACY_PREVIEW_ONLY' : null);
    if (!valid) {
      expect(row['routeUid'], isNull);
      expect(row['invalidReason'], isNotNull);
      continue;
    }
    final preview = m.entries[i].preview!;
    expect(preview.displayStatus, '\u4ec5\u65e7\u9884\u89c8');
    expect(preview.dataCompleteness, 'LEGACY_PREVIEW_ONLY');
    expect(preview.blobSha256, isNull);
    expect(preview.canLocateOriginal, isTrue);
    expect(preview.canExportOriginal, isFalse);
    expect(preview.canCompileEtr, isFalse);
    expect(preview.canSend, isFalse);
    expect(preview.requireOriginal, throwsStateError);
  }
  expect((await db.rawQuery('PRAGMA integrity_check')).single.values.single,
      'ok');
  return uids;
}

void main() {
  sqfliteFfiInit();

  group('P7:41 ledger interruption and two independent reopens', () {
    for (final cut in LegacyMigrationBoundary.values) {
      test(cut.name, () async {
        final fixture = await LegacyFixture.create();
        var db = await fixture.open();
        final failure = StateError('Injected interruption at ${cut.name}');
        var reads = 0;
        Future<LegacyRouteSnapshot> read() async {
          reads++;
          return duplicates();
        }

        await expectLater(
          _run(
            db,
            read: read,
            observe: (boundary, index) {
              if (boundary != cut) return;
              if (boundary == LegacyMigrationBoundary.entryWritten &&
                  index != 3) {
                return;
              }
              throw failure;
            },
          ),
          throwsA(same(failure)),
        );
        final committed = cut == LegacyMigrationBoundary.published ||
            cut == LegacyMigrationBoundary.verified;
        final frozen = cut.index >= LegacyMigrationBoundary.snapshotCommitted.index;
        if (cut == LegacyMigrationBoundary.beforeSchemaCommit) {
          expect(
            await db.rawQuery(
              "SELECT name FROM sqlite_master WHERE name LIKE 'legacy_route_%'",
            ),
            isEmpty,
          );
        } else {
          final marker = await _state(db);
          expect(
            marker['migrationState'],
            committed ? 'COMPLETED' : frozen ? 'IN_PROGRESS' : 'NOT_STARTED',
          );
          expect((await db.query(_items)).length, committed ? 9 : 0);
          expect((await db.query(_chunks)).isNotEmpty, frozen);
        }
        final beforeRestart = reads;
        await db.close();
        db = await fixture.open();
        final first = await _run(db, read: frozen ? _mustNotRead : read);
        expect(reads, beforeRestart + (frozen ? 0 : 1));
        final ids = await _verify(db, first);
        await db.close();
        db = await fixture.open();
        final second = await _run(db, read: _mustNotRead);
        expect(second.entryState, LegacyMigrationState.completed);
        expect(second.snapshotSha256, first.snapshotSha256);
        expect(await _verify(db, second), ids);
        expect(await _verify(db, await _run(db, read: _mustNotRead)), ids);
      });
    }
  });

  test('C-17 two independent same-title previews and a leading invalid item',
      () async {
    final fixture = await LegacyFixture.create();
    final db = await fixture.open();
    final result = await _run(
      db,
      read: () async => LegacyRouteSnapshot(
        importedRoutes: [originalRows[0], originalRows[1], originalRows[4]],
        favoriteTitles: const ['Twin'],
        selectedTitle: 'Twin',
      ),
    );
    final valid = result.manifest.validEntries.toList();
    expect(valid.map((e) => e.favorite), [true, true]);
    expect(valid[0].routeUid, isNot(valid[1].routeUid));
    expect(result.manifest.selectedLegacyIndex, 1);
    expect(result.manifest.ambiguousTitles, {'Twin': [1, 2]});
    expect(valid.map((e) => e.preview!.distance), ['1.00', '2.00']);
  });

  test('B3.1 order, old display values, stars and selection survive restart',
      () async {
    final fixture = await LegacyFixture.create();
    var db = await fixture.open();
    final initial = await _run(db, read: () async => upgrade());
    final ids = initial.manifest.entries.map((e) => e.routeUid).toList();
    expect(ids.toSet(), hasLength(2));
    for (var pass = 0; pass <= 2; pass++) {
      final result = pass == 0 ? initial : await _run(db, read: _mustNotRead);
      final m = result.manifest;
      expect(m.entries.map((e) => e.routeUid), ids);
      expect(m.entries.map((e) => e.legacyJsonSha256), upgradeDigests);
      expect(m.entries.map((e) => e.favorite), [false, true]);
      expect(m.selectedLegacyIndex, 0);
      expect(m.selectedRouteUid, ids.first);
      expect(m.ambiguousTitles, isEmpty);
      final previews = m.entries.map((e) => e.preview!).toList();
      expect(previews.map((p) => p.title), ['RB31 (2)', 'RB31']);
      expect(previews.map((p) => p.distance), ['0.22', '0.11']);
      expect(previews.map((p) => p.variant), [1, 0]);
      expect(previews.map((p) => p.track.last.lat), [30.002, 30.001]);
      for (final p in previews) {
        expect(p.date, '2026/01/01  08:00');
        expect(p.climb, '5');
        expect(p.duration, '00:01:00');
        expect(p.difficultyColor, 0xff62d729);
        expect(p.track.map((f) => f.ele), [10, 15]);
        expect(p.track.first.lat, 30);
        expect(p.warnings, isEmpty);
      }
      if (pass < 2) {
        await db.close();
        db = await fixture.open();
      }
    }
  });

  test('coercions, fallback text, invalid points and missing references',
      () async {
    final fixture = await LegacyFixture.create();
    final db = await fixture.open();
    final input = [
      '{"title":"  ","imported":"TrUe","variant":3.9,"difficultyColor":-1,'
          '"track":[null,{"lat":"1.5","lon":2,"ele":"7.25"},'
          '{"lat":0},{"lat":"bad","lon":1},'
          '{"lat":3,"lon":"4","ele":"bad"}]}',
      '{"title":" x ","track":"bad","variant":"12","imported":"1"}',
      '{"title":"x","distance":4,"track":[{"lat":"NaN","lon":200}]}',
    ];
    final snapshot = LegacyRouteSnapshot(
      importedRoutes: input,
      favoriteTitles: const ['x', 'missing', 'missing'],
      selectedTitle: 'X',
    );
    input.clear();
    final m = (await _run(db, read: () async => snapshot)).manifest;
    expect(m.entries, hasLength(3));
    final first = m.entries[0].preview!;
    expect(first.title, '\u5bfc\u5165\u8def\u7ebf');
    expect(first.date, '\u672a\u77e5\u65f6\u95f4');
    expect(first.distance, '0.00');
    expect(first.climb, '0');
    expect(first.duration, '00:00:00');
    expect(first.difficulty, '\u7b80\u5355');
    expect(first.difficultyColor, 0xffffffff);
    expect(first.variant, 3);
    expect(first.imported, isTrue);
    expect(first.track, [
      (lat: 1.5, lon: 2.0, ele: 7.25),
      (lat: 3.0, lon: 4.0, ele: null),
    ]);
    expect(first.warnings, containsAll([
      'skippedPoint:0', 'skippedPoint:2', 'skippedPoint:3', 'invalidElevation:4',
    ]));
    expect(m.entries[1].preview!.title, ' x ');
    expect(m.entries[1].preview!.track, isEmpty);
    expect(m.entries[1].preview!.variant, 12);
    expect(m.entries[1].preview!.imported, isFalse);
    expect(m.entries[2].preview!.distance, '0.00');
    expect(m.entries[2].preview!.track.first.lat.isNaN, isTrue);
    expect(m.entries[2].preview!.warnings, contains('invalidCoordinate:0'));
    expect(m.entries.map((e) => e.favorite), [false, false, true]);
    expect(m.missingFavorites, ['missing', 'missing']);
    expect(m.missingSelection, 'X');
    expect(m.selected, isNull);
    expect((await _state(db))['missingSelection'], 1);
    expect(first.track.clear, throwsUnsupportedError);
    expect(m.snapshot.importedRoutes!.clear, throwsUnsupportedError);
    expect(m.entries.clear, throwsUnsupportedError);
  });

  test('read and SQL failures roll back without touching other tables',
      () async {
    final fixture = await LegacyFixture.create();
    var db = await fixture.open();
    const otherTables = ['rides', 'ride_points', 'raw_blobs', 'data_sources'];
    await db.execute('PRAGMA user_version = 6');
    for (final table in otherTables) {
      await db.execute('CREATE TABLE $table (value TEXT PRIMARY KEY)');
      await db.insert(table, {'value': 'preserve:$table'});
    }
    final failure = StateError('preferences unavailable');
    await expectLater(
      _run(db, read: () async => throw failure),
      throwsA(same(failure)),
    );
    expect((await _state(db))['migrationState'], 'NOT_STARTED');
    expect(await db.query(_chunks), isEmpty);

    // Abort a real SQLite write partway through the publish transaction.
    await db.execute('''
      CREATE TEMP TRIGGER fail_entry AFTER INSERT ON $_items
      WHEN NEW.legacyIndex = 4
      BEGIN SELECT RAISE(ABORT, 'interrupted'); END
    ''');
    await expectLater(_run(db), throwsA(isA<DatabaseException>()));
    expect((await _state(db))['migrationState'], 'IN_PROGRESS');
    expect(await db.query(_items), isEmpty);
    expect(await db.query(_chunks), isNotEmpty);
    for (var pass = 0; pass < 2; pass++) {
      await db.close();
      db = await fixture.open();
      await _verify(db, await _run(db, read: _mustNotRead));
      expect(await db.getVersion(), 6);
      for (final table in otherTables) {
        expect((await db.query(table)).single, {'value': 'preserve:$table'});
      }
    }
  });

  test('concurrent callers and two connections publish one frozen mapping',
      () async {
    final fixture = await LegacyFixture.create();
    final first = await fixture.open();
    final second = await fixture.open();
    final entered = Completer<void>();
    final release = Completer<void>();
    final owner = _run(first, read: () async {
      entered.complete();
      await release.future;
      return duplicates();
    });
    await entered.future;
    final results = Future.wait([
      owner,
      _run(first, read: _mustNotRead),
      _run(second, read: _mustNotRead),
    ]);
    release.complete(Future<void>.delayed(const Duration(milliseconds: 25)));
    final all = await results;
    expect(all.map((r) => r.snapshotSha256).toSet(), hasLength(1));
    final ids = await _verify(first, all.first);
    for (final result in all.skip(1)) {
      expect(await _verify(second, result), ids);
    }
    await first.close();
    await second.close();
    final reopened = await fixture.open();
    expect(await _verify(reopened, await _run(reopened, read: _mustNotRead)), ids);
  });

  test('multi-chunk freeze preserves exact UTF-8 and all 800 preview points',
      () async {
    final fixture = await LegacyFixture.create();
    var db = await fixture.open();
    final raw = jsonEncode({
      'title': '\u8def' * 24000,
      'track': List.generate(800, (i) => {'lat': 30, 'lon': 120, 'ele': i}),
    });
    final snapshot = LegacyRouteSnapshot(
      importedRoutes: [raw],
      favoriteTitles: null,
      selectedTitle: null,
    );
    final cut = StateError('stop during second chunk');
    await expectLater(
      _run(
        db,
        read: () async => snapshot,
        observe: (boundary, index) {
          if (boundary == LegacyMigrationBoundary.chunkWritten && index == 1) {
            throw cut;
          }
        },
      ),
      throwsA(same(cut)),
    );
    expect(await db.query(_chunks), isEmpty);
    expect((await _state(db))['migrationState'], 'NOT_STARTED');
    for (var pass = 0; pass < 2; pass++) {
      await db.close();
      db = await fixture.open();
      final result = await _run(
        db,
        read: pass == 0 ? () async => snapshot : _mustNotRead,
      );
      final rows = await db.query(_chunks, orderBy: 'chunkIndex');
      expect(rows.length, greaterThan(1));
      final bytes = BytesBuilder();
      for (final row in rows) {
        bytes.add(row['content'] as Uint8List);
      }
      expect(jsonDecode(utf8.decode(bytes.takeBytes())), [
        [raw],
        null,
        null,
      ]);
      final entry = result.manifest.entries.single;
      expect(entry.legacyJsonSha256, sha256.convert(utf8.encode(raw)).toString());
      expect(entry.preview!.track, hasLength(800));
      expect(entry.preview!.track.last.ele, 799);
      expect(entry.preview!.canCompileEtr, isFalse);
    }
  });

  test('missing imported key and dangling references remain auditable',
      () async {
    final fixture = await LegacyFixture.create();
    var db = await fixture.open();
    final source = LegacyRouteSnapshot(
      importedRoutes: null,
      favoriteTitles: const ['Twin'],
      selectedTitle: 'Twin',
    );
    for (var pass = 0; pass <= 2; pass++) {
      if (pass > 0) {
        await db.close();
        db = await fixture.open();
      }
      final m = (await _run(
        db,
        read: pass == 0 ? () async => source : _mustNotRead,
      )).manifest;
      expect(m.snapshot.importedRoutes, isNull);
      expect(m.entries, isEmpty);
      expect(m.missingFavorites, ['Twin']);
      expect(m.missingSelection, 'Twin');
      expect(m.selectedLegacyIndex, isNull);
      expect(m.selectedRouteUid, isNull);
    }
  });

  test('rejects a non-durable database before reading preferences', () async {
    final fixture = await LegacyFixture.create();
    final db = await fixture.open();
    await db.execute('PRAGMA synchronous = OFF');
    await expectLater(
      _run(db, read: () => fail('unexpected read')),
      throwsStateError,
    );
    expect(
      await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE name LIKE 'legacy_route_%'",
      ),
      isEmpty,
    );
  });

  const damage = {
    'unsupported version': 'UPDATE $_header SET migrationSchemaVersion = 2',
    'missing marker': 'DELETE FROM $_header',
    'missing table': 'DROP TABLE $_items',
    'missing chunk': 'DELETE FROM $_chunks',
    'corrupt bytes': 'UPDATE $_chunks SET content = zeroblob(length(content))',
    'invalid selection': 'UPDATE $_header SET selectedLegacyIndex = 3',
    'changed favorite': 'UPDATE $_items SET favorite = 0 WHERE legacyIndex = 1',
    'lost duplicate': 'DELETE FROM $_items WHERE legacyIndex = 3',
  };
  for (final fault in damage.entries) {
    test('two restarts reject ${fault.key} instead of reimporting', () async {
      final fixture = await LegacyFixture.create();
      var db = await fixture.open();
      await _run(db);
      await db.execute(fault.value);
      for (var pass = 0; pass < 2; pass++) {
        await db.close();
        db = await fixture.open();
        await expectLater(
          _run(db, read: () => fail('corrupt ledger caused a new freeze')),
          throwsStateError,
        );
      }
    });
  }
}
