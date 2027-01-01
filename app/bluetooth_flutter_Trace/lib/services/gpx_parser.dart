import 'dart:convert';
import 'dart:typed_data';

import 'package:xml/xml_events.dart';

import '../models/gpx_document.dart';
import '../models/gpx_original.dart';

const _gpx10 = 'http://www.topografix.com/GPX/1/0';
const _gpx11 = 'http://www.topografix.com/GPX/1/1';
const _recorder = GpxRecorderHeader.namespace;
const _recorderFamily = 'https://etrack.local/ns/gpx-recorder/';
const _xmlNamespace = 'http://www.w3.org/XML/1998/namespace';
const _xmlnsNamespace = 'http://www.w3.org/2000/xmlns/';

const _badXml = GpxRejected('ERR_BAD_XML');
const _badStructure = GpxRejected('ERR_INVALID_GPX');
const _badCoordinate = GpxRejected('ERR_INVALID_COORD');
const _badSequence = GpxRejected('ERR_INVALID_SEQUENCE');
const _unsafeEntity = GpxRejected('ERR_XML_UNSAFE_ENTITY');
const _badEncoding = GpxRejected('ERR_UNSUPPORTED_ENCODING');

/// Single-use streaming admission for B1.1.
///
/// Pass GpxParser.new as the admission factory. A failed instance remains
/// rejected. No partial document is observable, even if the root has closed.
final class GpxParser implements GpxAdmission {
  GpxParser() {
    _decoder = utf8.decoder.startChunkedConversion(_XmlInput(_reader));
  }

  static const _sliceSize = 32768;

  final _Reader _reader = _Reader();
  late final ByteConversionSink _decoder;

  int _length = 0;
  int _prefix = 0;
  int _crlf = 0;
  bool _previousCr = false;
  bool _closed = false;
  GpxRejected? _failure;
  GpxDocument? _document;

  GpxDocument get document {
    final value = _document;
    if (value == null) {
      throw StateError('GPX admission has not succeeded');
    }
    return value;
  }

  void _checkOpen() {
    final error = _failure;
    if (error != null) {
      throw error;
    }
    if (_closed) {
      throw StateError('GPX admission is already closed');
    }
  }

  Never _reject(GpxRejected error) {
    _failure = error;
    _closed = true;
    _reader.clear();
    throw error;
  }

  @override
  void add(List<int> bytes) {
    _checkOpen();
    if (bytes.length > gpxMaxBytes - _length) {
      _reject(const GpxRejected('ERR_FILE_TOO_LARGE'));
    }

    try {
      for (var start = 0; start < bytes.length; start += _sliceSize) {
        final remaining = bytes.length - start;
        final size = remaining < _sliceSize ? remaining : _sliceSize;
        final chunk = Uint8List(size);

        for (var i = 0; i < size; i++) {
          final byte = bytes[start + i];
          if (byte < 0 || byte > 255 || byte == 0) {
            throw _badEncoding;
          }
          if (_length < 3) {
            _prefix = (_prefix << 8) | byte;
          }
          if (_previousCr && byte == 10) {
            _crlf++;
          }
          _previousCr = byte == 13;
          chunk[i] = byte;
          _length++;
        }
        _decoder.add(chunk);
      }
    } on GpxRejected catch (error) {
      _reject(error);
    } on FormatException {
      _reject(_badEncoding);
    }
  }

  @override
  Future<GpxCounts> finish() async {
    _checkOpen();
    _closed = true;
    try {
      _decoder.close();
      final result = _reader.finish(
        byteLength: _length,
        hasUtf8Bom: _length >= 3 && _prefix == 0xefbbbf,
        crlfCount: _crlf,
      );
      _document = result;
      _reader.clear();
      return result.counts;
    } on GpxRejected catch (error) {
      _reject(error);
    } on FormatException {
      _reject(_badEncoding);
    }
  }

  static Future<GpxDocument> parse(Stream<List<int>> source) async {
    final parser = GpxParser();
    await for (final bytes in source) {
      parser.add(bytes);
    }
    await parser.finish();
    return parser.document;
  }
}

enum _LexicalMode {
  text,
  opening,
  declaration,
  tag,
  singleQuote,
  doubleQuote,
  comment,
  cdata,
  processing,
}

/// Frames complete XML tokens for the package's lazy event iterator.
///
/// This guard does not extract GPX fields. It prevents DTDs and nonstandard
/// entity references from reaching the XML decoder, and retains incomplete
/// tokens across arbitrary UTF-8 chunks. A long whitespace run is consumed
/// incrementally rather than repeatedly reparsed.
final class _XmlInput implements Sink<String> {
  _XmlInput(this.reader);

  final _Reader reader;
  final StringBuffer _pending = StringBuffer();

  _LexicalMode _mode = _LexicalMode.text;
  StringBuffer? _reference;
  int _previous = -1;
  int _beforePrevious = -1;
  int _textBrackets = 0;
  bool _closed = false;

