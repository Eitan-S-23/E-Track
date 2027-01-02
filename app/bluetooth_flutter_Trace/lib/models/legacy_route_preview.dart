import 'dart:convert';

import 'package:crypto/crypto.dart';

/// A missing key is distinct from a present empty list/string. Never
/// normalize, sort or re-encode an individual imported JSON string.
final class LegacyRouteSnapshot {
  LegacyRouteSnapshot({
    required List<String>? importedRoutes,
    required List<String>? favoriteTitles,
    required this.selectedTitle,
  })  : importedRoutes = importedRoutes == null
            ? null
            : List<String>.unmodifiable(importedRoutes),
        favoriteTitles = favoriteTitles == null
            ? null
            : List<String>.unmodifiable(favoriteTitles) {
    for (final raw in this.importedRoutes ?? const <String>[]) {
      // UTF-8 would silently replace unpaired surrogates, aliasing digests.
      if (raw.runes.any((r) => r >= 0xd800 && r <= 0xdfff)) {
        throw const FormatException('Legacy route is not valid UTF-8 text');
      }
    }
  }

  final List<String>? importedRoutes;
  final List<String>? favoriteTitles;
  final String? selectedTitle;

  String encode() => jsonEncode([importedRoutes, favoriteTitles, selectedTitle]);

  factory LegacyRouteSnapshot.decode(String source) {
    List<String>? strings(Object? value) {
      if (value == null) return null;
      if (value is! List || value.any((item) => item is! String)) {
        throw const FormatException('Invalid legacy preference list');
      }
      return value.cast<String>();
    }

    final values = jsonDecode(source);
    if (values is! List ||
        values.length != 3 ||
        (values[2] != null && values[2] is! String)) {
      throw const FormatException('Invalid legacy route snapshot');
    }
    return LegacyRouteSnapshot(
      importedRoutes: strings(values[0]),
      favoriteTitles: strings(values[1]),
      selectedTitle: values[2] as String?,
    );
  }
}

typedef LegacyPreviewPoint = ({double lat, double lon, double? ele});

/// Sampled display data only. There is no GPX source key, canonical point
/// sequence, routing authority or implicit binding by title or filename.
final class LegacyRoutePreview {
  LegacyRoutePreview._({
    required this.routeUid,
    required this.title,
    required this.date,
    required this.distance,
    required this.climb,
    required this.duration,
    required this.difficulty,
    required this.difficultyColor,
    required this.variant,
    required this.imported,
    required List<LegacyPreviewPoint> track,
    required List<String> warnings,
  })  : track = List.unmodifiable(track),
        warnings = List.unmodifiable(warnings);

  final String routeUid;
  final String title;
  final String date;
  final String distance;
  final String climb;
  final String duration;
  final String difficulty;
  final int difficultyColor;
  final int variant;
  final bool imported;
  final List<LegacyPreviewPoint> track;
  final List<String> warnings;

  String get dataCompleteness => 'LEGACY_PREVIEW_ONLY';
  String get displayStatus => '\u4ec5\u65e7\u9884\u89c8';
  String? get blobSha256 => null;
  bool get canExportOriginal => false;
  bool get canCompileEtr => false;
  bool get canSend => false;
  bool get canLocateOriginal => true;

  Never requireOriginal() {
    throw StateError(
      'LEGACY_PREVIEW_ONLY: select and verify the original GPX before '
      'export, ETR compilation or transfer',
    );
  }
}

/// One row for every legacy position, including invalid entries. Only valid
/// rows have a preview and a route UID.
final class LegacyRouteEntry {
  const LegacyRouteEntry._(
    this.legacyIndex,
    this.legacyJsonSha256,
    this.preview,
    this.invalidReason,
    this.favorite,
  );

  final int legacyIndex;
  final String legacyJsonSha256;
  final LegacyRoutePreview? preview;
  final String? invalidReason;
  final bool favorite;

  String? get routeUid => preview?.routeUid;
  bool get valid => preview != null;
}

/// The immutable pre-upgrade interpretation, also used to reconcile the
/// completed SQLite mappings. Indices always refer to the unfiltered list.
final class LegacyRouteManifest {
  LegacyRouteManifest._(
    this.snapshot,
    List<LegacyRouteEntry> entries,
    this.selected,
    List<String> missingFavorites,
    Map<String, List<int>> ambiguous,
  )   : entries = List.unmodifiable(entries),
        missingFavorites = List.unmodifiable(missingFavorites),
        ambiguousTitles = Map.unmodifiable({
          for (final e in ambiguous.entries)
            if (e.value.length > 1) e.key: List<int>.unmodifiable(e.value),
        });

  final LegacyRouteSnapshot snapshot;
  final List<LegacyRouteEntry> entries;
  final LegacyRouteEntry? selected;
  final List<String> missingFavorites;
  final Map<String, List<int>> ambiguousTitles;

