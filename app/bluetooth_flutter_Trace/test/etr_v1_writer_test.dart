import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ble_monitor/services/etr_v1_writer.dart';
import 'package:ble_monitor/services/route_guidance.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fixtures/etr_v1_vectors.dart';

// Frozen A2.2 R2 accept and summary columns (SHA-256 of truth metadata:
// 9928dcb3af6dec342069d60420bba29058da6d6edafd44c8cf57f2997d781734).
// These literals are checks, never input to the writer.
const _accept = <String, (int, int, String, int, String)>{
  'min': (
    192, 0x70d1ebf4, '65e7cfe140fb385c', 0xad1dbef5,
    'a5100e07348cc215e2376006d617d428b347b2e1588d1d002a06d091fb2314c3',
  ),
  'zero': (
    208, 0xc0d6cc27, '3a25992b450b09bd', 0x5c226c15,
    '0653c8fdb02606d08850cd6edc7a6be2de23449e8e98bfbafa81780f6e5103e5',
  ),
  'u32': (
    192, 0xadcabb0c, 'a0c51c64a817b516', 0x65b0c843,
    '07c0e7ac755bae037e94651b7a02cf4197e1bcb8da0e559c4a0d850d80644476',
  ),
  'up': (
    200, 0xbf8d19ce, 'a7a88cd7e196ab05', 0x45689882,
    'bd352f2a49378161fd0ece768027fb76eb1f6221cc85c7a5a5b1e9562efaee47',
  ),
  'down': (
    200, 0x705282d0, '5b27cf5e2308b1e3', 0x14e905fa,
    '4048f7a3ced78152e29a4a5d5dbbdfb64bd663cd2031f2a5da0595cb0acad6d3',
  ),
  'neg': (
    200, 0x2af2c94c, 'b6b07b158c3b3968', 0xfe710b9c,
    'f035bef7ab297f08ec67594fb9512255d928a4e7e2b383baffa5b039b3195d0f',
  ),
  'back': (
    200, 0x287f02d5, '70dfdd417659e7e8', 0x2b0b288d,
    '4b985fb57de9b246224817a00d3e91bb9ca33a88a7bf0b819194fcfde4da397c',
  ),
  'gap': (
    304, 0x0eb9a813, '3b207bf307faa73d', 0x213f73ca,
    '7ee4f221fbdf5e0d195e66523a8b4d6de384d6cb6dbe35e09b3c08329bb2afd9',
  ),
  'hole': (
    220, 0xe1bf3bd1, 'dffede9cc0b3bb27', 0x7493bb08,
    '7ac02c60720be71649cf4f7771be0374bad6988a8087c9b4f2928de0fc098ad6',
  ),
  'inside': (
    212, 0xd575872f, '0efe937ae4df72ae', 0xc64fa8c2,
    '7edada156e17619e5add537ef57d0e7cc4a8b0f33e482021fa16717a8a21eb10',
  ),
  'edge': (
    2240, 0xc80df6d9, '0257ffd99b8a0e7a', 0x81759c30,
    'a2c543b1fd0c8d518fd4efd7b9f86f8d168b55852e11545bfcdda31d72d0a3fa',
  ),
  'next': (
    2164, 0x3033abe7, '2b53f9100775a6f7', 0x679489f8,
    '22cd68d5fa96acacecd80a109f2b2fe27e9618bf6eed7a6b2e3e581fc23a8163',
  ),
  'wide': (
    2240, 0x192d1343, '4d63c87d76742d16', 0xc3d5f97e,
    '74490cd2ab2f2e36645a0003083d75c61f6170934a6f8e67dd4bd4cc3b946b6d',
  ),
  'turn': (
    462, 0xb09022f9, 'f026454f6f4aaf30', 0x19f04e01,
    '9e8ea93e6c9d311b7749b16aef5369c3fafb468010a243375c50df3c8c68761a',
  ),
  'window': (
    12992, 0x27a9b6ac, 'acbe08b96ff12924', 0xc3474fbe,
    '47963202b8bb9aaf74853546d4a04d290df0b43bb9d44b4bc2cd9631303c8d7d',
  ),
  'max': (
    937343, 0xb20e42ed, '460b8eb2a7120d99', 0xf4a5a946,
    'c22aef286bd2c7e98fe3c911df3b74cd17b367bfe304eab2b881ab27224b7a13',
  ),
  'leading': (
    192, 0x4676e151, '000a000589fa1b32', 0xef45c7bf,
    '88e2d250ca26dd14a8bc7c501655c202326d2946d9d744b911a74aefddfdf8ab',
  ),
  'unicode': (
    192, 0x222e4d53, '567451401894bb81', 0x0455e5c9,
    'dc3fa310738860914a096a1c9a38884f0bc33ac4ee140e1260c4027d9d81492f',
  ),
  'edit': (
    192, 0x59195f06, 'b8082bdb7d0743b3', 0xfffac523,
    '084e58191447e4032feb0779d3b69ceb8df9b736e1033894a7c400258c106d29',
  ),
  'angle180': (
    462, 0x9ed3d6e1, '27cc7aad70a12439', 0xdbda1d54,
    '62db0d17536254db94ee14c14fc2a7bc7f0b75ddd2ef47c8050b4f342d935c0b',
  ),
};

