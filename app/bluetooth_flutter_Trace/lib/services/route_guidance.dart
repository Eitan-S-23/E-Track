import 'dart:convert';
import 'dart:math' as math;

import '../models/gpx_document.dart';
import '../models/gpx_original.dart';
import 'route_geometry.dart';

enum RouteSegmentKind { track, route }

/// Only static ETR v1 maneuvers. No inferred streets, junctions or exits.
enum RouteTurn {
  straight(1),
  left(2),
  right(3),
  sharpLeft(4),
  sharpRight(5),
  uTurn(6),
  finish(7);

  const RouteTurn(this.code);
  final int code;

  RouteTurn get reversed => switch (this) {
        RouteTurn.left => right,
        RouteTurn.right => left,
        RouteTurn.sharpLeft => sharpRight,
        RouteTurn.sharpRight => sharpLeft,
        _ => this,
      };
}

enum RouteCueSource { symbol, comment, description, name, manual, geometry }

/// Explicit directions stay in the frame in which they were authored.
/// The point is the actual canonical object, not an ordinal from another GPX.
final class RouteHint {
  const RouteHint._(
    this.point,
    this.turn,
    this.source, {
    this.name,
    this.angleDeg,
    this.roundabout = false,
    this.authoredInReverse = false,
    String? authorUid,
  }) : _authorUid = authorUid;

  final GpxPoint point;
  final RouteTurn turn;
  final RouteCueSource source;
  final String? name;
  final int? angleDeg;
  final bool roundabout;
  final bool authoredInReverse;
  final String? _authorUid;
}

/// Keyed by document sourceIndex, even when the travel order is reversed.
final class RouteCueConflict implements Exception {
  RouteCueConflict._(Map<int, List<RouteHint>> groups)
      : conflicts = Map.unmodifiable({
          for (final entry in groups.entries)
            if (entry.value.length > 1)
              entry.key: List<RouteHint>.unmodifiable(entry.value),
        });

  final Map<int, List<RouteHint>> conflicts;

  @override
  String toString() => 'Conflicting cues at source indices: '
      '${conflicts.keys.join(', ')}';
}

/// A local L2 version of exactly one canonical segment, never a preview.
/// The caller binds the admitted document to its verified original digest.
/// Neither editing nor deriving guidance confers WGS84 or send eligibility.
final class RouteVersion {
  RouteVersion._(
    this.geometry,
    this.blobSha256,
    this.parentUid,
    this.version,
    this.isReversed,
    Iterable<RouteHint> hints,
  ) : hints = List<RouteHint>.unmodifiable(hints);

  factory RouteVersion.fromGeometry(
    RouteGeometry geometry, {
    required String blobSha256,
    required RouteSegmentKind kind,
    required int segmentIndex,
  }) {
    if (blobSha256.length != 64 ||
        !RegExp(r'^[0-9a-f]+$').hasMatch(blobSha256)) {
      throw ArgumentError('Invalid original GPX digest');
    }
    final document = geometry.document;
    document.counts.check();
    if (document.byteLength <= 0 || document.byteLength > gpxMaxBytes) {
      throw ArgumentError('Invalid original GPX length');
    }
    final segments = kind == RouteSegmentKind.track
        ? geometry.trackSegments
        : geometry.routes;
    final selected = segments[segmentIndex];
    final segment = selected.source;
    if (segment.segmentIndex != segmentIndex ||
        segment.points.length > document.counts.validPoints) {
      throw ArgumentError('Inconsistent canonical GPX segment');
    }
    selected.requireUsableGeometry();
    return RouteVersion._(
      selected,
      blobSha256,
      null,
      1,
      false,
      segment.points.expand(_importHints),
    );
  }

  static final _random = math.Random.secure();

