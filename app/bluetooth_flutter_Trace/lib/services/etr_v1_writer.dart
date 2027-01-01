import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'route_geometry.dart';
import 'route_guidance.dart';

const _missing = -32768;
const _u32Max = 0xffffffff;
const _i64Max = 0x7fffffffffffffff;

void _range(int value, int min, int max, String field) {
  if (value < min || value > max) {
    throw RangeError.range(value, min, max, field);
  }
}

/// WGS84 storage fields. Only null represents a missing measurement;
/// passing the reserved wire value as an actual height is an error.
final class EtrPoint {
  const EtrPoint(this.latE7, this.lonE7, this.distM, this.eleM);

  factory EtrPoint.quantize({
    required double latitude,
    required double longitude,
    required double distanceMeters,
    required double? elevationMeters,
  }) {
    if (!latitude.isFinite || latitude.abs() > 90) {
      throw ArgumentError.value(latitude, 'latitude');
    }
    if (!longitude.isFinite || longitude.abs() > 180) {
      throw ArgumentError.value(longitude, 'longitude');
    }
    if (!distanceMeters.isFinite ||
        distanceMeters < 0 ||
        distanceMeters >= _u32Max + 0.5) {
      throw ArgumentError.value(distanceMeters, 'distanceMeters');
    }
    if (elevationMeters != null &&
        (!elevationMeters.isFinite || elevationMeters.abs() >= 32767.5)) {
      throw ArgumentError.value(elevationMeters, 'elevationMeters');
    }
    // Dart round() breaks exact ties away from zero.
    return EtrPoint(
      (latitude * 1e7).round(),
      (longitude * 1e7).round(),
      distanceMeters.round(),
      elevationMeters?.round(),
    );
  }

  final int latE7;
  final int lonE7;
  final int distM;
  final int? eleM;
}

final class EtrCue {
  const EtrCue({
    required this.pointIndex,
    required this.type,
    required this.angleDeg,
    this.flags = 0,
    this.name,
  });

  final int pointIndex;
  final int type;
  final int flags;
  final int angleDeg;
  final String? name;
}

final class EtrCueConflict implements Exception {
  EtrCueConflict._(Map<int, List<int>> groups)
      : cueIndicesByPoint = Map.unmodifiable({
          for (final entry in groups.entries)
            if (entry.value.length > 1)
              entry.key: List<int>.unmodifiable(entry.value),
        });

  final Map<int, List<int>> cueIndicesByPoint;

  @override
  String toString() => 'ETR cue conflicts: $cueIndicesByPoint';
}

/// Sealed bytes, not proof of source admission or permission to send.
final class EtrFile {
  EtrFile._(this._bytes, this.routeId, this.name, this.asciiLabel)
      : fileSha256 = sha256.convert(_bytes).toString();

  final Uint8List _bytes;
  final String routeId;
  final String fileSha256;
  final String name;
  final String asciiLabel;

  String get path => '/Route/$routeId.etr';
  int get length => _bytes.length;
  Uint8List get bytes => Uint8List.fromList(_bytes);

  bool matches(Uint8List reopened) =>
      reopened.length == length &&
      sha256.convert(reopened).toString() == fileSha256;

  String displayName(bool Function(String) canRender) {
    if (name.trim().isNotEmpty && canRender(name)) return name;
    return canRender(asciiLabel) ? asciiLabel : routeId;
  }

  /// Only for already valid files. Recheck after truncation and each suffix
  /// extension, including collisions with otherwise unique literal names.
  static List<String> listNames(
    List<EtrFile> files, {
    required bool Function(String) canRender,
    required int maxRunes,
  }) {
    if (maxRunes <= 0) throw RangeError.value(maxRunes, 'maxRunes');
    final identities = <String, String>{};
    for (final f in files) {
      final known = identities[f.routeId] ??= f.fileSha256;
      if (known != f.fileSha256) {
        throw StateError('ETR short ID collision');
      }
    }
    final labels = [
      for (final f in files) f.displayName(canRender).runes.toList(),
    ];
    final suffixes = <String, int>{};
    while (true) {
      final seen = <String, String>{};
      final ambiguous = <String>{};
      final titles = <String>[];
      for (var i = 0; i < files.length; i++) {
        final id = files[i].routeId;
        final n = suffixes[id] ?? 0;
        final suffix = n == 0 ? '' : '#${id.substring(16 - n)}';
        final available = maxRunes - suffix.length;
        final title = available <= 0
            ? id.substring(math.max(0, 16 - maxRunes))
            : String.fromCharCodes(labels[i].take(available)) + suffix;
        final other = seen[title];
        if (other != null && other != id) ambiguous.addAll([other, id]);
        seen[title] = id;
        titles.add(title);
      }
      if (ambiguous.isEmpty) return titles;
      var extended = false;
      for (final id in ambiguous) {
        final n = suffixes[id] ?? 0;
        if (n < 16 && n < maxRunes) {
          suffixes[id] = math.max(2, n + 1);
          extended = true;
        }
      }
      if (!extended) {
        throw StateError('ETR list width cannot disambiguate IDs');
      }
    }
  }
}