  @override
  void add(String data) {
    if (_closed) {
      throw StateError('XML input is closed');
    }

    var boundary = 0;
    for (var i = 0; i < data.length; i++) {
      final c = data.codeUnitAt(i);

      if ((c < 32 && c != 9 && c != 10 && c != 13) ||
          c == 0xfffe ||
          c == 0xffff) {
        throw _badXml;
      }

      final reference = _reference;
      if (reference != null) {
        if (c == 59) {
          _checkReference(reference.toString());
          _reference = null;
        } else {
          if (c == 38 ||
              c == 60 ||
              c == 62 ||
              c == 34 ||
              c == 39 ||
              c <= 32) {
            throw _unsafeEntity;
          }
          reference.writeCharCode(c);
        }
      } else {
        switch (_mode) {
          case _LexicalMode.text:
            if (c == 60) {
              _mode = _LexicalMode.opening;
              _textBrackets = 0;
            } else if (c == 38) {
              _reference = StringBuffer();
              _textBrackets = 0;
            } else {
              if (c == 62 && _textBrackets >= 2) {
                throw _badXml;
              }
              _textBrackets = c == 93 ? _textBrackets + 1 : 0;
            }

          case _LexicalMode.opening:
            if (c == 33) {
              _mode = _LexicalMode.declaration;
            } else if (c == 63) {
              _mode = _LexicalMode.processing;
            } else {
              if (c == 60 || c == 62 || c == 38 || c <= 32) {
                throw _badXml;
              }
              _mode = _LexicalMode.tag;
            }

          case _LexicalMode.declaration:
            if (c == 45) {
              _mode = _LexicalMode.comment;
            } else if (c == 91) {
              _mode = _LexicalMode.cdata;
            } else {
              // Includes DOCTYPE and ENTITY, before any internal subset.
              throw _unsafeEntity;
            }

          case _LexicalMode.tag:
            if (c == 62) {
              _mode = _LexicalMode.text;
            } else if (c == 39) {
              _mode = _LexicalMode.singleQuote;
            } else if (c == 34) {
              _mode = _LexicalMode.doubleQuote;
            } else if (c == 60 || c == 38) {
              throw _badXml;
            }

          case _LexicalMode.singleQuote:
          case _LexicalMode.doubleQuote:
            if (c == 60) {
              throw _badXml;
            }
            if (c == 38) {
              _reference = StringBuffer();
            } else if ((_mode == _LexicalMode.singleQuote && c == 39) ||
                (_mode == _LexicalMode.doubleQuote && c == 34)) {
              _mode = _LexicalMode.tag;
            }

          case _LexicalMode.comment:
            if (c == 62 && _previous == 45 && _beforePrevious == 45) {
              _mode = _LexicalMode.text;
            }

          case _LexicalMode.cdata:
            if (c == 62 && _previous == 93 && _beforePrevious == 93) {
              _mode = _LexicalMode.text;
            }

          case _LexicalMode.processing:
            if (c == 62 && _previous == 63) {
              _mode = _LexicalMode.text;
            }
        }
      }

      _beforePrevious = _previous;
      _previous = c;
      if (_mode == _LexicalMode.text && _reference == null) {
        boundary = i + 1;
      }
    }

    if (boundary > 0) {
      var input = data.substring(0, boundary);
      if (_pending.isNotEmpty) {
        _pending.write(input);
        input = _pending.toString();
        _pending.clear();
      }

      if (_textBrackets == 0) {
        _events(input);
      } else {
        // A trailing ] or ]] can still start a forbidden CDATA terminator.
        // Resolve preceding events before handling the bracket run so the
        // reader has the correct enclosing element.
        final start = input.length - _textBrackets;
        _events(input.substring(0, start));
        if (_textBrackets > 2) {
          reader.writeBracketPrefix(input.substring(start, input.length - 2));
          _textBrackets = 2;
        }
        _pending.write(input.substring(input.length - _textBrackets));
      }
    }

    if (boundary < data.length) {
      _pending.write(data.substring(boundary));
    }
  }

  static void _checkReference(String value) {
    if (value == 'lt' ||
        value == 'gt' ||
        value == 'amp' ||
        value == 'quot' ||
        value == 'apos') {
      return;
    }
    if (!value.startsWith('#')) {
      throw _unsafeEntity;
    }

    final hex = value.startsWith('#x');
    final start = hex ? 2 : 1;
    if (start == value.length) {
      throw _unsafeEntity;
    }

    var code = 0;
    final radix = hex ? 16 : 10;
    for (var i = start; i < value.length; i++) {
      final c = value.codeUnitAt(i);
      final int digit;
      if (c >= 48 && c <= 57) {
        digit = c - 48;
      } else if (hex && c >= 65 && c <= 70) {
        digit = c - 55;
      } else if (hex && c >= 97 && c <= 102) {
        digit = c - 87;
      } else {
        throw _unsafeEntity;
      }
      code = code * radix + digit;
      if (code > 0x10ffff) {
        throw _unsafeEntity;
      }
    }

    if (!(code == 9 ||
        code == 10 ||
        code == 13 ||
        (code >= 0x20 && code <= 0xd7ff) ||
        (code >= 0xe000 && code <= 0xfffd) ||
        (code >= 0x10000 && code <= 0x10ffff))) {
      throw _unsafeEntity;
    }
  }

