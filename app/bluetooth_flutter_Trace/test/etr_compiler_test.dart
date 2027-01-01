import 'dart:convert';
import 'dart:typed_data';

import 'package:ble_monitor/models/etr_route.dart';
import 'package:ble_monitor/models/gpx_original.dart';
import 'package:ble_monitor/services/etr_compiler.dart';
import 'package:ble_monitor/services/route_guidance.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fixtures/etr_v1_vectors.dart';

const _wgs = EtrCoordinateSystem.wgs84;
const _gcj = EtrCoordinateSystem.gcj02;
const _track = RouteSegmentKind.track;
const _le = Endian.little;

Future<EtrRouteSource> _open(String xml, {GpxOrigin? origin}) {
  final data = utf8.encode(xml);
  return EtrRouteSource.open(original(data, origin: origin), data);
}

EtrSourceRecord _record(
  EtrRouteSource source, {
  String id = 'demo',
  String revision = 'r1',
  String? sample,
  EtrCoordinateSystem system = _wgs,
  String basis = 'Fixture control',
  String comparison = 'Fixture independent comparison',
  EtrSourceConclusion conclusion = EtrSourceConclusion.measuredPass,
}) =>
    EtrSourceRecord(
      catalogId: id,
      catalogVersion: revision,
      sampleSha256: sample ?? source.blobSha256,
      basis: basis,
      independentComparison: comparison,
      conclusion: conclusion,
      system: system,
    );

EtrRoute _declared(EtrRouteSource source, RouteVersion v) =>
    source.bind(v, name: 'A').declare(_wgs, basis: 'Explicit selection');

ByteData _compile(EtrRouteSource source, int segment) {
  final v = source.select(_track, segment);
  final result = EtrCompiler.compile(_declared(source, v));
  return ByteData.sublistView(result.file.bytes);
}

