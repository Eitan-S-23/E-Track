import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ble_monitor/services/gpx_original_files.dart';
import 'package:ble_monitor/services/windows_gpx_launch.dart';
import 'package:ble_monitor/services/windows_gpx_queue.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'windows_gpx_files_test.dart' show windowsGpxFixture;

final _gpx = utf8.encode(
  '<gpx xmlns="http://www.topografix.com/GPX/1/1" version="1.1" '
  'creator="launch"><rte><rtept lat="20" lon="100"/>'
  '<rtept lat="22" lon="101"/></rte></gpx>',
);

class LaunchFixture {
  LaunchFixture._(this.root, this.support);

  final Directory root;
  final Directory support;

  static Future<LaunchFixture> create() async {
    sqfliteFfiInit();
    final root = await windowsGpxFixture();
    final support = await Directory(p.join(root.path, 'private')).create();
    await GpxFiles.requireDirectory(support);
    return LaunchFixture._(root, support);
  }

  WindowsGpxLaunch launch({Duration? timeout}) {
    final launch = WindowsGpxLaunch(
      supportDirectory: () async => support,
      factory: databaseFactoryFfiNoIsolate,
      handoffTimeout: timeout ?? const Duration(seconds: 10),
    );
    addTearDown(launch.close);
    return launch;
  }

  Future<File> input(String name, {bool valid = true}) =>
      File(p.join(root.path, name)).writeAsBytes(
        valid ? _gpx : utf8.encode('<other/>'),
        flush: true,
      );
}

