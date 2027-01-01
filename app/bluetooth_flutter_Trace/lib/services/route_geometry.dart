import 'dart:math' as math;

import '../models/gpx_document.dart';

/// Geometry-only findings. Coordinate admission, source verification and
/// permission to compile or send a route belong to the calling layer.
enum RouteGeometryIssue {
  emptySegment,
  singlePoint,
  noMovement,
  ambiguousDistance,
  tooManyPoints,
  distanceOverflow,
  elevationOutOfRange,
}

/// Ordered geometry views over a canonical GPX document.
///
/// Waypoints are never projected onto a route implicitly. A caller that has
/// established the owner of a cue supplies its track/route point sourceIndex.
final class RouteGeometry {
  RouteGeometry._(
    this.document,
    List<SegmentGeometry> tracks,
    List<SegmentGeometry> routes,
  )   : trackSegments = List<SegmentGeometry>.unmodifiable(tracks),
        routes = List<SegmentGeometry>.unmodifiable(routes);

  factory RouteGeometry.fromDocument(
    GpxDocument document, {
    Set<int> lockedSourceIndices = const <int>{},
  }) {
    final pending = Set<int>.of(lockedSourceIndices);
    final tracks = <SegmentGeometry>[];
    final routes = <SegmentGeometry>[];

    for (final track in document.tracks) {
      for (final segment in track.segments) {
        tracks.add(_analyze(segment, track.trackIndex, pending));
      }
    }
    for (final route in document.routes) {
      routes.add(_analyze(route, null, pending));
    }
    _checkLocks(pending);
    return RouteGeometry._(document, tracks, routes);
  }

  final GpxDocument document;

  /// Includes empty segments in their original track and segment order.
  final List<SegmentGeometry> trackSegments;

  /// Routes have their own segment index namespace.
  final List<SegmentGeometry> routes;
}

/// A derived, immutable view. All point indices here are zero-based offsets
/// into [source], except for explicitly named document source indices.
final class SegmentGeometry {
  SegmentGeometry._({
    required this.source,
    required this.trackIndex,
    required List<double> cumulative,
    required List<int> retained,
    required List<double> bounds,
    required this.ascentMeters,
    required this.descentMeters,
    required this.hasElevation,
    required Set<RouteGeometryIssue> findings,
  })  : cumulativeMeters = List<double>.unmodifiable(cumulative),
        retainedIndices = List<int>.unmodifiable(retained),
        intervalErrorBoundsMeters = List<double>.unmodifiable(bounds),
        issues = Set<RouteGeometryIssue>.unmodifiable(findings);

  /// Use only locks belonging to this segment. For document-wide locks use
  /// RouteGeometry.fromDocument instead.
  factory SegmentGeometry.fromSegment(
    GpxSegment segment, {
    Set<int> lockedSourceIndices = const <int>{},
  }) {
    final pending = Set<int>.of(lockedSourceIndices);
    final result = _analyze(segment, null, pending);
    _checkLocks(pending);
    return result;
  }

  static const int etrPointLimit = 50000;

  final GpxSegment source;

  /// Present for track segments analyzed through RouteGeometry.fromDocument.
  final int? trackIndex;

  /// Original horizontal cumulative distances, including discarded vertices.
  /// The first point in every nonempty segment starts at zero.
  final List<double> cumulativeMeters;

  /// Strictly increasing offsets into source.points.
  final List<int> retainedIndices;

  /// One bound per retained edge. An unchanged original edge has zero
  /// simplification error. Shortcut bounds include the E7 rounding reserve.
  final List<double> intervalErrorBoundsMeters;

  /// Raw GPX elevation differences, accumulated only across adjacent valid
  /// values. ETR header totals must be recomputed from stored quantized points.
  final double ascentMeters;
  final double descentMeters;
  final bool hasElevation;

  final Set<RouteGeometryIssue> issues;

  double get distanceMeters =>
      cumulativeMeters.isEmpty ? 0.0 : cumulativeMeters.last;

  bool get hasPreview => source.points.isNotEmpty;

  /// Necessary geometric conditions only. This never confirms WGS84,
  /// upgrades trust, resolves cues or grants permission to navigate/send.
  bool get meetsGeometryRequirements => issues.isEmpty;