/// Low-level R2 format encoder. This has no GPX, coordinate-selection,
/// version or transfer API. Business callers must use EtrCompiler.
abstract final class EtrV1Writer {
  static const _headerSize = 144;
  static const _labelSize = 16;
  static const _stride = 16;

  /// The independent physical guard is not a compact-layout check.
  static void checkFileSize(int value) =>
      _range(value, 192, 1048576, 'fileSize');

  static int tableEnd(int offset, int count, int width) {
    if (offset < 0 ||
        count < 0 ||
        width <= 0 ||
        count > (_i64Max - offset) ~/ width) {
      throw RangeError('ETR table arithmetic overflow');
    }
    return offset + count * width;
  }

  static int align4(int offset) => tableEnd(offset, 1, 3) & ~3;

  static EtrFile encode({
    required String name,
    String? asciiLabel,
    bool loop = false,
    required List<EtrPoint> points,
    List<EtrCue> cues = const [],
    List<RouteClimb> climbs = const [],
    ({int stepM, List<int?> samples})? expectedProfile,
  }) {
    _range(points.length, 2, SegmentGeometry.etrPointLimit, 'pointCount');
    _range(cues.length, 0, RouteGuidance.maxCues, 'cueCount');
    _range(climbs.length, 0, RouteGuidance.maxClimbs, 'climbCount');
    if (expectedProfile != null) {
      _range(expectedProfile.samples.length, 0, 1024, 'profileCount');
    }
    final title = _text(name, 47, 'name');
    final label = asciiLabel ??
        (_validLabel(name)
            ? name
            : 'R${crc32(title).toRadixString(16).padLeft(8, '0')}');
    if (!_validLabel(label)) {
      throw const FormatException('Invalid ETR asciiLabel');
    }

    final stats = _statistics(points);
    final (step, profile) = _profile(points, stats.hasElevation);
    if (expectedProfile != null) {
      if (step != expectedProfile.stepM ||
          profile.length != expectedProfile.samples.length) {
        throw const FormatException('ETR profile dimensions mismatch');
      }
      for (var i = 0; i < profile.length; i++) {
        if (profile[i] != expectedProfile.samples[i]) {
          throw FormatException('ETR profile mismatch at $i');
        }
      }
    }
    _checkClimbs(points, climbs);
    final names = _cueNames(cues, points.length);
    var stringSize = _labelSize;
    for (final text in names) {
      if (text != null) stringSize += text.length + 1;
    }
    _range(stringSize, _labelSize, RouteGuidance.maxStringBytes, 'stringSize');

    const pointOff = _headerSize;
    final cueOff = tableEnd(pointOff, points.length, _stride);
    final climbOff = tableEnd(cueOff, cues.length, _stride);
    final profileOff = tableEnd(climbOff, climbs.length, _stride);
    final stringOff = align4(tableEnd(profileOff, profile.length, 2));
    final size = tableEnd(stringOff, stringSize, 1);
    checkFileSize(size);

    // Zero initialization supplies all terminators, alignment, reserved
    // fields and the two placeholders used for the canonical digest.
    final bytes = Uint8List(size);
    final data = ByteData.sublistView(bytes);
    const le = Endian.little;
    final flags = (stats.hasElevation ? 1 : 0) |
        (stringSize > _labelSize ? 2 : 0) |
        (profile.isNotEmpty ? 4 : 0) |
        (loop ? 8 : 0);
    bytes.setRange(0, 4, 'ETR1'.codeUnits);
    data
      ..setUint16(4, 1, le)
      ..setUint16(6, _headerSize, le)
      ..setUint32(8, flags, le)
      ..setUint32(12, points.length, le)
      ..setUint32(16, cues.length, le)
      ..setUint16(20, climbs.length, le)
      ..setUint16(22, profile.length, le)
      ..setUint32(24, points.last.distM, le)
      ..setUint32(28, stats.gain, le)
      ..setUint32(32, stats.loss, le)
      ..setInt32(36, stats.minLat, le)
      ..setInt32(40, stats.minLon, le)
      ..setInt32(44, stats.maxLat, le)
      ..setInt32(48, stats.maxLon, le)
      ..setUint32(60, pointOff, le)
      ..setUint32(64, cueOff, le)
      ..setUint32(68, climbOff, le)
      ..setUint32(72, profileOff, le)
      ..setUint32(76, stringOff, le)
      ..setUint32(80, size, le)
      ..setUint16(136, step, le);
    bytes.setRange(88, 88 + title.length, title);
    bytes.setRange(stringOff, stringOff + label.length, label.codeUnits);

    // Both directions of each reference are derived from one ordered list.
    var nextCue = 0;
    for (var i = 0; i < points.length; i++) {
      final offset = pointOff + _stride * i;
      final p = points[i];
      final hasCue = nextCue < cues.length && cues[nextCue].pointIndex == i;
      data
        ..setInt32(offset, p.latE7, le)
        ..setInt32(offset + 4, p.lonE7, le)
        ..setUint32(offset + 8, p.distM, le)
        ..setInt16(offset + 12, p.eleM ?? _missing, le)
        ..setUint16(offset + 14, hasCue ? nextCue++ : 0xffff, le);
    }
    var cursor = _labelSize;
    for (var i = 0; i < cues.length; i++) {
      final offset = cueOff + _stride * i;
      final cue = cues[i];
      final text = names[i];
      data
        ..setUint32(offset, points[cue.pointIndex].distM, le)
        ..setUint32(offset + 4, cue.pointIndex, le)
        ..setUint8(offset + 8, cue.type)
        ..setUint8(offset + 9, cue.flags)
        ..setInt16(offset + 10, cue.angleDeg, le)
        ..setUint32(offset + 12, text == null ? _u32Max : cursor, le);
      if (text != null) {
        final start = stringOff + cursor;
        bytes.setRange(start, start + text.length, text);
        cursor += text.length + 1;
      }
    }
    for (var i = 0; i < climbs.length; i++) {
      final offset = climbOff + _stride * i;
      final c = climbs[i];
      data
        ..setUint32(offset, c.startDistM, le)
        ..setUint32(offset + 4, c.endDistM, le)
        ..setUint16(offset + 8, c.gainM, le)
        ..setInt16(offset + 10, c.avgGradePermille, le)
        ..setInt16(offset + 12, c.maxGradePermille, le)
        ..setUint8(offset + 14, c.category);
    }
    for (var i = 0; i < profile.length; i++) {
      data.setInt16(profileOff + 2 * i, profile[i] ?? _missing, le);
    }

    data.setUint32(84, crc32(Uint8List.sublistView(bytes, 144)), le);
    final canonical = sha256.convert(bytes);
    bytes.setRange(52, 60, canonical.bytes);
    data.setUint32(140, crc32(Uint8List.sublistView(bytes, 0, 140)), le);
    final id = canonical.toString().substring(0, 16);
    return EtrFile._(bytes, id, name, label);
  }