// Flags, N,Q,C,K, D, gain, loss, step; five offsets and string bytes.
const _summary = <String, List<int>>{
  'min': [0, 2, 0, 0, 0, 1, 0, 0, 0, 144, 176, 176, 176, 176, 16],
  'zero': [1, 3, 0, 0, 0, 0, 65534, 65534, 0, 144, 192, 192, 192, 192, 16],
  'u32': [0, 2, 0, 0, 0, 4294967295, 0, 0, 0, 144, 176, 176, 176, 176, 16],
  'up': [5, 2, 0, 0, 3, 50, 1, 0, 25, 144, 176, 176, 176, 184, 16],
  'down': [5, 2, 0, 0, 3, 50, 0, 1, 25, 144, 176, 176, 176, 184, 16],
  'neg': [5, 2, 0, 0, 3, 50, 0, 1, 25, 144, 176, 176, 176, 184, 16],
  'back': [5, 2, 0, 0, 3, 50, 1, 0, 25, 144, 176, 176, 176, 184, 16],
  'gap': [5, 8, 0, 0, 7, 150, 50, 0, 25, 144, 272, 272, 272, 288, 16],
  'hole': [5, 3, 0, 0, 5, 99, 0, 0, 25, 144, 192, 192, 192, 204, 16],
  'inside': [5, 3, 0, 0, 2, 2, 0, 0, 25, 144, 192, 192, 192, 196, 16],
  'edge': [5, 2, 0, 0, 1024, 25575, 0, 0, 25, 144, 176, 176, 176, 2224, 16],
  'next': [5, 2, 0, 0, 985, 25576, 0, 0, 26, 144, 176, 176, 176, 2148, 16],
  'wide': [
    5, 2, 0, 0, 1024, 67042305, 65534, 0, 65535,
    144, 176, 176, 176, 2224, 16,
  ],
  'turn': [15, 7, 7, 2, 5, 100, 8, 0, 25, 144, 256, 368, 400, 412, 50],
  'window': [
    0, 769, 33, 0, 0, 768, 0, 0, 0,
    144, 12448, 12976, 12976, 12976, 16,
  ],
  'max': [
    7, 50000, 4095, 256, 1024, 50127, 256, 0, 49,
    144, 800144, 865664, 869760, 871808, 65535,
  ],
};

const _le = Endian.little;

