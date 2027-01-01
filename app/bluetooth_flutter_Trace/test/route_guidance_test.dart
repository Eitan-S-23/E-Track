import 'dart:convert';

import 'package:ble_monitor/models/gpx_document.dart';
import 'package:ble_monitor/models/gpx_original.dart';
import 'package:ble_monitor/services/gpx_parser.dart';
import 'package:ble_monitor/services/route_geometry.dart';
import 'package:ble_monitor/services/route_guidance.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

typedef _Input = ({RouteGeometry geometry, String digest});

Future<_Input> _parse(String body) async {
  final bytes = utf8.encode(
    '<gpx xmlns="http://www.topografix.com/GPX/1/1" '
    'version="1.1" creator="guidance">$body</gpx>',
  );
  final document = await GpxParser.parse(Stream.value(bytes));
  return (
    geometry: RouteGeometry.fromDocument(document),
    digest: sha256.convert(bytes).toString(),
  );
}

RouteVersion _select(
  _Input input, {
  int index = 0,
  RouteSegmentKind kind = RouteSegmentKind.track,
}) =>
    RouteVersion.fromGeometry(
      input.geometry,
      blobSha256: input.digest,
      kind: kind,
      segmentIndex: index,
    );

Future<RouteVersion> _track(String points) async =>
    _select(await _parse('<trk><trkseg>$points</trkseg></trk>'));

// Model-only fixtures for numerical and size boundaries. One degree of
// equatorial longitude is pi * 6378137 / 180 metres, independent of B2.1.
GpxPoint _point(int index, num meters, [double? elevation]) => GpxPoint(
      sourceIndex: index,
      pointSeq: index + 1,
      lat: 0,
      lon: meters / 111319.49079327357,
      ele: elevation,
      srcFixSeq: null,
      utcMs: null,
      name: null,
      comment: null,
      description: null,
      symbol: null,
      rawTimes: const [],
      rawUtcFlags: const [],
    );

RouteVersion _fixture(
  Iterable<GpxPoint> points, {
  Set<int> locks = const {},
}) {
  final segment = GpxSegment(segmentIndex: 0, name: null, points: points);
  final n = segment.points.length;
  final document = GpxDocument(
    version: '1.1',
    creator: 'model-fixture',
    byteLength: 128 + 64 * n,
    hasUtf8Bom: false,
    crlfCount: 0,
    counts: GpxCounts(rawPoints: n, validPoints: n, maxDepth: 5),
    trackPointCount: n,
    trustedPointCount: 0,
    recorderHeader: null,
    hasRecorderV2Markers: false,
    timeBaseStatus: GpxTimeBaseStatus.unknown,
    utcCoverage: null,
    warnings: const [],
    tracks: [GpxTrack(trackIndex: 0, name: null, segments: [segment])],
    routes: const [],
    waypoints: const [],
  );
  return _select((
    geometry: RouteGeometry.fromDocument(document, lockedSourceIndices: locks),
    digest: '0' * 64,
  ));
}

// Tables below are hand-calculated. No geometry or reverse method produces
// expected values. Columns: source, retained index, metres, type, signed yaw.
List<(int, int, int, int, int)> _rows(RouteGuidance guidance) {
  final rows = <(int, int, int, int, int)>[];
  var next = 0;
  for (var i = 0; i < guidance.points.length; i++) {
    final p = guidance.points[i];
    if (p.cueIndex == 0xffff) continue;
    expect(p.cueIndex, next);
    final cue = guidance.cues[next++];
    expect(cue.pointIndex, i);
    expect(cue.distM, p.distM);
    rows.add((p.source.sourceIndex, i, cue.distM, cue.turn.code, cue.angleDeg));
  }
  expect(next, guidance.cues.length);
  return rows;
}

List<(int, int, int, int, int, int)> _slopes(RouteGuidance g) => [
      for (final c in g.climbs)
        (
          c.startDistM,
          c.endDistM,
          c.gainM,
          c.avgGradePermille,
          c.maxGradePermille,
          c.category,
        ),
    ];

Matcher _state(String reason) => throwsA(
      isA<StateError>().having((e) => e.message, 'reason', contains(reason)),
    );