  static final List<int> _crcTable = List.generate(256, (index) {
    var value = index;
    for (var bit = 0; bit < 8; bit++) {
      value = (value >> 1) ^ (value.isOdd ? 0xedb88320 : 0);
    }
    return value;
  });

  static int crc32(Uint8List bytes) {
    var value = _u32Max;
    for (final byte in bytes) {
      value = _crcTable[(value ^ byte) & 0xff] ^ (value >> 8);
    }
    return value ^ _u32Max;
  }
}

bool _validLabel(String label) =>
    label.isNotEmpty &&
    label.length <= 15 &&
    label.codeUnits.every((c) => c >= 0x20 && c <= 0x7e) &&
    label.trim().isNotEmpty;

Uint8List _text(String value, int limit, String field) {
  // The default encoder silently substitutes U+FFFD for lone surrogates.
  if (value.isEmpty ||
      value.length > limit ||
      value.contains('\x00') ||
      value.runes.any((r) => r >= 0xd800 && r <= 0xdfff)) {
    throw FormatException('Invalid ETR $field');
  }
  final bytes = utf8.encode(value);
  if (bytes.length > limit) {
    throw FormatException('ETR $field exceeds $limit UTF-8 bytes');
  }
  return bytes;
}

typedef _Stats = ({
  int minLat,
  int minLon,
  int maxLat,
  int maxLon,
  bool hasElevation,
  int gain,
  int loss,
});