void main() {
  test('keep decoded argv intact, including spaces, Unicode and repetitions', () {
    final files = [
      'D:\\\u8def\u4e66\\a  b.GpX',
      'No path.GPX',
      r'..\older\Route.gpx',
      r'\\?\D:\A b\Route.gpx',
      'C:/x/file.gpx',
      'No path.GPX',
    ];
    final result = WindowsGpxArguments(files, workingDirectory: r'D:\inbox');
    expect(result.files, files);
    expect(result.remaining, isEmpty);
    expect(result.filesOnly, isTrue);
    expect(result.files.clear, throwsUnsupportedError);
  });

  test('flags, non-files and unrelated invocations remain with the app', () {
    final other = [
      '', '--', '--input=x.gpx', '/option.gpx', 'route.gpx.bak',
      '"two words.gpx"', 'route.gpx ', 'x.xml', 'file:///d:/x.gpx',
      'trace://ride/a.gpx', 'https://example.invalid/x.gpx',
      r'\\host\share\x.gpx', r'D:relative.gpx', r'D:\aux.gpx',
      r'D:\log:stream.gpx', 'a\x00b.gpx',
    ];
    WindowsGpxArguments parse(List<String> args) =>
        WindowsGpxArguments(args, workingDirectory: r'D:\inbox');
    expect(parse([]).filesOnly, isFalse);
    expect(parse(other).files, isEmpty);
    final mixed = parse(['one.gpx', ...other, 'two.gpx']);
    expect(mixed.filesOnly, isFalse);
    expect(mixed.files, ['one.gpx', 'two.gpx']);
    expect(mixed.remaining, other);
  });

  test('setup failure preserves normal startup and reports no path', () async {
    const private = r'D:\private\hidden.gpx';
    final launch = WindowsGpxLaunch(
      supportDirectory: () async => throw const FileSystemException(
        'not accessible', private,
      ),
    );
    addTearDown(launch.close);
    final event = launch.results.first;
    final start = await launch.start([private]);
    expect(start.exitCode, isNull);
    expect(start.isPrimary, isNull);
    expect(start.remainingArguments, [private]);
    final result = await event;
    expect(await start.result, same(result));
    expect(result.outcome, WindowsGpxOutcome.unavailable);
    expect(result.acknowledged, isFalse);
    expect(result.items, isEmpty);
    expect(result.toString(), isNot(contains(private)));
  });

  test('an unavailable provider cannot hold startup or infer a secondary',
      () async {
    final never = Completer<Directory>();
    final launch = WindowsGpxLaunch(
      supportDirectory: () => never.future,
      openTimeout: const Duration(milliseconds: 30),
    );
    final start = await launch.start([r'D:\file.gpx']);
    expect(start.exitCode, isNull);
    expect(start.isPrimary, isNull);
    expect((await start.result)!.outcome, WindowsGpxOutcome.timeout);
    await launch.close();
  });

  test('picker cancellation, error and busy reentry release ownership',
      () async {
    final launch = WindowsGpxLaunch(
      supportDirectory: () async => fail('should not open the store'),
    );
    addTearDown(launch.close);
    final selection = Completer<List<String?>?>();
    final first = launch.pick(() => selection.future);
    final second = await launch.pick(() async => fail('unexpected second picker'));
    expect(second.outcome, WindowsGpxOutcome.busy);
    selection.complete(null);
    expect((await first).outcome, WindowsGpxOutcome.cancelled);
    final failed = await launch.pick(() async => throw StateError('private'));
    expect(failed.outcome, WindowsGpxOutcome.unavailable);
    expect((await launch.pick(() async => [])).outcome,
        WindowsGpxOutcome.cancelled);
  });

  test('request platform exit first; retain the code if the loop survives',
      () async {
    for (final code in [0, 2, 3, 4, 75, 76]) {
      final sequence = <Object>[];
      final response = Completer<bool>();
      final finish = finishWindowsGpxSecondary(
        code,
        () {
          sequence.add('platform');
          return response.future;
        },
        grace: const Duration(milliseconds: 25),
        forceExit: sequence.add,
      );
      expect(sequence, ['platform']);
      if (code == 2) {
        response.completeError(StateError('unavailable'));
      } else if (code != 75) {
        response.complete(code == 0);
      }
      await finish.timeout(const Duration(seconds: 2));
      expect(sequence, ['platform', code]);
    }
  });

  test('cold primary publishes a single ordered partial result', () async {
    final f = await LaunchFixture.create();
    final good = await f.input('a 1.GPX');
    final bad = await f.input('b.gpx', valid: false);
    final args = [good.path, bad.path, p.join(f.root.path, 'gone.gpx')];
    final owner = f.launch();
    final events = <WindowsGpxResult>[];
    final listener = owner.results.listen(events.add);
    addTearDown(listener.cancel);
    final started = owner.start(args);
    expect(owner.start(args), same(started));
    final start = await started;
    expect(start.isPrimary, isTrue);
    expect(start.exitCode, isNull);
    final result = (await start.result)!;
    expect(result.outcome, WindowsGpxOutcome.partial);
    expect(result.imported, 1);
    expect(result.channel, WindowsGpxChannel.argv);
    expect(result.items.map((i) => i.reason),
        [null, 'ERR_INVALID_GPX', 'ERR_FILE_NOT_FOUND']);
    expect((await owner.history()).single.items, result.items);
    expect(events.single.deliveryId, result.deliveryId);
    expect(owner.latest!.outcome, WindowsGpxOutcome.partial);
    expect(result.items.toString(), isNot(contains(f.root.path)));
  }, skip: !Platform.isWindows);

  test('empty primary accepts a file-only secondary before its exit', () async {
    final f = await LaunchFixture.create();
    final owner = f.launch();
    final start = await owner.start([]);
    expect(start.isPrimary, isTrue);
    expect(await start.result, isNull);
    expect(start.exitCode, isNull);
    final event = owner.results.first;
    final peer = f.launch();
    final file = await f.input('\u5bfc\u5165 2.gpx');
    final handed = await peer.start([file.path]);
    expect(handed.isPrimary, isFalse);
    expect(handed.exitCode, 0);
    final arrived = await event;
    expect(arrived.outcome, WindowsGpxOutcome.imported);
    expect(arrived.acknowledged, isTrue);
    expect(arrived.imported, 1);
    expect((await handed.result)!.deliveryId, arrived.deliveryId);
    expect((await owner.history()).single.deliveryId, arrived.deliveryId);
    await expectLater(peer.history(), throwsStateError);
  }, skip: !Platform.isWindows);

  test('secondary mixed and unrelated launches never short circuit the app',
      () async {
    final f = await LaunchFixture.create();
    final owner = f.launch();
    await owner.start([]);
    final file = await f.input('launch.gpx');
    final other = [r'--target=ota', 'trace://ride', 'plain.txt'];
    final plain = await f.launch().start(other);
    expect(plain.isPrimary, isFalse);
    expect(plain.exitCode, isNull);
    expect(await plain.result, isNull);
    expect(plain.remainingArguments, other);
    final mixed = await f.launch().start([...other, file.path]);
    expect(mixed.exitCode, isNull);
    expect(mixed.remainingArguments, other);
    expect((await mixed.result)!.outcome, WindowsGpxOutcome.imported);
    expect(await owner.history(), hasLength(1));
  }, skip: !Platform.isWindows);

  test('negative and partial receipts do not yield a successful exit', () async {
    final f = await LaunchFixture.create();
    final owner = f.launch();
    await owner.start([]);
    final bad = await f.input('rejected.gpx', valid: false);
    final good = await f.input('accepted.gpx');
    final failed = await f.launch().start([bad.path]);
    final mixed = await f.launch().start([bad.path, good.path]);
    expect((await failed.result)!.acknowledged, isTrue);
    expect((await failed.result)!.outcome, WindowsGpxOutcome.rejected);
    expect(failed.exitCode, 3);
    expect((await mixed.result)!.outcome, WindowsGpxOutcome.partial);
    expect(mixed.exitCode, 2);
    expect((await owner.history()).map((r) => r.imported), [1, 0]);
  }, skip: !Platform.isWindows);

  test('a pending ACK is not success; next primary uses real directory proof',
      () async {
    final f = await LaunchFixture.create();
    final missing = await WindowsGpxQueue.open(
      directory: f.support,
      factory: databaseFactoryFfiNoIsolate,
    );
    addTearDown(missing.close);
    final file = await f.input('deferred.gpx');
    final handed = await f.launch().start([file.path]);
    final waiting = (await handed.result)!;
    expect(handed.exitCode, 4);
    expect(waiting.acknowledged, isTrue);
    expect(waiting.outcome, WindowsGpxOutcome.pending);
    expect(waiting.imported, 0);
    expect(waiting.items.single.reason, 'ERR_PERSISTENCE_UNCONFIRMED');
    expect(await missing.store.sources(), isEmpty);
    await missing.close();
    await file.rename(p.join(f.root.path, 'old.input'));
    final owner = f.launch();
    await owner.start([]);
    final replay = (await owner.history()).single;
    expect(replay.outcome, WindowsGpxOutcome.imported);
    expect(replay.items.single.opId, waiting.items.single.opId);
  }, skip: !Platform.isWindows);

  test('timeout rechecks once, retains id, and a conflict cannot reuse an ACK',
      () async {
    final f = await LaunchFixture.create();
    final owner = f.launch();
    await owner.start([]);
    final peer = f.launch(timeout: const Duration(milliseconds: 100));
    expect((await peer.start([])).isPrimary, isFalse);
    await owner.close();
    final file = await f.input('one.gpx');
    final request = WindowsGpxRequest(
      [file.path],
      channel: WindowsGpxChannel.argv,
    );
    final lost = await peer.submit(request);
    expect(lost.outcome, WindowsGpxOutcome.timeout);
    expect(lost.acknowledged, isFalse);
    expect(lost.deliveryId, request.deliveryId);
    expect((await peer.history()).single.outcome, WindowsGpxOutcome.pending);
    final next = f.launch();
    await next.start([]);
    final retry = await peer.submit(request);
    expect(retry.outcome, WindowsGpxOutcome.imported);
    final conflict = await peer.submit(WindowsGpxRequest(
      [file.path],
      channel: WindowsGpxChannel.picker,
      deliveryId: request.deliveryId,
    ));
    expect(conflict.outcome, WindowsGpxOutcome.conflict);
    expect(conflict.acknowledged, isFalse);
    expect(conflict.outcome.exitCode, 76);
    expect((await next.history()).single.deliveryId, request.deliveryId);
  }, skip: !Platform.isWindows);

  test('picker submits exactly once, preserving unreadable selection slots',
      () async {
    final f = await LaunchFixture.create();
    final owner = f.launch();
    await owner.start([]);
    final a = await f.input('picked.gpx');
    final b = await f.input('second.GpX');
    final wrong = await f.input('other.txt');
    final arrived = owner.results.first;
    final result = await owner.pick(() async => [
          a.path, null, wrong.path, 'no-parent.gpx', b.path,
        ]);
    expect(result.outcome, WindowsGpxOutcome.partial);
    expect(result.imported, 2);
    expect(result.channel, WindowsGpxChannel.picker);
    expect(result.items.map((i) => i.reason), [
      null, 'ERR_WINDOWS_PATH', 'ERR_WINDOWS_PATH', 'ERR_WINDOWS_PATH', null,
    ]);
    expect((await arrived).deliveryId, result.deliveryId);
    expect((await owner.history()).single.items, result.items);
  }, skip: !Platform.isWindows);

  test('late queue readiness delivers once without a late exit', () async {
    final f = await LaunchFixture.create();
    final file = await f.input('late.gpx');
    final support = Completer<Directory>();
    final launch = WindowsGpxLaunch(
      supportDirectory: () => support.future,
      factory: databaseFactoryFfiNoIsolate,
      openTimeout: const Duration(milliseconds: 40),
    );
    addTearDown(launch.close);
    final startup = await launch.start([file.path]);
    expect(startup.exitCode, isNull);
    expect((await startup.result)!.outcome, WindowsGpxOutcome.timeout);
    final delivered = launch.results.first;
    support.complete(f.support);
    expect((await delivered).outcome, WindowsGpxOutcome.imported);
    expect(await launch.history(), hasLength(1));
    expect(startup.exitCode, isNull);
  }, skip: !Platform.isWindows);

  test('a crossed source key cannot turn a receipt into a successful exit',
      () async {
    final f = await LaunchFixture.create();
    final owner = f.launch();
    await owner.start([]);
    final a = await f.input('one.gpx');
    final b = await f.input('two.gpx');
    final request = WindowsGpxRequest(
      [a.path],
      channel: WindowsGpxChannel.argv,
    );
    final first = await owner.submit(request);
    final other = await owner.pick(() async => [b.path]);
    expect(first.imported, 1);
    expect(other.imported, 1);
    final db = await databaseFactoryFfiNoIsolate.openDatabase(
      p.join(f.support.path, 'windows-gpx.sqlite'),
      options: OpenDatabaseOptions(singleInstance: false),
    );
    try {
      final changed = await db.rawUpdate('''
        UPDATE windows_gpx_items SET sourceKey=(
          SELECT sourceKey FROM windows_gpx_items WHERE opId=?
        ) WHERE opId=?
      ''', [other.items.single.opId, first.items.single.opId]);
      expect(changed, 1);
    } finally {
      await db.close();
    }
    final retry = await f.launch().submit(request);
    expect(retry.acknowledged, isTrue);
    expect(retry.outcome, WindowsGpxOutcome.pending);
    expect(retry.imported, 0);
    expect(retry.outcome.exitCode, isNot(0));
  }, skip: !Platform.isWindows);
}