  static int _eventEnd(
    int? start,
    int? stop,
    int expectedStart,
    int inputLength,
  ) {
    if (start != expectedStart ||
        stop == null ||
        stop <= expectedStart ||
        stop > inputLength) {
      throw _badXml;
    }
    return stop;
  }

  void _events(String input) {
    if (input.isEmpty) {
      return;
    }
    try {
      var offset = 0;
      for (final event in parseEvents(
        input,
        withBuffer: true,
        withLocation: true,
      )) {
        final stop = _eventEnd(
          event.start,
          event.stop,
          offset,
          input.length,
        );
        reader.event(event, input.substring(offset, stop));
        offset = stop;
      }
      if (offset != input.length) {
        throw _badXml;
      }
    } on GpxRejected {
      rethrow;
    } on Exception {
      throw _badXml;
    }
  }

  @override
  void close() {
    if (_closed) {
      throw StateError('XML input is closed');
    }
    _closed = true;
    if (_reference != null) {
      throw _unsafeEntity;
    }
    if (_mode != _LexicalMode.text || _pending.isNotEmpty) {
      throw _badXml;
    }
    reader.endOfInput();
  }
}

enum _Kind {
  root,
  metadata,
  track,
  segment,
  route,
  trackPoint,
  routePoint,
  waypoint,
  extensions,
  recorder,
  scalar,
  other,
}

final class _Frame {
  _Frame({
    required this.qualified,
    required this.local,
    required this.uri,
    required this.namespaces,
    required this.kind,
    this.scalar,
  });

  final String qualified;
  final String local;
  final String uri;
  final Map<String, String> namespaces;
  final _Kind kind;
  final StringBuffer? scalar;
}

final class _Point {
  _Point({
    required this.sourceIndex,
    required this.pointSeq,
    required this.lat,
    required this.lon,
  });

  final int sourceIndex;
  final int pointSeq;
  final double lat;
  final double lon;

  double? ele;
  String? name;
  String? comment;
  String? description;
  String? symbol;
  int? sequence;
  int sequenceCount = 0;
  int? candidateUtcMs;

  List<String>? times;
  List<String>? flags;

  GpxPoint freeze(bool trustUtc) => GpxPoint(
        sourceIndex: sourceIndex,
        pointSeq: pointSeq,
        lat: lat,
        lon: lon,
        ele: ele,
        srcFixSeq: sequence,
        utcMs: trustUtc ? candidateUtcMs : null,
        name: name,
        comment: comment,
        description: description,
        symbol: symbol,
        rawTimes: times ?? const [],
        rawUtcFlags: flags ?? const [],
      );
}

final class _Segment {
  _Segment(this.index);

  final int index;
  String? name;
  final List<_Point> points = [];

  GpxSegment freeze(bool trustUtc) => GpxSegment(
        segmentIndex: index,
        name: name,
        points: points.map((point) => point.freeze(trustUtc)),
      );
}

final class _Track {
  _Track(this.index);

  final int index;
  String? name;
  final List<_Segment> segments = [];

  GpxTrack freeze(bool trustUtc) => GpxTrack(
        trackIndex: index,
        name: name,
        segments: segments.map((segment) => segment.freeze(trustUtc)),
      );
}

final class _Reader {
  static const _initialNamespaces = <String, String>{
    'xml': _xmlNamespace,
    '': '',
  };

  static const _headerFields = <String>{
    'schemaVersion',
    'timeBase',
    'fixSource',
    'fwVersion',
  };

  static const _pointFields = <String>{
    'ele',
    'time',
    'name',
    'cmt',
    'desc',
    'sym',
  };

  static const _pointKinds = <_Kind>{
    _Kind.trackPoint,
    _Kind.routePoint,
    _Kind.waypoint,
  };

  static const _coreNames = <String>{
    'gpx',
    'trk',
    'trkseg',
    'trkpt',
    'rte',
    'rtept',
    'wpt',
  };

  static final _decimal = RegExp(
    r'^[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)$',
  );

  static final _utc = RegExp(
    r'^([0-9]{4})-([0-9]{2})-([0-9]{2})T'
    r'([0-9]{2}):([0-9]{2}):([0-9]{2})(?:\.([0-9]{3}))?Z$',
  );

  final List<_Frame> _stack = [];
  final List<_Track> _tracks = [];
  final List<_Segment> _routes = [];
  final List<_Point> _waypoints = [];
  final Map<String, String> _header = {};
  final Set<GpxWarning> _timeWarnings = {};

  String? _namespace;
  String? _version;
  String? _creator;
  _Track? _track;
  _Segment? _segment;
  _Point? _point;

  bool _seenEvent = false;
  bool _seenRoot = false;
  bool _closedRoot = false;
  bool _eof = false;
  bool _hasV2 = false;
  bool _unknownRecorder = false;
  bool _invalidHeader = false;
  bool _invalidSequence = false;
  int _metadataCount = 0;
  int _recorderCount = 0;
  int _rawPoints = 0;
  int _trackPoints = 0;
  int _candidateTrusted = 0;
  int _segmentCount = 0;
  int _maxDepth = 0;
  int? _lastSequence;

