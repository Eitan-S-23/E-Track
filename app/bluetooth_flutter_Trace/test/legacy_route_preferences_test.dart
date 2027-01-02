import 'package:ble_monitor/services/legacy_route_migration.dart';
import 'package:ble_monitor/services/legacy_route_preferences.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fixtures/legacy_route_data.dart';

// Use the old page's persisted names, not the adapter's own constants.
const _imported = 'speedometer.imported_routes';
const _favorites = 'speedometer.favorite_routes';
const _selected = 'speedometer.selected_route';
const _legacy = <String, Object>{
  _imported: originalRows,
  _favorites: originalFavorites,
  _selected: 'Twin',
  'unrelated': 42,
};

Future<void> _expectUnchanged(Map<String, Object> original) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  expect(prefs.getKeys(), original.keys.toSet());
  for (final entry in original.entries) {
    expect(prefs.get(entry.key), entry.value, reason: entry.key);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test('startup imports the exact three keys without editing preferences',
      () async {
    SharedPreferences.setMockInitialValues(_legacy);
    final fixture = await LegacyFixture.create();
    final db = await fixture.open();
    final result = await LegacyRoutePreferences.migrate(db);
    final manifest = result.manifest;
    expect(result.entryState, LegacyMigrationState.notStarted);
    expect(manifest.snapshot.importedRoutes, originalRows);
    expect(manifest.snapshot.favoriteTitles, originalFavorites);
    expect(manifest.snapshot.selectedTitle, 'Twin');
    expect(manifest.entries.map((e) => e.legacyJsonSha256), originalDigests);
    expect(manifest.entries.map((e) => e.favorite), expectedFavorites);
    expect(manifest.selectedLegacyIndex, 1);
    expect(manifest.ambiguousTitles['Twin'], [1, 3, 4]);
    expect(manifest.missingFavorites, ['missing']);
    await _expectUnchanged(_legacy);
  });

  test('absent keys stay absent; empty and unmatched values are preserved',
      () async {
    SharedPreferences.setMockInitialValues({});
    final absent = await LegacyRoutePreferences.read();
    expect(absent.importedRoutes, isNull);
    expect(absent.favoriteTitles, isNull);
    expect(absent.selectedTitle, isNull);
    await _expectUnchanged({});

    const unmatched = <String, Object>{
      _imported: <String>[],
      _favorites: ['gone'],
      _selected: '',
    };
    SharedPreferences.setMockInitialValues(unmatched);
    final fixture = await LegacyFixture.create();
    final result = await LegacyRoutePreferences.migrate(await fixture.open());
    expect(result.manifest.snapshot.importedRoutes, isEmpty);
    expect(result.manifest.missingFavorites, ['gone']);
    expect(result.manifest.missingSelection, '');
    expect(result.manifest.selected, isNull);
    await _expectUnchanged(unmatched);
  });

  test('restart uses the committed snapshot, never a later preference cache',
      () async {
    SharedPreferences.setMockInitialValues(_legacy);
    final fixture = await LegacyFixture.create();
    final original = await fixture.open();
    final stop = StateError('stop after freeze');
    await expectLater(
      LegacyRouteMigration(
        database: original,
        readSnapshot: LegacyRoutePreferences.read,
        onBoundary: (boundary, _) {
          if (boundary == LegacyMigrationBoundary.snapshotCommitted) {
            throw stop;
          }
        },
      ).migrate(),
      throwsA(same(stop)),
    );
    await original.close();
    await _expectUnchanged(_legacy);

    // Simulate another writer. Even attempting to read this as a list fails.
    const later = <String, Object>{_imported: false, _selected: 'other'};
    SharedPreferences.setMockInitialValues(later);
    String? firstUid;
    for (var i = 0; i < 2; i++) {
      final db = await fixture.open();
      final result = await LegacyRoutePreferences.migrate(db);
      expect(
        result.entryState,
        i == 0 ? LegacyMigrationState.inProgress : LegacyMigrationState.completed,
      );
      expect(result.manifest.snapshot.importedRoutes, originalRows);
      expect(result.manifest.entries.map((e) => e.favorite), expectedFavorites);
      expect(result.manifest.selectedLegacyIndex, 1);
      firstUid ??= result.manifest.selectedRouteUid;
      expect(firstUid, isNotNull);
      expect(result.manifest.selectedRouteUid, firstUid);
      await db.close();
      await _expectUnchanged(later);
    }
  });

  for (final key in [_imported, _favorites, _selected]) {
    test('$key wrong type aborts the freeze and permits a clean retry',
        () async {
      final broken = {..._legacy, key: 7};
      SharedPreferences.setMockInitialValues(broken);
      final fixture = await LegacyFixture.create();
      final db = await fixture.open();
      await expectLater(
        LegacyRoutePreferences.migrate(db),
        throwsA(isA<TypeError>()),
      );
      await _expectUnchanged(broken);
      final marker = (await db.query('legacy_route_migration')).single;
      expect(marker['migrationState'], 'NOT_STARTED');
      expect(marker['snapshotSha256'], isNull);
      expect(await db.query('legacy_route_snapshot'), isEmpty);
      expect(await db.query('legacy_route_entries'), isEmpty);
      await db.close();

      SharedPreferences.setMockInitialValues(_legacy);
      final result = await LegacyRoutePreferences.migrate(await fixture.open());
      expect(result.manifest.selectedLegacyIndex, 1);
      await _expectUnchanged(_legacy);
    });
  }
}
