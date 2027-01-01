import '../models/etr_route.dart';
import 'etr_v1_writer.dart';
import 'route_guidance.dart';

/// Only the business compiler can produce this binding. A format vector
/// or raw ETR file alone cannot stand in for an admitted route version.
final class CompiledEtrRoute {
  const CompiledEtrRoute._(this.route, this.file);

  final EtrRoute route;
  final EtrFile file;
}

abstract final class EtrCompiler {
  /// Compile exactly one segment. Optional precomputed guidance must be
  /// from the same immutable version, not just the same original digest.
  static CompiledEtrRoute compile(
    EtrRoute route, {
    RouteGuidance? guidance,
  }) {
    if (route.status == EtrVersionStatus.unconfirmed ||
        route.coordSystem == null ||
        route.coordBasis == null ||
        route.coordBasis!.trim().isEmpty) {
      throw StateError('Unconfirmed coordinates or missing basis');
    }
    if (route.coordSystem != EtrCoordinateSystem.wgs84) {
      throw StateError('GCJ-02 conversion disabled; ETR requires WGS84');
    }
    final version = route.version;
    final g = guidance ?? version.guidance();
    if (!identical(g.version, version) ||
        !identical(g.geometry.source, version.geometry.source)) {
      throw ArgumentError('Guidance does not belong to this route version');
    }
    g.geometry.requireUsableGeometry();
    final points = <EtrPoint>[];
    final cues = <EtrCue>[];
    for (var i = 0; i < g.points.length; i++) {
      final p = g.points[i];
      points.add(EtrPoint.quantize(
        latitude: p.source.lat,
        longitude: p.source.lon,
        distanceMeters: p.distM.toDouble(),
        elevationMeters: p.eleM?.toDouble(),
      ));
      if (p.cueIndex == GuidancePoint.noCue) continue;
      if (p.cueIndex != cues.length || p.cueIndex >= g.cues.length) {
        throw StateError('Unmatched cue index at point $i');
      }
      final cue = g.cues[p.cueIndex];
      if (cue.pointIndex != i || cue.distM != p.distM) {
        throw StateError('Mismatched cue at point $i');
      }
      cues.add(EtrCue(
        pointIndex: i,
        type: cue.turn.code,
        flags: cue.flags,
        angleDeg: cue.angleDeg,
        name: cue.name,
      ));
    }
    if (cues.length != g.cues.length) throw StateError('Unreferenced cue');
    final file = EtrV1Writer.encode(
      name: route.name,
      asciiLabel: route.asciiLabel,
      loop: route.loop,
      points: points,
      cues: cues,
      climbs: g.climbs,
      expectedProfile: (stepM: g.profileStepM, samples: g.profile),
    );
    return CompiledEtrRoute._(route, file);
  }
}