  void clear() {
    _stack.clear();
    _tracks.clear();
    _routes.clear();
    _waypoints.clear();
    _header.clear();
    _timeWarnings.clear();
    _point = null;
    _segment = null;
    _track = null;
  }

  static bool _isXmlSpace(int c) =>
      c == 32 || c == 9 || c == 10 || c == 13;

  static int _skipSpace(String raw, int offset) {
    while (offset < raw.length && _isXmlSpace(raw.codeUnitAt(offset))) {
      offset++;
    }
    return offset;
  }

  // Verify the spelling of one complete event before consuming decoded
  // attributes. The event parser also accepts unquoted and absent values.
  static void _checkTag(
    String raw,
    String opening,
    Iterable<String> names,
    String closing, {
    bool declaration = false,
  }) {
    if (!raw.startsWith(opening)) {
      throw _badXml;
    }

    var offset = opening.length;
    for (final name in names) {
      final start = _skipSpace(raw, offset);
      if (start == offset ||
          name.isEmpty ||
          !raw.startsWith(name, start)) {
        throw _badXml;
      }

      offset = _skipSpace(raw, start + name.length);
      if (offset >= raw.length || raw.codeUnitAt(offset) != 61) {
        throw _badXml;
      }
      offset = _skipSpace(raw, offset + 1);
      if (offset >= raw.length) {
        throw _badXml;
      }

      final quote = raw.codeUnitAt(offset++);
      if (quote != 34 && quote != 39) {
        throw _badXml;
      }
      while (offset < raw.length && raw.codeUnitAt(offset) != quote) {
        final c = raw.codeUnitAt(offset++);
        if (c == 60 || (declaration && c == 38)) {
          throw _badXml;
        }
      }
      if (offset == raw.length) {
        throw _badXml;
      }
      offset++;
    }

    offset = _skipSpace(raw, offset);
    if (offset + closing.length != raw.length ||
        !raw.startsWith(closing, offset)) {
      throw _badXml;
    }
  }

  void event(XmlEvent event, String raw) {
    if (_eof) {
      throw _badXml;
    }

    if (event is XmlDeclarationEvent) {
      if (_seenEvent) {
        throw _badXml;
      }
      _checkTag(
        raw,
        '<?xml',
        event.attributes.map((attribute) => attribute.name),
        '?>',
        declaration: true,
      );
      var index = 0;
      var encodingSeen = false;
      var standaloneSeen = false;
      for (final attribute in event.attributes) {
        final name = attribute.name;
        final value = attribute.value;
        if (index == 0) {
          if (name != 'version' || value != '1.0') {
            throw _badXml;
          }
        } else if (name == 'encoding' && !encodingSeen && !standaloneSeen) {
          encodingSeen = true;
          if (value.toLowerCase() != 'utf-8') {
            throw _badEncoding;
          }
        } else if (name == 'standalone' && !standaloneSeen) {
          standaloneSeen = true;
          if (value != 'yes' && value != 'no') {
            throw _badXml;
          }
        } else {
          throw _badXml;
        }
        index++;
      }
      if (index == 0) {
        throw _badXml;
      }
    } else if (event is XmlStartElementEvent) {
      _checkTag(
        raw,
        '<${event.name}',
        event.attributes.map((attribute) => attribute.name),
        event.isSelfClosing ? '/>' : '>',
      );
      _start(event);
      if (event.isSelfClosing) {
        _end(event.name);
      }
    } else if (event is XmlEndElementEvent) {
      _checkTag(raw, '</${event.name}', const <String>[], '>');
      _end(event.name);
    } else if (event is XmlTextEvent) {
      // Outside the root XML permits literal S, never a reference that
      // happens to decode to S. Inside, retain the library's decoding.
      _text(_stack.isEmpty ? raw : event.value);
    } else if (event is XmlCDATAEvent) {
      if (_stack.isEmpty) {
        throw _badXml;
      }
      _text(event.value);
    } else if (event is XmlProcessingEvent) {
      final target = event.target;
      final opening = '<?$target';
      if (target.toLowerCase() == 'xml' ||
          !_ncName.hasMatch(target) ||
          !raw.startsWith(opening) ||
          !raw.endsWith('?>') ||
          raw.length < opening.length + 2 ||
          (raw.length > opening.length + 2 &&
              !_isXmlSpace(raw.codeUnitAt(opening.length)))) {
        throw _badXml;
      }
    } else if (event is XmlCommentEvent) {
      if (event.value.contains('--') || event.value.endsWith('-')) {
        throw _badXml;
      }
    } else {
      // No DTD, declaration subset or unrecognized XML event is admitted.
      throw _unsafeEntity;
    }
    _seenEvent = true;
  }

  // The lexer retains the last two literal brackets of this run. Preserve
  // the confirmed prefix in scalar values without repeatedly copying the
  // whole run. Other elements either ignore text or reject the retained
  // suffix once the lexer has ruled out a forbidden terminator.
  void writeBracketPrefix(String prefix) {
    if (_stack.isEmpty) {
      throw _badXml;
    }
    _stack.last.scalar?.write(prefix);
  }

