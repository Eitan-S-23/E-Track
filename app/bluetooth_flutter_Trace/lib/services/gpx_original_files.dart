import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

/// A successful call is a native persistence receipt for this exact object.
/// Host tests may inject an explicit simulation.
abstract interface class GpxPersistence {
  Future<String> syncFile(File file);
  Future<String> syncDirectory(Directory directory);

  /// Must be an atomic same-volume move which cannot replace an existing
  /// destination. A failed or ambiguous move must throw.
  Future<String> moveExclusive(File from, File to);
}

/// Supplied by an approved Windows host integration with a supported
/// directory or volume persistence primitive. It must throw on missing
/// evidence or return a nonempty receipt bound to the supplied directory.
typedef WindowsDirectoryBarrier = Future<String> Function(Directory directory);

typedef _OpenNative = Int32 Function(Pointer<Utf8>, Int32);
typedef _OpenDart = int Function(Pointer<Utf8>, int);
typedef _FdNative = Int32 Function(Int32);
typedef _FdDart = int Function(int);

typedef _RenameNative = Int32 Function(
  Int32,
  Pointer<Utf8>,
  Int32,
  Pointer<Utf8>,
  Uint32,
);
typedef _RenameDart = int Function(
  int,
  Pointer<Utf8>,
  int,
  Pointer<Utf8>,
  int,
);

typedef _CreateFileNative = IntPtr Function(
  Pointer<Utf16>,
  Uint32,
  Uint32,
  Pointer<Void>,
  Uint32,
  Uint32,
  IntPtr,
);
typedef _CreateFileDart = int Function(
  Pointer<Utf16>,
  int,
  int,
  Pointer<Void>,
  int,
  int,
  int,
);

typedef _HandleNative = Int32 Function(IntPtr);
typedef _HandleDart = int Function(int);

typedef _MoveNative = Int32 Function(
  Pointer<Utf16>,
  Pointer<Utf16>,
  Uint32,
);
typedef _MoveDart = int Function(
  Pointer<Utf16>,
  Pointer<Utf16>,
  int,
);

typedef _LinkNative = Int32 Function(Pointer<Utf8>, Pointer<Utf8>);
typedef _LinkDart = int Function(Pointer<Utf8>, Pointer<Utf8>);
typedef _HardLinkNative = Int32 Function(
  Pointer<Utf16>,
  Pointer<Utf16>,
  Pointer<Void>,
);
typedef _HardLinkDart = int Function(
  Pointer<Utf16>,
  Pointer<Utf16>,
  Pointer<Void>,
);

class NativeGpxPersistence implements GpxPersistence {
  NativeGpxPersistence({this.windowsDirectoryBarrier});

  final WindowsDirectoryBarrier? windowsDirectoryBarrier;

  static DynamicLibrary get _kernel =>
      DynamicLibrary.open('kernel32.dll');

  static DynamicLibrary get _libc {
    if (Platform.isAndroid) return DynamicLibrary.open('libc.so');
    if (Platform.isLinux) return DynamicLibrary.open('libc.so.6');
    throw UnsupportedError('No native GPX persistence primitive');
  }

  /// A second private name pins the exact file object across a restart.
  /// Failure grants no authority to remove either path.
  static bool pinStage(File stage, File witness) {
    if (Platform.isWindows) {
      final link = _kernel.lookupFunction<_HardLinkNative, _HardLinkDart>(
        'CreateHardLinkW',
      );
      final source = stage.path.toNativeUtf16();
      final target = witness.path.toNativeUtf16();
      try {
        return link(target, source, nullptr) != 0;
      } finally {
        malloc.free(source);
        malloc.free(target);
      }
    }
    if (!Platform.isAndroid && !Platform.isLinux) return false;
    final link = _libc.lookupFunction<_LinkNative, _LinkDart>('link');
    final source = stage.path.toNativeUtf8();
    final target = witness.path.toNativeUtf8();
    try {
      return link(source, target) == 0;
    } finally {
      malloc.free(source);
      malloc.free(target);
    }
  }

