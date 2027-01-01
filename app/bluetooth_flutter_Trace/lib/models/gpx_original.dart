import 'dart:convert';

import 'package:path/path.dart' as path;

const gpxMaxBytes = 16777216;
const gpxMaxPoints = 200000;
const gpxMaxDepth = 64;

/// Each read gets a fresh B1.2 validator.
///
/// Implementations must reject forbidden entities, unsupported encoding,
/// malformed XML, invalid coordinates, invalid applicable recorder sequences
/// and structural errors. Limits must be enforced while parsing.
/// finish() must validate EOF and must never accept a partial document.
abstract interface class GpxAdmission {
  void add(List<int> bytes);
  Future<GpxCounts> finish();
}

typedef GpxAdmissionFactory = GpxAdmission Function();

class GpxCounts {
  const GpxCounts({
    required this.rawPoints,
    required this.validPoints,
    required this.maxDepth,
  });

  final int rawPoints;
  final int validPoints;
  final int maxDepth;

  void check() {
    if (rawPoints > gpxMaxPoints) {
      throw const GpxRejected('ERR_POINT_LIMIT_EXCEEDED');
    }
    if (maxDepth > gpxMaxDepth) {
      throw const GpxRejected('ERR_XML_DEPTH_EXCEEDED');
    }
    if (validPoints == 0) {
      throw const GpxRejected('ERR_NO_VALID_POINTS');
    }
    if (validPoints < 0 || validPoints > rawPoints || maxDepth < 1) {
      throw StateError('Invalid GPX admission result');
    }
  }
}

class GpxRejected implements Exception {
  const GpxRejected(this.code);

  final String code;

  @override
  String toString() => 'GPX rejected ($code)';
}

class GpxPending implements Exception {
  const GpxPending(this.opId, this.reason);

  final String opId;
  final String reason;

  @override
  String toString() => 'GPX pending ($opId, $reason)';
}

/// The intake adapter owns the proof of persistent origin identity.
/// An unproven Android grant must use ephemeral().
final class GpxOrigin {
  GpxOrigin._(this._identity, this.displayFileName, this.intakeChannel) {
    if ([..._identity, intakeChannel].any(
      (s) => s.trim().isEmpty || s.contains('\x00'),
    )) {
      throw ArgumentError('Missing GPX origin information');
    }
  }

  factory GpxOrigin.curated(
    String catalogId,
    String catalogVersion,
    String displayFileName,
  ) =>
      GpxOrigin._(
        ['curated', catalogId, catalogVersion],
        displayFileName,
        'curated',
      );

  factory GpxOrigin.windows(
    String absolutePath,
    String displayFileName,
    String channel,
  ) {
    final normalized = path.windows.normalize(absolutePath);
    if (!RegExp(r'^(?:[a-zA-Z]:\\|\\\\[^\\?.]+\\[^\\]+\\)')
            .hasMatch(normalized) ||
        normalized.endsWith('\\') ||
        normalized.contains('\x00')) {
      throw ArgumentError('Expected an absolute Windows file path');
    }

    // The Windows adapter supplies canonical spelling for case-sensitive
    // directories. Arbitrary Unicode path components are not case-folded.
    final token = normalized[1] == ':'
        ? normalized[0].toUpperCase() + normalized.substring(1)
        : normalized;

    return GpxOrigin._(
      ['local_import', 'windows', 'STABLE', token],
      displayFileName,
      channel,
    );
  }

  factory GpxOrigin.persistentAndroidDocument(
    String authority,
    String documentId,
    String displayFileName,
    String channel,
  ) {
    if (authority.trim().isEmpty ||
        documentId.trim().isEmpty ||
        authority.contains('\x00') ||
        documentId.contains('\x00')) {
      throw ArgumentError('Expected persistent authority and document ID');
    }

    return GpxOrigin._(
      [
        'local_import',
        'android',
        'STABLE',
        jsonEncode([authority, documentId]),
      ],
      displayFileName,
      channel,
    );
  }

  factory GpxOrigin.ephemeral(
    String platform,
    String displayFileName,
    String channel,
  ) {
    if (platform != 'android' && platform != 'windows') {
      throw ArgumentError.value(platform);
    }
    return GpxOrigin._(
      ['local_import', platform, 'EPHEMERAL'],
      displayFileName,
      channel,
    );
  }

  final List<String> _identity;
  final String displayFileName;
  final String intakeChannel;

  String get sourceType => _identity.first;

  bool get temporary =>
      sourceType == 'local_import' && _identity[2] == 'EPHEMERAL';

  String originMeta(String opId) =>
      jsonEncode([..._identity, if (temporary) opId]);

  static String sourceKey(String originMeta, String sha) {
    final identity = jsonDecode(originMeta);
    if (identity is! List ||
        identity.any((element) => element is! String)) {
      throw const FormatException('Invalid source identity');
    }
    return jsonEncode([...identity, sha]);
  }
}

class GpxOriginal {
  const GpxOriginal({
    required this.sourceKey,
    required this.blobSha256,
    required this.byteLength,
    required this.displayFileName,
    required this.importedAtUtcMs,
    required this.originMeta,
    required this.intakeChannel,
  });

  final String sourceKey;
  final String blobSha256;
  final int byteLength;
  final String displayFileName;
  final int importedAtUtcMs;
  final String originMeta;
  final String intakeChannel;
}

class GpxOperation {
  const GpxOperation({
    required this.opId,
    required this.phase,
    required this.deliveryId,
    required this.reason,
    required this.sourceKey,
    required this.blobSha256,
  });

  final String opId;
  final String phase;
  final String? deliveryId;
  final String? reason;
  final String? sourceKey;
  final String? blobSha256;

  bool get terminal =>
      phase == 'COMMITTED' || phase == 'REJECTED' || phase == 'ABORTED';
}
