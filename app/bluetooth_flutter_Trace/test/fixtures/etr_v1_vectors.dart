import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ble_monitor/models/etr_route.dart';
import 'package:ble_monitor/models/gpx_original.dart';
import 'package:ble_monitor/services/etr_compiler.dart';
import 'package:ble_monitor/services/etr_v1_writer.dart';
import 'package:ble_monitor/services/route_guidance.dart';
import 'package:crypto/crypto.dart';

// A2.2 R2 field recipes, not encoded fixtures. The W3 original input SHA is
// 19c94bfd4a3d19338bf2849657f514cdc6aa4ffc26ababa858094633a58efa8a.
// Keep the expected checksums separate from this encoder input.
const _plain = <String, List<(int, int?)>>{
  'min': [(0, null), (1, null)],
  'zero': [(0, -32767), (0, 32767), (0, -32767)],
  'u32': [(0, null), (4294967295, null)],
  'up': [(0, 100), (50, 101)],
  'down': [(0, 101), (50, 100)],
  'neg': [(0, -100), (50, -101)],
  'back': [(0, -101), (50, -100)],
  'gap': [
    (0, null),
    (0, 10),
    (50, null),
    (50, 20),
    (100, 30),
    (100, 60),
    (150, 70),
    (150, null),
  ],
  'hole': [(0, 2), (50, null), (99, 7)],
  'inside': [(0, null), (1, 0), (2, null)],
  'edge': [(0, 1), (25575, 1)],
  'next': [(0, 1), (25576, 1)],
  'turn': [(0, 0), (0, 0), (25, 2), (25, 2), (50, 4), (75, 6), (100, 8)],
};

const mountain = '\u5c71';
const turnName = '01234567890123456789012345678901234567890123$mountain';
const turnLabel = ' 123456789abcd~';
const turnCueName = '0123456789012345678901234567$mountain';

final vectorNames = List<String>.unmodifiable([
  ..._plain.keys,
  'wide',
  'window',
  'max',
  'leading',
  'unicode',
  'edit',
  'angle180',
]);

RouteClimb climb(
  int start,
  int end, {
  int gain = 1,
  int average = 10,
  int maximum = 1000,
  int category = 0,
}) =>
    (
      startDistM: start,
      endDistM: end,
      gainM: gain,
      avgGradePermille: average,
      maxGradePermille: maximum,
      category: category,
    );

EtrFile writeVector(String key) {
  if (key == 'max') return denseVector();
  if (key == 'window') {
    return EtrV1Writer.encode(
      name: 'A',
      points: [
        for (var i = 0; i < 769; i++)
          EtrPoint(0, 90 * i, i == 256 ? 255 : i, null),
      ],
      cues: [
        for (var i = 224; i <= 256; i++)
          EtrCue(pointIndex: i, type: 1, flags: 1, angleDeg: 0),
      ],
    );
  }
  if (key == 'wide') {
    return EtrV1Writer.encode(
      name: 'A',
      points: const [
        EtrPoint(-900000000, -1800000000, 0, -32767),
        EtrPoint(900000000, 1800000000, 67042305, 32767),
      ],
    );
  }
  final base = switch (key) {
    'leading' || 'unicode' || 'edit' => 'min',
    'angle180' => 'turn',
    _ => key,
  };
  final pairs = _plain[base]!;
  final points = [
    for (var i = 0; i < pairs.length; i++)
      EtrPoint(0, 90 * i, pairs[i].$1, pairs[i].$2),
  ];
  if (base != 'turn') {
    return EtrV1Writer.encode(
      name: key == 'unicode' ? mountain : 'A',
      asciiLabel: switch (key) {
        'leading' => '196',
        'edit' => 'B',
        _ => null,
      },
      points: points,
    );
  }

  return EtrV1Writer.encode(
    name: turnName,
    asciiLabel: turnLabel,
    loop: true,
    points: points,
    cues: [
      const EtrCue(pointIndex: 0, type: 1, flags: 1, angleDeg: 0, name: 'A'),
      const EtrCue(
        pointIndex: 1,
        type: 2,
        flags: 3,
        angleDeg: -90,
        name: turnCueName,
      ),
      const EtrCue(pointIndex: 2, type: 3, angleDeg: 90),
      const EtrCue(pointIndex: 3, type: 4, angleDeg: -150),
      const EtrCue(pointIndex: 4, type: 5, angleDeg: 150),
      EtrCue(pointIndex: 5, type: 6, angleDeg: key == 'turn' ? -180 : 180),
      const EtrCue(pointIndex: 6, type: 7, angleDeg: 0),
    ],
    climbs: [
      climb(0, 50, gain: 4, average: 80, maximum: 80),
      climb(50, 100, gain: 4, average: 80, maximum: 80, category: 5),
    ],
  );
}

