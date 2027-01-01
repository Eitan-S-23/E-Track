import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../services/gpx_parser.dart';
import '../services/route_geometry.dart';
import '../services/route_guidance.dart';
import 'gpx_original.dart';

enum EtrCoordinateSystem { wgs84, gcj02 }

enum EtrVersionStatus { unconfirmed, userDeclared, verified }

enum EtrSourceConclusion { unverified, measuredPass }

/// A1.2/A1.3 evidence, supplied by the source registry, never by a GPX tag.
/// No source records or conversions are enabled by the compiler itself.
final class EtrSourceRecord {
  const EtrSourceRecord({
    required this.catalogId,
    required this.catalogVersion,
    required this.sampleSha256,
    required this.system,
    required this.basis,
    required this.independentComparison,
    required this.conclusion,
  });

  final String catalogId;
  final String catalogVersion;
  final String sampleSha256;
  final EtrCoordinateSystem system;
  final String basis;
  final String independentComparison;
  final EtrSourceConclusion conclusion;
}

bool _present(String text) => text.trim().isNotEmpty && !text.contains('\x00');

/// One verified original snapshot, parsed once for all segment selections.
/// Pass the B1.1 store record and its reopened export, not preview points.
final class EtrRouteSource {
  EtrRouteSource._(
    this.sourceKey,
    this.blobSha256,
    this.geometry,
    this._catalog,
  );

  final String sourceKey;
  final String blobSha256;
  final RouteGeometry geometry;
  final (String, String)? _catalog;

  static Future<EtrRouteSource> open(
    GpxOriginal original,
    Uint8List bytes,
  ) async {
    if (bytes.isEmpty ||
        bytes.length > gpxMaxBytes ||
        bytes.length != original.byteLength) {
      throw const FormatException('Original GPX length mismatch');
    }
    final snapshot = Uint8List.fromList(bytes);
    final digest = sha256.convert(snapshot).toString();
    final origin = original.originMeta;
    final key = original.sourceKey;
    if (digest != original.blobSha256 ||
        key != GpxOrigin.sourceKey(origin, digest)) {
      throw const FormatException('Original GPX or source key mismatch');
    }

    // Only curated deliveries are direct sources in the M0 original store.
    // Matching bytes, filenames and user-provided intake names prove nothing.
    final fields = (jsonDecode(origin) as List).cast<String>();
    if (!fields.every(_present)) {
      throw const FormatException('Incomplete GPX origin');
    }
    final catalog = switch (fields) {
      ['curated', final id, final version]
          when original.intakeChannel == 'curated' =>
        (id, version),
      ['local_import', 'android' || 'windows', 'STABLE' || 'EPHEMERAL', _] =>
        null,
      _ => throw const FormatException('Unsupported GPX origin'),
    };
    final document = await GpxParser.parse(Stream.value(snapshot));
    return EtrRouteSource._(
      key,
      digest,
      RouteGeometry.fromDocument(document),
      catalog,
    );
  }

  RouteVersion select(RouteSegmentKind kind, int segmentIndex) =>
      RouteVersion.fromGeometry(
        geometry,
        blobSha256: blobSha256,
        kind: kind,
        segmentIndex: segmentIndex,
      );

  /// Bind an initial interpretation to this exact version. A record for a
  /// different source, revision, sample or interpretation is not evidence.
  EtrRoute bind(
    RouteVersion version, {
    required String name,
    bool loop = false,
    EtrSourceRecord? record,
    EtrCoordinateSystem? interpretation,
  }) {
    final ref = version.segmentRef;
    final segments =
        ref.trackIndex == null ? geometry.routes : geometry.trackSegments;
    if (version.blobSha256 != blobSha256 ||
        ref.segmentIndex >= segments.length ||
        !identical(segments[ref.segmentIndex], version.geometry)) {
      throw ArgumentError('Route version does not belong to this GPX source');
    }
    final verified = record != null &&
        _catalog == (record.catalogId, record.catalogVersion) &&
        record.conclusion == EtrSourceConclusion.measuredPass &&
        record.sampleSha256 == blobSha256 &&
        record.system == interpretation &&
        _present(record.basis) &&
        _present(record.independentComparison);
    return EtrRoute._(
      version: version,
      sourceKey: sourceKey,
      name: name,
      loop: loop,
      status:
          verified ? EtrVersionStatus.verified : EtrVersionStatus.unconfirmed,
      coordSystem: verified ? interpretation : null,
      coordBasis: verified ? record.basis : null,
      evidence: verified ? record : null,
    );
  }
}

/// One immutable compilation request. The interpretation cannot be attached
/// to another segment, a reverse traversal or a different edit.
final class EtrRoute {
  const EtrRoute._({
    required this.version,
    required this.sourceKey,
    required this.name,
    required this.loop,
    required this.status,
    required this.coordSystem,
    required this.coordBasis,
    this.asciiLabel,
    this.evidence,
  });

  final RouteVersion version;
  final String sourceKey;
  final String name;
  final String? asciiLabel;
  final bool loop;
  final EtrVersionStatus status;
  final EtrCoordinateSystem? coordSystem;
  final String? coordBasis;
  final EtrSourceRecord? evidence;

  /// Only an explicit rider choice can take an external file out of the
  /// unconfirmed state. A declaration is not a source measurement.
  EtrRoute declare(EtrCoordinateSystem system, {required String basis}) {
    if (status != EtrVersionStatus.unconfirmed) {
      throw StateError('Coordinate interpretation already selected');
    }
    if (!_present(basis)) {
      throw ArgumentError('Missing coordinate basis');
    }
    return EtrRoute._(
      version: version,
      sourceKey: sourceKey,
      name: name,
      asciiLabel: asciiLabel,
      loop: loop,
      status: EtrVersionStatus.userDeclared,
      coordSystem: system,
      coordBasis: basis,
    );
  }

  /// Only the label changes; preserve but never promote coordinate trust.
  EtrRoute relabel(String label) => EtrRoute._(
        version: version.edit(),
        sourceKey: sourceKey,
        name: name,
        asciiLabel: label,
        loop: loop,
        status: status,
        coordSystem: coordSystem,
        coordBasis: coordBasis,
        evidence: evidence,
      );
}
