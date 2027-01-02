import 'dart:io';

import 'package:ble_monitor/models/legacy_route_preview.dart';
import 'package:ble_monitor/services/gpx_original_files.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

// Hand-listed loader results, including byte-identical positions 1 and 3.
// The digests were computed independently over each original UTF-8 string.
const originalRows = [
  '{"title":"Twin",',
  '{"title":"Twin","distance":"1.00","track":[{"lat":1,"lon":2}]}',
  '{"title":" Twin ","distance":"5.00"}',
  '{"title":"Twin","distance":"1.00","track":[{"lat":1,"lon":2}]}',
  '{"title":"Twin","distance":"2.00","track":[{"lat":3,"lon":4}]}',
  '[1,2]',
  '{}',
  '{} ',
  '{"title":"Twin","variant":1e999}',
];

const originalDigests = [
  '549761301d7e36d418fd82a3303058001f10d8fa81a74977bc7f6f834648b300',
  '0c7c55ac2c1b32577f9f0dbadd8072f80a8f77ab3186208c6a7f7eb603c6f6dd',
  'fd75cad0529ec7e7deffa182fa4cc9fc06cafbdcaccd6ec40e8ac131cf4a1f32',
  '0c7c55ac2c1b32577f9f0dbadd8072f80a8f77ab3186208c6a7f7eb603c6f6dd',
  '664447065cee78a6cb1863aff1aa52a1b3b9246571328667a68fbdfef9126eb1',
  '49a64717d5d4cb19952e6eac2946415cf6879adacf9908e7d872332d32c6e684',
  '44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a',
  '3d8e6a3f3561a8683abc16c3851110c4e607124c4c5a919cb7e78764882f37ad',
  'bc7dbdf91b59caf505befb6d42faea7a4ca928fa17a940fd45360f31c73969bd',
];

const originalFavorites = ['Twin', 'missing', 'Twin', '\u5bfc\u5165\u8def\u7ebf'];
const expectedFavorites = [
  false, true, false, true, true, false, true, true, false,
];
const expectedValidIndices = [1, 2, 3, 4, 6, 7];

LegacyRouteSnapshot duplicates() => LegacyRouteSnapshot(
      importedRoutes: originalRows,
      favoriteTitles: originalFavorites,
      selectedTitle: 'Twin',
    );

// B3.1, two synthetic legacy previews in the old UI's newest-first order.
// The external GPX hashes are deliberately NOT attached to these previews.
const upgradeRows = [
  '{"title":"RB31 (2)","date":"2026/01/01  08:00","distance":"0.22",'
      '"climb":"5","duration":"00:01:00","difficulty":"\u7b80\u5355",'
      '"difficultyColor":4284667689,"variant":1,"imported":true,'
      '"track":[{"lat":30.0,"lon":120.0,"ele":10.0},'
      '{"lat":30.002,"lon":120.0,"ele":15.0}]}',
  '{"title":"RB31","date":"2026/01/01  08:00","distance":"0.11",'
      '"climb":"5","duration":"00:01:00","difficulty":"\u7b80\u5355",'
      '"difficultyColor":4284667689,"variant":0,"imported":true,'
      '"track":[{"lat":30.0,"lon":120.0,"ele":10.0},'
      '{"lat":30.001,"lon":120.0,"ele":15.0}]}',
];

const upgradeDigests = [
  '256363a6f8a0be27f689cf9558ace02a9b72dcfec5d5e92377bff74846f5e8db',
  'f8c969748f1f7a79bfefe3135b33032ccdd36a01651225aad5e7b81b8f7b8f42',
];

LegacyRouteSnapshot upgrade() => LegacyRouteSnapshot(
      importedRoutes: upgradeRows,
      favoriteTitles: const ['RB31'],
      selectedTitle: 'RB31 (2)',
    );

/// B1.1-style file-backed connections, never the user's shared database.
final class LegacyFixture {
  LegacyFixture._(this.directory);

  final Directory directory;

  static Future<LegacyFixture> create() async {
    final project = Directory.current.absolute;
    if (!await File(p.join(project.path, 'pubspec.yaml')).exists()) {
      throw StateError('Run legacy tests from the package root');
    }
    await GpxFiles.requireDirectory(project);
    final parent = Directory(p.join(project.path, 'build'));
    await parent.create();
    await GpxFiles.requireDirectory(parent);
    final owned = await parent.createTemp('legacy-b13-');
    await GpxFiles.requireDirectory(owned);
    addTearDown(() async {
      await GpxFiles.requireDirectory(parent);
      await GpxFiles.requireDirectory(owned);
      if (!p.equals(owned.parent.path, parent.path) ||
          !p.basename(owned.path).startsWith('legacy-b13-') ||
          !p.isWithin(project.path, owned.path)) {
        throw StateError('Unexpected legacy fixture location');
      }
      await owned.delete(recursive: true);
    });
    return LegacyFixture._(owned);
  }

  Future<Database> open() async {
    await GpxFiles.requireDirectory(directory);
    final path = p.join(directory.absolute.path, 'routes.sqlite');
    for (final suffix in ['', '-journal', '-shm', '-wal']) {
      final file = File('$path$suffix');
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        await GpxFiles.requireFile(file);
      }
    }
    final db = await databaseFactoryFfiNoIsolate.openDatabase(
      path,
      options: OpenDatabaseOptions(
        singleInstance: false,
        onConfigure: (db) async {
          await db.execute('PRAGMA synchronous = FULL');
          await db.execute('PRAGMA temp_store = MEMORY');
          await db.execute('PRAGMA foreign_keys = ON');
        },
      ),
    );
    addTearDown(() async {
      if (db.isOpen) await db.close();
    });
    return db;
  }
}