  void _text(String value) {
    if (_stack.isEmpty) {
      if (!_xmlWhitespace(value)) {
        throw _badXml;
      }
      return;
    }

    final current = _stack.last;
    final scalar = current.scalar;
    if (scalar != null) {
      scalar.write(value);
      return;
    }

    if (current.kind != _Kind.other &&
        current.kind != _Kind.extensions &&
        !_xmlWhitespace(value)) {
      throw _badStructure;
    }
  }

  static bool _xmlWhitespace(String value) =>
      _skipSpace(value, 0) == value.length;

  // XML 1.0 Fifth Edition NameStartChar and NameChar, excluding colon.
  // Apply to individual QName components, including namespace declarations.
  static const _ncStart = r'A-Z_a-z\u00C0-\u00D6\u00D8-\u00F6'
      r'\u00F8-\u02FF\u0370-\u037D\u037F-\u1FFF'
      r'\u200C-\u200D\u2070-\u218F\u2C00-\u2FEF'
      r'\u3001-\uD7FF\uF900-\uFDCF\uFDF0-\uFFFD'
      r'\u{10000}-\u{EFFFF}';

  static final _ncName = RegExp(
    '^[$_ncStart][$_ncStart'
    r'0-9.\u00B7\u0300-\u036F\u203F-\u2040-]*$',
    unicode: true,
  );

  static (String, String) _splitName(String qualified) {
    final colon = qualified.indexOf(':');
    if (colon < 0) {
      if (!_ncName.hasMatch(qualified)) {
        throw _badXml;
      }
      return ('', qualified);
    }

    final prefix = qualified.substring(0, colon);
    final local = qualified.substring(colon + 1);
    if (!_ncName.hasMatch(prefix) || !_ncName.hasMatch(local)) {
      throw _badXml;
    }
    return (prefix, local);
  }

  static String _resolve(
    Map<String, String> namespaces,
    String prefix,
  ) {
    final uri = namespaces[prefix];
    if (uri == null || prefix == 'xmlns') {
      throw _badXml;
    }
    return uri;
  }

  void _start(XmlStartElementEvent event) {
    final depth = _stack.length + 1;
    if (depth > gpxMaxDepth) {
      throw const GpxRejected('ERR_XML_DEPTH_EXCEEDED');
    }
    if (depth > _maxDepth) {
      _maxDepth = depth;
    }

    final parent = _stack.isEmpty ? null : _stack.last;
    if (parent == null && (_seenRoot || _closedRoot)) {
      throw _badXml;
    }
    if (parent?.kind == _Kind.scalar) {
      throw _badStructure;
    }

    final inherited = parent?.namespaces ?? _initialNamespaces;
    Map<String, String>? changed;
    Set<String>? declared;

    for (final attribute in event.attributes) {
      final name = attribute.name;
      if (name != 'xmlns' && !name.startsWith('xmlns:')) {
        continue;
      }
      final prefix = name == 'xmlns' ? '' : _splitName(name).$2;
      final uri = attribute.value;
      if (!(declared ??= <String>{}).add(prefix) ||
          prefix == 'xmlns' ||
          (prefix.isNotEmpty && uri.isEmpty) ||
          uri.codeUnits.any(_isXmlSpace) ||
          uri == _xmlnsNamespace ||
          (prefix == 'xml') != (uri == _xmlNamespace)) {
        throw _badXml;
      }
      (changed ??= Map<String, String>.of(inherited))[prefix] = uri;
    }

    final namespaces = changed ?? inherited;
    final (prefix, local) = _splitName(event.name);
    final uri = _resolve(namespaces, prefix);

    String? lat;
    String? lon;
    String? version;
    String? creator;
    Set<(String, String)>? attributes;

    for (final attribute in event.attributes) {
      final name = attribute.name;
      if (name == 'xmlns' || name.startsWith('xmlns:')) {
        continue;
      }

      final (attributePrefix, attributeLocal) = _splitName(name);
      final attributeUri = attributePrefix.isEmpty
          ? ''
          : _resolve(namespaces, attributePrefix);
      final key = (attributeUri, attributeLocal);
      if (!(attributes ??= <(String, String)>{}).add(key)) {
        throw _badXml;
      }
      if (attributeUri.isNotEmpty) {
        continue;
      }

      switch (attributeLocal) {
        case 'lat':
          lat = attribute.value;
        case 'lon':
          lon = attribute.value;
        case 'version':
          version = attribute.value;
        case 'creator':
          creator = attribute.value;
      }
    }

    _Kind kind;
    if (parent == null) {
      if (local != 'gpx' ||
          !((uri == _gpx10 && version == '1.0') ||
              (uri == _gpx11 && version == '1.1'))) {
        throw _badStructure;
      }
      _seenRoot = true;
      _namespace = uri;
      _version = version;
      _creator = creator;
      kind = _Kind.root;
    } else {
      kind = _classify(
        parent: parent,
        uri: uri,
        local: local,
        lat: lat,
        lon: lon,
      );
    }

    _stack.add(
      _Frame(
        qualified: event.name,
        local: local,
        uri: uri,
        namespaces: namespaces,
        kind: kind,
        scalar: kind == _Kind.scalar ? StringBuffer() : null,
      ),
    );
  }