_Stats _statistics(List<EtrPoint> points) {
  var minLat = points.first.latE7;
  var maxLat = minLat;
  var minLon = points.first.lonE7;
  var maxLon = minLon;
  var hasElevation = false;
  var gain = 0;
  var loss = 0;
  var distance = 0;
  int? previous;
  for (var i = 0; i < points.length; i++) {
    final p = points[i];
    _range(p.latE7, -900000000, 900000000, 'latE7');
    _range(p.lonE7, -1800000000, 1800000000, 'lonE7');
    _range(p.distM, distance, i == 0 ? 0 : _u32Max, 'distM');
    distance = p.distM;
    minLat = math.min(minLat, p.latE7);
    minLon = math.min(minLon, p.lonE7);
    maxLat = math.max(maxLat, p.latE7);
    maxLon = math.max(maxLon, p.lonE7);
    final h = p.eleM;
    if (h != null) {
      _range(h, -32767, 32767, 'eleM');
      hasElevation = true;
      if (previous != null) {
        gain += math.max(0, h - previous);
        loss += math.max(0, previous - h);
      }
    }
    previous = h;
  }
  _range(gain, 0, _u32Max, 'totalGainM');
  _range(loss, 0, _u32Max, 'totalLossM');
  return (
    minLat: minLat,
    minLon: minLon,
    maxLat: maxLat,
    maxLon: maxLon,
    hasElevation: hasElevation,
    gain: gain,
    loss: loss,
  );
}

List<Uint8List?> _cueNames(List<EtrCue> cues, int count) {
  final byPoint = <int, List<int>>{};
  for (var i = 0; i < cues.length; i++) {
    (byPoint[cues[i].pointIndex] ??= []).add(i);
  }
  if (byPoint.length != cues.length) {
    throw EtrCueConflict._(byPoint);
  }

  var last = -1;
  final names = <Uint8List?>[];
  for (final cue in cues) {
    _range(cue.pointIndex, last + 1, count - 1, 'pointIndex');
    _range(cue.type, 1, 7, 'type');
    _range(cue.flags, 0, 3, 'cueFlags');
    _range(cue.angleDeg, -180, 180, 'angleDeg');
    if (cue.type == RouteTurn.finish.code && cue.pointIndex != count - 1) {
      throw const FormatException('ETR FINISH must be on the last point');
    }
    if (((cue.type == 2 || cue.type == 4) && cue.angleDeg > 0) ||
        ((cue.type == 3 || cue.type == 5) && cue.angleDeg < 0)) {
      throw const FormatException('ETR turn angle has the wrong sign');
    }
    final text = cue.name;
    names.add(text == null ? null : _text(text, 31, 'cue name'));
    last = cue.pointIndex;
  }
  return names;
}

void _checkClimbs(List<EtrPoint> points, List<RouteClimb> climbs) {
  var previousEnd = 0;
  var left = 0;
  for (final c in climbs) {
    _range(c.startDistM, previousEnd, points.last.distM, 'startDistM');
    _range(c.endDistM, c.startDistM + 1, points.last.distM, 'endDistM');
    _range(c.gainM, 0, 65535, 'gainM');
    _range(c.avgGradePermille, -32768, 32767, 'avgGradePermille');
    _range(c.maxGradePermille, c.avgGradePermille, 32767, 'maxGradePermille');
    _range(c.category, 0, 5, 'category');

    // Advance once across ordered, non-overlapping climbs. At a repeated
    // metre use the last departure and the first arrival, not a nearby fix.
    while (left + 1 < points.length && points[left + 1].distM <= c.startDistM) {
      left++;
    }
    for (var j = left; points[j].distM < c.endDistM; j++) {
      if (points[j].eleM == null || points[j + 1].eleM == null) {
        throw const FormatException('ETR climb crosses missing elevation');
      }
      left = j;
    }
    previousEnd = c.endDistM;
  }
}

// R2 section 5: resample stored integers in one monotone sweep. Endpoints
// override coincident interior points. Round the signed result, not a delta.
(int, List<int?>) _profile(List<EtrPoint> points, bool hasElevation) {
  final distance = points.last.distM;
  if (!hasElevation || distance == 0) return (0, const <int?>[]);
  final step = math.max(25, (distance + 1022) ~/ 1023);
  _range(step, 25, 65535, 'profileStepM');
  final count = (distance + step - 1) ~/ step + 1;
  _range(count, 2, 1024, 'profileCount');
  final profile = List<int?>.filled(count, null);
  profile.first = points.first.eleM;
  profile.last = points.last.eleM;
  var right = 1;
  for (var i = 1; i < count - 1; i++) {
    final x = step * i;
    while (points[right].distM < x) {
      right++;
    }
    final r = points[right];
    if (r.distM == x) {
      profile[i] = r.eleM;
      continue;
    }
    final l = points[right - 1];
    final lo = l.eleM;
    final hi = r.eleM;
    if (lo == null || hi == null) continue;
    final width = r.distM - l.distM;
    final height = (r.distM - x) * lo + (x - l.distM) * hi;
    profile[i] = height.sign * ((height.abs() + width ~/ 2) ~/ width);
  }
  return (step, profile);
}