void _checkFields(String key, EtrFile file) {
  final bytes = file.bytes;
  final d = ByteData.sublistView(bytes);
  int u16(int at) => d.getUint16(at, _le);
  int i16(int at) => d.getInt16(at, _le);
  int u32(int at) => d.getUint32(at, _le);
  int i32(int at) => d.getInt32(at, _le);
  final (size, payloadCrc, id, headerCrc, digest) = _accept[key]!;
  final base = switch (key) {
    'leading' || 'edit' || 'unicode' => 'min',
    'angle180' => 'turn',
    _ => key,
  };
  final summary = _summary[base]!;
  expect(bytes.length, size);
  expect(file.length, size);
  expect(file.routeId, id);
  expect(file.path, '/Route/$id.etr');
  expect(file.fileSha256, digest);
  expect(sha256.convert(bytes).toString(), digest);
  expect(ascii.decode(bytes.sublist(0, 4)), 'ETR1');
  expect([u16(4), u16(6), u16(138)], [1, 144, 0]);
  expect(u32(84), payloadCrc);
  expect(u32(140), headerCrc);
  expect(u32(80), size);
  expect(
    bytes
        .sublist(52, 60)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join(),
    id,
  );
  expect([
    u32(8),
    u32(12),
    u32(16),
    u16(20),
    u16(22),
    u32(24),
    u32(28),
    u32(32),
    u16(136),
    u32(60),
    u32(64),
    u32(68),
    u32(72),
    u32(76),
    size - u32(76),
  ], summary);

  final n = summary[1];
  final bbox = switch (base) {
    'wide' => [-900000000, -1800000000, 900000000, 1800000000],
    'max' => [0, 0, 0, 4511430],
    _ => [0, 0, 0, 90 * (n - 1)],
  };
  expect([i32(36), i32(40), i32(44), i32(48)], bbox);
  final title = switch (base) {
    'turn' => turnName,
    _ => key == 'unicode' ? mountain : 'A',
  };
  final label = switch (key) {
    'turn' || 'angle180' => turnLabel,
    'leading' => '196',
    'edit' => 'B',
    'unicode' => 'R11d0d7ba',
    _ => 'A',
  };
  expect(file.name, title);
  expect(file.asciiLabel, label);
  final strings = summary[13];
  final titleBytes = utf8.encode(title);
  expect(bytes.sublist(88, 136), [
    ...titleBytes,
    ...List.filled(48 - titleBytes.length, 0),
  ]);
  expect(bytes.sublist(strings, strings + 16), [
    ...label.codeUnits,
    ...List.filled(16 - label.length, 0),
  ]);

  final values = [
    for (var i = 0; i < summary[4]; i++) i16(summary[12] + 2 * i),
  ];
  final heights = switch (base) {
    'up' => [100, 101, 101],
    'down' => [101, 101, 100],
    'neg' => [-100, -101, -101],
    'back' => [-101, -101, -100],
    'gap' => [-32768, -32768, -32768, 25, 30, 65, -32768],
    'hole' => [2, -32768, -32768, -32768, 7],
    'inside' => [-32768, -32768],
    'turn' => [0, 2, 4, 6, 8],
    'edge' => List.filled(1024, 1),
    'next' => List.filled(985, 1),
    'wide' =>
      List.generate(1024, (i) => -32767 + 64 * i + (62 * i + 511) ~/ 1023),
    'max' => List.generate(1024, (i) => math.min(256, i * 49 ~/ 100)),
    _ => <int>[],
  };
  expect(values, heights);
  expect(
    bytes.sublist(summary[12] + 2 * heights.length, strings),
    heights.length.isOdd ? [0, 0] : isEmpty,
  );
  if (base == 'turn') {
    expect(
        bytes.sublist(strings + 16), [65, 0, ...utf8.encode(turnCueName), 0]);
  }

  // Independent window and simultaneous-maximum formulas, including all
  // record references. Avoid constructing tens of thousands of matchers.
  for (var i = 0; i < n; i++) {
    final off = 144 + i * 16;
    final ref = switch (base) {
      'max' when i < 4095 => i,
      'window' when i >= 224 && i <= 256 => i - 224,
      'turn' => i,
      _ => 65535,
    };
    final lon = switch (base) {
      'max' when i == 49999 => 4511430,
      'wide' => i == 0 ? -1800000000 : 1800000000,
      _ => i * 90,
    };
    final lat = base == 'wide' ? (i == 0 ? -900000000 : 900000000) : 0;
    if (i32(off) != lat || i32(off + 4) != lon || u16(off + 14) != ref) {
      fail('$key point $i coordinate or cue index');
    }
    if (base == 'max') {
      if (u32(off + 8) != (i == 49999 ? 50127 : i) ||
          i16(off + 12) != math.min(256, i ~/ 100)) {
        fail('max point $i');
      }
    } else if (base == 'window') {
      if (u32(off + 8) != (i == 256 ? 255 : i) || i16(off + 12) != -32768) {
        fail('window point $i');
      }
    }
  }
  for (var i = 0; i < summary[2]; i++) {
    final off = summary[10] + i * 16;
    final row = (
      u32(off),
      u32(off + 4),
      bytes[off + 8],
      bytes[off + 9],
      i16(off + 10),
      u32(off + 12),
    );
    if (base == 'max') {
      if (row != (i, i, 1, 1, 0, 16 * (i + 1))) fail('max cue $i');
    } else if (base == 'window') {
      expect(row, (math.min(224 + i, 255), 224 + i, 1, 1, 0, 0xffffffff));
    } else {
      expect(
          row,
          [
            (0, 0, 1, 1, 0, 16),
            (0, 1, 2, 3, -90, 18),
            (25, 2, 3, 0, 90, 0xffffffff),
            (25, 3, 4, 0, -150, 0xffffffff),
            (50, 4, 5, 0, 150, 0xffffffff),
            (75, 5, 6, 0, key == 'turn' ? -180 : 180, 0xffffffff),
            (100, 6, 7, 0, 0, 0xffffffff),
          ][i]);
    }
  }
  for (var i = 0; i < summary[3]; i++) {
    final off = summary[11] + 16 * i;
    final row = (
      u32(off),
      u32(off + 4),
      u16(off + 8),
      i16(off + 10),
      i16(off + 12),
      bytes[off + 14],
      bytes[off + 15],
    );
    expect(
      row,
      base == 'max'
          ? (100 * i, 100 * (i + 1), 1, 10, 1000, 0, 0)
          : (50 * i, 50 * (i + 1), 4, 80, 80, 5 * i, 0),
    );
  }
}