  _Kind _classify({
    required _Frame parent,
    required String uri,
    required String local,
    required String? lat,
    required String? lon,
  }) {
    final parentKind = parent.kind;

    if (uri == _recorder) {
      if (local == 'recorder' ||
          _headerFields.contains(local) ||
          local == 'seq' ||
          local == 'utc') {
        _hasV2 = true;
      }

      if (local == 'recorder') {
        _recorderCount++;
        if (parentKind != _Kind.extensions ||
            _grandparentKind != _Kind.metadata ||
            _recorderCount != 1 ||
            _trackPoints != 0) {
          _invalidHeader = true;
        }
        return _Kind.recorder;
      }

      if (_headerFields.contains(local)) {
        if (parentKind != _Kind.recorder) {
          _invalidHeader = true;
          return _Kind.other;
        }
        return _Kind.scalar;
      }

      if (local == 'seq' || local == 'utc') {
        if (parentKind != _Kind.extensions ||
            _grandparentKind != _Kind.trackPoint ||
            _point == null) {
          if (local == 'seq') {
            _invalidSequence = true;
          } else {
            _timeWarnings.add(GpxWarning.invalidUtcFlag);
          }
          return _Kind.other;
        }
        return _Kind.scalar;
      }
      return _Kind.other;
    }

    if (local == 'recorder' &&
        uri.startsWith(_recorderFamily) &&
        uri != _recorder) {
      _unknownRecorder = true;
    }

    if (uri != _namespace) {
      if ((uri == _gpx10 || uri == _gpx11) && _coreNames.contains(local)) {
        throw _badStructure;
      }
      if (_coreNames.contains(local) &&
          parentKind != _Kind.extensions &&
          parentKind != _Kind.other) {
        throw _badStructure;
      }
      return _Kind.other;
    }

    switch (local) {
      case 'gpx':
        throw _badStructure;

      case 'metadata':
        if (parentKind != _Kind.root || ++_metadataCount != 1) {
          throw _badStructure;
        }
        return _Kind.metadata;

      case 'trk':
        if (parentKind != _Kind.root) {
          throw _badStructure;
        }
        final track = _Track(_tracks.length);
        _tracks.add(track);
        _track = track;
        return _Kind.track;

      case 'trkseg':
        if (parentKind != _Kind.track || _track == null) {
          throw _badStructure;
        }
        final segment = _Segment(_segmentCount++);
        _track!.segments.add(segment);
        _segment = segment;
        return _Kind.segment;

      case 'rte':
        if (parentKind != _Kind.root) {
          throw _badStructure;
        }
        final route = _Segment(_routes.length);
        _routes.add(route);
        _segment = route;
        return _Kind.route;

      case 'trkpt':
      case 'rtept':
      case 'wpt':
        if (++_rawPoints > gpxMaxPoints) {
          throw const GpxRejected('ERR_POINT_LIMIT_EXCEEDED');
        }

        final _Kind kind;
        final int pointSeq;
        if (local == 'trkpt') {
          if (parentKind != _Kind.segment || _segment == null) {
            throw _badStructure;
          }
          kind = _Kind.trackPoint;
          pointSeq = ++_trackPoints;
        } else if (local == 'rtept') {
          if (parentKind != _Kind.route || _segment == null) {
            throw _badStructure;
          }
          kind = _Kind.routePoint;
          pointSeq = _segment!.points.length + 1;
        } else {
          if (parentKind != _Kind.root) {
            throw _badStructure;
          }
          kind = _Kind.waypoint;
          pointSeq = _waypoints.length + 1;
        }

        _point = _Point(
          sourceIndex: _rawPoints - 1,
          pointSeq: pointSeq,
          lat: _coordinate(lat, 90),
          lon: _coordinate(lon, 180),
        );
        return kind;

      case 'extensions':
        if (parentKind == _Kind.root ||
            parentKind == _Kind.metadata ||
            parentKind == _Kind.track ||
            parentKind == _Kind.segment ||
            parentKind == _Kind.route ||
            _pointKinds.contains(parentKind)) {
          return _Kind.extensions;
        }
        return _Kind.other;

      case 'name':
        if (parentKind == _Kind.track || parentKind == _Kind.route) {
          return _Kind.scalar;
        }
    }

    if (_pointKinds.contains(parentKind) && _pointFields.contains(local)) {
      return _Kind.scalar;
    }
    return _Kind.other;
  }

  _Kind? get _grandparentKind =>
      _stack.length < 2 ? null : _stack[_stack.length - 2].kind;