  bool get exceedsEtrPointLimit => retainedIndices.length > etrPointLimit;

  Iterable<GpxPoint> get retainedPoints =>
      retainedIndices.map((index) => source.points[index]);

  Iterable<int> get retainedSourceIndices =>
      retainedPoints.map((point) => point.sourceIndex);

  Iterable<double> get retainedCumulativeMeters =>
      retainedIndices.map((index) => cumulativeMeters[index]);

  double get maxErrorBoundMeters {
    var maximum = 0.0;
    for (final value in intervalErrorBoundsMeters) {
      maximum = math.max(maximum, value);
    }
    return maximum;
  }

  /// The full preview remains available on failure. Never truncate the route
  /// to make a device point budget appear satisfied.
  void requireUsableGeometry() {
    if (issues.isNotEmpty) {
      throw StateError(
        'Segment ${source.segmentIndex}: '
        '${retainedIndices.length} retained points, '
        'ETR limit $etrPointLimit, '
        '${issues.map((issue) => issue.name).join(', ')}',
      );
    }
  }
}

void _checkLocks(Set<int> pending) {
  if (pending.isNotEmpty) {
    throw ArgumentError.value(
      pending.first,
      'lockedSourceIndices',
      'No matching track or route point',
    );
  }
}

const _degrees = math.pi / 180.0;
const _majorAxis = 6378137.0;
const _flattening = 1.0 / 298.257223563;
const _minorAxis = _majorAxis * (1.0 - _flattening);
const _meanRadius = 6371008.8;

SegmentGeometry _analyze(
  GpxSegment segment,
  int? trackIndex,
  Set<int> pending,
) {
  final points = segment.points;
  final count = points.length;
  final cumulative = List<double>.filled(count, 0.0);
  final locked = List<bool>.filled(count, false);
  final findings = <RouteGeometryIssue>{};
  var ascent = 0.0;
  var descent = 0.0;
  var hasElevation = false;

  if (count == 0) {
    findings.add(RouteGeometryIssue.emptySegment);
  } else {
    locked[0] = true;
    locked[count - 1] = true;
    if (count == 1) {
      findings.add(RouteGeometryIssue.singlePoint);
    }
  }

  for (var i = 0; i < count; i++) {
    final point = points[i];
    _validatePoint(point);
    if (i > 0 && point.sourceIndex <= points[i - 1].sourceIndex) {
      throw ArgumentError.value(
        point.sourceIndex,
        'sourceIndex',
        'Expected increasing document order within a segment',
      );
    }

    final explicit = pending.remove(point.sourceIndex);
    if (explicit || point.cueHint != null || point.symbol != null) {
      locked[i] = true;
    }

    final elevation = point.ele;
    if (elevation != null) {
      hasElevation = true;
      if (elevation.abs() >= 32767.5) {
        findings.add(RouteGeometryIssue.elevationOutOfRange);
        locked[i] = true;
      }
    }

    if (i == 0) {
      continue;
    }

    final previous = points[i - 1];
    final distance = _ellipsoidDistance(previous, point);
    if (distance == null) {
      findings.add(RouteGeometryIssue.ambiguousDistance);
      locked[i - 1] = true;
      locked[i] = true;
    }
    final step = distance ?? _previewDistance(previous, point);
    cumulative[i] = cumulative[i - 1] + step;

    if (step == 0.0 ||
        (previous.ele == null) != (point.ele == null) ||
        previous.utcTrusted != point.utcTrusted ||
        previous.rawTimes.isEmpty != point.rawTimes.isEmpty) {
      locked[i - 1] = true;
      locked[i] = true;
    }

    final before = previous.ele;
    if (before != null && elevation != null) {
      final change = elevation - before;
      if (change > 0.0) {
        ascent += change;
      } else {
        descent -= change;
      }

      if (i >= 2) {
        final earlier = points[i - 2].ele;
        if (earlier != null && (before - earlier).sign != change.sign) {
          // Retain peaks, valleys and both sides of elevation plateaus.
          locked[i - 1] = true;
        }
      }
    }
  }

  if (!ascent.isFinite || !descent.isFinite) {
    throw StateError('Elevation accumulation overflow');
  }
  if (count >= 2 && cumulative.last == 0.0) {
    findings.add(RouteGeometryIssue.noMovement);
  }
  if (count > 0 && cumulative.last >= 4294967295.5) {
    findings.add(RouteGeometryIssue.distanceOverflow);
  }

  final retained = <int>[];
  final bounds = <double>[];
  if (count > 0) {
    retained.add(0);
    var start = 0;
    for (var end = 1; end < count; end++) {
      if (locked[end]) {
        _simplifyRange(points, start, end, retained, bounds);
        start = end;
      }
    }
  }
  if (retained.length > SegmentGeometry.etrPointLimit) {
    findings.add(RouteGeometryIssue.tooManyPoints);
  }

  return SegmentGeometry._(
    source: segment,
    trackIndex: trackIndex,
    cumulative: cumulative,
    retained: retained,
    bounds: bounds,
    ascentMeters: ascent,
    descentMeters: descent,
    hasElevation: hasElevation,
    findings: findings,
  );
}