void main() {
  group('A2.2 valid fields, CRCs, short IDs and full SHA-256', () {
    test('complete independent corpus and IEEE CRC32 check', () {
      expect(vectorNames, unorderedEquals(_accept.keys));
      expect(vectorNames, hasLength(20));
      expect(EtrV1Writer.crc32(utf8.encode('123456789')), 0xcbf43926);
    });

    for (final key in vectorNames) {
      test(key, () => _checkFields(key, writeVector(key)));
    }
  });

  group('R2 writer-only quantization and arithmetic', () {
    EtrPoint quantize({
      double lat = 0,
      double lon = 0,
      double dist = 0,
      double? ele,
    }) =>
        EtrPoint.quantize(
          latitude: lat,
          longitude: lon,
          distanceMeters: dist,
          elevationMeters: ele,
        );

    test('validate degrees before E7 rounding; exact halves away from zero',
        () {
      final p = quantize(lat: 0.00000005, lon: -0.00000005, dist: 0.5);
      expect((p.latE7, p.lonE7, p.distM, p.eleM), (1, -1, 1, null));
      expect(quantize(lat: 90).latE7, 900000000);
      expect(quantize(lon: -180).lonE7, -1800000000);
      expect(quantize(ele: -0.5).eleM, -1);
      expect(quantize(ele: 0.5).eleM, 1);
      expect(quantize(ele: 32767.49).eleM, 32767);
      expect(quantize(dist: 4294967295.49).distM, 4294967295);
      expect(() => quantize(lat: 90.00000001), throwsArgumentError);
      expect(() => quantize(lon: -180.00000001), throwsArgumentError);
      expect(() => quantize(ele: 32767.5), throwsArgumentError);
      expect(() => quantize(ele: -32767.5), throwsArgumentError);
      expect(() => quantize(dist: 4294967295.5), throwsArgumentError);
      expect(() => quantize(dist: -0.01), throwsArgumentError);
      for (final value in [double.nan, double.infinity, -double.infinity]) {
        expect(() => quantize(lat: value), throwsArgumentError);
        expect(() => quantize(lon: value), throwsArgumentError);
        expect(() => quantize(dist: value), throwsArgumentError);
        expect(() => quantize(ele: value), throwsArgumentError);
      }
    });

    test('physical guard distinct from maximum compact size', () {
      for (final n in [192, 937343, 1048575, 1048576]) {
        EtrV1Writer.checkFileSize(n);
      }
      expect(() => EtrV1Writer.checkFileSize(191), throwsRangeError);
      expect(() => EtrV1Writer.checkFileSize(1048577), throwsRangeError);
    });

    test('table arithmetic stays wide; true signed overflow is rejected', () {
      const end = EtrV1Writer.tableEnd;
      expect(end(0, 268435458, 16), 4294967328);
      expect(end(0, 268435456, 16), 4294967296);
      expect(end(4294967280, 2, 16), 4294967312);
      expect(EtrV1Writer.align4(end(4294967292, 3, 2)), 4294967300);
      expect(end(4294967294, 2, 1), 4294967296);
      const largest = 0x7fffffffffffffff;
      expect(end(largest - 1, 1, 1), largest);
      expect(() => end(largest, 1, 1), throwsRangeError);
      expect(() => end(0, largest, 2), throwsRangeError);
      expect(() => EtrV1Writer.align4(largest), throwsRangeError);
    });

    test('one over each maximum rejects the named table, never truncates', () {
      final bad = <String, EtrFile Function()>{
        'pointCount': () => denseVector(n: 50001),
        'cueCount': () => denseVector(q: 4096),
        'climbCount': () => denseVector(c: 257),
        'profileCount': () => denseVector(k: 1025),
        'stringSize': () => denseVector(tail: 15),
        'profileStepM': () => EtrV1Writer.encode(
              name: 'stepOver',
              points: const [
                EtrPoint(0, 0, 0, -32767),
                EtrPoint(0, 90, 67042306, 32767),
              ],
            ),
      };
      for (final entry in bad.entries) {
        expect(
          entry.value,
          throwsA(isA<RangeError>().having((e) => e.name, 'field', entry.key)),
        );
      }
    });
  });

  group('Fail closed on invalid fields and associations', () {
    const first = EtrPoint(0, 0, 0, 1);
    const last = EtrPoint(0, 90, 100, 2);
    EtrFile encode({
      String name = 'A',
      String? label,
      List<EtrPoint> points = const [first, last],
      List<EtrCue> cues = const [],
      List<RouteClimb> climbs = const [],
      ({int stepM, List<int?> samples})? profile,
    }) =>
        EtrV1Writer.encode(
          name: name,
          asciiLabel: label,
          points: points,
          cues: cues,
          climbs: climbs,
          expectedProfile: profile,
        );

    test('bad point counts, ranges, order and reserved height', () {
      for (final points in const <List<EtrPoint>>[
        [],
        [first],
        [last, last],
        [first, last, EtrPoint(0, 0, 99, null)],
        [first, EtrPoint(900000001, 0, 1, 1)],
        [first, EtrPoint(0, -1800000001, 1, 1)],
        [first, EtrPoint(0, 0, 4294967296, null)],
        [first, EtrPoint(0, 0, 1, -32768)],
        [first, EtrPoint(0, 0, 1, 32768)],
      ]) {
        expect(() => encode(points: points), throwsRangeError);
      }
    });

    test('conflict preserves every affected point and cue ordinal', () {
      const a = EtrCue(pointIndex: 0, type: 1, flags: 1, angleDeg: 0);
      const b = EtrCue(pointIndex: 1, type: 7, angleDeg: 0);
      try {
        encode(cues: [a, b, a, b, a]);
        fail('writer accepted duplicate cues');
      } on EtrCueConflict catch (error) {
        expect(error.cueIndicesByPoint, {
          0: [0, 2, 4],
          1: [1, 3],
        });
      }
      expect(() => encode(cues: [b, a]), throwsRangeError);
    });

    test('no runtime codes, early FINISH, bad flags, angle or index', () {
      for (final type in [0, 8, 9, 10, 11, 257]) {
        expect(
          () => encode(cues: [EtrCue(pointIndex: 0, type: type, angleDeg: 0)]),
          throwsRangeError,
        );
      }
      for (final cue in const [
        EtrCue(pointIndex: 2, type: 1, angleDeg: 0),
        EtrCue(pointIndex: -1, type: 1, angleDeg: 0),
        EtrCue(pointIndex: 0, type: 1, flags: 4, angleDeg: 0),
        EtrCue(pointIndex: 0, type: 6, angleDeg: -181),
        EtrCue(pointIndex: 0, type: 6, angleDeg: 181),
      ]) {
        expect(() => encode(cues: [cue]), throwsRangeError);
      }
      for (final cue in const [
        EtrCue(pointIndex: 0, type: 7, angleDeg: 0),
        EtrCue(pointIndex: 0, type: 2, angleDeg: 90),
        EtrCue(pointIndex: 0, type: 5, angleDeg: -90),
      ]) {
        expect(() => encode(cues: [cue]), throwsFormatException);
      }
    });

    test('climb interval, grade and narrowing constraints', () {
      for (final bad in [
        [climb(-1, 10)],
        [climb(0, 101)],
        [climb(25, 25)],
        [climb(0, 50), climb(49, 100)],
        [climb(0, 50, gain: -1)],
        [climb(0, 50, gain: 65536)],
        [climb(0, 50, average: -32769)],
        [climb(0, 50, maximum: 9)],
        [climb(0, 50, maximum: 32768)],
        [climb(0, 50, category: 6)],
      ]) {
        expect(() => encode(climbs: bad), throwsRangeError);
      }
    });

    test('climbs cannot cross or interpolate over missing measurements', () {
      for (final bad in const [
        [first, EtrPoint(0, 45, 50, null), last],
        [EtrPoint(0, 0, 0, null), EtrPoint(0, 90, 100, null)],
        [EtrPoint(0, 0, 0, null), last],
        [first, EtrPoint(0, 90, 100, null)],
      ]) {
        expect(
          () => encode(points: bad, climbs: [climb(10, 90)]),
          throwsFormatException,
        );
      }
      for (final profile in const <({int stepM, List<int?> samples})>[
        (stepM: 0, samples: []),
        (stepM: 26, samples: [1, 1, 2, 2, 2]),
        (stepM: 25, samples: [1, 1, null, 2, 2]),
        (stepM: 25, samples: [1, 1, 1, 2, 2]),
      ]) {
        expect(() => encode(profile: profile), throwsFormatException);
      }
    });

    test('strict UTF-8, valid supplementary characters and label bounds', () {
      for (final bad in ['', '\x00', 'a\x00b', '\ud800', '\udfff', 'a' * 48]) {
        expect(() => encode(name: bad), throwsFormatException);
        expect(
          () => encode(cues: [
            EtrCue(pointIndex: 0, type: 1, angleDeg: 0, name: bad),
          ]),
          throwsFormatException,
        );
      }
      for (final label in ['', '   ', '\x1f', '\x7f', mountain, 'a' * 16]) {
        expect(
            () => encode(name: mountain, label: label), throwsFormatException);
      }
      const astral = '\u{20000}';
      expect(encode(name: astral).name, astral);
      expect(() => encode(name: astral * 12), throwsFormatException);
      expect(
        () => encode(cues: [
          EtrCue(pointIndex: 0, type: 1, angleDeg: 0, name: astral * 8),
        ]),
        throwsFormatException,
      );
      expect(encode(name: '  An A~ ').asciiLabel, '  An A~ ');
      expect(encode(name: mountain).asciiLabel, 'R11d0d7ba');
      expect(encode(name: ' ' * 3).asciiLabel, matches(r'^R[0-9a-f]{8}$'));
    });

    test('readback checks the final bytes, not length or short ID', () {
      final f = writeVector('min');
      final b = f.bytes;
      expect(f.matches(b), isTrue);
      b[156] ^= 1;
      expect(f.matches(b), isFalse);
      expect(f.matches(f.bytes), isTrue);
      expect(f.matches(Uint8List.sublistView(b, 1)), isFalse);
      expect(f.matches(writeVector('edit').bytes), isFalse);
    });

    test('display fallback, truncation and duplicate names retain identity',
        () {
      final unicode = writeVector('unicode');
      expect(unicode.displayName((_) => true), mountain);
      expect(unicode.displayName((s) => s != mountain), 'R11d0d7ba');
      expect(unicode.displayName((_) => false), '567451401894bb81');
      final a = encode(name: 'North trail A');
      final b = encode(name: 'North trail B');
      final labels = EtrFile.listNames(
        [a, b, writeVector('min'), writeVector('edit')],
        canRender: (_) => true,
        maxRunes: 10,
      );
      expect(labels.toSet(), hasLength(4));
      expect(labels.first, 'North t#${a.routeId.substring(14)}');
      expect(labels[1], 'North t#${b.routeId.substring(14)}');
      expect(labels[2], 'A#5c');
      expect(labels[3], 'A#b3');
      final u32 = writeVector('u32');
      final wide = writeVector('wide');
      List<String> names(int width) => EtrFile.listNames(
            [u32, u32, wide],
            canRender: (_) => true,
            maxRunes: width,
          );
      expect(names(10), ['A#516', 'A#516', 'A#d16']);
      expect(names(3), ['516', '516', 'd16']);
      expect(() => names(2), throwsStateError);
    });
  });
}