  void _end(String qualified) {
    if (_stack.isEmpty || _stack.last.qualified != qualified) {
      throw _badXml;
    }
    final current = _stack.removeLast();

    switch (current.kind) {
      case _Kind.root:
        _closedRoot = true;

      case _Kind.track:
        _track = null;

      case _Kind.segment:
      case _Kind.route:
        _segment = null;

      case _Kind.trackPoint:
      case _Kind.routePoint:
      case _Kind.waypoint:
        final point = _point;
        if (point == null) {
          throw _badStructure;
        }
        if (current.kind == _Kind.trackPoint) {
          _checkTrackPoint(point);
        }

        if (current.kind == _Kind.waypoint) {
          _waypoints.add(point);
        } else {
          final segment = _segment;
          if (segment == null) {
            throw _badStructure;
          }
          segment.points.add(point);
        }
        _point = null;

      case _Kind.scalar:
        if (_stack.isEmpty) {
          throw _badStructure;
        }
        _scalar(current, _stack.last, current.scalar!.toString());

      case _Kind.metadata:
      case _Kind.extensions:
      case _Kind.recorder:
      case _Kind.other:
        break;
    }
  }

  void _scalar(_Frame current, _Frame parent, String value) {
    final local = current.local;

    if (current.uri == _recorder) {
      if (parent.kind == _Kind.recorder) {
        if (_header.containsKey(local)) {
          _invalidHeader = true;
        } else {
          _header[local] = value;
        }
        return;
      }

      final point = _point;
      if (point == null) {
        throw _badStructure;
      }
      if (local == 'seq') {
        point.sequenceCount++;
        if (point.sequenceCount != 1) {
          _invalidSequence = true;
        } else {
          point.sequence = _sequence(value);
          if (point.sequence == null) {
            _invalidSequence = true;
          }
        }
      } else if (local == 'utc') {
        (point.flags ??= <String>[]).add(value);
      }
      return;
    }

    if (parent.kind == _Kind.track) {
      if (_track!.name != null) {
        throw _badStructure;
      }
      _track!.name = value;
      return;
    }
    if (parent.kind == _Kind.route) {
      if (_segment!.name != null) {
        throw _badStructure;
      }
      _segment!.name = value;
      return;
    }

    final point = _point;
    if (point == null) {
      throw _badStructure;
    }

    switch (local) {
      case 'ele':
        if (point.ele != null) {
          throw _badStructure;
        }
        final elevation = _finiteDecimal(value);
        if (elevation == null) {
          throw _badStructure;
        }
        point.ele = elevation;

      case 'time':
        (point.times ??= <String>[]).add(value);

      case 'name':
        if (point.name != null) {
          throw _badStructure;
        }
        point.name = value;

      case 'cmt':
        if (point.comment != null) {
          throw _badStructure;
        }
        point.comment = value;

      case 'desc':
        if (point.description != null) {
          throw _badStructure;
        }
        point.description = value;

      case 'sym':
        if (point.symbol != null) {
          throw _badStructure;
        }
        point.symbol = value;
    }
  }

  /// Accumulate sequence evidence even before encountering a v2 marker.
  /// A late marker makes the rule applicable to earlier track points too.
  void _checkTrackPoint(_Point point) {
    final sequence = point.sequence;
    if (point.sequenceCount != 1 || sequence == null) {
      _invalidSequence = true;
    } else {
      if ((point.pointSeq == 1 && sequence != 1) ||
          (_lastSequence != null && sequence <= _lastSequence!)) {
        _invalidSequence = true;
      }
      _lastSequence = sequence;
    }

    final flags = point.flags;
    final times = point.times;
    final count = times?.length ?? 0;

    if (count > 1) {
      _timeWarnings.add(GpxWarning.duplicateTime);
    }
    if (flags == null || flags.isEmpty) {
      _timeWarnings.add(GpxWarning.missingUtcFlag);
      return;
    }
    if (flags.length != 1) {
      _timeWarnings.add(GpxWarning.duplicateUtcFlag);
      return;
    }
    switch (flags.first) {
      case '0':
        if (count != 0) {
          _timeWarnings.add(GpxWarning.unexpectedTime);
        }
      case '1':
        if (count == 0) {
          _timeWarnings.add(GpxWarning.missingTime);
        } else if (count == 1) {
          final instant = _parseUtc(times!.first);
          if (instant == null) {
            _timeWarnings.add(GpxWarning.invalidTime);
          } else {
            point.candidateUtcMs = instant;
            _candidateTrusted++;
          }
        }
      default:
        _timeWarnings.add(GpxWarning.invalidUtcFlag);
    }
  }

  static double? _finiteDecimal(String value) {
    final text = value.trim();
    if (!_decimal.hasMatch(text)) {
      return null;
    }
    final number = double.tryParse(text);
    return number != null && number.isFinite ? number : null;
  }

  static double _coordinate(String? value, int limit) {
    if (value == null) {
      throw _badCoordinate;
    }
    final number = _finiteDecimal(value);
    if (number == null || number.abs() > limit) {
      throw _badCoordinate;
    }

    // A decimal just outside a pole or antimeridian can round to the
    // boundary when converted to double. Check that case in decimal form.
    if (number.abs() == limit) {
      final text = value.trim();
      final start =
          text.startsWith('-') || text.startsWith('+') ? 1 : 0;
      final dot = text.indexOf('.');
      if (dot >= 0) {
        final whole = int.tryParse(text.substring(start, dot));
        if (whole == limit) {
          for (var i = dot + 1; i < text.length; i++) {
            if (text.codeUnitAt(i) != 48) {
              throw _badCoordinate;
            }
          }
        }
      }
    }
    return number;
  }