void _validatePoint(GpxPoint point) {
  if (!point.lat.isFinite ||
      !point.lon.isFinite ||
      point.lat.abs() > 90.0 ||
      point.lon.abs() > 180.0) {
    throw ArgumentError.value(
      point.sourceIndex,
      'point',
      'Invalid geographic coordinate',
    );
  }
  final elevation = point.ele;
  if (elevation != null && !elevation.isFinite) {
    throw ArgumentError.value(point.sourceIndex, 'point', 'Invalid elevation');
  }
}

double _longitudeDelta(GpxPoint a, GpxPoint b) {
  final delta = b.lon - a.lon;
  if (delta > 180.0) {
    return delta - 360.0;
  }
  if (delta < -180.0) {
    return delta + 360.0;
  }
  return delta;
}

/// Vincenty's inverse on WGS84. An unresolved inverse must never be treated
/// as a coincident point. The bounded iteration also covers antipodal input.
double? _ellipsoidDistance(GpxPoint a, GpxPoint b) {
  final longitude = _longitudeDelta(a, b) * _degrees;
  if (a.lat == b.lat && (longitude == 0.0 || a.lat.abs() == 90.0)) {
    return 0.0;
  }
  if (a.lat == -b.lat &&
      (longitude.abs() == math.pi || a.lat.abs() == 90.0)) {
    return null;
  }

  const f = _flattening;
  final u1 = math.atan((1.0 - f) * math.tan(a.lat * _degrees));
  final u2 = math.atan((1.0 - f) * math.tan(b.lat * _degrees));
  final sin1 = math.sin(u1);
  final cos1 = math.cos(u1);
  final sin2 = math.sin(u2);
  final cos2 = math.cos(u2);
  var lambda = longitude;

  for (var iteration = 0; iteration < 48; iteration++) {
    final sinLambda = math.sin(lambda);
    final cosLambda = math.cos(lambda);
    final x = cos2 * sinLambda;
    final y = cos1 * sin2 - sin1 * cos2 * cosLambda;
    final sinSigma = math.sqrt(x * x + y * y);
    final cosSigma = sin1 * sin2 + cos1 * cos2 * cosLambda;
    if (sinSigma == 0.0) {
      return null;
    }
    final sigma = math.atan2(sinSigma, cosSigma);
    final sinAlpha = cos1 * cos2 * sinLambda / sinSigma;
    final cosSquaredAlpha = math.max(0.0, 1.0 - sinAlpha * sinAlpha);
    final middle = cosSquaredAlpha < 1e-15
        ? 0.0
        : cosSigma - 2.0 * sin1 * sin2 / cosSquaredAlpha;
    final middleTerm = 2.0 * middle * middle - 1.0;
    final c = f /
        16.0 *
        cosSquaredAlpha *
        (4.0 + f * (4.0 - 3.0 * cosSquaredAlpha));
    final next = longitude +
        (1.0 - c) *
            f *
            sinAlpha *
            (sigma +
                c * sinSigma * (middle + c * cosSigma * middleTerm));

    if (!next.isFinite) {
      return null;
    }
    if ((next - lambda).abs() <= 1e-15 * lambda.abs()) {
      final uSquared =
          cosSquaredAlpha * f * (2.0 - f) / ((1.0 - f) * (1.0 - f));
      final coefficientA = 1.0 +
          uSquared /
              16384.0 *
              (4096.0 +
                  uSquared *
                      (-768.0 + uSquared * (320.0 - 175.0 * uSquared)));
      final coefficientB = uSquared /
          1024.0 *
          (256.0 +
              uSquared *
                  (-128.0 + uSquared * (74.0 - 47.0 * uSquared)));
      final correction = coefficientB *
          sinSigma *
          (middle +
              coefficientB /
                  4.0 *
                  (cosSigma * middleTerm -
                      coefficientB /
                          6.0 *
                          middle *
                          (4.0 * sinSigma * sinSigma - 3.0) *
                          (4.0 * middle * middle - 3.0)));
      final meters = _minorAxis * coefficientA * (sigma - correction);
      return meters.isFinite && meters > 0.0 ? meters : null;
    }
    lambda = next;
  }
  return null;
}

