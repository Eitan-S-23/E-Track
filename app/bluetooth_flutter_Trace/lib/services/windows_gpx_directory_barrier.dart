import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import 'gpx_original_files.dart';
import 'windows_gpx_files.dart';

typedef _Identity = ({
  int serial,
  String serial64,
  String fileId,
  String fileId128,
  String created,
  String fileSystem,
});

typedef _Visit = ({Map<String, _Identity> identities, String? receipt});

/// Explicit opt-in for one trusted, existing, app-private support directory.
/// Pass the result of bind(support) as windowsDirectoryBarrier when opening
/// the queue. Never derive support from an incoming file or working directory.
///
/// Receipts describe actual directory-handle calls on local NTFS, not a
/// portable power-loss guarantee. There is no volume or privilege fallback.
final class WindowsGpxDirectoryBarrier {
  WindowsGpxDirectoryBarrier._(this._paths, this._pins);

  final List<String> _paths;
  Map<String, _Identity> _pins;
  Future<void> _tail = Future.value();

  static Future<WindowsDirectoryBarrier> bind(Directory support) async {
    if (!Platform.isWindows) {
      throw UnsupportedError('Windows GPX directory barrier only');
    }
    final base = support.path.replaceAll('/', r'\');
    // Require an absolute DOS spelling, not a device, UNC, traversal, or
    // short-name alias. Also compare the exact handle-resolved name below.
    if (WindowsGpxFile.absolute(base) != base) {
      throw ArgumentError('Expected a canonical Windows support directory');
    }
    final root = p.windows.join(base, 'gpx-originals');
    final paths = [
      base,
      root,
      for (final child in const ['.staging', 'blobs', '.quarantine'])
        p.windows.join(root, child),
    ];
    final initial = await _visit(paths, const {}, null);
    return WindowsGpxDirectoryBarrier._(paths, initial.identities)._flush;
  }

  Future<String> _flush(Directory directory) async {
    final target = directory.path.replaceAll('/', r'\');
    if (!_paths.contains(target)) {
      throw ArgumentError('Directory is outside the GPX barrier scope');
    }
    // Serialize updates to identities first observed after the store creates
    // its directories. A failure propagates to its caller, not to later calls.
    final result = _tail.then((_) async {
      if (_pins.length < _paths.length) {
        // Keep first-use pins even if the following flush fails.
        _pins = (await _visit(_paths, _pins, null)).identities;
      }
      if (!_pins.containsKey(target)) {
        throw FileSystemException('Missing GPX directory', target);
      }
      final visit = await _visit(_paths, _pins, target);
      _pins = visit.identities;
      return visit.receipt!;
    });
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  // Synchronous Win32 operations, including the potentially blocking flush,
  // stay in one worker. No native pointer or open handle crosses isolates.
  static Future<_Visit> _visit(
    List<String> paths,
    Map<String, _Identity> pinned,
    String? target,
  ) =>
      Isolate.run(() => _Directories().visit(paths, pinned, target));
}

final class _Directories {
  static const _prefix = r'\\?\';
  static const _readAttributes = 0x80;
  static const _write = 0x40000000; // GENERIC_WRITE
  static const _share = 3; // READ | WRITE, deny DELETE during verification
  // FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT
  static const _flags = 0x02000000 | 0x00200000;
  static const _directory = 0x10;
  // DEVICE, REPARSE_POINT, OFFLINE and the two RECALL attributes.
  static const _unsafe = 0x40 | 0x400 | 0x1000 | 0x40000 | 0x400000;

  static final _kernel = DynamicLibrary.open('kernel32.dll');
  final _lastError = _kernel.lookupFunction<Uint32 Function(),
      int Function()>('GetLastError');
  final _driveType = _kernel.lookupFunction<Uint32 Function(Pointer<Utf16>),
      int Function(Pointer<Utf16>)>('GetDriveTypeW');
  final _attributes = _kernel.lookupFunction<Uint32 Function(Pointer<Utf16>),
      int Function(Pointer<Utf16>)>('GetFileAttributesW');
  final _create = _kernel.lookupFunction<
      IntPtr Function(Pointer<Utf16>, Uint32, Uint32, Pointer<Void>, Uint32,
          Uint32, IntPtr),
      int Function(Pointer<Utf16>, int, int, Pointer<Void>, int, int, int)>(
    'CreateFileW',
  );
  final _type = _kernel.lookupFunction<Uint32 Function(IntPtr),
      int Function(int)>('GetFileType');
  final _name = _kernel.lookupFunction<
      Uint32 Function(IntPtr, Pointer<Utf16>, Uint32, Uint32),
      int Function(int, Pointer<Utf16>, int, int)>('GetFinalPathNameByHandleW');
  final _info = _kernel.lookupFunction<
      Int32 Function(IntPtr, Pointer<Uint32>),
      int Function(int, Pointer<Uint32>)>('GetFileInformationByHandle');
  final _infoEx = _kernel.lookupFunction<
      Int32 Function(IntPtr, Int32, Pointer<Void>, Uint32),
      int Function(int, int, Pointer<Void>, int)>('GetFileInformationByHandleEx');
  final _filesystem = _kernel.lookupFunction<
      Int32 Function(IntPtr, Pointer<Utf16>, Uint32, Pointer<Uint32>,
          Pointer<Uint32>, Pointer<Uint32>, Pointer<Utf16>, Uint32),
      int Function(int, Pointer<Utf16>, int, Pointer<Uint32>,
          Pointer<Uint32>, Pointer<Uint32>, Pointer<Utf16>, int)>(
    'GetVolumeInformationByHandleW',
  );
  final _flush = _kernel.lookupFunction<Int32 Function(IntPtr),
      int Function(int)>('FlushFileBuffers');
  final _close = _kernel.lookupFunction<Int32 Function(IntPtr),
      int Function(int)>('CloseHandle');

  final _handles = <int, String>{};

  static FileSystemException _failed(String api, String path, int code) =>
      FileSystemException('$api failed', path, OSError('Win32', code));

  static void _requireDirectory(int attrs, String path) {
    if ((attrs & (_directory | _unsafe)) != _directory) {
      throw FileSystemException('Not an ordinary local directory', path);
    }
  }

  // Check every prefix before descending: OPEN_REPARSE_POINT applies only
  // to the final component. Ancestors outside support are never opened.
  bool _checkPath(String path, {required bool optional}) {
    final name = _prefix + path;
    for (var i = _prefix.length + 3; i <= name.length; i++) {
      if (i != name.length && name.codeUnitAt(i) != 92) continue;
      final part = name.substring(0, i).toNativeUtf16();
      try {
        final attrs = _attributes(part);
        if (attrs == 0xffffffff) {
          final code = _lastError();
          if (optional && (code == 2 || code == 3)) return false;
          throw _failed('GetFileAttributesW', path, code);
        }
        _requireDirectory(attrs, path);
      } finally {
        malloc.free(part);
      }
    }
    return true;
  }

  int _open(String path, int access) {
    final name = '$_prefix$path'.toNativeUtf16();
    try {
      final handle = _create(name, access, _share, nullptr, 3, _flags, 0);
      if (handle == -1) throw _failed('CreateFileW', path, _lastError());
      _handles[handle] = path;
      return handle;
    } finally {
      malloc.free(name);
    }
  }

  static String _hex(int word) => word.toRadixString(16).padLeft(8, '0');

  _Identity _identity(int handle) {
    final path = _handles[handle]!;
    return using((arena) {
      if (_type(handle) != 1) {
        throw FileSystemException('Expected a disk directory', path);
      }
      final name = arena<Uint16>(32768).cast<Utf16>();
      final count = _name(handle, name, 32768, 0); // normalized DOS path
      if (count == 0) {
        throw _failed('GetFinalPathNameByHandleW', path, _lastError());
      }
      if (count >= 32768 ||
          name.toDartString(length: count) != '$_prefix$path') {
        throw FileSystemException('Directory name changed', path);
      }
      // BY_HANDLE_FILE_INFORMATION: 13 DWORDs. Use the NTFS file reference,
      // creation time and filesystem serial, not mutable last-write times.
      final info = arena<Uint32>(13);
      if (_info(handle, info) == 0) {
        throw _failed('GetFileInformationByHandle', path, _lastError());
      }
      _requireDirectory(info[0], path);
      // FileIdInfo: a 64-bit serial and a 128-bit ID. The older calls
      // expose only the low 32 and 64 bits respectively on NTFS.
      final full = arena<Uint64>(3).cast<Uint32>();
      if (_infoEx(handle, 18, full.cast<Void>(), 24) == 0) {
        throw _failed('GetFileInformationByHandleEx', path, _lastError());
      }
      final serial = arena<Uint32>();
      final fs = arena<Uint16>(32).cast<Utf16>();
      if (_filesystem(handle, nullptr, 0, serial, nullptr, nullptr, fs, 32) ==
          0) {
        throw _failed('GetVolumeInformationByHandleW', path, _lastError());
      }
      final type = fs.toDartString();
      if (type != 'NTFS' ||
          serial.value != info[7] ||
          full[0] != info[7] ||
          full[2] != info[12] ||
          full[3] != info[11] ||
          (info[11] == 0 && info[12] == 0)) {
        throw UnsupportedError('Unconfirmed NTFS directory identity');
      }
      return (
        serial: serial.value,
        serial64: '${_hex(full[1])}${_hex(full[0])}',
        fileId: '${_hex(info[11])}${_hex(info[12])}',
        fileId128: [5, 4, 3, 2].map((i) => _hex(full[i])).join(),
        created: '${_hex(info[2])}${_hex(info[1])}',
        fileSystem: type,
      );
    });
  }

  int _closeAll() {
    FileSystemException? failure;
    var closed = 0;
    for (final handle in _handles.keys.toList().reversed) {
      if (_close(handle) == 0) {
        final code = _lastError();
        failure ??= _failed('CloseHandle', _handles[handle]!, code);
      } else {
        closed++;
      }
    }
    if (failure != null) throw failure;
    return closed;
  }

  _Visit visit(
    List<String> paths,
    Map<String, _Identity> pinned,
    String? target,
  ) {
    final base = paths.first;
    final drive = using((arena) =>
        _driveType(base.substring(0, 3).toNativeUtf16(allocator: arena)));
    if (drive != 3) throw UnsupportedError('Expected a fixed local drive');
    final identities = <String, _Identity>{};
    late final int closed;
    late final int flushed;
    try {
      for (final path in paths) {
        final previous = pinned[path];
        if (!_checkPath(path, optional: path != base && previous == null)) {
          continue;
        }
        final id = _identity(_open(path, _readAttributes));
        if ((previous != null && previous != id) ||
            (path != base && id.serial64 != identities[base]!.serial64)) {
          throw FileSystemException('GPX directory replaced', path);
        }
        identities[path] = id;
      }
      if (target != null) {
        final handle = _open(target, _write);
        if (_identity(handle) != identities[target]) {
          throw FileSystemException('Wrong flush handle', target);
        }
        flushed = _flush(handle);
        if (flushed == 0) {
          throw _failed('FlushFileBuffers', target, _lastError());
        }
        // Fail closed even on a change discovered after a successful call.
        for (final entry in _handles.entries) {
          _checkPath(entry.value, optional: false);
          if (_identity(entry.key) != identities[entry.value]) {
            throw FileSystemException('GPX directory changed', entry.value);
          }
        }
      }
    } finally {
      closed = _closeAll();
    }
    if (target == null) return (identities: identities, receipt: null);
    final id = identities[target]!;
    final evidence = jsonEncode({
      'kind': 'win32-gpx-directory-v1',
      'api': 'FlushFileBuffers',
      'path': target,
      'supportId': identities[base]!.fileId,
      'fileId': id.fileId,
      'fileId128': id.fileId128,
      'creationTime': id.created,
      'serial': _hex(id.serial),
      'serial64': id.serial64,
      'fs': id.fileSystem,
      'driveType': drive,
      'access': _write,
      'flags': _flags,
      'share': _share,
      'flush': flushed != 0,
      'closed': closed == _handles.length,
      'completedAtUtcUs': DateTime.now().toUtc().microsecondsSinceEpoch,
    });
    return (identities: identities, receipt: evidence);
  }
}
