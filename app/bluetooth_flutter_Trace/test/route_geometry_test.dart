import 'dart:convert';
import 'dart:math' as math;

import 'package:ble_monitor/models/gpx_document.dart';
import 'package:ble_monitor/services/gpx_parser.dart';
import 'package:ble_monitor/services/route_geometry.dart';
import 'package:flutter_test/flutter_test.dart';

const _root = '<gpx xmlns="http://www.topografix.com/GPX/1/1" '
    'version="1.1" creator="geometry-test">';

Future<GpxDocument> _parse(String xml) async {
  final parser = GpxParser();
  final bytes = utf8.encode(xml);
  for (var start = 0; start < bytes.length; start += 7) {
    parser.add(bytes.sublist(start, math.min(start + 7, bytes.length)));
  }
  await parser.finish();
  return parser.document;
}

GpxPoint _point(
  int index,
  double lat,
  double lon, {
  double? ele,
  String? name,
  String? comment,
  String? description,
  String? symbol,
  int? utcMs,
  List<String> rawTimes = const <String>[],
}) {
  return GpxPoint(
    sourceIndex: index,
    pointSeq: index + 1,
    lat: lat,
    lon: lon,
    ele: ele,
    srcFixSeq: null,
    utcMs: utcMs,
    name: name,
    comment: comment,
    description: description,
    symbol: symbol,
    rawTimes: rawTimes,
    rawUtcFlags: const <String>[],
  );
}

GpxSegment _segment(Iterable<GpxPoint> points) {
  return GpxSegment(segmentIndex: 0, name: null, points: points);
}

SegmentGeometry _geometry(
  Iterable<GpxPoint> points, {
  Set<int> locks = const <int>{},
}) {
  return SegmentGeometry.fromSegment(
    _segment(points),
    lockedSourceIndices: locks,
  );
}

// Independent local oracle for the small equatorial fixtures below.
// These are WGS84 equatorial longitude and meridional latitude metres per
// degree. The oracle does not call the service distance or error functions.
typedef _XY = ({double x, double y});

_XY _project(GpxPoint point, {bool e7 = false}) {
  final lat = e7 ? (point.lat * 1e7).round() / 1e7 : point.lat;
  final lon = e7 ? (point.lon * 1e7).round() / 1e7 : point.lon;
  return (x: lon * 111319.49079327357, y: lat * 110574.27582159436);
}

_XY _interpolate(_XY a, _XY b, double t) {
  return (x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t);
}

double _finiteDistance(_XY point, _XY a, _XY b) {
  final dx = b.x - a.x;
  final dy = b.y - a.y;
  final squared = dx * dx + dy * dy;
  final t = squared == 0.0
      ? 0.0
      : (((point.x - a.x) * dx + (point.y - a.y) * dy) / squared)
          .clamp(0.0, 1.0)
          .toDouble();
  final nearest = _interpolate(a, b, t);
  final x = point.x - nearest.x;
  final y = point.y - nearest.y;
  return math.sqrt(x * x + y * y);
}

/// Check both directions separately, within the matching original interval.
/// Unrelated branches of a crossing or a return leg cannot mask an error.
({double forward, double reverse}) _sampleErrors(SegmentGeometry geometry) {
  final points = geometry.source.points;
  final retained = geometry.retainedIndices;
  var forward = 0.0;
  var reverse = 0.0;

  for (var edge = 1; edge < retained.length; edge++) {
    final first = retained[edge - 1];
    final last = retained[edge];
    final a = _project(points[first], e7: true);
    final b = _project(points[last], e7: true);

    for (var i = first; i < last; i++) {
      final p = _project(points[i]);
      final q = _project(points[i + 1]);
      for (var sample = 0; sample <= 32; sample++) {
        final s = _interpolate(p, q, sample / 32.0);
        forward = math.max(forward, _finiteDistance(s, a, b));
      }
    }

    for (var sample = 0; sample <= 128; sample++) {
      final s = _interpolate(a, b, sample / 128.0);
      var nearest = double.infinity;
      for (var i = first; i < last; i++) {
        nearest = math.min(
          nearest,
          _finiteDistance(s, _project(points[i]), _project(points[i + 1])),
        );
      }
      reverse = math.max(reverse, nearest);
    }
  }
  return (forward: forward, reverse: reverse);
}