double _previewDistance(GpxPoint a, GpxPoint b) {
  final latitude = (b.lat - a.lat) * _degrees;
  final longitude = _longitudeDelta(a, b) * _degrees;
  final x = math.sin(latitude / 2.0);
  final y = math.sin(longitude / 2.0);
  final h = (x * x +
          math.cos(a.lat * _degrees) *
              math.cos(b.lat * _degrees) *
              y *
              y)
      .clamp(0.0, 1.0)
      .toDouble();
  return 2.0 * _meanRadius * math.atan2(math.sqrt(h), math.sqrt(1.0 - h));
}

// Use only small, unwrapped, nonpolar charts for shortcuts.
// Outside them the original edges remain available without approximation.
const _maxSpanDegrees = 0.008;
const _maxLatitude = 85.0;
const _metersPerDegreeUpper = 6400000.0 * _degrees;
const _shortcutBudget = 4.70;
const _curveAndRoundingReserve = 0.25;

/// Balanced subdivision has O(n log n) worst-case work and O(log n) pending
/// intervals. It cannot recurse on the Dart call stack. The two children are
/// pushed right first so final intervals are certified in source order.
void _simplifyRange(
  List<GpxPoint> points,
  int start,
  int end,
  List<int> retained,
  List<double> bounds,
) {
  final stack = <(int, int)>[(start, end)];
  while (stack.isNotEmpty) {
    final (first, last) = stack.removeLast();
    if (last == first + 1) {
      retained.add(last);
      bounds.add(0.0);
      continue;
    }

    if (_proposeShortcut(points, first, last)) {
      // Revisit every original vertex against the actual final endpoints.
      // No distance to a discarded intermediate shortcut is reused.
      final bound = _certifyShortcut(points, first, last);
      if (bound != null) {
        retained.add(last);
        bounds.add(bound);
        continue;
      }
    }

    final middle = first + (last - first) ~/ 2;
    stack.add((middle, last));
    stack.add((first, middle));
  }
}

