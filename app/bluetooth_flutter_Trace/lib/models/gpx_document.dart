import 'gpx_original.dart';

/// Coverage is meaningful only for a validated Recorder v2 document.
enum GpxUtcCoverage { full, partial, none }

enum GpxTimeBaseStatus { unknown, gpsUtcPerPoint }

enum GpxWarning {
  missingRecorderHeader,
  invalidRecorderHeader,
  unknownRecorderVersion,
  missingUtcFlag,
  duplicateUtcFlag,
  invalidUtcFlag,
  missingTime,
  unexpectedTime,
  duplicateTime,
  invalidTime,
}

enum GpxPointQuality {
  missingElevation,
  missingTime,
  untrustedTime,
  multipleTimes,
  multipleUtcFlags,
}

/// A validated v2 header. It does not establish per-point UTC on its own.
final class GpxRecorderHeader {
  const GpxRecorderHeader({
    required this.fixSource,
    required this.fwVersion,
  });

  static const namespace = 'https://etrack.local/ns/gpx-recorder/v2';

  int get schemaVersion => 2;
  String get timeBase => 'gps_utc_per_point';

  final String fixSource;
  final String fwVersion;
}

/// A point in source order. Original XML bytes remain in the original store.
///
/// rawTimes and rawUtcFlags retain duplicate declarations for diagnostics.
/// Only utcMs is suitable for time-dependent calculations.
final class GpxPoint {
  GpxPoint({
    required this.sourceIndex,
    required this.pointSeq,
    required this.lat,
    required this.lon,
    required this.ele,
    required this.srcFixSeq,
    required this.utcMs,
    required this.name,
    required this.comment,
    required this.description,
    required this.symbol,
    required List<String> rawTimes,
    required List<String> rawUtcFlags,
  })  : rawTimes = rawTimes.isEmpty
            ? const <String>[]
            : List<String>.unmodifiable(rawTimes),
        rawUtcFlags = rawUtcFlags.isEmpty
            ? const <String>[]
            : List<String>.unmodifiable(rawUtcFlags);

  /// Zero-based document position among all trkpt, rtept and wpt elements.
  final int sourceIndex;

  /// One-based actual position, independent of Recorder sequence gaps.
  ///
  /// Track points share one counter across tracks and segments. Each route
  /// has its own counter. Waypoints use their document-order counter.
  final int pointSeq;

  final double lat;
  final double lon;
  final double? ele;
  final int? srcFixSeq;
  final int? utcMs;
  final String? name;
  final String? comment;
  final String? description;
  final String? symbol;
  final List<String> rawTimes;
  final List<String> rawUtcFlags;

  bool get utcTrusted => utcMs != null;
  int? get timestampMs => utcMs;

  String? get rawTime => rawTimes.length == 1 ? rawTimes.first : null;

  String? get rawUtcFlag =>
      rawUtcFlags.length == 1 ? rawUtcFlags.first : null;

  /// Preserve supplied cue text without synthesizing a navigation maneuver.
  String? get cueHint => comment ?? description ?? name;

  Set<GpxPointQuality> get qualityFlags =>
      Set<GpxPointQuality>.unmodifiable({
        if (ele == null) GpxPointQuality.missingElevation,
        if (rawTimes.isEmpty) GpxPointQuality.missingTime,
        if (rawTimes.isNotEmpty && !utcTrusted)
          GpxPointQuality.untrustedTime,
        if (rawTimes.length > 1) GpxPointQuality.multipleTimes,
        if (rawUtcFlags.length > 1) GpxPointQuality.multipleUtcFlags,
      });
}

/// A single continuous track segment or a single route.
///
/// Empty segments occupy their original position. Consumers must choose
/// segments explicitly and must never join their endpoints implicitly.
final class GpxSegment {
  GpxSegment({
    required this.segmentIndex,
    required this.name,
    required Iterable<GpxPoint> points,
  }) : points = List<GpxPoint>.unmodifiable(points);

  /// Zero-based across the document's track segments, or across its routes.
  final int segmentIndex;
  final String? name;
  final List<GpxPoint> points;

  bool get isEmpty => points.isEmpty;
  bool get hasMinimumRoutePoints => points.length >= 2;
}

final class GpxTrack {
  GpxTrack({
    required this.trackIndex,
    required this.name,
    required Iterable<GpxSegment> segments,
  }) : segments = List<GpxSegment>.unmodifiable(segments);

  final int trackIndex;
  final String? name;
  final List<GpxSegment> segments;
}

/// Complete local GPX admission result, published only after successful EOF.
final class GpxDocument {
  GpxDocument({
    required this.version,
    required this.creator,
    required this.byteLength,
    required this.hasUtf8Bom,
    required this.crlfCount,
    required this.counts,
    required this.trackPointCount,
    required this.trustedPointCount,
    required this.recorderHeader,
    required this.hasRecorderV2Markers,
    required this.timeBaseStatus,
    required this.utcCoverage,
    required Iterable<GpxWarning> warnings,
    required Iterable<GpxTrack> tracks,
    required Iterable<GpxSegment> routes,
    required Iterable<GpxPoint> waypoints,
  })  : warnings = Set<GpxWarning>.unmodifiable(warnings),
        tracks = List<GpxTrack>.unmodifiable(tracks),
        routes = List<GpxSegment>.unmodifiable(routes),
        waypoints = List<GpxPoint>.unmodifiable(waypoints);

  final String version;
  final String? creator;
  final int byteLength;
  final bool hasUtf8Bom;
  final int crlfCount;
  final GpxCounts counts;
  final int trackPointCount;
  final int trustedPointCount;

  final GpxRecorderHeader? recorderHeader;
  final bool hasRecorderV2Markers;
  final GpxTimeBaseStatus timeBaseStatus;
  final GpxUtcCoverage? utcCoverage;
  final Set<GpxWarning> warnings;

  final List<GpxTrack> tracks;
  final List<GpxSegment> routes;
  final List<GpxPoint> waypoints;

  /// Retains empty segments, including consecutive empty segments.
  Iterable<GpxSegment> get segments =>
      tracks.expand((track) => track.segments);

  /// For ordered inspection only. Geometry must iterate segments.
  Iterable<GpxPoint> get trackPoints =>
      segments.expand((segment) => segment.points);

  int get routePointCount =>
      counts.validPoints - trackPointCount - waypoints.length;

  bool get hasWarnings => warnings.isNotEmpty;

  int? get startMs {
    for (final segment in segments) {
      if (segment.points.isNotEmpty) {
        return segment.points.first.utcMs;
      }
    }
    return null;
  }

  int? get endMs {
    for (final track in tracks.reversed) {
      for (final segment in track.segments.reversed) {
        if (segment.points.isNotEmpty) {
          return segment.points.last.utcMs;
        }
      }
    }
    return null;
  }

  /// Source verification and coordinate selection belong to later stages.
  String? get coordSystem => null;
  String? get coordBasis => null;
  String get versionStatus => '未确认';
}