void _checkIndices(SegmentGeometry geometry) {
  final kept = geometry.retainedIndices;
  final points = geometry.source.points;
  expect(geometry.cumulativeMeters.length, points.length);
  expect(
    geometry.intervalErrorBoundsMeters.length,
    math.max(0, kept.length - 1),
  );

  if (points.isEmpty) {
    expect(kept, isEmpty);
    return;
  }

  expect(kept.first, 0);
  expect(kept.last, points.length - 1);
  expect(geometry.cumulativeMeters.first, 0.0);
  for (var i = 1; i < kept.length; i++) {
    expect(kept[i], greaterThan(kept[i - 1]));
  }
  for (var i = 1; i < geometry.cumulativeMeters.length; i++) {
    expect(
      geometry.cumulativeMeters[i],
      greaterThanOrEqualTo(geometry.cumulativeMeters[i - 1]),
    );
  }
  expect(geometry.maxErrorBoundMeters, lessThanOrEqualTo(5.0));
}

void main() {
  group('Canonical GPX segmentation', () {
    test('routes, waypoints, multiple tracks and consecutive empty segments',
        () async {
      const xml = '$_root'
          '<wpt lat="40" lon="100"><name>separate</name></wpt>'
          '<rte><name>route</name>'
          '<rtept lat="0" lon="0"/>'
          '<rtept lat="0" lon="0.001"/>'
          '<rtept lat="0" lon="0.002"/>'
          '</rte><rte/>'
          '<trk><name>first</name><trkseg>'
          '<trkpt lat="0" lon="10"><ele>100</ele></trkpt>'
          '<trkpt lat="0" lon="10.001"><ele>103</ele></trkpt>'
          '</trkseg><trkseg/><trkseg/></trk>'
          '<trk><name>second</name><trkseg>'
          '<trkpt lat="60" lon="-120"><ele>900</ele></trkpt>'
          '</trkseg><trkseg>'
          '<trkpt lat="0" lon="-10"><ele>25</ele></trkpt>'
          '<trkpt lat="0" lon="-10.002"><ele>20</ele></trkpt>'
          '</trkseg></trk></gpx>';
      final document = await _parse(xml);
      final originalPoints = document.trackPoints.toList();
      final geometry = RouteGeometry.fromDocument(
        document,
        lockedSourceIndices: const {2},
      );

      expect(geometry.document, same(document));
      expect(geometry.routes.length, 2);
      expect(geometry.routes.first.retainedSourceIndices, [1, 2, 3]);
      expect(geometry.routes.first.distanceMeters, closeTo(222.638982, 0.001));
      expect(geometry.routes.last.issues, contains(RouteGeometryIssue.emptySegment));
      expect(geometry.trackSegments.map((s) => s.trackIndex), [0, 0, 0, 1, 1]);
      expect(
        geometry.trackSegments.map((s) => s.source.segmentIndex),
        [0, 1, 2, 3, 4],
      );
      expect(
        geometry.trackSegments.map((s) => s.source.points.length),
        [2, 0, 0, 1, 2],
      );

      final first = geometry.trackSegments.first;
      final last = geometry.trackSegments.last;
      expect(first.distanceMeters, closeTo(111.319491, 0.001));
      expect(last.distanceMeters, closeTo(222.638982, 0.001));
      expect(first.ascentMeters, 3.0);
      expect(first.descentMeters, 0.0);
      expect(last.ascentMeters, 0.0);
      expect(last.descentMeters, 5.0);
      expect(last.cumulativeMeters.first, 0.0);
      expect(last.retainedSourceIndices, [7, 8]);

      for (final segment in geometry.trackSegments) {
        _checkIndices(segment);
      }
      final empty = geometry.trackSegments[1];
      expect(empty.hasPreview, isFalse);
      expect(empty.distanceMeters, 0.0);
      expect(empty.requireUsableGeometry, throwsStateError);

      final single = geometry.trackSegments[3];
      expect(single.hasPreview, isTrue);
      expect(single.retainedIndices, [0]);
      expect(single.distanceMeters, 0.0);
      expect(single.issues, contains(RouteGeometryIssue.singlePoint));
      expect(single.requireUsableGeometry, throwsStateError);

      expect(document.trackPoints, originalPoints);
      expect(document.waypoints.single.sourceIndex, 0);
      expect(document.coordSystem, isNull);
      expect(document.coordBasis, isNull);
      expect(document.versionStatus, '未确认');
      expect(
        () => RouteGeometry.fromDocument(
          document,
          lockedSourceIndices: const {0},
        ),
        throwsArgumentError,
      );
    });

    test('trusted UTC and sequence gaps survive without reordering', () async {
      const xml = '<gpx xmlns="http://www.topografix.com/GPX/1/1" '
          'xmlns:r="https://etrack.local/ns/gpx-recorder/v2" '
          'version="1.1" creator="geometry-test">'
          '<metadata><extensions><r:recorder>'
          '<r:schemaVersion>2</r:schemaVersion>'
          '<r:timeBase>gps_utc_per_point</r:timeBase>'
          '<r:fixSource>gnss_sim</r:fixSource>'
          '<r:fwVersion>test</r:fwVersion>'
          '</r:recorder></extensions></metadata>'
          '<trk><trkseg>'
          '<trkpt lat="0" lon="0">'
          '<time>2026-12-20T00:15:02Z</time>'
          '<extensions><r:seq>1</r:seq><r:utc>1</r:utc></extensions>'
          '</trkpt>'
          '<trkpt lat="0" lon="0.001">'
          '<extensions><r:seq>3</r:seq><r:utc>0</r:utc></extensions>'
          '</trkpt>'
          '<trkpt lat="0" lon="0.002">'
          '<time>2026-12-20T00:15:03Z</time>'
          '<extensions><r:seq>4</r:seq><r:utc>1</r:utc></extensions>'
          '</trkpt>'
          '</trkseg></trk></gpx>';
      final document = await _parse(xml);
      final source = document.segments.single;
      final geometry = RouteGeometry.fromDocument(document).trackSegments.single;

      expect(document.utcCoverage, GpxUtcCoverage.partial);
      expect(geometry.retainedIndices, [0, 1, 2]);
      expect(geometry.retainedPoints.map((p) => p.srcFixSeq), [1, 3, 4]);
      expect(geometry.retainedPoints.map((p) => p.utcTrusted), [true, false, true]);
      expect(geometry.retainedPoints.elementAt(1).utcMs, isNull);
      expect(geometry.retainedPoints.first, same(source.points.first));
      expect(geometry.retainedPoints.last, same(source.points.last));
      expect(
        source.points.first.utcMs,
        DateTime.utc(2026, 12, 20, 0, 15, 2).millisecondsSinceEpoch,
      );
    });
  });

  group('Original cumulative geometry', () {
    test('fixed WGS84 equator and meridian distances', () {
      final geometry = _geometry([
        _point(0, 0, 0),
        _point(1, 0, 1),
        _point(2, 1, 1),
      ]);
      expect(geometry.cumulativeMeters[1], closeTo(111319.490793, 0.002));
      expect(geometry.distanceMeters, closeTo(221893.879351, 0.002));
      expect(geometry.retainedIndices, [0, 1, 2]);
      expect(geometry.meetsGeometryRequirements, isTrue);
      geometry.requireUsableGeometry();
      _checkIndices(geometry);
    });

    test('dateline takes the short path and polar coordinates remain finite',
        () {
      final crossing = _geometry([
        _point(0, 0, 179.999),
        _point(1, 0, -179.999),
        _point(2, 0, -179.998),
      ]);
      expect(crossing.cumulativeMeters[1], closeTo(222.638982, 0.001));
      expect(crossing.distanceMeters, closeTo(333.958472, 0.001));
      expect(crossing.retainedIndices, [0, 1, 2]);

      final high = _geometry([
        _point(0, 89, 0),
        _point(1, 89, 0.001),
        _point(2, 89, 0.002),
      ]);
      expect(high.distanceMeters, closeTo(3.898653, 0.001));
      expect(high.retainedIndices, [0, 1, 2]);

      final polar = _geometry([
        _point(0, 89.999, 0),
        _point(1, 89.999, 180),
      ]);
      expect(polar.distanceMeters, closeTo(223.387959, 0.002));

      final pole = _geometry([
        _point(0, 90, 0),
        _point(1, 90, 180),
      ]);
      expect(pole.distanceMeters, 0.0);
      expect(pole.issues, contains(RouteGeometryIssue.noMovement));
    });

    test('antipodal inverse remains preview-only and retains the interval', () {
      final geometry = _geometry([
        _point(0, 0, 0),
        _point(1, 0, 180),
        _point(2, 0, 179.999),
      ]);
      expect(geometry.distanceMeters.isFinite, isTrue);
      expect(geometry.distanceMeters, greaterThan(20000000.0));
      expect(geometry.retainedIndices, [0, 1, 2]);
      expect(geometry.issues, contains(RouteGeometryIssue.ambiguousDistance));
      expect(geometry.requireUsableGeometry, throwsStateError);
    });

    test('missing elevation breaks both directions and preserves boundaries',
        () {
      final values = <double?>[10, 12.5, null, null, 100, 96, 98, 98, 97];
      final geometry = _geometry(
        List.generate(
          values.length,
          (i) => _point(i, 0, i * 0.0001, ele: values[i]),
        ),
      );
      expect(geometry.ascentMeters, 4.5);
      expect(geometry.descentMeters, 5.0);
      expect(geometry.hasElevation, isTrue);
      expect(geometry.retainedIndices, containsAll([0, 1, 2, 3, 4, 5, 6, 7, 8]));
      expect(geometry.source.points.map((p) => p.ele), values);

      final missing = _geometry([
        _point(0, 0, 0),
        _point(1, 0, 0.001),
        _point(2, 0, 0.002),
      ]);
      expect(missing.hasElevation, isFalse);
      expect(missing.ascentMeters, 0.0);
      expect(missing.descentMeters, 0.0);
    });

    test('repeated positions keep point identity and independent elevations',
        () {
      final geometry = _geometry([
        _point(0, 0, 0, ele: 1),
        _point(1, 0, 0.001, ele: 2),
        _point(2, 0, 0.001, ele: 5, comment: 'manual'),
        _point(3, 0, 0.002, ele: 4),
      ]);
      expect(geometry.retainedIndices, [0, 1, 2, 3]);
      expect(geometry.cumulativeMeters[1], geometry.cumulativeMeters[2]);
      expect(geometry.ascentMeters, 4.0);
      expect(geometry.descentMeters, 1.0);
      expect(geometry.retainedPoints.elementAt(2).comment, 'manual');
      expect(geometry.distanceMeters, closeTo(222.638982, 0.001));
    });

    test('invalid coordinates and nonfinite elevation fail explicitly', () {
      for (final point in [
        _point(0, double.nan, 0),
        _point(0, 0, double.infinity),
        _point(0, -90.00001, 0),
        _point(0, 0, 180.00001),
        _point(0, 0, 0, ele: double.negativeInfinity),
      ]) {
        expect(() => _geometry([point]), throwsArgumentError);
      }
      final outOfRange = _geometry([
        _point(0, 0, 0, ele: -32767.5),
        _point(1, 0, 0.001, ele: 0),
      ]);
      expect(
        outOfRange.issues,
        contains(RouteGeometryIssue.elevationOutOfRange),
      );
      expect(outOfRange.source.points.first.ele, -32767.5);
      expect(outOfRange.requireUsableGeometry, throwsStateError);
    });
  });

  group('Final-interval simplification', () {
    test('locked source indices, cues and symbols survive on a straight line',
        () {
      final points = [
        _point(10, 0, 0),
        _point(11, 0, 0.0001),
        _point(12, 0, 0.0002, name: 'named'),
        _point(13, 0, 0.0003, comment: 'manual'),
        _point(14, 0, 0.0004, description: 'imported'),
        _point(15, 0, 0.0005, symbol: 'flag'),
        _point(16, 0, 0.0006),
        _point(17, 0, 0.0007),
        _point(18, 0, 0.0008),
      ];
      final geometry = _geometry(points, locks: const {16});
      expect(geometry.retainedSourceIndices, [10, 12, 13, 14, 15, 16, 18]);
      expect(geometry.retainedIndices, [0, 2, 3, 4, 5, 6, 8]);
      expect(
        geometry.retainedCumulativeMeters.last,
        geometry.cumulativeMeters.last,
      );
      expect(geometry.source.points.length, points.length);
      expect(geometry.retainedPoints.elementAt(2), same(points[3]));
      expect(() => geometry.retainedIndices.add(9), throwsUnsupportedError);
      expect(
        () => geometry.cumulativeMeters[0] = 42.0,
        throwsUnsupportedError,
      );
      expect(
        () => _geometry(points, locks: const {1}),
        throwsArgumentError,
      );
      _checkIndices(geometry);
    });

    test('short hairpin, near turns and same-metre tips are preserved', () {
      final hairpin = _geometry([
        _point(0, 0, 0),
        _point(1, 0, 0.00002),
        _point(2, 0, 0.000001),
        _point(3, 0, 0.000021),
      ]);
      expect(hairpin.retainedIndices, [0, 1, 2, 3]);
      expect(hairpin.distanceMeters, closeTo(6.56785, 0.002));

      final near = _geometry([
        _point(0, 0, 0),
        _point(1, 0, 0.0001),
        _point(2, 0.000001, 0.0001),
        _point(3, 0.000001, 0.0002),
      ]);
      expect(near.retainedIndices, [0, 1, 2, 3]);
      expect(
        near.cumulativeMeters[1].round(),
        near.cumulativeMeters[2].round(),
      );
      _checkIndices(near);
    });

    test('a collinear overshoot cannot hide behind an infinite line', () {
      final geometry = _geometry([
        _point(0, 0, 0),
        _point(1, 0, 0.002),
        _point(2, 0, 0.0001),
      ]);
      expect(geometry.retainedIndices, [0, 1, 2]);
      expect(geometry.distanceMeters, closeTo(434.146014, 0.002));
      final errors = _sampleErrors(geometry);
      expect(errors.forward, lessThan(0.001));
      expect(errors.reverse, lessThan(0.001));
    });

    test('independent equatorial error table covers both directions and E7',
        () {
      // At the equator these offsets correspond to 0, 2.21149, 4.42297,
      // 4.99796 and 5.08642 m of northing, independently of the service.
      const cases = <({double offset, bool shortcut})>[
        (offset: 0.0, shortcut: true),
        (offset: 0.0000200, shortcut: true),
        (offset: 0.0000400, shortcut: true),
        (offset: 0.0000452, shortcut: false),
        (offset: 0.0000460, shortcut: false),
      ];

      for (final sample in cases) {
        final geometry = _geometry([
          _point(0, 0.000000049, 0.000000049),
          _point(1, sample.offset + 0.000000049, 0.002000049),
          _point(2, 0.000000049, 0.004000049),
        ]);
        expect(
          geometry.retainedIndices,
          sample.shortcut ? [0, 2] : [0, 1, 2],
          reason: 'offset=${sample.offset}',
        );
        final errors = _sampleErrors(geometry);
        expect(errors.forward, lessThanOrEqualTo(5.0));
        expect(errors.reverse, lessThanOrEqualTo(5.0));
        if (sample.shortcut) {
          final expected = (sample.offset + 0.000000049) * 110574.27582159436;
          expect(errors.forward, closeTo(expected, 0.01));
          expect(errors.forward, lessThanOrEqualTo(geometry.maxErrorBoundMeters));
          expect(errors.reverse, lessThanOrEqualTo(geometry.maxErrorBoundMeters));
        }
        _checkIndices(geometry);
      }
    });

    test('every retained edge uses the corresponding source interval', () {
      final geometry = _geometry([
        _point(0, 0, 0),
        _point(1, 0.00002, 0.001),
        _point(2, 0, 0.002),
        _point(3, -0.00002, 0.003),
        _point(4, 0, 0.004),
        _point(5, 0.00002, 0.005),
        _point(6, 0, 0.006),
      ], locks: const {2, 4});
      expect(geometry.retainedIndices, [0, 2, 4, 6]);
      expect(geometry.intervalErrorBoundsMeters.length, 3);
      final errors = _sampleErrors(geometry);
      expect(errors.forward, closeTo(2.211486, 0.01));
      expect(errors.reverse, closeTo(2.211486, 0.01));
      expect(errors.forward, lessThanOrEqualTo(5.0));
      expect(errors.reverse, lessThanOrEqualTo(5.0));
      expect(geometry.distanceMeters, greaterThan(667.916));
      expect(
        geometry.retainedCumulativeMeters.elementAt(1),
        geometry.cumulativeMeters[2],
      );
      _checkIndices(geometry);
    });

    test('a closed segment never gains a synthetic closing edge', () {
      final geometry = _geometry([
        _point(0, 0, 0),
        _point(1, 0, 0.001),
        _point(2, 0.001, 0.001),
        _point(3, 0.001, 0),
        _point(4, 0, 0),
      ]);
      expect(geometry.retainedIndices, [0, 1, 2, 3, 4]);
      expect(geometry.distanceMeters, closeTo(443.787533, 0.01));
      final errors = _sampleErrors(geometry);
      expect(errors.forward, lessThan(0.001));
      expect(errors.reverse, lessThan(0.001));
    });
  });

  group('Bounded large inputs and device point budget', () {
    test('200000 original points retain full cumulative geometry', () {
      const count = 200000;
      final source = _segment(
        Iterable<GpxPoint>.generate(
          count,
          (i) => _point(i, 0, i * 0.00001),
        ),
      );
      final geometry = SegmentGeometry.fromSegment(
        source,
        lockedSourceIndices: const {12345, 100000, 199998},
      );

      expect(geometry.source, same(source));
      expect(geometry.source.points.length, count);
      expect(geometry.cumulativeMeters.length, count);
      expect(geometry.retainedIndices.first, 0);
      expect(geometry.retainedIndices.last, count - 1);
      expect(geometry.retainedIndices, containsAll([12345, 100000, 199998]));
      expect(geometry.retainedIndices.length, lessThan(50000));
      expect(geometry.distanceMeters, closeTo(222637.868392, 0.05));
      expect(geometry.cumulativeMeters[100000], closeTo(111319.490793, 0.03));
      expect(geometry.maxErrorBoundMeters, lessThanOrEqualTo(5.0));
      expect(geometry.meetsGeometryRequirements, isTrue);
      geometry.requireUsableGeometry();
    });

    test('50000 is allowed and 50001 mandatory points are never truncated',
        () {
      SegmentGeometry build(int count) {
        return _geometry(
          Iterable<GpxPoint>.generate(
            count,
            (i) => _point(i, 0, i * 0.00001, comment: 'keep'),
          ),
        );
      }

      final exact = build(50000);
      expect(exact.retainedIndices.length, 50000);
      expect(exact.exceedsEtrPointLimit, isFalse);
      expect(exact.meetsGeometryRequirements, isTrue);
      exact.requireUsableGeometry();

      final excess = build(50001);
      expect(excess.source.points.length, 50001);
      expect(excess.retainedIndices.length, 50001);
      expect(excess.retainedIndices.last, 50000);
      expect(excess.retainedPoints.last.comment, 'keep');
      expect(excess.exceedsEtrPointLimit, isTrue);
      expect(excess.issues, contains(RouteGeometryIssue.tooManyPoints));
      expect(excess.meetsGeometryRequirements, isFalse);
      expect(excess.requireUsableGeometry, throwsStateError);
      expect(excess.distanceMeters, closeTo(55659.745397, 0.03));
    });

    test('adversarial reversals require no recursive subdivision', () {
      const count = 60001;
      final geometry = _geometry(
        Iterable<GpxPoint>.generate(
          count,
          (i) => _point(i, 0, i.isEven ? 0.0 : 0.00001),
        ),
      );
      expect(geometry.retainedIndices.length, count);
      expect(geometry.retainedIndices.last, count - 1);
      expect(geometry.issues, contains(RouteGeometryIssue.tooManyPoints));
      expect(geometry.distanceMeters, closeTo(66791.694476, 0.03));
      expect(geometry.maxErrorBoundMeters, 0.0);
    });
  });
}