/// The proposal rejects reversals and sharp or closely spaced turns even
/// when the whole excursion would fit inside a five-metre disk.
bool _proposeShortcut(List<GpxPoint> points, int first, int last) {
  final a = points[first];
  final b = points[last];
  final latitudeDelta = b.lat - a.lat;
  final longitudeDelta = b.lon - a.lon;
  if (a.lat.abs() > _maxLatitude ||
      b.lat.abs() > _maxLatitude ||
      latitudeDelta.abs() > _maxSpanDegrees ||
      longitudeDelta.abs() > _maxSpanDegrees) {
    return false;
  }

  final scaleX =
      _metersPerDegreeUpper * math.cos((a.lat + b.lat) * _degrees / 2.0);
  final dx = longitudeDelta * scaleX;
  final dy = latitudeDelta * _metersPerDegreeUpper;
  final length = math.sqrt(dx * dx + dy * dy);
  if (length < 0.05 || !length.isFinite) {
    return false;
  }

  var minLat = a.lat;
  var maxLat = a.lat;
  var minLon = a.lon;
  var maxLon = a.lon;
  var previousX = 0.0;
  var previousY = 0.0;

  for (var i = first + 1; i <= last; i++) {
    final p = points[i];
    minLat = math.min(minLat, p.lat);
    maxLat = math.max(maxLat, p.lat);
    minLon = math.min(minLon, p.lon);
    maxLon = math.max(maxLon, p.lon);
    if (p.lat.abs() > _maxLatitude ||
        maxLat - minLat > _maxSpanDegrees ||
        maxLon - minLon > _maxSpanDegrees) {
      return false;
    }

    final x = (p.lon - a.lon) * scaleX;
    final y = (p.lat - a.lat) * _metersPerDegreeUpper;
    final edgeX = x - previousX;
    final edgeY = y - previousY;
    final forward = edgeX * dx + edgeY * dy;
    final sideways = edgeX * dy - edgeY * dx;

    // Each original leg must agree with the shortcut direction. A zero
    // leg, an overshoot, a hairpin or a sharp corner forces subdivision.
    if (forward <= 0.0 ||
        sideways.abs() > 0.03 * forward ||
        (x * dy - y * dx).abs() > _shortcutBudget * length) {
      return false;
    }
    previousX = x;
    previousY = y;
  }
  return true;
}

/// Independent finite-segment certificate using a monotone parameter on
/// the dominant axis, rather than the proposal's perpendicular distances.
///
/// Each source vertex maps to a point in [0, 1], with endpoints fixed.
/// Linear extension of that mapping over each original edge covers the entire
/// final segment in order. The residual on an edge is affine, so its L1 norm
/// cannot exceed the larger endpoint residual. This establishes both directed
/// bounds and prevents a different nearby branch from hiding an error.
///
/// 6,400,000 m bounds both WGS84 coordinate scale radii. For a chart spanning
/// at most 0.008 degrees on each axis, a coordinate-linear edge differs from
/// its Earth-centred chord by less than 0.065 m (second derivative bound
/// 6.5e6 * (|dLat| + |dLon|)^2 / 8, radians). A shortest ellipsoid edge of
/// this size differs from its chord by less than 0.033 m. The reserve covers
/// both curves, E7 endpoint rounding (<0.008 m) and numerical slack.
///
/// The certificate applies to simplification here. The original unchanged
/// edges do not gain a new coordinate interpretation or a compilation grant.
double? _certifyShortcut(List<GpxPoint> points, int first, int last) {
  final a = points[first];
  final b = points[last];
  final deltaLat = b.lat - a.lat;
  final deltaLon = b.lon - a.lon;
  final useLongitude = deltaLon.abs() * math.cos(a.lat * _degrees) >=
      deltaLat.abs();
  final denominator = useLongitude ? deltaLon : deltaLat;
  if (!denominator.isFinite || denominator == 0.0) {
    return null;
  }

  var previous = 0.0;
  var maximum = 0.0;
  var minLat = a.lat;
  var maxLat = a.lat;
  var minLon = a.lon;
  var maxLon = a.lon;
  for (var i = first + 1; i <= last; i++) {
    final p = points[i];
    minLat = math.min(minLat, p.lat);
    maxLat = math.max(maxLat, p.lat);
    minLon = math.min(minLon, p.lon);
    maxLon = math.max(maxLon, p.lon);
    if (minLat < -_maxLatitude ||
        maxLat > _maxLatitude ||
        maxLat - minLat > _maxSpanDegrees ||
        maxLon - minLon > _maxSpanDegrees) {
      return null;
    }

    final t = useLongitude
        ? (p.lon - a.lon) / denominator
        : (p.lat - a.lat) / denominator;
    if (!t.isFinite || t <= previous || t > 1.0) {
      return null;
    }
    final residualLat = (p.lat - a.lat) - t * deltaLat;
    final residualLon = (p.lon - a.lon) - t * deltaLon;
    final error =
        (residualLat.abs() + residualLon.abs()) * _metersPerDegreeUpper;
    if (!error.isFinite || error > _shortcutBudget) {
      return null;
    }
    maximum = math.max(maximum, error);
    previous = t;
  }
  if (previous != 1.0) {
    return null;
  }
  return maximum + _curveAndRoundingReserve;
}
