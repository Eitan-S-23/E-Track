import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ble_monitor/models/gpx_document.dart';
import 'package:ble_monitor/models/gpx_original.dart';
import 'package:ble_monitor/services/gpx_parser.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

typedef _Json = Map<String, dynamic>;

const _contractSha =
    'c85a7a6cb2891a96d03bb35b7cd9732492195ac3ad74e67be30d3f68c1f07d3f';
const _inputsSha =
    '4a95922aa735cd1e2f56215e2cae548edb11a27e9e28a72e153d975f9effb00d';
const _truthSha =
    '5248f935536c76b0cf5a40a77cf7105c74a088fbf862e35967c8dfad30507618';

// A1.2 includes exactly one byte beyond the admission limit.
const _recipeLimit = 16777217;

const _root =
    '<gpx xmlns="http://www.topografix.com/GPX/1/1" '
    'version="1.1" creator="S">';
const _track = '<trk><trkseg>';
const _point = '<trkpt lat="1" lon="2"/>';
const _tail = '</trkseg></trk></gpx>';
const _simple = '$_root$_track$_point$_tail';

const _v2 =
    '<gpx xmlns="http://www.topografix.com/GPX/1/1" '
    'xmlns:r="https://etrack.local/ns/gpx-recorder/v2" '
    'version="1.1" creator="S">'
    '<metadata><extensions><r:recorder>'
    '<r:schemaVersion>2</r:schemaVersion>'
    '<r:timeBase>gps_utc_per_point</r:timeBase>'
    '<r:fixSource>gnss_sim</r:fixSource>'
    '<r:fwVersion>test</r:fwVersion>'
    '</r:recorder></extensions></metadata>';

const _stamp = '2026-12-20T00:15:02Z';

const _warningByReason = <String, GpxWarning>{
  '缺头': GpxWarning.missingRecorderHeader,
  '头字段不全': GpxWarning.invalidRecorderHeader,
  '未知v3，无v2标记': GpxWarning.unknownRecorderVersion,
  'utc=1无时间': GpxWarning.missingTime,
  'utc=0带时间': GpxWarning.unexpectedTime,
  'utc标记2': GpxWarning.invalidUtcFlag,
  '无效日期': GpxWarning.invalidTime,
  '缺utc标记': GpxWarning.missingUtcFlag,
  '重复utc标记': GpxWarning.duplicateUtcFlag,
  '重复时间': GpxWarning.duplicateTime,
};

_Json _readFixture(String file, String digest, String format) {
  final path = 'test/fixtures/routebook/$file';
  final bytes = File(path).readAsBytesSync();
  final actual = sha256.convert(bytes).toString();
  if (actual != digest) {
    throw FormatException(
      '$path SHA-256 mismatch, expected $digest, got $actual '
      '(${bytes.length} bytes)',
    );
  }

  // Parse only the byte-identical, independently reviewed A1.2 files.
  final value = jsonDecode(utf8.decode(bytes)) as _Json;
  if (value['format'] != format || value['contractSha256'] != _contractSha) {
    throw FormatException('$path has an unexpected format or contract');
  }
  return value;
}

