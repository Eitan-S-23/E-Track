import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import '../models/gpx_original.dart';
import 'gpx_original_store.dart';

/// A delivery pins a version of a local file, not a display name. The stamp
/// guards a deferred open; it is never used as the store's content digest.
final class WindowsGpxFile {
  const WindowsGpxFile({
    required this.path,
    required this.stamp,
    required this.byteLength,
  });

  final String path;
  final String stamp;
  final int byteLength;

  GpxOrigin origin(String channel) =>
      GpxOrigin.windows(path, p.windows.basename(path), channel);

  static const chunkBytes = 64 * 1024;
  static const _prefix = r'\\?\';
  static final _drive = RegExp(r'^[a-zA-Z]:\\');
  // Unpaired UTF-16 surrogates cannot round-trip through SQLite UTF-8.
  static final _forbidden = RegExp(
    r'[\x00-\x1f<>:"|?*\ud800-\udfff]',
    unicode: true,
  );
  static final _device = RegExp(
    r'^(?:CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|(?:COM|LPT)[0-9\u00b9\u00b2\u00b3])$',
    caseSensitive: false,
  );

  /// Resolve relative argv against the sender's directory, never the owner's.
  /// Only local drive paths have a supported identity. Do not let Win32 turn
  /// an ADS, DOS device, UNC name or whitespace alias into a different file.
  static String absolute(String input, {String? workingDirectory}) {
    const invalid = GpxReadAborted('ERR_WINDOWS_PATH');
    if (input.isEmpty || input.length > 32760) throw invalid;
    var name = input.replaceAll('/', r'\');
    final extended = name.startsWith(_prefix);
    if (extended) name = name.substring(_prefix.length);
    if (!_drive.hasMatch(name)) {
      if (extended ||
          workingDirectory == null ||
          name.startsWith(r'\') ||
          name.contains(':')) {
        throw invalid;
      }
      var base = workingDirectory.replaceAll('/', r'\');
      if (base.startsWith(_prefix)) base = base.substring(_prefix.length);
      if (!_drive.hasMatch(base)) throw invalid;
      name = p.windows.join(base, name);
    }
    final pieces = name.substring(3).split(r'\');
    if (pieces.last.isEmpty || pieces.last == '.' || pieces.last == '..') {
      throw invalid;
    }
    final kept = <String>[];
    for (final part in pieces) {
      if (!extended && part == '.') continue;
      if (!extended && part == '..') {
        if (kept.isEmpty) throw invalid;
        kept.removeLast();
        continue;
      }
      if (part.isEmpty ||
          part.length > 255 ||
          part.endsWith(' ') ||
          part.endsWith('.') ||
          _forbidden.hasMatch(part) ||
          _device.hasMatch(part.split('.').first.trimRight())) {
        throw invalid;
      }
      kept.add(part);
    }
    final result = '${name[0].toUpperCase()}:\\${kept.join(r'\')}';
    if (result.length > 32760) throw invalid;
    return result;
  }

  /// This is only metadata. Even an oversized file gets its original opId
  /// and a durable rejection without reading any of its contents.
  static WindowsGpxFile inspect(String absolutePath) {
    final handle = _LocalHandle.open(absolute(absolutePath));
    try {
      return handle.snapshot();
    } finally {
      handle.close();
    }
  }

  void _match(WindowsGpxFile opened) {
    if (opened.path != path ||
        opened.byteLength != byteLength ||
        opened.stamp != stamp) {
      throw const GpxReadAborted('ERR_FILE_CHANGED');
    }
  }

  /// One subscription, one read-only handle. Deny writes and deletion for the
  /// duration of the read; cancellation by the parser also closes the handle.
  Stream<List<int>> read() async* {
    if (byteLength > gpxMaxBytes) {
      throw const GpxRejected('ERR_FILE_TOO_LARGE');
    }
    final handle = _LocalHandle.open(absolute(path));
    try {
      _match(handle.snapshot());
      var received = 0;
      while (true) {
        final bytes = handle.read();
        if (bytes.isEmpty) break;
        received += bytes.length;
        if (received > gpxMaxBytes) {
          throw const GpxRejected('ERR_FILE_TOO_LARGE');
        }
        if (received > byteLength) {
          throw const GpxReadAborted('ERR_LENGTH_MISMATCH');
        }
        yield bytes;
      }
      if (received != byteLength) {
        throw const GpxReadAborted('ERR_LENGTH_MISMATCH');
      }
      _match(handle.snapshot());
    } finally {
      handle.close();
    }
  }
}

/// Use the same file handle for identity and ReadFile. Reopening by a name
/// after a separate stat would allow a replacement between the two calls.
final class _LocalHandle {
  _LocalHandle(this.value);

  final int value;
  final _buffer = malloc<Uint8>(WindowsGpxFile.chunkBytes);
  final _count = calloc<Uint32>();

  static final _kernel = DynamicLibrary.open('kernel32.dll');
  static final _attributes = _kernel.lookupFunction<
      Uint32 Function(Pointer<Utf16>),
      int Function(Pointer<Utf16>)>('GetFileAttributesW');
  static final _open = _kernel.lookupFunction<
      IntPtr Function(Pointer<Utf16>, Uint32, Uint32, Pointer<Void>, Uint32,
          Uint32, IntPtr),
      int Function(Pointer<Utf16>, int, int, Pointer<Void>, int, int, int)>(
    'CreateFileW',
  );
  static final _type = _kernel.lookupFunction<Uint32 Function(IntPtr),
      int Function(int)>('GetFileType');
  static final _info = _kernel.lookupFunction<
      Int32 Function(IntPtr, Pointer<Uint32>),
      int Function(int, Pointer<Uint32>)>('GetFileInformationByHandle');
  static final _name = _kernel.lookupFunction<
      Uint32 Function(IntPtr, Pointer<Utf16>, Uint32, Uint32),
      int Function(int, Pointer<Utf16>, int, int)>('GetFinalPathNameByHandleW');
  static final _read = _kernel.lookupFunction<
      Int32 Function(IntPtr, Pointer<Uint8>, Uint32, Pointer<Uint32>,
          Pointer<Void>),
      int Function(int, Pointer<Uint8>, int, Pointer<Uint32>, Pointer<Void>)>(
    'ReadFile',
  );
  static final _close = _kernel.lookupFunction<Int32 Function(IntPtr),
      int Function(int)>('CloseHandle');
  static final _error = _kernel.lookupFunction<Uint32 Function(),
      int Function()>('GetLastError');

  // DEVICE, REPARSE_POINT, OFFLINE, RECALL_ON_OPEN and RECALL_ON_DATA_ACCESS.
  static const _unsafe = 0x40 | 0x400 | 0x1000 | 0x40000 | 0x400000;
  static const _directory = 0x10;
  static const _notRegular = GpxReadAborted('ERR_NOT_REGULAR_FILE');

  static Never _failed(int code) {
    if (code == 2 || code == 3) {
      throw const GpxReadAborted('ERR_FILE_NOT_FOUND');
    }
    if (code == 32 || code == 33) {
      throw const GpxReadAborted('ERR_FILE_BUSY');
    }
    throw const GpxReadAborted('ERR_FILE_UNAVAILABLE');
  }

  static _LocalHandle open(String path) {
    if (!Platform.isWindows) throw UnsupportedError('Windows files only');
    final lastError = _error;
    final name = WindowsGpxFile._prefix + path;
    // Check ancestors before opening the next component. In particular, do
    // not use a cloud placeholder or a directory junction as a local source.
    for (var i = WindowsGpxFile._prefix.length + 3; i <= name.length; i++) {
      if (i != name.length && name.codeUnitAt(i) != 92) continue;
      final part = name.substring(0, i).toNativeUtf16();
      try {
        final flags = _attributes(part);
        if (flags == 0xffffffff) _failed(lastError());
        if ((flags & _unsafe) != 0 ||
            ((flags & _directory) != 0) != (i != name.length)) {
          throw _notRegular;
        }
        if (i == name.length) {
          // GENERIC_READ, SHARE_READ, OPEN_EXISTING, OPEN_REPARSE_POINT.
          final file = _open(part, 0x80000000, 1, nullptr, 3, 0x00200000, 0);
          if (file == -1) _failed(lastError());
          return _LocalHandle(file);
        }
      } finally {
        malloc.free(part);
      }
    }
    throw _notRegular;
  }

  WindowsGpxFile snapshot() {
    if (_type(value) != 1) throw _notRegular; // FILE_TYPE_DISK
    // BY_HANDLE_FILE_INFORMATION is thirteen DWORDs. Exclude last access
    // time: our own reads may change it. Do not case-fold a user path.
    final info = calloc<Uint32>(13);
    final name = malloc<Uint16>(32768).cast<Utf16>();
    try {
      if (_info(value, info) == 0 ||
          (info[0] & (_unsafe | _directory)) != 0 ||
          info[10] != 1 ||
          (info[11] == 0 && info[12] == 0) ||
          info[8] > 0x7fffffff) {
        throw _notRegular;
      }
      final n = _name(value, name, 32768, 0);
      if (n == 0 || n >= 32768) throw _notRegular;
      final path = WindowsGpxFile.absolute(name.toDartString(length: n));
      return WindowsGpxFile(
        path: path,
        stamp: [7, 11, 12, 1, 2, 5, 6].map((i) => info[i]).join(':'),
        byteLength: (info[8] << 32) | info[9],
      );
    } finally {
      calloc.free(info);
      malloc.free(name);
    }
  }

  Uint8List read() {
    if (_read(value, _buffer, WindowsGpxFile.chunkBytes, _count, nullptr) == 0) {
      throw const GpxReadAborted('ERR_FILE_READ');
    }
    return Uint8List.fromList(_buffer.asTypedList(_count.value));
  }

  void close() {
    malloc.free(_buffer);
    calloc.free(_count);
    if (_close(value) == 0) throw const GpxReadAborted('ERR_FILE_CLOSE');
  }
}