  /// Business identity, not a content digest or an ETR short ID.
  final String routeUid = List.generate(
    16,
    (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
  final String? parentUid;
  final int version;
  final String blobSha256;
  final bool isReversed;
  final SegmentGeometry geometry;
  final List<RouteHint> hints;

  /// A null track index selects the separate GPX route namespace.
  ({int? trackIndex, int segmentIndex}) get segmentRef => (
        trackIndex: geometry.trackIndex,
        segmentIndex: geometry.source.segmentIndex,
      );

  /// Stage an edit in this version's direction. A waypoint, a point in a
  /// different segment or even an equal-looking point from a reparse fails.
  RouteHint manual(
    GpxPoint point,
    RouteTurn turn, {
    int? angleDeg,
    String? name,
    bool roundabout = false,
  }) {
    final points = geometry.source.points;
    var low = 0;
    var high = points.length;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      if (points[mid].sourceIndex < point.sourceIndex) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    if (low == points.length || !identical(points[low], point)) {
      throw ArgumentError('Manual cue outside the selected segment');
    }
    if (angleDeg != null &&
        (angleDeg < -180 ||
            angleDeg > 180 ||
            !_consistentAngle(turn, angleDeg))) {
      throw ArgumentError.value(angleDeg, 'angleDeg');
    }
    return RouteHint._(
      point,
      turn,
      RouteCueSource.manual,
      name: name,
      angleDeg: angleDeg,
      roundabout: roundabout,
      authoredInReverse: isReversed,
      authorUid: routeUid,
    );
  }

  /// Replacement is explicit: remove the old hint(s) in the same edit.
  /// Unresolved alternatives survive editing, but block guidance generation.
  RouteVersion edit({
    List<RouteHint> remove = const [],
    List<RouteHint> add = const [],
  }) {
    // Duplicate requests are distinct conflicts, even for the same object.
    final pending = <RouteHint, int>{};
    for (final hint in remove) {
      pending[hint] = (pending[hint] ?? 0) + 1;
    }
    final next = <RouteHint>[];
    for (final hint in hints) {
      final count = pending.remove(hint);
      if (count == null) {
        next.add(hint);
      } else if (count > 1) {
        pending[hint] = count - 1;
      }
    }
    if (pending.isNotEmpty) {
      throw ArgumentError('Cue edit does not belong to this version');
    }
    for (final hint in add) {
      if (hint._authorUid != routeUid) {
        throw ArgumentError('Cue edit does not belong to this version');
      }
      next.add(hint);
    }
    return RouteVersion._(
      geometry,
      blobSha256,
      routeUid,
      version + 1,
      isReversed,
      next,
    );
  }

  RouteVersion reverse() => RouteVersion._(
        geometry,
        blobSha256,
        routeUid,
        version + 1,
        !isReversed,
        hints,
      );

  RouteGuidance guidance() => _derive(this);
}

// Only exact, point-local instructions qualify. Never search arbitrary text
// for substrings or project loose waypoints, even onto matching coordinates.
RouteTurn? _instruction(String? text) {
  if (text == null || text.length > 64) return null;
  return switch (text.trim().toUpperCase().replaceAll(' ', '_')) {
    'STRAIGHT' || '\u76f4\u884c' => RouteTurn.straight,
    'LEFT' || 'TURN_LEFT' || '\u5de6\u8f6c' => RouteTurn.left,
    'RIGHT' || 'TURN_RIGHT' || '\u53f3\u8f6c' => RouteTurn.right,
    'SHARP_LEFT' || '\u6025\u5de6\u8f6c' => RouteTurn.sharpLeft,
    'SHARP_RIGHT' || '\u6025\u53f3\u8f6c' => RouteTurn.sharpRight,
    'UTURN' || 'U_TURN' || 'U-TURN' || '\u6389\u5934' => RouteTurn.uTurn,
    'FINISH' || '\u7ec8\u70b9' => RouteTurn.finish,
    _ => null,
  };
}

Iterable<RouteHint> _importHints(GpxPoint point) sync* {
  if (point.symbol == null && point.cueHint == null) return;
  final label = _instruction(point.name);
  for (final (source, turn) in [
    (RouteCueSource.symbol, _instruction(point.symbol)),
    (RouteCueSource.comment, _instruction(point.comment)),
    (RouteCueSource.description, _instruction(point.description)),
    (RouteCueSource.name, label),
  ]) {
    if (turn != null) {
      yield RouteHint._(
        point,
        turn,
        source,
        name: label == null ? point.name : null,
      );
    }
  }
}

bool _consistentAngle(RouteTurn turn, int angle) => switch (turn) {
      RouteTurn.left || RouteTurn.sharpLeft => angle <= 0,
      RouteTurn.right || RouteTurn.sharpRight => angle >= 0,
      RouteTurn.straight || RouteTurn.finish => angle == 0,
      RouteTurn.uTurn => true,
    };

/// Point table in travel order. Null elevation is the ETR missing value,
/// not zero; [source] retains all original fields including raw elevation.
final class GuidancePoint {
  const GuidancePoint._(this.source, this.distM, this.eleM, this.cueIndex);

  static const noCue = 0xffff;
  final GpxPoint source;
  final int distM;
  final int? eleM;
  final int cueIndex;

  int get latE7 => (source.lat * 1e7).round();
  int get lonE7 => (source.lon * 1e7).round();
}

final class RouteCue {
  const RouteCue._({
    required this.pointIndex,
    required this.distM,
    required this.turn,
    required this.angleDeg,
    required this.hint,
    this.rebasedFinish = false,
  });

  final int pointIndex;
  final int distM;
  final RouteTurn turn;
  final int angleDeg;
  final RouteHint? hint;

  /// A reversed destination is a fresh, unnamed finish, not the old place.
  /// Keep the author's original request available for inspection and undo.
  final bool rebasedFinish;

  RouteCueSource get source => rebasedFinish
      ? RouteCueSource.geometry
      : hint?.source ?? RouteCueSource.geometry;
  String? get name => rebasedFinish ? null : hint?.name;
  int get flags =>
      (source == RouteCueSource.manual ? 1 : 0) |
      (!rebasedFinish && (hint?.roundabout ?? false) ? 2 : 0);
}

typedef RouteClimb = ({
  int startDistM,
  int endDistM,
  int gainM,
  int avgGradePermille,
  int maxGradePermille,
  int category,
});

/// B2.3 input, not a serialized file. Point/cue indices are zero based and
/// local to this version. The geometry certificate remains in source order;
/// use [RouteVersion.segmentRef] for ownership, not a re-certified track index.
final class RouteGuidance {
  RouteGuidance._({
    required this.version,
    required this.geometry,
    required List<GuidancePoint> points,
    required List<RouteCue> cues,
    required List<RouteClimb> climbs,
    required List<int?> profile,
    required this.profileStepM,
    required this.stringBytes,
    required this.totalGainM,
    required this.totalLossM,
  })  : points = List.unmodifiable(points),
        cues = List.unmodifiable(cues),
        climbs = List.unmodifiable(climbs),
        profile = List.unmodifiable(profile);

  static const maxCues = 4095;
  static const maxClimbs = 256;
  static const maxStringBytes = 65535;

  final RouteVersion version;
  final SegmentGeometry geometry;
  final List<GuidancePoint> points;
  final List<RouteCue> cues;
  final List<RouteClimb> climbs;
  final List<int?> profile;
  final int profileStepM;
  final int stringBytes;
  final int totalGainM;
  final int totalLossM;
  int get totalDistM => points.last.distM;
}

Map<int, RouteHint> _resolveHints(RouteVersion version) {
  final groups = <int, List<RouteHint>>{};
  final points = version.geometry.source.points;
  for (final hint in version.hints) {
    (groups[hint.point.sourceIndex] ??= []).add(hint);
  }
  if (groups.length != version.hints.length) {
    throw RouteCueConflict._(groups);
  }
  if (groups.length > RouteGuidance.maxCues) {
    throw StateError('ETR cue count exceeds 4095');
  }
  for (final hint in version.hints) {
    if (hint.turn != RouteTurn.finish) continue;
    final end = hint.authoredInReverse ? points.first : points.last;
    if (!identical(hint.point, end)) {
      throw StateError('FINISH not at destination: ${hint.point.sourceIndex}');
    }
    if (version.isReversed != hint.authoredInReverse) {
      groups.remove(end.sourceIndex);
      final target = version.isReversed ? points.first : points.last;
      (groups[target.sourceIndex] ??= []).add(hint);
    }
  }
  if (groups.length != version.hints.length) {
    throw RouteCueConflict._(groups);
  }
  return groups.map((key, value) => MapEntry(key, value.single));
}

double _bearing(GpxPoint from, GpxPoint to) {
  const rad = math.pi / 180;
  final a = from.lat * rad;
  final b = to.lat * rad;
  var longitude = to.lon - from.lon;
  if (longitude > 180) longitude -= 360;
  if (longitude < -180) longitude += 360;
  final delta = longitude * rad;
  final east = math.sin(delta) * math.cos(b);
  final north =
      math.cos(a) * math.sin(b) - math.sin(a) * math.cos(b) * math.cos(delta);
  return math.atan2(east, north) / rad;
}

// Work on the original legs, not on an already simplified chord. A stopped
// run has one geometric pivot but keeps every explicit hint. Do not group
// on rounded metres: two distinct bends may be centimetres apart.
Map<int, int> _turnAngles(
  SegmentGeometry geometry,
  Map<int, RouteHint> hints,
) {
  final angles = {for (final index in hints.keys) index: 0};
  final points = geometry.source.points;
  final distances = geometry.cumulativeMeters;
  void addBend(int sourceIndex, int angle) {
    angles[sourceIndex] = angle;
    if (angles.length > RouteGuidance.maxCues) {
      throw StateError('ETR cue count exceeds 4095');
    }
  }

  // A rounded switchback can have no individually qualifying vertex.
  // Accumulate only local, same-sign, sub-threshold turns. Each enters
  // and leaves one arc, bounded by 180 degrees at >= 0.1 degree per leg.
  final arc = <(int, double)>[];
  var sweep = 0.0;
  var arcHints = 0;
  var pinned = 0;
  void finishArc() {
    if (arc.isEmpty) return;
    final angle = sweep.round();
    if (angle.abs() >= 30) {
      if (arcHints == 1) {
        angles[pinned] = angle;
      } else if (arcHints == 0) {
        var remaining = sweep.abs() / 2;
        for (final (index, yaw) in arc) {
          remaining -= yaw.abs();
          if (remaining <= 0) {
            addBend(points[index].sourceIndex, angle);
            break;
          }
        }
      }
    }
    arc.clear();
    sweep = 0;
    arcHints = 0;
  }

  for (var first = 0; first < points.length;) {
    var next = first + 1;
    while (next < points.length && distances[next] == distances[first]) {
      next++;
    }
    if (first > 0 && next < points.length) {
      final at = points[first];
      // Both bearings are evaluated at the vertex, including at the dateline.
      final delta =
          _bearing(at, points[next]) - _bearing(at, points[first - 1]);
      final yaw = delta % 360 - 180;
      final angle = yaw.round();
      final gentle = yaw.abs() >= 0.1 && angle.abs() < 30;
      if (arc.isNotEmpty &&
          (!gentle ||
              yaw.sign != sweep.sign ||
              distances[first] - distances[arc.first.$1] > 80 ||
              (sweep + yaw).round().abs() > 180)) {
        finishArc();
      }
      if (gentle) {
        arc.add((first, yaw));
        sweep += yaw;
      }
      var explicit = false;
      for (var i = first; i < next; i++) {
        final index = points[i].sourceIndex;
        if (hints.containsKey(index)) {
          angles[index] = angle;
          explicit = true;
          if (gentle) {
            arcHints++;
            pinned = index;
          }
        }
      }
      if (!explicit && angle.abs() >= 30) {
        addBend(at.sourceIndex, angle);
      }
    }
    first = next;
  }
  finishArc();
  return angles;
}

RouteTurn _bend(int angle) {
  if (angle.abs() >= 165) return RouteTurn.uTurn;
  if (angle <= -120) return RouteTurn.sharpLeft;
  if (angle >= 120) return RouteTurn.sharpRight;
  return angle < 0 ? RouteTurn.left : RouteTurn.right;
}

RouteCue _cue(
  int pointIndex,
  int distM,
  int originalAngle,
  RouteHint? hint,
  bool reverse,
) {
  final measured = reverse ? -originalAngle : originalAngle;
  final flip = hint != null && hint.authoredInReverse != reverse;
  final turn = hint == null
      ? _bend(measured)
      : flip
          ? hint.turn.reversed
          : hint.turn;
  final supplied = hint?.angleDeg;
  return RouteCue._(
    pointIndex: pointIndex,
    distM: distM,
    turn: turn,
    angleDeg: supplied != null
        ? (flip ? -supplied : supplied)
        : (_consistentAngle(turn, measured) ? measured : 0),
    hint: hint,
    rebasedFinish: flip && turn == RouteTurn.finish,
  );
}

int _nameBytes(String? name) {
  if (name == null) return 0;
  if (name.isEmpty ||
      name.length > 31 ||
      name.contains('\x00') ||
      name.runes.any((r) => r >= 0xd800 && r <= 0xdfff)) {
    throw StateError('Invalid ETR cue name');
  }
  final count = utf8.encode(name).length;
  if (count > 31) throw StateError('ETR cue name exceeds 31 UTF-8 bytes');
  return count + 1;
}

RouteGuidance _derive(RouteVersion version) {
  final base = version.geometry;
  final hints = _resolveHints(version);
  final angles = _turnAngles(base, hints);
  final locks = {...base.retainedSourceIndices, ...angles.keys};
  final heights = _smooth(base, locks);

  // Re-certify only when an edit or a new extremum splits a shortcut.
  // Never splice an uncertified point into the old final polyline.
  final geometry = locks.length == base.retainedIndices.length
      ? base
      : SegmentGeometry.fromSegment(base.source, lockedSourceIndices: locks);
  geometry.requireUsableGeometry();
  final reverse = version.isReversed;
  final kept = geometry.retainedIndices;
  final points = <GuidancePoint>[];
  final cues = <RouteCue>[];
  var stringBytes = 16;
  var gain = 0;
  var loss = 0;
  int? previous;
  for (final i in reverse ? kept.reversed : kept) {
    final source = geometry.source.points[i];
    final original = geometry.cumulativeMeters[i];
    final travel = reverse ? geometry.distanceMeters - original : original;
    final distM = travel.round();
    final angle = angles[source.sourceIndex];
    var cueIndex = GuidancePoint.noCue;
    if (angle != null) {
      cueIndex = cues.length;
      final cue = _cue(
        points.length,
        distM,
        angle,
        hints[source.sourceIndex],
        reverse,
      );
      stringBytes += _nameBytes(cue.name);
      if (stringBytes > RouteGuidance.maxStringBytes) {
        throw StateError('ETR string table exceeds 65535 bytes');
      }
      cues.add(cue);
    }
    final height = heights[i];
    if (previous != null && height != null) {
      gain += math.max(0, height - previous);
      loss += math.max(0, previous - height);
    }
    previous = height;
    points.add(GuidancePoint._(source, distM, height, cueIndex));
  }
  if (cues.length != angles.length) {
    throw StateError('Unretained cue point');
  }
  if (gain > 0xffffffff || loss > 0xffffffff) {
    throw StateError('ETR elevation totals overflow');
  }
  final (step, profile) = _profile(points);
  return RouteGuidance._(
    version: version,
    geometry: geometry,
    points: points,
    cues: cues,
    climbs: _climbs(points),
    profile: profile,
    profileStepM: step,
    stringBytes: stringBytes,
    totalGainM: gain,
    totalLossM: loss,
  );
}

// A symmetric 1:2:1 filter at physical offsets, not neighboring sample
// ordinals. Shrink both arms equally near a boundary, keeping endpoints
// fixed. Split at missing values and zero-length legs (stationary fixes).
// The two lookup positions never retreat, so even dense runs take O(n).
List<int?> _smooth(SegmentGeometry geometry, Set<int> locks) {
  final points = geometry.source.points;
  final d = geometry.cumulativeMeters;
  final result = List<int?>.filled(points.length, null);
  double sample(int upper, double x) {
    final lower = upper - 1;
    final t = (x - d[lower]) / (d[upper] - d[lower]);
    final a = points[lower].ele!;
    final b = points[upper].ele!;
    return a + (b - a) * t;
  }

  var start = 0;
  while (start < points.length) {
    if (points[start].ele == null) {
      start++;
      continue;
    }
    var end = start;
    while (end + 1 < points.length &&
        points[end + 1].ele != null &&
        d[end + 1] > d[end]) {
      end++;
    }
    var left = start + 1;
    var right = start + 1;
    var trend = 0;
    for (var i = start; i <= end; i++) {
      var height = points[i].ele!;
      if (i > start && i < end) {
        final radius = math.min(25.0, math.min(d[i] - d[start], d[end] - d[i]));
        final lo = d[i] - radius;
        final hi = d[i] + radius;
        while (left < i && d[left] < lo) {
          left++;
        }
        while (right < end && d[right] < hi) {
          right++;
        }
        height = (sample(left, lo) + 2 * height + sample(right, hi)) / 4;
      }
      final h = height.round();
      if (h < -32767 || h > 32767) {
        throw StateError('ETR elevation out of range');
      }
      result[i] = h;
      if (i > start) {
        final sign = (h - result[i - 1]!).sign;
        if (sign != 0) {
          if (trend != 0 && trend != sign) {
            locks.add(points[i - 1].sourceIndex);
          }
          trend = sign;
        }
      }
    }
    start = end + 1;
  }
  return result;
}

int _nearest(int numerator, int denominator) =>
    numerator.sign * ((numerator.abs() + denominator ~/ 2) ~/ denominator);

// Maximal rising runs, including internal plateaus. A zero-metre edge may
// contribute to header gain/loss, but cannot supply a slope denominator.
List<RouteClimb> _climbs(List<GuidancePoint> points) {
  final climbs = <RouteClimb>[];
  var start = -1;
  var end = -1;
  var peak = 0;
  void emit() {
    if (start < 0) return;
    final first = points[start];
    final last = points[end];
    final gain = last.eleM! - first.eleM!;
    final average = _nearest(gain * 1000, last.distM - first.distM);
    if (gain > 0xffff || peak > 0x7fff || average > peak) {
      throw StateError('ETR climb gain or grade out of range');
    }
    if (climbs.length >= RouteGuidance.maxClimbs) {
      throw StateError('ETR climb count exceeds 256');
    }
    climbs.add((
      startDistM: first.distM,
      endDistM: last.distM,
      gainM: gain,
      avgGradePermille: average,
      maxGradePermille: peak,
      category: 0, // No difficulty classification inferred.
    ));
    start = -1;
    peak = 0;
  }

  for (var i = 1; i < points.length; i++) {
    final a = points[i - 1].eleM;
    final b = points[i].eleM;
    final run = points[i].distM - points[i - 1].distM;
    if (a == null || b == null || b < a || run == 0) {
      emit();
    } else if (b > a) {
      if (start < 0) start = i - 1;
      end = i;
      peak = math.max(peak, _nearest((b - a) * 1000, run));
    }
  }
  emit();
  return climbs;
}

// ETR v1 section 5: only stored, quantized heights are visible here. The
// first and last samples have precedence over any coincident interior fixes.
(int, List<int?>) _profile(List<GuidancePoint> points) {
  final distance = points.last.distM;
  if (distance == 0 || !points.any((p) => p.eleM != null)) {
    return (0, const <int?>[]);
  }
  final step = math.max(25, (distance + 1022) ~/ 1023);
  final count = (distance + step - 1) ~/ step + 1;
  if (step > 0xffff || count > 1024) {
    throw StateError('ETR profile step or count out of range');
  }
  final samples = <int?>[points.first.eleM];
  var right = 1;
  for (var i = 1; i < count - 1; i++) {
    final x = i * step;
    while (points[right].distM < x) {
      right++;
    }
    final a = points[right - 1];
    final b = points[right];
    if (b.distM == x) {
      samples.add(b.eleM);
    } else if (a.eleM == null || b.eleM == null) {
      samples.add(null);
    } else {
      final sum = (b.distM - x) * a.eleM! + (x - a.distM) * b.eleM!;
      samples.add(_nearest(sum, b.distM - a.distM));
    }
  }
  samples.add(points.last.eleM);
  return (step, samples);
}
