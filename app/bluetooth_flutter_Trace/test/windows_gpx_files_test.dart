import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:ble_monitor/models/gpx_original.dart';
import 'package:ble_monitor/services/gpx_original_files.dart';
import 'package:ble_monitor/services/gpx_original_store.dart';
import 'package:ble_monitor/services/windows_gpx_files.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

Future<Directory> windowsGpxFixture() async {
  final project = Directory.current.absolute;
  await GpxFiles.requireDirectory(project);
  if (!await File(p.join(project.path, 'pubspec.yaml')).exists()) {
    throw StateError('Run from the package root');
  }
  final build = Directory(p.join(project.path, 'build'));
  await build.create();
  await GpxFiles.requireDirectory(build);
  final root = await build.createTemp('win-gpx-');
  await GpxFiles.requireDirectory(root);
  addTearDown(() async {
    await GpxFiles.requireDirectory(build);
    await GpxFiles.requireDirectory(root);
    if (!p.equals(root.parent.path, build.path) ||
        !p.basename(root.path).startsWith('win-gpx-')) {
      throw StateError('Unexpected Windows GPX fixture');
    }
    await root.delete(recursive: true);
  });
  return root;
}

void main() {
  test('sender-relative resolution preserves Unicode and component case', () {
    expect(
      WindowsGpxFile.absolute(
        '../A b/\u8def\u4e66.GPX',
        workingDirectory: r'd:\Tracks\pick',
      ),
      'D:\\Tracks\\A b\\\u8def\u4e66.GPX',
    );
    expect(WindowsGpxFile.absolute(r'\\?\d:\Aa\B.gpx'), r'D:\Aa\B.gpx');
    expect(WindowsGpxFile.absolute(r'D:\a\.\b'), r'D:\a\b');
    expect(
      WindowsGpxFile.absolute(
        '\u{20000}.gpx',
        workingDirectory: r'\\?\d:\Tracks',
      ),
      'D:\\Tracks\\\u{20000}.gpx',
    );
  });

  test('devices, streams and ambiguous paths never reach an OS open', () {
    for (final name in [
      '', r'D:trip.gpx', r'\trip.gpx', r'\\server\share\a.gpx',
      r'\\.\pipe\a.gpx', r'\\?\UNC\server\share\a.gpx',
      r'\\?\D:\a\..\b', r'D:\..\a.gpx', r'D:\NUL.gpx', r'D:\prn .gpx',
      r'D:\a\Lpt6', r'D:\a\com0.xml', r'D:\a.gpx:x', r'D:\a.b ',
      r'D:\x.', r'D:\folder\', 'D:\\f\x00.gpx', 'D:\\a\nb', 'D:\\\ud800',
    ]) {
      expect(() => WindowsGpxFile.absolute(name),
          throwsA(isA<GpxReadAborted>()), reason: name);
    }
  });

  test('handle name unifies alternate case but preserves stored spelling',
      () async {
    final folder = await windowsGpxFixture();
    final path = p.join(folder.path, 'MixEd Route.GPX');
    await File(path).writeAsBytes([1, 2, 3]);
    final direct = WindowsGpxFile.inspect(path);
    final alternate = WindowsGpxFile.inspect(
      p.join(folder.path, 'mixed route.gpx'),
    );
    expect(p.basename(direct.path), 'MixEd Route.GPX');
    expect(alternate.path, direct.path);
    expect(direct.stamp, alternate.stamp);
    expect(direct.origin('picker').originMeta('a'),
        alternate.origin('argv').originMeta('b'));
  }, skip: !Platform.isWindows);

  test('long spaced Chinese path streams bounded, independent chunk copies',
      () async {
    final folder = await windowsGpxFixture();
    var dir = folder.path;
    for (var i = 0; i < 3; i++) {
      dir = p.join(dir, 'Trip $i ${'\u8def\u4e66' * 40}');
      final long = Directory('\\\\?\\$dir');
      await long.create();
      expect(WindowsGpxFile.absolute(await long.resolveSymbolicLinks()), dir);
    }
    final path = p.join(dir, '\u7b2c 1 \u6bb5.gpx');
    expect(path.length, greaterThan(260));
    final data = Uint8List(WindowsGpxFile.chunkBytes * 2 + 1);
    data[0] = 17;
    data.last = 42;
    await File('\\\\?\\$path').writeAsBytes(data, flush: true);
    final source = WindowsGpxFile.inspect(path);
    expect(source.path, path);
    final blocks = await source.read().toList();
    expect(blocks.map((b) => b.length), [65536, 65536, 1]);
    expect(blocks.expand((b) => b), orderedEquals(data));
  }, skip: !Platform.isWindows);

  test('read holds the source and cancellation releases the handle', () async {
    final folder = await windowsGpxFixture();
    final file = File(p.join(folder.path, 'held.gpx'));
    await file.writeAsBytes(Uint8List(100000));
    final input = StreamIterator(WindowsGpxFile.inspect(file.path).read());
    try {
      expect(await input.moveNext(), isTrue);
      await expectLater(
        file.writeAsBytes([1], mode: FileMode.append),
        throwsA(isA<FileSystemException>()),
      );
    } finally {
      await input.cancel();
    }
    await file.writeAsBytes([2], mode: FileMode.append);
    expect(await file.length(), 100001);
  }, skip: !Platform.isWindows);

  test('replaced or vanished file cannot supply an old snapshot', () async {
    final folder = await windowsGpxFixture();
    final file = File(p.join(folder.path, 'change.gpx'));
    await file.writeAsBytes([8, 7, 6]);
    final source = WindowsGpxFile.inspect(file.path);
    await file.rename(p.join(folder.path, 'saved.gpx'));
    await file.writeAsBytes([1, 2, 3]);
    await expectLater(source.read().toList(),
        throwsA(isA<GpxReadAborted>().having(
            (e) => e.code, 'code', 'ERR_FILE_CHANGED')));
    await file.delete();
    await expectLater(source.read().toList(),
        throwsA(isA<GpxReadAborted>().having(
            (e) => e.code, 'code', 'ERR_FILE_NOT_FOUND')));
  }, skip: !Platform.isWindows);

  test('directory and multiply linked file have no stable proof', () async {
    final folder = await windowsGpxFixture();
    final file = File(p.join(folder.path, 'linked.gpx'));
    final alias = File(p.join(folder.path, 'alias.gpx'));
    await file.writeAsBytes([1, 2]);
    expect(NativeGpxPersistence.pinStage(file, alias), isTrue);
    for (final path in [folder.path, file.path, alias.path]) {
      expect(() => WindowsGpxFile.inspect(path),
          throwsA(isA<GpxReadAborted>()));
    }
  }, skip: !Platform.isWindows);

  test('16 MiB is inclusive; oversize yields no prefix', () async {
    final folder = await windowsGpxFixture();
    final file = File(p.join(folder.path, 'limit.gpx'));
    final handle = await file.open(mode: FileMode.write);
    try {
      await handle.truncate(gpxMaxBytes);
    } finally {
      await handle.close();
    }
    final source = WindowsGpxFile.inspect(file.path);
    expect(await source.read().fold<int>(0, (n, b) => n + b.length),
        gpxMaxBytes);
    await file.writeAsBytes([1], mode: FileMode.append);
    final tooBig = WindowsGpxFile.inspect(file.path);
    var blocks = 0;
    await expectLater(tooBig.read().forEach((_) => blocks++),
        throwsA(isA<GpxRejected>().having(
            (e) => e.code, 'code', 'ERR_FILE_TOO_LARGE')));
    expect(blocks, 0);
  }, skip: !Platform.isWindows);
}