Uint8List _hexBytes(String value) {
  if (value.length.isOdd ||
      !RegExp(r'^[0-9a-f]+$').hasMatch(value)) {
    throw const FormatException('Invalid A1.2 hex fragment');
  }
  final result = Uint8List(value.length ~/ 2);
  for (var i = 0; i < result.length; i++) {
    result[i] = int.parse(value.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return result;
}

Uint8List _materialize(
  List<dynamic> parts,
  _Json fragments,
  int expectedLength,
) {
  final units = <(List<int>, int)>[];
  var length = 0;

  // Check the complete expansion length before allocating the result.
  for (final part in parts) {
    final List<int> unit;
    var repeat = 1;
    if (part is String) {
      unit = utf8.encode(part);
    } else {
      final spec = part as _Json;
      if (spec.keys.any((key) => !const {'ref', 'hex', 'repeat'}.contains(key)) ||
          spec.containsKey('ref') == spec.containsKey('hex')) {
        throw const FormatException('Invalid A1.2 recipe part');
      }
      if (spec.containsKey('repeat')) {
        repeat = spec['repeat'] as int;
      }
      if (spec.containsKey('ref')) {
        final ref = spec['ref'] as String;
        final fragment = fragments[ref];
        if (fragment is! String) {
          throw FormatException('Unknown A1.2 fragment $ref');
        }
        unit = utf8.encode(fragment);
      } else {
        unit = _hexBytes(spec['hex'] as String);
      }
    }

    if (repeat < 1 ||
        repeat > _recipeLimit ||
        unit.isEmpty ||
        unit.length > (_recipeLimit - length) ~/ repeat) {
      throw const FormatException('Invalid or oversized A1.2 expansion');
    }
    final size = unit.length * repeat;
    units.add((unit, size));
    length += size;
  }

  if (length != expectedLength) {
    throw FormatException(
      'A1.2 recipe length $length differs from truth $expectedLength',
    );
  }

  final output = Uint8List(length);
  var offset = 0;
  for (final (unit, size) in units) {
    output.setRange(offset, offset + unit.length, unit);
    var filled = unit.length;
    // Double the already materialized prefix. This also handles the
    // 16 MiB whitespace fixture without millions of one-byte appends.
    while (filled < size) {
      final remaining = size - filled;
      final copy = filled < remaining ? filled : remaining;
      output.setRange(
        offset + filled,
        offset + filled + copy,
        output,
        offset,
      );
      filled += copy;
    }
    offset += size;
  }
  return output;
}

Iterable<List<int>> _chunks(Uint8List bytes, int width) sync* {
  for (var start = 0; start < bytes.length; start += width) {
    final end = start + width;
    yield Uint8List.sublistView(
      bytes,
      start,
      end < bytes.length ? end : bytes.length,
    );
  }
}

Uint8List _bytes(String xml) => Uint8List.fromList(utf8.encode(xml));

Future<GpxDocument> _parseSmall(String xml, {int width = 1}) {
  return GpxParser.parse(
    Stream<List<int>>.fromIterable(_chunks(_bytes(xml), width)),
  );
}

Matcher _rejected(String code) => throwsA(
      isA<GpxRejected>().having((error) => error.code, 'code', code),
    );

Future<void> _checkRejected(
  Iterable<List<int>> chunks,
  String code,
) async {
  final parser = GpxParser();
  final GpxAdmission admission = parser;

  expect(() => parser.document, throwsStateError);
  try {
    for (final chunk in chunks) {
      admission.add(chunk);
    }
    expect(() => parser.document, throwsStateError);
    await admission.finish();
    fail('Expected $code, but admission succeeded');
  } on GpxRejected catch (error) {
    expect(error.code, code);
  }

  // Either add() or finish() may discover the first error. Both paths
  // must permanently reject this instance without exposing a prefix.
  expect(() => parser.document, throwsStateError);
  expect(() => admission.add(const []), _rejected(code));
  await expectLater(admission.finish(), _rejected(code));
  expect(() => parser.document, throwsStateError);
}

String _rejectionCode(String reason) {
  if (reason.startsWith('ERR_')) {
    return reason;
  }
  // These two names are internal parser diagnostics. A1.2 supplies
  // descriptive XML and sequence reasons, not new contract error codes.
  if (reason.startsWith('XML')) {
    return 'ERR_BAD_XML';
  }
  if (reason.startsWith('seq ')) {
    return 'ERR_INVALID_SEQUENCE';
  }
  throw FormatException('Unmapped A1.2 rejection $reason');
}

List<dynamic> _list(_Json value, String key) =>
    value[key] as List<dynamic>? ?? const [];

int _checkPoints({
  required String location,
  required List<GpxPoint> actual,
  required List<dynamic> expected,
  required _Json points,
  required int sourceBase,
  required int sequenceBase,
}) {
  var index = 0;
  for (final item in expected) {
    final String key;
    final int count;
    if (item is String) {
      key = item;
      count = 1;
    } else {
      final run = item as _Json;
      key = run['run'] as String;
      count = run['count'] as int;
      if (count < 1 || count > 200000) {
        throw FormatException('Invalid A1.2 point run at $location');
      }
    }

    final truth = points[key] as List<dynamic>;
    if (truth.length != 5) {
      throw FormatException('Invalid point definition $key');
    }
    final lat = truth[0] as num;
    final lon = truth[1] as num;
    final ele = truth[2] as num?;
    final fix = truth[3] as int?;
    final utc = truth[4] as int?;

    if (index + count > actual.length) {
      fail('$location missing points at $index, expected run $key x $count');
    }

    // Compare every position, including every repeated point. Construct
    // matcher diagnostics only on a mismatch in the large point fixture.
    for (var n = 0; n < count; n++, index++) {
      final point = actual[index];
      if (point.sourceIndex != sourceBase + index ||
          point.pointSeq != sequenceBase + index + 1 ||
          point.lat != lat ||
          point.lon != lon ||
          point.ele != ele ||
          point.srcFixSeq != fix ||
          point.utcMs != utc ||
          point.timestampMs != utc ||
          point.utcTrusted != (utc != null)) {
        fail(
          '$location[$index] expected $key $truth, '
          'sourceIndex=${sourceBase + index}, '
          'pointSeq=${sequenceBase + index + 1}, '
          'got [${point.lat}, ${point.lon}, ${point.ele}, '
          '${point.srcFixSeq}, ${point.utcMs}], '
          'sourceIndex=${point.sourceIndex}, pointSeq=${point.pointSeq}, '
          'timestampMs=${point.timestampMs}, trusted=${point.utcTrusted}',
        );
      }
    }
  }
  expect(actual.length, index, reason: '$location point count');
  return index;
}

int _checkSegments({
  required String label,
  required List<GpxSegment> actual,
  required List<dynamic> expected,
  required _Json points,
  required int sourceBase,
  required bool track,
}) {
  expect(actual.length, expected.length, reason: '$label segment count');
  var count = 0;
  for (var i = 0; i < expected.length; i++) {
    final segment = actual[i];
    final location = '$label[$i]';
    expect(segment.segmentIndex, i, reason: location);
    final size = _checkPoints(
      location: location,
      actual: segment.points,
      expected: expected[i] as List<dynamic>,
      points: points,
      sourceBase: sourceBase + count,
      sequenceBase: track ? count : 0,
    );
    expect(segment.isEmpty, size == 0, reason: location);
    expect(segment.hasMinimumRoutePoints, size >= 2, reason: location);
    count += size;
  }
  return count;
}

int _expectedDepth(String id) {
  switch (id) {
    case 'route':
      return 3;
    case 'b0':
    case 'p0':
      return 4;
    case 'p10':
    case 'mix':
    case 'old':
    case 'future':
      return 5;
    case 'd0':
      return 64;
    default:
      // All remaining accepted A1.2 recipes contain a Recorder
      // field at depth six.
      return 6;
  }
}

void _checkDocument(
  String id,
  GpxDocument document,
  List<dynamic> row,
  _Json truth,
) {
  final verdict = row[2] as String;
  final verdictInfo = (truth['verdicts'] as _Json)[verdict] as _Json;
  final layout = (truth['layouts'] as _Json)[row[3]] as _Json;
  final points = truth['points'] as _Json;
  final tracks = _list(layout, 'trk');
  final routes = _list(layout, 'rte');
  final waypoints = _list(layout, 'wpt');

  expect(document.byteLength, row[0]);
  expect(document.version, layout['version'] ?? '1.1');
  expect(document.creator, 'S');
  expect(document.hasUtf8Bom, layout['bom'] ?? false);
  expect(document.crlfCount, layout['crlf'] ?? 0);
  expect(document.counts.maxDepth, _expectedDepth(id));

  final source = (truth['sourceRecords'] as List<dynamic>).single as _Json;
  expect(document.coordSystem, source['coordSystem']);
  expect(document.coordBasis, source['coordBasis']);
  expect(document.versionStatus, source['versionStatus']);

  // The frozen recipes order the collections wpt, rte, trk. sourceIndex
  // counts all three, while pointSeq follows each collection's own rules.
  final waypointCount = _checkPoints(
    location: 'wpt',
    actual: document.waypoints,
    expected: waypoints,
    points: points,
    sourceBase: 0,
    sequenceBase: 0,
  );
  if (layout.containsKey('wptNames')) {
    expect(
      document.waypoints.map((point) => point.name),
      orderedEquals(_list(layout, 'wptNames')),
    );
  }

  final routeCount = _checkSegments(
    label: 'rte',
    actual: document.routes,
    expected: routes,
    points: points,
    sourceBase: waypointCount,
    track: false,
  );

  expect(document.tracks.length, tracks.isEmpty ? 0 : 1);
  if (tracks.isNotEmpty) {
    expect(document.tracks.single.trackIndex, 0);
    expect(document.tracks.single.segments.length, tracks.length);
  }
  final trackCount = _checkSegments(
    label: 'trk',
    actual: document.segments.toList(growable: false),
    expected: tracks,
    points: points,
    sourceBase: waypointCount + routeCount,
    track: true,
  );

  final total = trackCount + routeCount + waypointCount;
  expect(trackCount, layout['n']);
  expect(document.trackPointCount, trackCount);
  expect(document.routePointCount, routeCount);
  expect(document.counts.rawPoints, total);
  expect(document.counts.validPoints, total);
  expect(document.trustedPointCount, layout['trusted'] ?? 0);

  if (layout.containsKey('rawTime')) {
    expect(
      document.trackPoints.map((point) => point.rawTime),
      orderedEquals(_list(layout, 'rawTime')),
    );
  }

  final coverage = verdictInfo['utcCoverage'] as String?;
  expect(document.utcCoverage?.name.toUpperCase(), coverage);
  expect(
    document.timeBaseStatus,
    coverage == null
        ? GpxTimeBaseStatus.unknown
        : GpxTimeBaseStatus.gpsUtcPerPoint,
  );

  final hasV2 = coverage != null || (verdict == 'W' && id != 'future');
  expect(document.hasRecorderV2Markers, hasV2);
  final validHeader = hasV2 && id != 'lost' && id != 'broken';
  if (validHeader) {
    final header = document.recorderHeader;
    expect(header, isNotNull);
    expect(header!.schemaVersion, 2);
    expect(header.timeBase, 'gps_utc_per_point');
    expect(header.fixSource, 'gnss_sim');
    expect(header.fwVersion, 'test');
  } else {
    expect(document.recorderHeader, isNull);
  }

  final expectedWarnings = <GpxWarning>{};
  if (verdict == 'W') {
    expect(row.length, 5);
    final reason = row[4] as String;
    final warning = _warningByReason[reason];
    if (warning == null) {
      throw FormatException('Unmapped A1.2 warning $reason');
    }
    expectedWarnings.add(warning);
  } else {
    expect(row.length, 4);
  }
  expect(document.warnings, unorderedEquals(expectedWarnings));
  expect(document.hasWarnings, expectedWarnings.isNotEmpty);

  if (layout.containsKey('startMs')) {
    expect(document.startMs, layout['startMs']);
  }
  if (layout.containsKey('endMs')) {
    expect(document.endMs, layout['endMs']);
  }
  if (coverage == null || coverage == 'NONE') {
    expect(document.startMs, isNull);
    expect(document.endMs, isNull);
  }
  if (id == 'recovered') {
    expect(document.startMs, (points['x'] as List<dynamic>)[4]);
    expect(document.endMs, (points['x'] as List<dynamic>)[4]);
  }

  if (id == 'dupFlag') {
    final point = document.trackPoints.first;
    expect(point.rawUtcFlags, ['0', '0']);
    expect(point.rawUtcFlag, isNull);
    expect(point.qualityFlags, contains(GpxPointQuality.multipleUtcFlags));
  }
  if (id == 'dupTime') {
    final point = document.trackPoints.first;
    expect(point.rawTimes, [_stamp, _stamp]);
    expect(point.rawTime, isNull);
    expect(point.qualityFlags, contains(GpxPointQuality.multipleTimes));
  }
  if (id == 'old' || id == 'future') {
    final point = document.trackPoints.single;
    expect(point.rawTime, _stamp);
    expect(point.qualityFlags, contains(GpxPointQuality.untrustedTime));
  }
}

Future<void> _runCase(
  String id,
  _Json recipe,
  List<dynamic> row,
  _Json fragments,
  _Json truth,
) async {
  final bytes = _materialize(
    recipe['parts'] as List<dynamic>,
    fragments,
    row[0] as int,
  );
  expect(bytes.length, row[0], reason: '$id raw length');
  expect(sha256.convert(bytes).toString(), row[1], reason: '$id raw SHA-256');

  final chunks = _chunks(bytes, bytes.length > 65536 ? 65536 : 7);
  final verdict = row[2] as String;
  if (const {'E', 'B', 'I'}.contains(verdict)) {
    await _checkRejected(chunks, _rejectionCode(row[3] as String));
    return;
  }
  if (!const {'L', 'R', 'FULL', 'PARTIAL', 'NONE', 'W'}.contains(verdict)) {
    throw FormatException('Unknown A1.2 verdict $verdict');
  }

  final parser = GpxParser();
  final GpxAdmission admission = parser;
  expect(() => parser.document, throwsStateError);
  for (final chunk in chunks) {
    admission.add(chunk);
  }
  expect(() => parser.document, throwsStateError);
  final counts = await admission.finish();
  counts.check();
  final document = parser.document;
  expect(counts.rawPoints, document.counts.rawPoints);
  expect(counts.validPoints, document.counts.validPoints);
  expect(counts.maxDepth, document.counts.maxDepth);
  _checkDocument(id, document, row, truth);
}

String _recorderPoint(
  int sequence, {
  String flag = '1',
  String? time = _stamp,
}) {
  final timeField = time == null ? '' : '<time>$time</time>';
  return '<trkpt lat="1" lon="2">$timeField'
      '<extensions><r:seq>$sequence</r:seq>'
      '<r:utc>$flag</r:utc></extensions></trkpt>';
}

void main() {
  // Use the same App-local raw files on both development hosts.
  // No platform condition, fixture fallback or production-generated oracle.
  final inputs = _readFixture(
    'a12-gpx-inputs.json',
    _inputsSha,
    'A12-GPX-INPUTS-1',
  );
  final truth = _readFixture(
    'a12-gpx-truth.json',
    _truthSha,
    'A12-GPX-TRUTH-1',
  );
  final recipes = (inputs['cases'] as List<dynamic>).cast<_Json>();
  final cases = truth['cases'] as _Json;
  final fragments = inputs['fragments'] as _Json;
  final ids = recipes.map((recipe) => recipe['id'] as String).toSet();

  if (inputs['synthetic'] != true ||
      recipes.length != 50 ||
      ids.length != 50 ||
      cases.length != 50 ||
      !ids.containsAll(cases.keys)) {
    throw const FormatException('A1.2 requires 50 unique, matching case IDs');
  }

  group('A1.2 frozen GPX corpus', () {
    for (final recipe in recipes) {
      final id = recipe['id'] as String;
      final row = cases[id] as List<dynamic>;
      test(
        '$id ${row[2]} ${row[3]}',
        () => _runCase(id, recipe, row, fragments, truth),
        timeout: const Timeout(Duration(minutes: 3)),
      );
    }
  });

  group('stream boundaries and XML', () {
    test('one-byte BOM, declaration, prefixes, UTF-8 and references', () async {
      const xml = '\uFEFF<?xml version="1.0" encoding="UTF-8"?>\r\n'
          '<g:gpx xmlns:g="http://www.topografix.com/GPX/1/1" '
          'version="1.1" creator="A&amp;B">'
          '<g:trk><g:name>中文骑行</g:name><g:trkseg>'
          '<g:trkpt lat="&#49;.5" lon="-2">'
          '<g:ele>-3.25</g:ele>'
          '<g:name>北&amp;南&#x4E2D;&#25991;</g:name>'
          '<g:cmt><![CDATA[左转 & <桥>]]></g:cmt>'
          '<g:desc>经过&#32;公园</g:desc>'
          '<g:sym>转弯</g:sym>'
          '</g:trkpt></g:trkseg></g:trk></g:gpx>\r\n';

      final document = await _parseSmall(xml);
      expect(document.hasUtf8Bom, isTrue);
      expect(document.byteLength, utf8.encode(xml).length);
      expect(document.crlfCount, 2);
      expect(document.creator, 'A&B');
      expect(document.tracks.single.name, '中文骑行');
      final point = document.trackPoints.single;
      expect(point.lat, 1.5);
      expect(point.lon, -2);
      expect(point.ele, -3.25);
      expect(point.name, '北&南中文');
      expect(point.comment, '左转 & <桥>');
      expect(point.description, '经过 公园');
      expect(point.symbol, '转弯');
      expect(point.cueHint, '左转 & <桥>');
      expect(point.utcMs, isNull);
      expect(point.qualityFlags, contains(GpxPointQuality.missingTime));
    });

    test('comments, processing instructions and legal trailing whitespace',
        () async {
      const xml = '<?xml version="1.0" standalone="yes"?>'
          '<!--before--><?sample ok?>'
          '$_simple<!--after-->\r\n\t ';
      final document = await _parseSmall(xml);
      expect(document.trackPointCount, 1);
      expect(document.crlfCount, 1);
      expect(document.hasUtf8Bom, isFalse);
    });

    test('unknown extension names cannot create points or Recorder evidence',
        () async {
      const xml = '$_root$_track'
          '<trkpt lat="1" lon="2"><extensions '
          'xmlns:x="urn:unrelated" '
          'xmlns:r="https://etrack.local/ns/gpx-recorder/v2">'
          '<x:seq>9</x:seq><x:utc>1</x:utc>'
          '<x:trkpt lat="3" lon="4"/>'
          '<r:unknown>future data</r:unknown>'
          '</extensions></trkpt>$_tail';

      final document = await _parseSmall(xml, width: 2);
      expect(document.counts.rawPoints, 1);
      expect(document.trackPoints.single.srcFixSeq, isNull);
      expect(document.hasRecorderV2Markers, isFalse);
      expect(document.recorderHeader, isNull);
      expect(document.warnings, isEmpty);
      expect(document.timeBaseStatus, GpxTimeBaseStatus.unknown);
    });

    test('multiple tracks, consecutive empty segments and route counters',
        () async {
      const xml = '$_root'
          '<wpt lat="0" lon="1"/><wpt lat="0" lon="2"/>'
          '<rte><name>甲</name><rtept lat="3" lon="4"/></rte>'
          '<rte><name>乙</name><rtept lat="5" lon="6"/>'
          '<rtept lat="7" lon="8"/></rte>'
          '<trk><name>一</name><trkseg>$_point</trkseg>'
          '<trkseg/><trkseg/></trk>'
          '<trk><name>二</name><trkseg>$_point</trkseg></trk>'
          '</gpx>';

      final document = await _parseSmall(xml, width: 3);
      expect(document.counts.rawPoints, 7);
      expect(document.waypoints.map((p) => p.pointSeq), [1, 2]);
      expect(document.routes.map((r) => r.name), ['甲', '乙']);
      expect(document.routes.first.points.single.pointSeq, 1);
      expect(document.routes.last.points.map((p) => p.pointSeq), [1, 2]);
      expect(document.routes.last.points.map((p) => p.sourceIndex), [3, 4]);
      expect(document.tracks.map((t) => t.trackIndex), [0, 1]);
      expect(document.tracks.map((t) => t.name), ['一', '二']);
      expect(document.segments.map((s) => s.segmentIndex), [0, 1, 2, 3]);
      expect(document.segments.map((s) => s.points.length), [1, 0, 0, 1]);
      expect(document.trackPoints.map((p) => p.sourceIndex), [5, 6]);
      expect(document.trackPoints.map((p) => p.pointSeq), [1, 2]);
      expect(document.segments.any((s) => s.hasMinimumRoutePoints), isFalse);
    });

    test('strict lexical checks preserve legacy XML in both chunk modes',
        () async {
      const xml = '<?xml version = \'1.0\' encoding="UTF-8" standalone="no"?>'
          '\r\n<?xml-stylesheet href="a>b"?>\n'
          '<g:gpx xmlns:g="http://www.topografix.com/GPX/1/0" '
          'xmlns:x="urn:extra" x:_1=">" version="1.0" '
          'creator="旧>机 &amp; &#x41;">'
          '&#x20;<g:trk><g:trkseg>'
          '<g:trkpt\tlat = \'&#49;\'\r\nlon="2">'
          '<g:name>桥🚲<![CDATA[>&#32;]]>&amp;</g:name>'
          '</g:trkpt></g:trkseg></g:trk></g:gpx \t>\r\n';

      for (final width in [utf8.encode(xml).length, 1]) {
        final document = await _parseSmall(xml, width: width);
        expect(document.version, '1.0');
        expect(document.creator, '旧>机 & A');
        expect(document.trackPointCount, 1);
        expect(document.crlfCount, 3);
        expect(document.timeBaseStatus, GpxTimeBaseStatus.unknown);
        final point = document.trackPoints.single;
        expect(point.lat, 1);
        expect(point.lon, 2);
        expect(point.name, '桥🚲>&#32;&');
        expect(point.utcTrusted, isFalse);
      }
    });

    test('quoted delimiters and literal references stay in their XML context',
        () async {
      const xml = '<?xml version="1.0"?>'
          '<!-- &#32; --><?trace data="a>b"?>'
          '$_root$_track'
          '<trkpt lat="1" lon="2" label=\'a>b "quoted"\'>'
          '<name>&lt;&gt;&quot;&apos;&amp;&#32;&#x41;</name>'
          '<cmt><![CDATA[<&unknown;>]]></cmt>'
          '</trkpt>$_tail'
          '<!-- &#x20; -->\t\r\n';

      for (final width in [utf8.encode(xml).length, 1]) {
        final document = await _parseSmall(xml, width: width);
        final point = document.trackPoints.single;
        expect(point.name, '<>"\'& A');
        expect(point.comment, '<&unknown;>');
        expect(document.crlfCount, 1);
      }
    });

    const afterPoint = '$_root$_track$_point';
    const malformedXml = <String, String>{
      'leading whitespace reference': '&#x20;$_simple',
      'trailing whitespace reference among literal spaces':
          ' $_simple\t&#10; ',
      'unquoted declaration version': '<?xml version=1.0?>$_simple',
      'unquoted declaration encoding':
          '<?xml version="1.0" encoding=UTF-8?>$_simple',
      'unquoted declaration standalone':
          '<?xml version="1.0" standalone=yes?>$_simple',
      'declaration attribute without assignment':
          '<?xml version="1.0" standalone?>$_simple',
      'reference in declaration version':
          '<?xml version="1.&#48;"?>$_simple',
      'reference in declaration encoding':
          '<?xml version="1.0" encoding="UTF&#45;8"?>$_simple',
      'reference in declaration standalone':
          '<?xml version="1.0" standalone="y&#101;s"?>$_simple',
      'adjacent declaration attributes':
          '<?xml version="1.0"encoding="UTF-8"?>$_simple',
      'malformed declaration cannot become a processing instruction':
          '<?xml version="1.0" !?>$_simple',
      'non-XML declaration separator':
          '<?xml\u00a0version="1.0"?>$_simple',
      'non-XML processing instruction separator':
          '<?trace\u00a0data?>$_simple',
      'colon in processing instruction target':
          '<?xml:fake version="1.0"?>$_simple',
      'unquoted coordinate':
          '$afterPoint<trkpt lat=1 lon="2"/>$_tail',
      'unquoted name token':
          '$afterPoint<trkpt lat="1" lon="2" extra=bare/>$_tail',
      'attribute without assignment':
          '$afterPoint<trkpt lat="1" lon="2" extra/>$_tail',
      'adjacent attributes':
          '$afterPoint<trkpt lat="1"lon="2"/>$_tail',
      'non-XML attribute separator':
          '$afterPoint<trkpt\u00a0lat="1" lon="2"/>$_tail',
      'non-XML whitespace before equals':
          '$afterPoint<trkpt lat\u00a0="1" lon="2"/>$_tail',
      'non-XML whitespace after equals':
          '$afterPoint<trkpt lat=\u00a0"1" lon="2"/>$_tail',
      'space inside empty element delimiter':
          '$afterPoint<trkpt lat="1" lon="2" / >$_tail',
      'unquoted namespace binding':
          '$afterPoint<trkpt xmlns:x=urn lat="1" lon="2"/>$_tail',
      'namespace prefix starting with digit':
          '$afterPoint<trkpt xmlns:1x="urn:x" lat="1" lon="2"/>$_tail',
      'invalid local attribute name':
          '$afterPoint<trkpt xmlns:x="urn:x" x:.id="v" '
              'lat="1" lon="2"/>$_tail',
      'invalid local element name':
          '$afterPoint<x:1bad xmlns:x="urn:x"/>$_tail',
      'multiple namespace separators':
          '$afterPoint<x:a:b xmlns:x="urn:x"/>$_tail',
      'empty namespace prefix':
          '$afterPoint<trkpt xmlns:="urn:x" lat="1" lon="2"/>$_tail',
      'whitespace in namespace binding':
          '$afterPoint<trkpt xmlns:x="urn: bad" lat="1" lon="2"/>$_tail',
      'reserved namespace rebound':
          '$afterPoint<trkpt xmlns:xml="urn:x" lat="1" lon="2"/>$_tail',
      'duplicate expanded attribute name':
          '$afterPoint<trkpt xmlns:x="urn:x" xmlns:y="urn:x" '
              'x:id="1" y:id="2" lat="1" lon="2"/>$_tail',
      'non-XML end tag separator':
          '$afterPoint</trkseg></trk></gpx\u00a0>',
    };

    for (final entry in malformedXml.entries) {
      test('strict XML rejection ${entry.key}', () async {
        final bytes = _bytes(entry.value);
        await _checkRejected([bytes], 'ERR_BAD_XML');
        await _checkRejected(_chunks(bytes, 1), 'ERR_BAD_XML');
      });
    }

    test('raw CDATA terminator wins over GPX text rejection at every split',
        () async {
      for (final length in const [2, 3, 65]) {
        final run = ']' * length;
        final bytes = _bytes('$afterPoint$run>$_tail');
        final end = afterPoint.length + length;

        await _checkRejected([bytes], 'ERR_BAD_XML');
        await _checkRejected(_chunks(bytes, 1), 'ERR_BAD_XML');

        for (final cut in [end - 1, end]) {
          await _checkRejected(
            [
              Uint8List.sublistView(bytes, 0, cut),
              Uint8List.sublistView(bytes, cut),
            ],
            'ERR_BAD_XML',
          );
        }

        await _checkRejected(
          [
            _bytes(afterPoint),
            _bytes(run.substring(0, length - 1)),
            _bytes(']'),
            _bytes('>$_tail'),
          ],
          'ERR_BAD_XML',
        );
      }
    });

    test('ordinary brackets still obey GPX container text rules', () async {
      for (final text in const [']', ']]', ']]]', ']]&gt;']) {
        final bytes = _bytes('$afterPoint$text$_tail');
        await _checkRejected([bytes], 'ERR_INVALID_GPX');
        await _checkRejected(_chunks(bytes, 1), 'ERR_INVALID_GPX');
      }
    });

    test('literal brackets, escaped delimiters and CDATA preserve text',
        () async {
      const xml = '$_root$_track<trkpt lat="1" lon="2">'
          '<name>]>|]]x|]]]y|]]&gt;|]&#93;>|]]<![CDATA[>a]]b]]>|]]</name>'
          '<cmt>]</cmt></trkpt>$_tail';

      for (final width in [utf8.encode(xml).length, 1, 2, 3]) {
        final document = await _parseSmall(xml, width: width);
        final point = document.trackPoints.single;
        expect(point.name, ']>|]]x|]]]y|]]>|]]>|]]>a]]b|]]');
        expect(point.comment, ']');
      }
    });

    test('long bracket runs preserve every scalar character across slices',
        () async {
      final run = ']' * 65539;
      const prefix = '$_root$_track<trkpt lat="1" lon="2"><name>';
      const suffix = '</name></trkpt>$_tail';
      final xml = '$prefix$run$suffix';

      for (final width in [xml.length, 127, 32768]) {
        final document = await _parseSmall(xml, width: width);
        expect(document.trackPoints.single.name, run);
      }

      final invalidBytes = _bytes('$prefix$run>$suffix');
      await _checkRejected([invalidBytes], 'ERR_BAD_XML');
      await _checkRejected(_chunks(invalidBytes, 127), 'ERR_BAD_XML');
    });

    final invalid = <String, (String, String)>{
      'unsupported declaration encoding': (
        '<?xml version="1.0" encoding="UTF-16"?>$_simple',
        'ERR_UNSUPPORTED_ENCODING',
      ),
      'late XML declaration': (
        ' $_simple<?xml version="1.0"?>',
        'ERR_BAD_XML',
      ),
      'empty input at EOF': ('', 'ERR_BAD_XML'),
      'unclosed root after valid point': (
        '$_root$_track$_point</trkseg></trk>',
        'ERR_BAD_XML',
      ),
      'incomplete closing tag': (
        '$_root$_track$_point</trkseg></trk></gpx',
        'ERR_BAD_XML',
      ),
      'mismatched closing tag': (
        '$_root$_track$_point</trk></trkseg></gpx>',
        'ERR_BAD_XML',
      ),
      'undeclared prefix': (
        '$_root$_track$_point<x:extra/>$_tail',
        'ERR_BAD_XML',
      ),
      'duplicate attribute': (
        '$_root$_track<trkpt lat="1" lat="2" lon="3"/>$_tail',
        'ERR_BAD_XML',
      ),
      'second root': ('$_simple$_simple', 'ERR_BAD_XML'),
      'trailing text': ('${_simple}junk', 'ERR_BAD_XML'),
      'trailing character reference': ('$_simple&#32;', 'ERR_BAD_XML'),
      'unterminated trailing comment': ('$_simple<!--', 'ERR_BAD_XML'),
      'unterminated CDATA': (
        '$_root$_track$_point<![CDATA[unfinished',
        'ERR_BAD_XML',
      ),
      'CDATA terminator in text': (
        '$_root$_track$_point]]>$_tail',
        'ERR_BAD_XML',
      ),
      'DTD at document start': (
        '<!DOCTYPE gpx>$_simple',
        'ERR_XML_UNSAFE_ENTITY',
      ),
      'DTD with internal subset': (
        '<!DOCTYPE gpx [<!ENTITY sample "text">]>$_simple',
        'ERR_XML_UNSAFE_ENTITY',
      ),
      'undeclared named entity': (
        '$_root$_track$_point&sample;$_tail',
        'ERR_XML_UNSAFE_ENTITY',
      ),
      'unfinished reference at EOF': (
        '$_root$_track$_point&amp',
        'ERR_XML_UNSAFE_ENTITY',
      ),
      'invalid numeric reference': (
        '$_root$_track$_point&#xD800;$_tail',
        'ERR_XML_UNSAFE_ENTITY',
      ),
      'missing GPX namespace': (
        '<gpx version="1.1">$_track$_point$_tail',
        'ERR_INVALID_GPX',
      ),
      'track point outside segment': (
        '$_root<trk>$_point</trk></gpx>',
        'ERR_INVALID_GPX',
      ),
      'missing latitude after valid point': (
        '$_root$_track$_point<trkpt lon="0"/>$_tail',
        'ERR_INVALID_COORD',
      ),
      'latitude rounded to the boundary by double': (
        '$_root$_track<trkpt lat="90.00000000000000001" lon="0"/>$_tail',
        'ERR_INVALID_COORD',
      ),
      'longitude rounded to the boundary by double': (
        '$_root$_track<trkpt lat="0" lon="-180.00000000000000001"/>$_tail',
        'ERR_INVALID_COORD',
      ),
    };

    for (final entry in invalid.entries) {
      test('one-byte rejection ${entry.key}', () async {
        final (xml, code) = entry.value;
        await _checkRejected(_chunks(_bytes(xml), 1), code);
      });
    }

    test('incomplete UTF-8 after a closed root fails at EOF', () async {
      final bytes = Uint8List.fromList([...utf8.encode(_simple), 0xe4, 0xb8]);
      await _checkRejected(_chunks(bytes, 1), 'ERR_UNSUPPORTED_ENCODING');
    });

    test('NUL cannot be silently discarded', () async {
      await _checkRejected(
        _chunks(_bytes('$_root$_track$_point\u0000$_tail'), 2),
        'ERR_UNSUPPORTED_ENCODING',
      );
    });

    test('split DTD is rejected before the rest of the declaration', () async {
      final parser = GpxParser();
      final GpxAdmission admission = parser;
      admission.add(utf8.encode('<!'));
      expect(
        () => admission.add(utf8.encode('D')),
        _rejected('ERR_XML_UNSAFE_ENTITY'),
      );
      expect(() => parser.document, throwsStateError);
      await expectLater(
        admission.finish(),
        _rejected('ERR_XML_UNSAFE_ENTITY'),
      );
    });
  });

  group('Recorder time and ordering', () {
    test('late conflict removes earlier UTC trust across segments', () async {
      final xml = '$_v2$_track${_recorderPoint(1)}'
          '</trkseg><trkseg/>'
          '<trkseg>${_recorderPoint(3, time: null)}$_tail';
      final document = await _parseSmall(xml);
      expect(document.segments.map((s) => s.points.length), [1, 0, 1]);
      expect(document.trackPoints.map((p) => p.pointSeq), [1, 2]);
      expect(document.trackPoints.map((p) => p.srcFixSeq), [1, 3]);
      expect(document.trackPoints.map((p) => p.rawTime), [_stamp, null]);
      expect(document.trackPoints.map((p) => p.utcMs), [null, null]);
      expect(document.trackPoints.every((p) => !p.utcTrusted), isTrue);
      expect(document.trustedPointCount, 0);
      expect(document.timeBaseStatus, GpxTimeBaseStatus.unknown);
      expect(document.utcCoverage, isNull);
      expect(document.startMs, isNull);
      expect(document.endMs, isNull);
      expect(document.warnings, unorderedEquals([GpxWarning.missingTime]));
    });

    test('late v2 marker requires sequence on earlier legacy-looking points',
        () async {
      const xml = '<gpx xmlns="http://www.topografix.com/GPX/1/1" '
          'xmlns:r="https://etrack.local/ns/gpx-recorder/v2" '
          'version="1.1">$_track$_point'
          '</trkseg><trkseg>'
          '<trkpt lat="3" lon="4"><extensions>'
          '<r:seq>2</r:seq><r:utc>0</r:utc>'
          '</extensions></trkpt>$_tail';
      await _checkRejected(
        _chunks(_bytes(xml), 3),
        'ERR_INVALID_SEQUENCE',
      );
    });

    test('sequence reset outranks an earlier time conflict', () async {
      final xml = '$_v2$_track${_recorderPoint(1, time: null)}'
          '</trkseg><trkseg>${_recorderPoint(1)}$_tail';
      await _checkRejected(
        _chunks(_bytes(xml), 2),
        'ERR_INVALID_SEQUENCE',
      );
    });

    test('missing timezone and explicit offset never inherit host timezone',
        () async {
      for (final literal in [
        '2026-12-20T00:15:02',
        '2026-12-20T08:15:02+08:00',
      ]) {
        final xml =
            '$_v2$_track${_recorderPoint(1, time: literal)}$_tail';
        final document = await _parseSmall(xml);
        final point = document.trackPoints.single;
        expect(point.rawTime, literal);
        expect(point.rawUtcFlag, '1');
        expect(point.utcTrusted, isFalse);
        expect(point.timestampMs, isNull);
        expect(document.utcCoverage, isNull);
        expect(document.timeBaseStatus, GpxTimeBaseStatus.unknown);
        expect(document.warnings, unorderedEquals([GpxWarning.invalidTime]));
      }
    });

    test('legacy local time remains literal and untrusted', () async {
      const xml = '$_root$_track'
          '<trkpt lat="1" lon="2">'
          '<time>2026-12-20T08:15:02</time></trkpt>$_tail';
      final document = await _parseSmall(xml);
      final point = document.trackPoints.single;
      expect(point.rawTime, '2026-12-20T08:15:02');
      expect(point.utcMs, isNull);
      expect(point.timestampMs, isNull);
      expect(point.utcTrusted, isFalse);
      expect(document.warnings, isEmpty);
      expect(document.timeBaseStatus, GpxTimeBaseStatus.unknown);
    });

    test('milliseconds are UTC and missing last time is not extrapolated',
        () async {
      final xml = '$_v2$_track'
          '${_recorderPoint(1, time: '2026-12-20T00:15:02.123Z')}'
          '${_recorderPoint(2, flag: '0', time: null)}$_tail';
      final document = await _parseSmall(xml);
      expect(document.utcCoverage, GpxUtcCoverage.partial);
      expect(document.timeBaseStatus, GpxTimeBaseStatus.gpsUtcPerPoint);
      expect(document.trustedPointCount, 1);
      expect(document.startMs, 1797725702123);
      expect(document.endMs, isNull);
      expect(document.trackPoints.map((p) => p.utcMs), [1797725702123, null]);
      expect(document.warnings, isEmpty);
    });
  });

  group('GpxAdmission lifecycle', () {
    test('factory produces independent single-use admissions', () async {
      const GpxAdmissionFactory create = GpxParser.new;
      final first = create();
      final second = create();
      expect(identical(first, second), isFalse);

      first.add(_bytes(_simple));
      first.add(const []);
      second.add(_bytes('$_root$_track$_point'));

      expect(() => (first as GpxParser).document, throwsStateError);
      await expectLater(second.finish(), _rejected('ERR_BAD_XML'));
      expect(() => (second as GpxParser).document, throwsStateError);

      final counts = await first.finish();
      expect(counts.rawPoints, 1);
      expect(counts.validPoints, 1);
      expect(counts.maxDepth, 4);
      final document = (first as GpxParser).document;
      expect(document.trackPoints.single.lat, 1);
      expect(() => first.add(const []), throwsStateError);
      await expectLater(first.finish(), throwsStateError);
      expect(identical(first.document, document), isTrue);
    });

    test('a good prefix never escapes a failure in a later chunk', () async {
      final parser = GpxParser();
      final GpxAdmission admission = parser;
      admission.add(_bytes('$_root$_track$_point'));
      expect(() => parser.document, throwsStateError);
      expect(
        () => admission.add(_bytes('<trkpt lat="91" lon="2"/>')),
        _rejected('ERR_INVALID_COORD'),
      );
      expect(() => parser.document, throwsStateError);
      expect(
        () => admission.add(_bytes(_tail)),
        _rejected('ERR_INVALID_COORD'),
      );
      await expectLater(admission.finish(), _rejected('ERR_INVALID_COORD'));
      expect(() => parser.document, throwsStateError);
    });

    test('closed root is still provisional until successful EOF', () async {
      final parser = GpxParser();
      parser.add(_bytes(_simple));
      expect(() => parser.document, throwsStateError);
      expect(
        () => parser.add(_bytes('<another/>')),
        _rejected('ERR_BAD_XML'),
      );
      await expectLater(parser.finish(), _rejected('ERR_BAD_XML'));
      expect(() => parser.document, throwsStateError);
    });

    test('source stream errors propagate after a complete root', () async {
      final failure = StateError('source read failed');

      Stream<List<int>> source() async* {
        yield _bytes(_simple);
        throw failure;
      }

      await expectLater(GpxParser.parse(source()), throwsA(same(failure)));
    });

    test('published document and nested collections are immutable', () async {
      final xml = '$_v2'
          '<wpt lat="0" lon="1"/>'
          '<rte><rtept lat="1" lon="0"/></rte>'
          '$_track${_recorderPoint(1)}'
          '${_recorderPoint(2, time: null)}$_tail';
      final document = await _parseSmall(xml, width: 5);
      final track = document.tracks.single;
      final segment = track.segments.single;
      final point = segment.points.first;

      expect(document.warnings, unorderedEquals([GpxWarning.missingTime]));
      expect(document.tracks.clear, throwsUnsupportedError);
      expect(document.routes.clear, throwsUnsupportedError);
      expect(document.waypoints.clear, throwsUnsupportedError);
      expect(document.warnings.clear, throwsUnsupportedError);
      expect(track.segments.clear, throwsUnsupportedError);
      expect(segment.points.clear, throwsUnsupportedError);
      expect(document.routes.single.points.clear, throwsUnsupportedError);
      expect(() => segment.points[0] = segment.points.last, throwsUnsupportedError);
      expect(point.rawTimes.clear, throwsUnsupportedError);
      expect(point.rawUtcFlags.clear, throwsUnsupportedError);
      expect(point.qualityFlags.clear, throwsUnsupportedError);

      expect(document.trackPointCount, 2);
      expect(document.trackPoints.map((p) => p.pointSeq), [1, 2]);
      expect(point.rawTimes, [_stamp]);
      expect(point.rawUtcFlags, ['1']);
      expect(point.utcMs, isNull);
      expect(document.warnings, unorderedEquals([GpxWarning.missingTime]));
    });
  });
}