void main() {
  group('A1.1 source admission and WGS84 gate', () {
    final curated = GpxOrigin.curated('demo', 'r1', 'ride.gpx');

    test('only the full admitted snapshot, never preview or partial input',
        () async {
      final data = utf8.encode(rideGpx);
      for (final bad in [
        original(data, digest: '0' * 64),
        original(data, length: data.length - 1),
        original(data, key: 'a filename'),
      ]) {
        await expectLater(
            EtrRouteSource.open(bad, data), throwsFormatException);
      }
      final old = original(data);
      final pending = EtrRouteSource.open(old, data);
      data[0] ^= 1;
      final parsed = await pending;
      expect(parsed.blobSha256, old.blobSha256);
      await expectLater(EtrRouteSource.open(old, data), throwsFormatException);
      await expectLater(_open('$gpxStart<trk>'), throwsA(isA<GpxRejected>()));
      await expectLater(
        _open('$gpxStart<rte><rtept lat="0" lon="0"/>'
            '<rtept lat="90.00000001" lon="1"/></rte></gpx>'),
        throwsA(isA<GpxRejected>()),
      );
    });

    test('external channels initially unconfirmed even with matching sample',
        () async {
      for (final origin in [
        GpxOrigin.ephemeral('android', 'ride.gpx', 'share'),
        GpxOrigin.persistentAndroidDocument('host', 'id', 'ride.gpx', 'open'),
        GpxOrigin.windows(r'C:\rides\ride.gpx', 'ride.gpx', 'picker'),
        GpxOrigin.ephemeral('windows', 'ride.gpx', 'curated'),
      ]) {
        final source = await _open(rideGpx, origin: origin);
        final v = source.select(_track, 1);
        final route = source.bind(
          v,
          name: 'A',
          record: _record(source),
          interpretation: _wgs,
        );
        expect(route.status, EtrVersionStatus.unconfirmed);
        expect(route.coordSystem, isNull);
        expect(route.coordBasis, isNull);
        expect(route.evidence, isNull);
        expect(() => EtrCompiler.compile(route), throwsStateError);
        for (final missing in ['', ' \t ', 'a\x00b']) {
          expect(
              () => route.declare(_wgs, basis: missing), throwsArgumentError);
        }
        final selected = route.declare(_wgs, basis: 'Rider choice');
        final result = EtrCompiler.compile(selected);
        expect(result.route.status, EtrVersionStatus.userDeclared);
        expect(result.route.coordBasis, 'Rider choice');
        expect(result.route.coordSystem, _wgs);
        expect(result.route.sourceKey, source.sourceKey);
        expect(result.route.evidence, isNull);
        expect(route.coordSystem, isNull);
        expect(source.geometry.document.coordSystem, isNull);
      }
    });

    test('only an exact direct measured record is verified', () async {
      final source = await _open(rideGpx, origin: curated);
      final v = source.select(_track, 1);
      for (final record in [
        null,
        _record(source, revision: 'r2'),
        _record(source, id: 'other'),
        _record(source, sample: '0' * 64),
        _record(source, conclusion: EtrSourceConclusion.unverified),
        _record(source, basis: ' '),
        _record(source, comparison: ''),
        _record(source, system: _gcj),
      ]) {
        final route = source.bind(
          v,
          name: 'A',
          record: record,
          interpretation: _wgs,
        );
        expect(route.status, EtrVersionStatus.unconfirmed);
        expect(route.coordSystem, isNull);
        expect(() => EtrCompiler.compile(route), throwsStateError);
      }
      final evidence = _record(source);
      final unset = source.bind(v, name: 'A', record: evidence);
      expect(() => EtrCompiler.compile(unset), throwsStateError);
      final valid = source.bind(
        v,
        name: 'A',
        record: evidence,
        interpretation: _wgs,
      );
      final compiled = EtrCompiler.compile(valid);
      expect(compiled.route.status, EtrVersionStatus.verified);
      expect(compiled.route.evidence, same(evidence));
      expect(compiled.route.coordBasis, evidence.basis);
      expect(compiled.route.coordSystem, _wgs);
      expect(() => valid.declare(_gcj, basis: 'Other'), throwsStateError);
    });

    test('no GCJ conversion for declared or measured versions', () async {
      final source = await _open(rideGpx, origin: curated);
      final v = source.select(_track, 1);
      final measured = source.bind(
        v,
        name: 'A',
        record: _record(source, system: _gcj),
        interpretation: _gcj,
      );
      final local = await _open(rideGpx);
      final declared = local
          .bind(local.select(_track, 1), name: 'A')
          .declare(_gcj, basis: 'Explicit selection');
      expect(measured.status, EtrVersionStatus.verified);
      expect(declared.status, EtrVersionStatus.userDeclared);
      for (final route in [measured, declared, declared.relabel('other')]) {
        expect(
          () => EtrCompiler.compile(route),
          throwsA(isA<StateError>().having(
            (e) => e.message,
            'reason',
            contains('GCJ-02 conversion disabled'),
          )),
        );
      }
    });

    test('a digest is not a version, segment, source or direction', () async {
      final source = await _open(rideGpx, origin: curated);
      final local = await _open(rideGpx);
      final version = source.select(_track, 1);
      final selected = _declared(source, version);
      final foreign = local.select(_track, 1);
      expect(foreign.blobSha256, version.blobSha256);
      expect(() => source.bind(foreign, name: 'A'), throwsArgumentError);
      final cached = version.guidance();
      expect(
        EtrCompiler.compile(selected, guidance: cached).file.fileSha256,
        EtrCompiler.compile(selected).file.fileSha256,
      );
      for (final other in [
        foreign,
        source.select(_track, 1),
        source.select(_track, 2),
        source.select(RouteSegmentKind.route, 0),
        version.reverse(),
        version.edit(),
      ]) {
        expect(
          () => EtrCompiler.compile(selected, guidance: other.guidance()),
          throwsArgumentError,
        );
      }
      final unconfirmed = source.bind(version.reverse(), name: 'B');
      expect(() => EtrCompiler.compile(unconfirmed), throwsStateError);
      final mislabeled = RouteVersion.fromGeometry(
        source.geometry,
        blobSha256: '0' * 64,
        kind: _track,
        segmentIndex: 1,
      );
      expect(() => source.bind(mislabeled, name: 'A'), throwsArgumentError);
    });

    test('a label edit has new business and ETR identities, not new trust',
        () async {
      final source = await _open(rideGpx);
      final v = source.select(_track, 1);
      final a = _declared(source, v);
      final b = a.relabel('New');
      final first = EtrCompiler.compile(a);
      final second = EtrCompiler.compile(b);
      expect(first.file.asciiLabel, 'A');
      expect(second.file.asciiLabel, 'New');
      expect(b.version.routeUid, isNot(v.routeUid));
      expect(b.version.parentUid, v.routeUid);
      expect(b.version.version, v.version + 1);
      expect(b.version.blobSha256, v.blobSha256);
      expect(b.coordBasis, a.coordBasis);
      expect(b.status, EtrVersionStatus.userDeclared);
      expect(second.file.routeId, isNot(first.file.routeId));
      expect(second.file.fileSha256, isNot(first.file.fileSha256));
      expect(first.file.matches(second.file.bytes), isFalse);
      expect(() => EtrCompiler.compile(a.relabel('  ')), throwsFormatException);
    });
  });

  group('B1.2 -> B2.1 -> B2.2 -> B2.3', () {
    test('real GPX and reverse keep source bytes and separate cue identities',
        () async {
      final bytes = utf8.encode(rideGpx);
      final originalBytes = Uint8List.fromList(bytes);
      final (out, back) = await rideVersions(bytes);
      expect(bytes, originalBytes);
      expect(out.route.version.blobSha256, sha256.convert(bytes).toString());
      expect(out.route.version.segmentRef, (trackIndex: 0, segmentIndex: 1));
      expect(back.route.version.parentUid, out.route.version.routeUid);
      expect(back.route.version.isReversed, isTrue);
      expect(out.file.fileSha256, isNot(back.file.fileSha256));
      expect(out.file.routeId, isNot(back.file.routeId));
      expect(back.file.asciiLabel, 'Back');
      final a = ByteData.sublistView(out.file.bytes);
      final b = ByteData.sublistView(back.file.bytes);
      for (final file in [a, b]) {
        expect(file.getUint32(8, _le), 7);
        expect(file.getUint32(12, _le), 7);
        expect(file.getUint32(16, _le), 3);
        expect(file.getUint32(24, _le), 557);
        expect(file.getUint32(60, _le), 144);
        expect(file.getUint32(64, _le), 256);
      }
      // E/W legs 111.319 m, N leg 0.111 m. Two different pivots at
      // metre 111. Smooth both to 111 m; the gap breaks all climbs.
      List<(int, int, int)> points(ByteData f) => [
            for (var i = 0; i < 7; i++)
              (
                f.getUint32(152 + 16 * i, _le),
                f.getInt16(156 + 16 * i, _le),
                f.getUint16(158 + 16 * i, _le),
              ),
          ];
      expect(points(a), [
        (0, 100, 65535),
        (111, 111, 0),
        (111, 111, 1),
        (223, 130, 65535),
        (334, -32768, 65535),
        (445, 40, 2),
        (557, 20, 65535),
      ]);
      expect(points(b), [
        (0, 20, 65535),
        (111, 40, 0),
        (223, -32768, 65535),
        (334, 130, 65535),
        (445, 111, 1),
        (445, 111, 2),
        (557, 100, 65535),
      ]);
      List<(int, int, int, int, int, int)> cues(ByteData f) => [
            for (var i = 256; i <= 288; i += 16)
              (
                f.getUint32(i, _le),
                f.getUint32(i + 4, _le),
                f.getUint8(i + 8),
                f.getUint8(i + 9),
                f.getInt16(i + 10, _le),
                f.getUint32(i + 12, _le),
              ),
          ];
      expect(cues(a), [
        (111, 1, 2, 0, -90, 16),
        (111, 2, 3, 0, 90, 0xffffffff),
        (445, 5, 1, 1, 0, 21),
      ]);
      expect(cues(b), [
        (111, 1, 1, 1, 0, 16),
        (445, 4, 2, 0, -90, 0xffffffff),
        (445, 5, 3, 0, 90, 21),
      ]);
      expect((a.getUint32(28, _le), a.getUint32(32, _le)), (30, 20));
      expect((b.getUint32(28, _le), b.getUint32(32, _le)), (20, 30));
      expect([a.getUint16(20, _le), b.getUint16(20, _le)], [2, 1]);
    });

    test('two 2-point segments restart distance and keep their endpoints',
        () async {
      final source = await _open(
        '$gpxStart<trk><trkseg><trkpt lat="0" lon="0"/>'
        '<trkpt lat="0" lon="0.000009"/></trkseg>'
        '<trkseg><trkpt lat="0" lon="100"><ele>-0.5</ele></trkpt>'
        '<trkpt lat="0" lon="100.00045"><ele>0.5</ele></trkpt>'
        '</trkseg></trk></gpx>',
      );
      final a = _compile(source, 0);
      final b = _compile(source, 1);
      expect(a.buffer.asUint8List(), writeVector('min').bytes);
      expect(a.getUint32(24, _le), 1);
      expect(a.getInt32(164, _le), 90);
      expect(b.getUint32(152, _le), 0);
      expect(b.getUint32(168, _le), 50);
      expect(b.getInt32(148, _le), 1000000000);
      expect(b.getInt32(164, _le), 1000004500);
      expect(b.getInt16(156, _le), -1);
      expect(b.getInt16(172, _le), 1);
    });

    test('empty, singleton and valid segments have independent results',
        () async {
      final source = await _open(
        '$gpxStart<trk><trkseg/><trkseg><trkpt lat="0" lon="2"/></trkseg>'
        '<trkseg><trkpt lat="0" lon="0"/><trkpt lat="0" lon="0.000009"/>'
        '</trkseg></trk></gpx>',
      );
      for (final (index, reason) in [(0, 'emptySegment'), (1, 'singlePoint')]) {
        expect(
          () => _compile(source, index),
          throwsA(isA<StateError>().having(
            (e) => e.message,
            'segment',
            contains(reason),
          )),
        );
      }
      expect(_compile(source, 2).getUint32(24, _le), 1);
    });

    test('769 and 50000 locked fixes do not share tables or distance',
        () async {
      final xml = StringBuffer('$gpxStart<trk>');
      for (final n in [769, 50001, 50000]) {
        xml.write('<trkseg>');
        for (var i = 0; i < n; i++) {
          final lon = (i / 100000).toStringAsFixed(5);
          xml.write('<trkpt lat="0" lon="$lon"><sym>Flag</sym></trkpt>');
        }
        xml.write('</trkseg>');
      }
      final input = await _open('${xml.toString()}</trk></gpx>');
      expect(
        () => _compile(input, 1),
        throwsA(isA<StateError>().having(
          (e) => e.message,
          'mandatory point limit',
          contains('tooManyPoints'),
        )),
      );
      for (final (i, n) in [(0, 769), (2, 50000)]) {
        final d = _compile(input, i);
        expect(d.getUint32(12, _le), n);
        expect(d.getUint32(16, _le), 0);
        expect(d.getUint32(152, _le), 0);
        expect(d.getUint32(64, _le), 144 + n * 16);
        expect(d.getInt32(148 + (n - 1) * 16, _le), (n - 1) * 100);
        expect(d.getUint32(24, _le), i == 0 ? 855 : 55659);
      }
    });

    test('business conflicts reach the caller with all original hints',
        () async {
      final source = await _open(rideGpx);
      final v = source.select(_track, 1);
      final at = v.geometry.source.points[1];
      final manual = v.manual(at, RouteTurn.straight);
      final conflict = v.edit(add: [manual]);
      final route = _declared(source, conflict);
      try {
        EtrCompiler.compile(route);
        fail('unresolved conflict produced an ETR');
      } on RouteCueConflict catch (error) {
        expect(error.conflicts[at.sourceIndex], [v.hints.single, manual]);
      }
      final fixed = conflict.edit(remove: [manual]);
      expect(_declared(source, fixed).status, EtrVersionStatus.userDeclared);
      expect(EtrCompiler.compile(_declared(source, fixed)).file.length,
          greaterThan(192));
    });
  });
}