void main() {
  group('Directed segment truth tables', () {
    test('unequal legs, point references and quantized ascent both ways',
        () async {
      final initial = await _track(
        '<trkpt lat="0" lon="0"><ele>100</ele></trkpt>'
        '<trkpt lat="0" lon="0.001"><ele>110</ele></trkpt>'
        '<trkpt lat="0.002" lon="0.001"><ele>130</ele></trkpt>'
        '<trkpt lat="0.002" lon="-0.002"><ele>110</ele></trkpt>',
      );
      // East 111.31949, north 221.14855, west 333.95847. Two lefts.
      // At the summit the 25 m arms read 127.739 and 128.503 m:
      // (127.739 + 260 + 128.503) / 4 -> 129. Raw ascent remains 30.
      final out = initial.guidance();
      expect(out.points.map((p) => p.distM), [0, 111, 332, 666]);
      expect(out.points.map((p) => p.eleM), [100, 110, 129, 110]);
      expect(_rows(out), [(1, 1, 111, 2, -90), (2, 2, 332, 2, -90)]);
      expect((out.totalGainM, out.totalLossM), (29, 19));
      expect(_slopes(out), [(0, 332, 29, 87, 90, 0)]);
      expect(out.geometry.ascentMeters, 30);
      expect(out.points.last.lonE7, -20000);
      expect(out.points.last.latE7, 20000);
      expect(out.profile.length, 28);

      // West-to-east 333.95847 then south 221.14855 then west 111.31949.
      final back = initial.reverse().guidance();
      expect(back.points.map((p) => p.distM), [0, 334, 555, 666]);
      expect(back.points.map((p) => p.eleM), [110, 129, 110, 100]);
      expect(_rows(back), [(2, 1, 334, 3, 90), (1, 2, 555, 3, 90)]);
      expect((back.totalGainM, back.totalLossM), (19, 29));
      expect(_slopes(back), [(0, 334, 19, 57, 57, 0)]);
      expect(back.points.map((p) => p.source.sourceIndex), [3, 2, 1, 0]);
      expect(initial.geometry.source.points[2].ele, 130);
      for (final cue in [...out.cues, ...back.cues]) {
        expect(cue.source, RouteCueSource.geometry);
        expect(cue.name, isNull);
        expect(cue.flags, 0);
      }
    });

    test('two distinct bends at metre 11, not a distance-keyed merge',
        () async {
      final v = await _track(
        '<trkpt lat="0" lon="0"/>'
        '<trkpt lat="0" lon="0.0001"/>'
        '<trkpt lat="0.000001" lon="0.0001"/>'
        '<trkpt lat="0.000001" lon="0.0002"/>',
      );
      // 11.132 m east, 0.111 m north, 11.132 m east.
      final out = v.guidance();
      final back = v.reverse().guidance();
      expect(_rows(out), [(1, 1, 11, 2, -90), (2, 2, 11, 3, 90)]);
      expect(_rows(back), [(2, 1, 11, 2, -90), (1, 2, 11, 3, 90)]);
      expect(out.points.map((p) => p.cueIndex), [65535, 0, 1, 65535]);
      expect(out.totalDistM, 22);
      expect(out.points.map((p) => p.eleM), [null, null, null, null]);
      expect(out.profile, isEmpty);
      expect(out.profileStepM, 0);
      expect(out.climbs, isEmpty);
      expect(back.climbs, isEmpty);
      expect((out.totalGainM, out.totalLossM), (0, 0));
    });

    test('reverse subtracts unrounded distances before quantization', () {
      final points = [_point(0, 0), _point(1, 10.4), _point(2, 20.6)];
      final v = _fixture(points, locks: {1});
      expect(v.guidance().points.map((p) => p.distM), [0, 10, 21]);
      // 20.6 - 10.4 = 10.2, not 21 - 10.
      expect(v.reverse().guidance().points.map((p) => p.distM), [0, 10, 21]);
    });

    test('an imported instruction does not suppress the next same-metre bend',
        () async {
      final v = await _track(
        '<trkpt lat="0" lon="0"/>'
        '<trkpt lat="0" lon="0.0001"><cmt>\u5de6\u8f6c</cmt></trkpt>'
        '<trkpt lat="0.000001" lon="0.0001"><name>Exit 2?</name></trkpt>'
        '<trkpt lat="0.000001" lon="0.0002"/>',
      );
      final out = v.guidance();
      final back = v.reverse().guidance();
      expect(_rows(out), [(1, 1, 11, 2, -90), (2, 2, 11, 3, 90)]);
      expect(_rows(back), [(2, 1, 11, 2, -90), (1, 2, 11, 3, 90)]);
      expect(out.cues.first.source, RouteCueSource.comment);
      expect(out.cues.last.source, RouteCueSource.geometry);
      expect(back.cues.last.source, RouteCueSource.comment);
      expect(out.cues.map((c) => c.name), [null, null]);
      expect(back.cues.map((c) => c.flags), [0, 0]);
    });

    test('stopped hairpin and immediate second U-turn survive reversal', () {
      final v = _fixture([
        _point(0, 0),
        _point(1, 4),
        _point(2, 4),
        _point(3, 1),
        _point(4, 5),
      ]);
      expect(_rows(v.guidance()), [(1, 1, 4, 6, -180), (3, 3, 7, 6, -180)]);
      expect(_rows(v.reverse().guidance()), [
        (3, 1, 4, 6, 180),
        (1, 3, 7, 6, 180),
      ]);
      final hint = v.manual(v.geometry.source.points[2], RouteTurn.uTurn);
      final edited = v.edit(add: [hint]).guidance();
      expect(_rows(edited), [(2, 2, 4, 6, -180), (3, 3, 7, 6, -180)]);
    });

    test('a rounded hairpin made of sub-threshold legs has one apex',
        () async {
      // Symmetric east/north/west arc: each corner is only 14 to 28
      // degrees. Five incoming legs total about 21.60 m, one left U-turn.
      final v = await _track(
        '<trkpt lat="0" lon="-0.00004"/>'
        '<trkpt lat="0" lon="0"/>'
        '<trkpt lat="0.00001" lon="0.00004"/>'
        '<trkpt lat="0.00003" lon="0.00007"/>'
        '<trkpt lat="0.00006" lon="0.00009"/>'
        '<trkpt lat="0.00010" lon="0.00010"/>'
        '<trkpt lat="0.00014" lon="0.00009"/>'
        '<trkpt lat="0.00017" lon="0.00007"/>'
        '<trkpt lat="0.00019" lon="0.00004"/>'
        '<trkpt lat="0.00020" lon="0"/>'
        '<trkpt lat="0.00020" lon="-0.00004"/>',
      );
      expect(_rows(v.guidance()), [(5, 5, 22, 6, -180)]);
      expect(_rows(v.reverse().guidance()), [(5, 5, 22, 6, 180)]);
      final hint = v.manual(v.geometry.source.points[5], RouteTurn.uTurn);
      final explicit = v.edit(add: [hint]).guidance();
      expect(explicit.cues.single.source, RouteCueSource.manual);
      expect(_rows(explicit), [(5, 5, 22, 6, -180)]);
    });

    test('dateline follows the short east leg, sharp bend is signed',
        () async {
      final v = await _track(
        '<trkpt lat="0" lon="179.999"/>'
        '<trkpt lat="0" lon="-179.999"/>'
        '<trkpt lat="0.001" lon="-179.999"/>',
      );
      expect(_rows(v.guidance()), [(1, 1, 223, 2, -90)]);
      expect(_rows(v.reverse().guidance()), [(1, 1, 111, 3, 90)]);
      expect(v.guidance().totalDistM, 333);
      final sharp = await _track(
        '<trkpt lat="0" lon="0"/>'
        '<trkpt lat="0" lon="0.001"/>'
        '<trkpt lat="0.001" lon="0"/>',
      );
      expect(_rows(sharp.guidance()), [(1, 1, 111, 4, -135)]);
      expect(_rows(sharp.reverse().guidance()), [(1, 1, 157, 5, 135)]);
    });
  });

  group('Ownership and edits', () {
    const body = '<wpt lat="0" lon="0.001"><sym>LEFT</sym></wpt>'
        '<rte><rtept lat="0" lon="0"/>'
        '<rtept lat="0" lon="0.001"><name>Gate</name>'
        '<sym>TURN RIGHT</sym></rtept><rtept lat="0.001" lon="0.001"/></rte>'
        '<trk><trkseg><trkpt lat="0" lon="0"/>'
        '<trkpt lat="0" lon="0.001"><name>Left Bank</name>'
        '<cmt>Right after Exit 2</cmt><sym>Flag</sym></trkpt>'
        '<trkpt lat="0" lon="0.002"/></trkseg><trkseg/><trkseg>'
        '<trkpt lat="1" lon="1"/></trkseg></trk>'
        '<trk><trkseg><trkpt lat="0" lon="10"><ele>500</ele></trkpt>'
        '<trkpt lat="0" lon="10.001"><ele>505</ele></trkpt></trkseg></trk>';

    test('namespace, segment gaps and exact cues, no waypoint projection',
        () async {
      final input = await _parse(body);
      final doc = input.geometry.document;
      final track = _select(input);
      final route = _select(input, kind: RouteSegmentKind.route);
      final other = _select(input, index: 3);
      expect(track.segmentRef, (trackIndex: 0, segmentIndex: 0));
      expect(route.segmentRef, (trackIndex: null, segmentIndex: 0));
      expect(other.segmentRef, (trackIndex: 1, segmentIndex: 3));
      expect(track.geometry.source, same(doc.segments.first));
      expect(route.geometry.source, same(doc.routes.single));
      expect(track.blobSha256, input.digest);
      expect(track.hints, isEmpty);
      expect(track.guidance().cues, isEmpty);
      expect(track.guidance().totalDistM, 223);
      expect(other.guidance().points.first.distM, 0);
      expect(other.guidance().totalDistM, 111);
      expect(other.guidance().totalGainM, 5);
      expect(() => _select(input, index: 1), _state('emptySegment'));
      expect(() => _select(input, index: 2), _state('singlePoint'));
      expect(() => _select(input, index: 4), throwsRangeError);
      expect(() => _select((geometry: input.geometry, digest: 'preview')),
          throwsArgumentError);

      // The point's typed right wins over a geometric left. No angle is
      // supplied and the opposite measured angle must not be borrowed.
      final cue = route.guidance().cues.single;
      expect(_rows(route.guidance()), [(2, 1, 111, 3, 0)]);
      expect(cue.source, RouteCueSource.symbol);
      expect(cue.hint!.point, same(doc.routes.single.points[1]));
      expect(cue.name, 'Gate');
      expect(cue.flags, 0);
      expect(route.guidance().stringBytes, 21);
      expect(_rows(route.reverse().guidance()), [(2, 1, 111, 2, 0)]);
      expect(doc.coordSystem, isNull);
      expect(doc.coordBasis, isNull);
    });

    test('rejects foreign objects, stale edits and invalid manual angles',
        () async {
      final input = await _parse(body);
      final track = _select(input);
      final doc = input.geometry.document;
      final copy = await _parse(body);
      for (final point in [
        doc.waypoints.first,
        doc.routes.first.points[1],
        doc.segments.last.points.first,
        copy.geometry.trackSegments.first.source.points[1],
      ]) {
        expect(() => track.manual(point, RouteTurn.left), throwsArgumentError);
      }
      final at = track.geometry.source.points[1];
      final hint = track.manual(at, RouteTurn.left);
      expect(() => track.reverse().edit(add: [hint]), throwsArgumentError);
      expect(() => track.edit(remove: [hint]), throwsArgumentError);
      expect(() => _select(input).edit(add: [hint]), throwsArgumentError);
      expect(() => track.manual(at, RouteTurn.left, angleDeg: 60),
          throwsArgumentError);
      expect(() => track.manual(at, RouteTurn.uTurn, angleDeg: -181),
          throwsArgumentError);
      expect(() => track.manual(at, RouteTurn.uTurn, angleDeg: 181),
          throwsArgumentError);
    });

    test('new identity per edit, immutable history, lock and re-certify', () {
      final points = List.generate(7, (i) => _point(i, i * 10));
      final original = _fixture(points, locks: {4});
      expect(original.geometry.retainedIndices, [0, 4, 6]);
      final added = original.manual(
        points[2],
        RouteTurn.sharpLeft,
        angleDeg: -130,
        name: 'A',
        roundabout: true,
      );
      final input = [added];
      final edit = original.edit(add: input);
      input.clear();
      final out = edit.guidance();
      final reversed = edit.reverse();
      final back = reversed.guidance();
      expect(original.parentUid, isNull);
      expect(original.version, 1);
      expect(original.hints, isEmpty);
      expect(original.guidance().cues, isEmpty);
      expect(edit.parentUid, original.routeUid);
      expect(reversed.parentUid, edit.routeUid);
      expect((edit.version, reversed.version), (2, 3));
      expect(
        {original.routeUid, edit.routeUid, reversed.routeUid},
        hasLength(3),
      );
      expect(original.reverse().routeUid, isNot(original.reverse().routeUid));
      expect(reversed.blobSha256, original.blobSha256);
      expect(reversed.segmentRef, original.segmentRef);
      expect(reversed.geometry.source, same(original.geometry.source));
      expect(out.geometry.retainedIndices, [0, 2, 4, 6]);
      expect(out.geometry.maxErrorBoundMeters, lessThanOrEqualTo(5));
      expect(out.points[1].source, same(added.point));
      expect(_rows(out), [(2, 1, 20, 4, -130)]);
      expect(_rows(back), [(2, 2, 40, 5, 130)]);
      expect(back.cues.single.name, 'A');
      expect(back.cues.single.flags, 3);
      expect(back.cues.single.source, RouteCueSource.manual);

      final replace = reversed.manual(points[2], RouteTurn.right, angleDeg: 68);
      final newer = reversed.edit(remove: [added], add: [replace]);
      expect(_rows(newer.guidance()), [(2, 2, 40, 3, 68)]);
      expect(_rows(newer.reverse().guidance()), [(2, 1, 20, 2, -68)]);
      expect(newer.edit(remove: [replace]).guidance().cues, isEmpty);
      expect(_rows(edit.guidance()), [(2, 1, 20, 4, -130)]);
      expect(original.geometry.retainedIndices, [0, 4, 6]);
      expect(edit.hints.clear, throwsUnsupportedError);
      expect(out.points.clear, throwsUnsupportedError);
      expect(out.cues.clear, throwsUnsupportedError);
      expect(out.climbs.clear, throwsUnsupportedError);
      expect(out.profile.clear, throwsUnsupportedError);
    });

    test('all alternatives at each conflict survive until explicit removal',
        () async {
      final v = await _track(
        '<trkpt lat="0" lon="0"/>'
        '<trkpt lat="0" lon="0.001"><cmt>LEFT</cmt><sym>RIGHT</sym></trkpt>'
        '<trkpt lat="0.001" lon="0.001"><desc>STRAIGHT</desc></trkpt>'
        '<trkpt lat="0.001" lon="0.002"/>',
      );
      final at = v.geometry.source.points;
      final manual = v.manual(at[1], RouteTurn.sharpLeft, angleDeg: -140);
      final sameType = v.manual(at[2], RouteTurn.straight);
      final conflict = v.edit(add: [manual, sameType]);
      for (final current in [conflict, conflict.reverse()]) {
        try {
          current.guidance();
          fail('same-point alternatives cannot be compiled');
        } on RouteCueConflict catch (error) {
          expect(error.conflicts.keys, [1, 2]);
          expect(error.conflicts[1], [v.hints[0], v.hints[1], manual]);
          expect(error.conflicts[2], [v.hints[2], sameType]);
          expect(error.conflicts.clear, throwsUnsupportedError);
          expect(error.conflicts[1]!.clear, throwsUnsupportedError);
        }
      }
      final resolved = conflict.edit(remove: [
        v.hints[0],
        v.hints[1],
        sameType,
      ]);
      expect(_rows(resolved.guidance()), [
        (1, 1, 111, 4, -140),
        (2, 2, 222, 1, 0),
      ]);
      expect(resolved.guidance().cues.last.source, RouteCueSource.description);
      expect(resolved.edit(remove: [manual]).guidance().cues.first.source,
          RouteCueSource.geometry);
      expect(v.guidance, throwsA(isA<RouteCueConflict>()));
    });

    test('removing one occurrence must not drop two identical edits', () {
      final v = _fixture([_point(0, 0), _point(1, 20)]);
      final hint = v.manual(v.geometry.source.points.first, RouteTurn.straight);
      final duplicate = v.edit(add: [hint, hint]);
      expect(duplicate.guidance, throwsA(isA<RouteCueConflict>()));
      final resolved = duplicate.edit(remove: [hint]);
      expect(resolved.hints, [hint]);
      expect(resolved.guidance().cues.single.hint, same(hint));
      expect(duplicate.edit(remove: [hint, hint]).hints, isEmpty);
      expect(() => resolved.edit(remove: [hint, hint]), throwsArgumentError);
    });

    test('authored finish only at destination; no stale name on reversal',
        () async {
      final v = await _track(
        '<trkpt lat="0" lon="0"/>'
        '<trkpt lat="0" lon="0.001"><name>Depot</name>'
        '<sym>FINISH</sym></trkpt>',
      );
      expect(_rows(v.guidance()), [(1, 1, 111, 7, 0)]);
      expect(v.guidance().cues.single.name, 'Depot');
      final back = v.reverse().guidance();
      expect(_rows(back), [(0, 1, 111, 7, 0)]);
      expect(back.cues.single.name, isNull);
      expect(back.cues.single.rebasedFinish, isTrue);
      expect(back.cues.single.hint, same(v.hints.single));
      expect(back.version.reverse().guidance().cues.single.name, 'Depot');
      final start = v.geometry.source.points.first;
      final atStart = v.edit(add: [v.manual(start, RouteTurn.straight)]);
      expect(atStart.reverse().guidance, throwsA(isA<RouteCueConflict>()));
      final bad = v.edit(add: [v.manual(start, RouteTurn.finish)]);
      expect(bad.guidance, _state('FINISH'));
    });
  });

  group('Distance smoothing and stored-height tables', () {
    test('irregular spacing: arms at 25 and 75 m, not adjacent ordinals', () {
      // Raw (0,0) (50,48) (150,0). At x=50, arm heights are 24 and
      // 36: (24 + 2*48 + 36)/4 = 39, not the index-based result of 24.
      final sparse = _fixture([
        _point(0, 0, 0),
        _point(1, 50, 48),
        _point(2, 150, 0),
      ]);
      final dense = _fixture([
        _point(0, 0, 0),
        _point(1, 10, 9.6),
        _point(2, 50, 48),
        _point(3, 75, 36),
        _point(4, 100, 24),
        _point(5, 150, 0),
      ]);
      for (final version in [sparse, dense]) {
        final out = version.guidance();
        expect(out.points.map((p) => p.eleM), [0, 39, 0]);
        expect(out.points[1].source.ele, 48);
        expect(out.profileStepM, 25);
        expect(out.profile, [0, 20, 39, 29, 20, 10, 0]);
        expect(_slopes(out), [(0, 50, 39, 780, 780, 0)]);
        final back = version.reverse().guidance();
        expect(back.profile, [0, 10, 20, 29, 39, 20, 0]);
        expect(_slopes(back), [(0, 100, 39, 390, 390, 0)]);
        expect((back.totalGainM, back.totalLossM), (39, 39));
      }
    });

    test('missing heights break all metrics, negative half rounds away', () {
      final v = _fixture([
        _point(0, 0, -2.5),
        _point(1, 50, -1.5),
        _point(2, 100),
        _point(3, 150, 470),
        _point(4, 200, 460),
      ]);
      final out = v.guidance();
      final back = v.reverse().guidance();
      expect(out.points.map((p) => p.eleM), [-3, -2, null, 470, 460]);
      expect(out.profile, [-3, -3, -2, null, null, null, 470, 465, 460]);
      expect(back.profile, [460, 465, 470, null, null, null, -2, -3, -3]);
      expect((out.totalGainM, out.totalLossM), (1, 10));
      expect((back.totalGainM, back.totalLossM), (10, 1));
      expect(_slopes(out), [(0, 50, 1, 20, 20, 0)]);
      expect(_slopes(back), [(0, 50, 10, 200, 200, 0)]);
      final isolated = _fixture([
        _point(0, 0),
        _point(1, 1, 100),
        _point(2, 2),
        _point(3, 3, 500),
        _point(4, 4),
      ]).guidance();
      expect(isolated.profile, [null, null]);
      expect(isolated.totalGainM, 0);
      expect(isolated.climbs, isEmpty);
    });

    test('same-metre fixes contribute to gain, never divide by zero', () {
      final v = _fixture([
        _point(0, 0, 1),
        _point(1, 0, 4),
        _point(2, 25),
        _point(3, 25, 100),
        _point(4, 50, 103),
        _point(5, 50, 110),
      ]);
      final at = v.geometry.source.points;
      final pair = v.edit(add: [
        v.manual(at[0], RouteTurn.straight),
        v.manual(at[1], RouteTurn.right),
      ]);
      final out = pair.guidance();
      final back = pair.reverse().guidance();
      expect(_rows(out), [(0, 0, 0, 1, 0), (1, 1, 0, 3, 0)]);
      expect(_rows(back), [(1, 4, 50, 2, 0), (0, 5, 50, 1, 0)]);
      expect(out.points.map((p) => p.distM), [0, 0, 25, 25, 50, 50]);
      expect((out.totalGainM, out.totalLossM), (13, 0));
      expect((back.totalGainM, back.totalLossM), (0, 13));
      expect(_slopes(out), [(25, 50, 3, 120, 120, 0)]);
      expect(back.climbs, isEmpty);
      // At the internal exact metre, take the first point in travel order.
      expect(out.profile, [1, null, 110]);
      expect(back.profile, [110, 100, 1]);
      final short = _fixture([_point(0, 0, 4), _point(1, 0.2, 5)]).guidance();
      expect(short.totalDistM, 0);
      expect(short.totalGainM, 1);
      expect(short.profile, isEmpty);
      expect(short.climbs, isEmpty);
    });

    test('a climb may include a flat but never cross a descent', () {
      // Each arm is 1/4 of a 100 m edge. The two plateau ends stay
      // at 10 m after rounding, the next peak moves from 16 to 15.
      final v = _fixture([
        _point(0, 0, 6),
        _point(1, 100, 10),
        _point(2, 200, 10),
        _point(3, 300, 16),
        _point(4, 400, 12),
        _point(5, 500, 18),
      ]);
      final g = v.guidance();
      expect(g.points.map((p) => p.eleM), [6, 10, 10, 15, 13, 18]);
      expect(_slopes(g), [(0, 300, 9, 30, 50, 0), (400, 500, 5, 50, 50, 0)]);
      expect(_slopes(v.reverse().guidance()), [(100, 200, 2, 20, 20, 0)]);
    });
  });

  group('ETR limits and complexity', () {
    test('strict UTF-8 cue names, no implicit trimming or substitution', () {
      final points = [_point(0, 0), _point(1, 20)];
      final v = _fixture(points);
      RouteGuidance named(String? name) => v.edit(add: [
            v.manual(points.first, RouteTurn.straight, name: name),
          ]).guidance();

      final exact = '${'\u8def' * 10}A';
      expect(named(exact).stringBytes, 48);
      expect(named(exact).cues.single.name, exact);
      expect(named(null).stringBytes, 16);
      for (final name in ['', 'a\x00b', '\ud800', '\udfff', '${exact}B']) {
        expect(() => named(name), _state('cue name'));
      }
    });

    test('65535 string bytes fit, one more cannot drop a manual cue', () {
      final points = List.generate(2048, (i) => _point(i, i));
      final v = _fixture(points);
      RouteVersion batch(int lastLength) => v.edit(add: [
            for (final point in points)
              v.manual(
                point,
                RouteTurn.straight,
                name: 'a' * (point == points.last ? lastLength : 31),
              ),
          ]);
      // 16 + 2047 * 32 + 15 = 65535, no deduplication of repeated names.
      final exact = batch(14).guidance();
      expect(exact.stringBytes, 65535);
      expect(exact.cues, hasLength(2048));
      expect(batch(15).guidance, _state('string table'));
    });

    test('4095 turns fit, neither manual nor geometric overflow truncates', () {
      RouteVersion zigzag(int count) => _fixture(
            Iterable.generate(count, (i) => _point(i, i.isEven ? 0 : 5)),
          );
      final exact = zigzag(4097);
      final output = exact.guidance();
      expect(output.cues, hasLength(4095));
      expect(output.cues.last.pointIndex, 4095);
      expect(output.points[4095].cueIndex, 4094);
      expect(output.points.last.cueIndex, 0xffff);
      final added = exact.manual(
        exact.geometry.source.points.last,
        RouteTurn.finish,
      );
      expect(exact.edit(add: [added]).guidance, _state('cue count'));
      expect(zigzag(4098).guidance, _state('cue count'));
      expect(zigzag(4098).reverse().guidance, _state('cue count'));
      final straight = _fixture(Iterable.generate(4096, (i) => _point(i, i)));
      final edits = [
        for (final p in straight.geometry.source.points)
          straight.manual(p, RouteTurn.straight),
      ];
      expect(() => straight.edit(add: edits).guidance(), _state('cue count'));
    });

    test('256 climbs fit; 257, grade overflow and profile overflow fail', () {
      RouteVersion hills(int n) => _fixture(
            Iterable.generate(
              n * 2,
              (i) => _point(i, i * 100, i.isEven ? 0.0 : 10.0),
            ),
          );
      final exact = hills(256).guidance();
      expect(exact.climbs, hasLength(256));
      expect(exact.climbs.last.endDistM, 51100);
      expect(exact.profileStepM, 50);
      expect(exact.profile, hasLength(1023));
      expect(hills(257).guidance, _state('climb count'));
      final steep = _fixture([_point(0, 0, 0), _point(1, 1, 33)]);
      expect(steep.guidance, _state('grade'));
      // Four 17,000 km legs exceed 1023 * 65535 m, but fit in uint32.
      final long = _fixture(
        Iterable.generate(5, (i) => _point(i, i.isEven ? 0 : 17000000, 0)),
      );
      expect(long.guidance, _state('profile step'));
    });

    test('maximum profile fits; one extra metre cannot use a larger step', () {
      RouteVersion spans(int extra) => _fixture([
            _point(0, 0, 0),
            _point(1, 17000000, 0),
            _point(2, 0, 0),
            _point(3, 17000000, 0),
            _point(4, 68000000 - 1023 * 65535 - extra, 0),
          ]);
      final exact = spans(0).guidance();
      expect(exact.totalDistM, 1023 * 65535);
      expect(exact.profileStepM, 65535);
      expect(exact.profile, hasLength(1024));
      expect(spans(1).guidance, _state('profile step'));
    });

    test('50000 retained fit; a new lock at 50001 is not ignored', () {
      final points = List.generate(50001, (i) => _point(i, i));
      final v = _fixture(points, locks: {
        for (var i = 0; i < points.length; i++)
          if (i != 1) i,
      });
      final exact = v.guidance();
      expect(exact.points, hasLength(50000));
      expect(exact.points.last.source, same(points.last));
      final edit = v.edit(add: [v.manual(points[1], RouteTurn.straight)]);
      expect(edit.guidance, _state('tooManyPoints'));
      expect(v.geometry.retainedIndices, hasLength(50000));
    });

    test('200000 raw fixes: bounded distance smoothing and retained locks', () {
      final v = _fixture(
        Iterable.generate(200000, (i) => _point(i, i, i / 1000)),
        locks: {12345, 100000},
      );
      final middle = v.geometry.source.points[100001];
      final edited = v.edit(add: [v.manual(middle, RouteTurn.straight)]);
      final back = edited.reverse().guidance();
      expect(back.points.length, lessThan(50000));
      expect(back.points.first.source.sourceIndex, 199999);
      expect(back.points.last.source.sourceIndex, 0);
      expect(
        back.geometry.retainedIndices,
        containsAll([12345, 100000, 100001]),
      );
      expect(back.totalDistM, 199999);
      expect(back.cues.single.distM, 99998);
      expect(back.points[back.cues.single.pointIndex].source, same(middle));
      expect((back.totalGainM, back.totalLossM), (0, 200));
      expect(back.profileStepM, 196);
      expect(back.profile.length, lessThanOrEqualTo(1024));
      expect(back.climbs, isEmpty);
    });

    test('invalid base geometry cannot become guidance', () async {
      expect(
        () => _fixture([_point(0, 0), _point(1, 0)]),
        _state('noMovement'),
      );
      expect(
        () => _fixture([_point(0, 0, -32767.5), _point(1, 50, 5)]),
        _state('elevationOutOfRange'),
      );
      final antipodes = await _parse(
        '<trk><trkseg><trkpt lat="0" lon="0"/>'
        '<trkpt lat="0" lon="180"/></trkseg></trk>',
      );
      expect(() => _select(antipodes), _state('ambiguousDistance'));
    });
  });
}