  static void _posixSync(String path, {required bool directory}) {
    final library = _libc;
    final open = library.lookupFunction<_OpenNative, _OpenDart>('open');
    final fsync = library.lookupFunction<_FdNative, _FdDart>('fsync');
    final close = library.lookupFunction<_FdNative, _FdDart>('close');

    final name = path.toNativeUtf8();
    try {
      // O_RDONLY for directory handles, O_RDWR for original file handles.
      // The caller checks the path type without following symbolic links.
      final descriptor = open(name, directory ? 0 : 2);
      if (descriptor < 0) {
        throw FileSystemException('open failed for native fsync', path);
      }
      try {
        if (fsync(descriptor) != 0) {
          throw FileSystemException('fsync failed', path);
        }
      } finally {
        if (close(descriptor) != 0) {
          throw FileSystemException('close failed after fsync', path);
        }
      }
    } finally {
      malloc.free(name);
    }
  }

  static void _flushWindowsFile(String path) {
    final kernel = _kernel;
    final create = kernel.lookupFunction<_CreateFileNative, _CreateFileDart>(
      'CreateFileW',
    );
    final flush = kernel.lookupFunction<_HandleNative, _HandleDart>(
      'FlushFileBuffers',
    );
    final close = kernel.lookupFunction<_HandleNative, _HandleDart>(
      'CloseHandle',
    );

    final name = path.toNativeUtf16();
    try {
      final handle = create(
        name,
        0x40000000, // GENERIC_WRITE
        0x00000007, // FILE_SHARE_READ | WRITE | DELETE
        nullptr,
        3, // OPEN_EXISTING
        0x00200000, // FILE_FLAG_OPEN_REPARSE_POINT
        0,
      );
      if (handle == -1) {
        throw FileSystemException('CreateFileW failed', path);
      }
      try {
        if (flush(handle) == 0) {
          throw FileSystemException('FlushFileBuffers failed', path);
        }
      } finally {
        if (close(handle) == 0) {
          throw FileSystemException('CloseHandle failed', path);
        }
      }
    } finally {
      malloc.free(name);
    }
  }

  @override
  Future<String> syncFile(File file) async {
    await GpxFiles.requireFile(file);
    if (Platform.isWindows) {
      _flushWindowsFile(file.path);
      return 'FlushFileBuffers:${file.path}';
    }
    _posixSync(file.path, directory: false);
    return 'fsync-file:${file.path}';
  }

  @override
  Future<String> syncDirectory(Directory directory) async {
    await GpxFiles.requireDirectory(directory);
    if (Platform.isWindows) {
      final barrier = windowsDirectoryBarrier;
      if (barrier == null) {
        throw UnsupportedError(
          'Windows directory or volume persistence evidence unavailable',
        );
      }
      final receipt = await barrier(directory);
      if (receipt.trim().isEmpty) {
        throw StateError('Missing Windows directory persistence evidence');
      }
      return receipt;
    }

    _posixSync(directory.path, directory: true);
    return 'fsync-directory:${directory.path}';
  }

  @override
  Future<String> moveExclusive(File from, File to) async {
    await GpxFiles.requireFile(from);
    await GpxFiles.requireDirectory(from.parent);
    await GpxFiles.requireDirectory(to.parent);

    if (await FileSystemEntity.type(to.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw FileSystemException('Destination already exists', to.path);
    }

    if (Platform.isWindows) {
      final move = _kernel.lookupFunction<_MoveNative, _MoveDart>(
        'MoveFileExW',
      );
      final source = from.path.toNativeUtf16();
      final target = to.path.toNativeUtf16();
      try {
        // MOVEFILE_WRITE_THROUGH. Neither REPLACE_EXISTING nor
        // COPY_ALLOWED is set, so cross-volume and overwrite moves fail.
        if (move(source, target, 0x00000008) == 0) {
          throw FileSystemException('MoveFileExW failed', from.path);
        }
      } finally {
        malloc.free(source);
        malloc.free(target);
      }
      return 'MoveFileExW:${from.path}->${to.path}';
    }

    // renameat2 fails with EXDEV for different file systems.
    // If the runtime has no renameat2 symbol, lookup fails closed.
    final rename = _libc.lookupFunction<_RenameNative, _RenameDart>(
      'renameat2',
    );
    final source = from.path.toNativeUtf8();
    final target = to.path.toNativeUtf8();
    try {
      const atFdcwd = -100;
      const renameNoReplace = 1;
      if (rename(
            atFdcwd,
            source,
            atFdcwd,
            target,
            renameNoReplace,
          ) !=
          0) {
        throw FileSystemException('renameat2 failed', from.path);
      }
    } finally {
      malloc.free(source);
      malloc.free(target);
    }
    return 'renameat2-noreplace:${from.path}->${to.path}';
  }
}

/// Private application-owned root. Never pass a picker directory or a
/// directory containing the user's original documents.
class GpxFiles {
  GpxFiles._(this.root, this.persistence);