EtrFile denseVector({
  int n = 50000,
  int q = 4095,
  int c = 256,
  int k = 1024,
  int tail = 14,
}) =>
    EtrV1Writer.encode(
      name: 'A',
      points: [
        for (var i = 0; i < n - 1; i++)
          EtrPoint(0, 90 * i, i, math.min(c, i ~/ 100)),
        EtrPoint(0, 4511430, 50127, c),
      ],
      cues: [
        for (var i = 0; i < q; i++)
          EtrCue(
            pointIndex: i,
            type: 1,
            flags: 1,
            angleDeg: 0,
            name: switch (i) {
              4094 => 'y' * tail,
              4095 => null,
              _ => 'x' * 15,
            },
          ),
      ],
      climbs: [for (var i = 0; i < c; i++) climb(100 * i, 100 * (i + 1))],
      expectedProfile: (
        stepM: 49,
        samples: [for (var i = 0; i < k; i++) math.min(c, 49 * i ~/ 100)],
      ),
    );

// A distinct business input. The parser must preserve the unselected
// route, waypoint, empty segment and second track without joining them.
const gpxStart = '<gpx xmlns="http://www.topografix.com/GPX/1/1" '
    'version="1.1" creator="W6">';
const rideGpx = '$gpxStart'
    '<wpt lat="0" lon="0.001"><sym>RIGHT</sym></wpt>'
    '<rte><rtept lat="20" lon="10"/><rtept lat="21" lon="10"/></rte>'
    '<trk><trkseg/>'
    '<trkseg>'
    '<trkpt lat="0" lon="0"><ele>100</ele></trkpt>'
    '<trkpt lat="0" lon="0.001"><ele>110</ele>'
    '<name>Gate</name><sym>LEFT</sym></trkpt>'
    '<trkpt lat="0.000001" lon="0.001"><ele>110</ele></trkpt>'
    '<trkpt lat="0.000001" lon="0.002"><ele>130</ele></trkpt>'
    '<trkpt lat="0.000001" lon="0.003"/>'
    '<trkpt lat="0.000001" lon="0.004"><ele>40</ele></trkpt>'
    '<trkpt lat="0.000001" lon="0.005"><ele>20</ele></trkpt>'
    '</trkseg></trk>'
    '<trk><trkseg><trkpt lat="10" lon="20"/>'
    '<trkpt lat="10" lon="20.001"/></trkseg></trk></gpx>';

GpxOriginal original(
  Uint8List bytes, {
  GpxOrigin? origin,
  String? digest,
  String? key,
  int? length,
}) {
  final source = origin ?? GpxOrigin.ephemeral('android', 'ride.gpx', 'share');
  final sha = digest ?? sha256.convert(bytes).toString();
  final meta = source.originMeta('w6-test-delivery');
  return GpxOriginal(
    sourceKey: key ?? GpxOrigin.sourceKey(meta, sha),
    blobSha256: sha,
    byteLength: length ?? bytes.length,
    displayFileName: source.displayFileName,
    importedAtUtcMs: 0,
    originMeta: meta,
    intakeChannel: source.intakeChannel,
  );
}

Future<(CompiledEtrRoute, CompiledEtrRoute)> rideVersions(
  Uint8List bytes,
) async {
  final source = await EtrRouteSource.open(original(bytes), bytes);
  final v = source.select(RouteSegmentKind.track, 1);
  final edited = v.edit(add: [
    v.manual(v.geometry.source.points[5], RouteTurn.straight, name: 'Camp'),
  ]);
  CompiledEtrRoute compile(RouteVersion version, String name) {
    final route = source.bind(version, name: name).declare(
          EtrCoordinateSystem.wgs84,
          basis: 'Explicit W6 fixture selection',
        );
    return EtrCompiler.compile(route);
  }

  return (compile(edited, 'Ride $mountain'), compile(edited.reverse(), 'Back'));
}