  String? get missingSelection => selected == null ? snapshot.selectedTitle : null;
  String? get selectedRouteUid => selected?.routeUid;
  int? get selectedLegacyIndex => selected?.legacyIndex;
  Iterable<LegacyRouteEntry> get validEntries => entries.where((e) => e.valid);
  Iterable<String> get favoriteRouteUids =>
      entries.where((e) => e.favorite).map((e) => e.routeUid!);

  factory LegacyRouteManifest.fromSnapshot(LegacyRouteSnapshot snapshot) {
    final originals = snapshot.importedRoutes ?? const <String>[];
    final favorites = snapshot.favoriteTitles ?? const <String>[];
    final titles = favorites.toSet();
    final byTitle = <String, List<int>>{};
    final entries = <LegacyRouteEntry>[];
    LegacyRouteEntry? selected;
    for (var i = 0; i < originals.length; i++) {
      final raw = originals[i];
      final digest = sha256.convert(utf8.encode(raw)).toString();
      final (preview, reason) = _parse(raw, i, digest);
      final entry = LegacyRouteEntry._(
        i,
        digest,
        preview,
        reason,
        preview != null && titles.contains(preview.title),
      );
      entries.add(entry);
      if (preview == null) continue;
      (byTitle[preview.title] ??= []).add(i);
      if (preview.title == snapshot.selectedTitle) selected ??= entry;
    }
    return LegacyRouteManifest._(
      snapshot,
      entries,
      selected,
      favorites.where((title) => !byTitle.containsKey(title)).toList(),
      byTitle,
    );
  }
}

// Match speedometer_page.dart's _RouteListEntry.tryFromJson and
// _GpxPoint.tryFromJson, not the stricter admission rules for a new GPX.
(LegacyRoutePreview?, String?) _parse(String raw, int index, String digest) {
  final Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } on FormatException {
    return (null, 'malformedJson');
  }
  if (decoded is! Map<String, dynamic>) return (null, 'notObject');
  final json = decoded;

  final warnings = <String>[];
  String text(String key, String fallback) {
    final value = json[key];
    if (value is String && value.trim().isNotEmpty) return value;
    warnings.add('default:$key');
    return fallback;
  }

  int integer(String key, int fallback) {
    final value = json[key];
    if (value is num) return value.toInt();
    final parsed = value is String ? int.tryParse(value) : null;
    if (parsed != null) return parsed;
    warnings.add('default:$key');
    return fallback;
  }

  final int color;
  final int variant;
  try {
    color = integer('difficultyColor', 0xff62d729) & 0xffffffff;
    variant = integer('variant', 0);
  } on UnsupportedError {
    // Non-finite JSON exponents throw on num.toInt() in the old loader.
    return (null, 'invalidInteger');
  }

  final imported = switch (json['imported']) {
    bool value => value,
    String value => value.toLowerCase() == 'true',
    _ => true,
  };
  final points = <LegacyPreviewPoint>[];
  final track = json['track'];
  if (track is List) {
    for (var i = 0; i < track.length; i++) {
      final item = track[i];
      final lat = item is Map ? _number(item['lat']) : null;
      final lon = item is Map ? _number(item['lon']) : null;
      if (item is! Map || lat == null || lon == null) {
        warnings.add('skippedPoint:$i');
        continue;
      }
      final ele = _number(item['ele']);
      if (item['ele'] != null && (ele == null || !ele.isFinite)) {
        warnings.add('invalidElevation:$i');
      }
      if (!lat.isFinite || !lon.isFinite || lat.abs() > 90 || lon.abs() > 180) {
        warnings.add('invalidCoordinate:$i');
      }
      points.add((lat: lat, lon: lon, ele: ele));
    }
    if (points.length > 800) warnings.add('unexpectedSampleCount');
  } else {
    warnings.add('noTrackList');
  }

  // Include the slot even for byte-identical items. Deriving the UID from
  // the frozen pair also makes retries independent of the point of failure.
  final uid = sha256.convert(utf8.encode('legacy-route:v1:$index:$digest'));
  return (
    LegacyRoutePreview._(
      routeUid: uid.toString(),
      title: text('title', '\u5bfc\u5165\u8def\u7ebf'),
      date: text('date', '\u672a\u77e5\u65f6\u95f4'),
      distance: text('distance', '0.00'),
      climb: text('climb', '0'),
      duration: text('duration', '00:00:00'),
      difficulty: text('difficulty', '\u7b80\u5355'),
      difficultyColor: color,
      variant: variant,
      imported: imported,
      track: points,
      warnings: warnings,
    ),
    null,
  );
}

double? _number(Object? value) => switch (value) {
      num number => number.toDouble(),
      String number => double.tryParse(number),
      _ => null,
    };