  final Directory root;
  final GpxPersistence persistence;

  Directory get staging => Directory(p.join(root.path, '.staging'));
  Directory get blobs => Directory(p.join(root.path, 'blobs'));
  Directory get quarantine => Directory(p.join(root.path, '.quarantine'));

  static final _opPattern = RegExp(r'^[0-9a-f]{32}$');
  static final _shaPattern = RegExp(r'^[0-9a-f]{64}$');

  static void checkOp(String value) {
    if (!_opPattern.hasMatch(value) || value.length != 32) {
      throw const FormatException('Invalid GPX operation identity');
    }
  }

  static void checkSha(String value) {
    if (!_shaPattern.hasMatch(value) || value.length != 64) {
      throw const FormatException('Invalid GPX digest');
    }
  }

  static Future<void> requireDirectory(Directory directory) async {
    if (await FileSystemEntity.type(directory.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw FileSystemException('Expected a directory', directory.path);
    }

    final actual = p.normalize(await directory.resolveSymbolicLinks());
    final expected = p.normalize(directory.absolute.path);
    if (!p.equals(actual, expected)) {
      throw FileSystemException('Unexpected directory redirection', expected);
    }
  }

  static Future<void> requireFile(File file) async {
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw FileSystemException('Expected a regular file', file.path);
    }
    final actual = p.normalize(await file.resolveSymbolicLinks());
    if (!p.equals(actual, p.normalize(file.absolute.path))) {
      throw FileSystemException('Unexpected file redirection', file.path);
    }
  }

  static Future<GpxFiles> open(
    Directory root,
    GpxPersistence persistence,
  ) async {
    final directory = Directory(p.normalize(root.absolute.path));
    if (p.equals(directory.path, directory.parent.path)) {
      throw ArgumentError('A dedicated GPX storage directory is required');
    }

    await requireDirectory(directory.parent);
    final type = await FileSystemEntity.type(
      directory.path,
      followLinks: false,
    );
    if (type == FileSystemEntityType.notFound) {
      await directory.create();
    }
    await requireDirectory(directory);

    final result = GpxFiles._(directory, persistence);
    for (final child in [
      result.staging,
      result.blobs,
      result.quarantine,
    ]) {
      final childType = await FileSystemEntity.type(
        child.path,
        followLinks: false,
      );
      if (childType == FileSystemEntityType.notFound) {
        await child.create();
      }
      await requireDirectory(child);
    }

    return result;
  }

  String stagePath(String opId) {
    checkOp(opId);
    return '.staging/$opId.tmp';
  }

  String blobPath(String sha) {
    checkSha(sha);
    return 'blobs/$sha.gpx';
  }

  String quarantinePath(String opId, String sha) {
    checkOp(opId);
    checkSha(sha);
    return '.quarantine/$sha.$opId.bad';
  }

  File stage(String opId) {
    checkOp(opId);
    return File(p.join(staging.path, '$opId.tmp'));
  }

  File witness(String opId, String token) {
    checkOp(opId);
    checkOp(token);
    return File(p.join(staging.path, '.$opId.$token.owner'));
  }

  static bool sameRegularFile(File first, File second) {
    for (final file in [first, second]) {
      if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
          FileSystemEntityType.file) {
        return false;
      }
    }
    return FileSystemEntity.identicalSync(first.path, second.path);
  }

  File blob(String sha) {
    checkSha(sha);
    return File(p.join(blobs.path, '$sha.gpx'));
  }

  File isolated(String opId, String sha) {
    checkOp(opId);
    checkSha(sha);
    return File(p.join(quarantine.path, '$sha.$opId.bad'));
  }

  Future<void> checkParents() async {
    for (final directory in [root, staging, blobs, quarantine]) {
      await requireDirectory(directory);
    }
  }

  Future<List<String>> directoryBarrier() async {
    final receipts = <String>[];
    // Includes initial creation of the root and all child directories.
    for (final directory in [
      staging,
      blobs,
      quarantine,
      root,
      root.parent,
    ]) {
      final receipt = await persistence.syncDirectory(directory);
      if (receipt.trim().isEmpty) {
        throw StateError('Missing native directory receipt');
      }
      receipts.add(receipt);
    }
    return receipts;
  }
}
