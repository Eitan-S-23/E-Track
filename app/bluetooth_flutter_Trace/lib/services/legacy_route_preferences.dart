import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show Database;

import '../models/legacy_route_preview.dart';
import 'legacy_route_migration.dart';

/// B2.4 startup entry. Run before enabling any legacy preference writers.
/// The caller owns the durable B1.1 database and its lifetime.
abstract final class LegacyRoutePreferences {
  static const importedKey = 'speedometer.imported_routes';
  static const favoritesKey = 'speedometer.favorite_routes';
  static const selectedKey = 'speedometer.selected_route';

  static Future<LegacyRouteMigrationResult> migrate(Database database) =>
      LegacyRouteMigration(database: database, readSnapshot: read).migrate();

  static Future<LegacyRouteSnapshot> read() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    // All three reads are synchronous against the same refreshed cache.
    // A wrong type or failed reload must abort, not freeze an empty library.
    return LegacyRouteSnapshot(
      importedRoutes: prefs.getStringList(importedKey),
      favoriteTitles: prefs.getStringList(favoritesKey),
      selectedTitle: prefs.getString(selectedKey),
    );
  }
}