  static int? _sequence(String value) {
    if (value.isEmpty) {
      return null;
    }
    var result = 0;
    for (var i = 0; i < value.length; i++) {
      final c = value.codeUnitAt(i);
      if (c < 48 || c > 57) {
        return null;
      }
      result = result * 10 + c - 48;
      if (result > 4294967295) {
        return null;
      }
    }
    return result == 0 ? null : result;
  }

  static int? _parseUtc(String value) {
    final match = _utc.firstMatch(value);
    if (match == null || match.end != value.length) {
      return null;
    }

    final year = int.parse(match[1]!);
    final month = int.parse(match[2]!);
    final day = int.parse(match[3]!);
    final hour = int.parse(match[4]!);
    final minute = int.parse(match[5]!);
    final second = int.parse(match[6]!);
    final fraction = match[7];
    final millisecond = fraction == null ? 0 : int.parse(fraction);

    if (year == 0 ||
        month < 1 ||
        month > 12 ||
        day < 1 ||
        day > 31 ||
        hour > 23 ||
        minute > 59 ||
        second > 59) {
      return null;
    }

    final instant = DateTime.utc(
      year,
      month,
      day,
      hour,
      minute,
      second,
      millisecond,
    );
    // DateTime.utc normalizes invalid dates, including February 30.
    if (instant.year != year ||
        instant.month != month ||
        instant.day != day ||
        instant.hour != hour ||
        instant.minute != minute ||
        instant.second != second) {
      return null;
    }
    return instant.millisecondsSinceEpoch;
  }

  GpxRecorderHeader? _validHeader() {
    final source = _header['fixSource'];
    final firmware = _header['fwVersion'];
    if (_invalidHeader ||
        _recorderCount != 1 ||
        _namespace != _gpx11 ||
        _version != '1.1' ||
        _header['schemaVersion'] != '2' ||
        _header['timeBase'] != 'gps_utc_per_point' ||
        source == null ||
        (source != 'gnss_physical' && source != 'gnss_sim') ||
        firmware == null ||
        firmware.trim().isEmpty) {
      return null;
    }
    return GpxRecorderHeader(fixSource: source, fwVersion: firmware);
  }

  void endOfInput() {
    if (_eof ||
        !_seenRoot ||
        !_closedRoot ||
        _stack.isNotEmpty ||
        _point != null ||
        _segment != null ||
        _track != null) {
      throw _badXml;
    }
    _eof = true;
  }

  GpxDocument finish({
    required int byteLength,
    required bool hasUtf8Bom,
    required int crlfCount,
  }) {
    if (!_eof || _version == null) {
      throw _badXml;
    }

    // Hard sequence errors outrank all time warnings, including a missing
    // header. Legacy documents have no applicable v2 sequence requirement.
    if (_hasV2 && _invalidSequence) {
      throw _badSequence;
    }

    final counts = GpxCounts(
      rawPoints: _rawPoints,
      validPoints: _rawPoints,
      maxDepth: _maxDepth,
    );
    counts.check();

    final warnings = <GpxWarning>{};
    final header = _validHeader();

    if (_unknownRecorder) {
      warnings.add(GpxWarning.unknownRecorderVersion);
    }
    if (_hasV2) {
      if (header == null) {
        warnings.add(
          _recorderCount == 0
              ? GpxWarning.missingRecorderHeader
              : GpxWarning.invalidRecorderHeader,
        );
      }
      warnings.addAll(_timeWarnings);
    }

    final trustUtc =
        header != null && _trackPoints > 0 && warnings.isEmpty;
    final GpxUtcCoverage? coverage;
    if (!trustUtc) {
      coverage = null;
    } else if (_candidateTrusted == 0) {
      coverage = GpxUtcCoverage.none;
    } else if (_candidateTrusted == _trackPoints) {
      coverage = GpxUtcCoverage.full;
    } else {
      coverage = GpxUtcCoverage.partial;
    }

    // Freeze only after the entire input has passed. A conflict in the last
    // point removes UTC trust from every prior point in the same document.
    return GpxDocument(
      version: _version!,
      creator: _creator,
      byteLength: byteLength,
      hasUtf8Bom: hasUtf8Bom,
      crlfCount: crlfCount,
      counts: counts,
      trackPointCount: _trackPoints,
      trustedPointCount: trustUtc ? _candidateTrusted : 0,
      recorderHeader: header,
      hasRecorderV2Markers: _hasV2,
      timeBaseStatus: trustUtc
          ? GpxTimeBaseStatus.gpsUtcPerPoint
          : GpxTimeBaseStatus.unknown,
      utcCoverage: coverage,
      warnings: warnings,
      tracks: _tracks.map((track) => track.freeze(trustUtc)),
      routes: _routes.map((route) => route.freeze(false)),
      waypoints: _waypoints.map((point) => point.freeze(false)),
    );
  }
}
