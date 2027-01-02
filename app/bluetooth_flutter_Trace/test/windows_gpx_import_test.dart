import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:ble_monitor/services/windows_gpx_import.dart';
import 'package:ble_monitor/services/windows_gpx_launch.dart' show WindowsGpxLaunch;
import 'package:ble_monitor/services/windows_gpx_queue.dart' show WindowsGpxChannel;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'windows_gpx_launch_test.dart' show LaunchFixture;

class _Picker extends Fake implements FilePicker {
  _Picker(this.select);

  Future<FilePickerResult?> Function() select;
  final calls = <Invocation>[];

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName != #pickFiles) {
      return super.noSuchMethod(invocation);
    }
    calls.add(invocation);
    return select();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the engine supports a positional exit code', () {
    // Compile the same call shape as main, without terminating the test host.
    final Future<ui.AppExitResponse> Function(ui.AppExitType, int) request =
        ServicesBinding.instance.exitApplication;
    expect(request, isA<Function>());
  });

  WindowsGpxImport withoutStorage(_Picker picker) {
    final service = WindowsGpxImport(
      picker: picker,
      launch: WindowsGpxLaunch(
        supportDirectory: () async => fail('unexpected storage access'),
      ),
    );
    addTearDown(service.close);
    return service;
  }

  test('picker requests several GPX paths, never file bytes or streams',
      () async {
    final picker = _Picker(() async => null);
    final service = withoutStorage(picker);
    final event = service.results.first;
    final result = await service.pick();
    expect(result.outcome, WindowsGpxOutcome.cancelled);
    expect(await event, same(result));
    expect(service.latest, same(result));
    final args = picker.calls.single.namedArguments;
    expect(args[#type], FileType.custom);
    expect(args[#allowedExtensions], ['gpx']);
    expect(args[#allowMultiple], isTrue);
    expect(args[#withData], isFalse);
    expect(args[#withReadStream], isFalse);
  });

  test('a plugin error does not leak a path or leave the picker busy', () async {
    final pending = Completer<FilePickerResult?>();
    final picker = _Picker(() => pending.future);
    final service = withoutStorage(picker);
    final first = service.pick();
    expect((await service.pick()).outcome, WindowsGpxOutcome.busy);
    expect(picker.calls, hasLength(1));
    pending.completeError(PlatformException(
      code: 'unavailable',
      message: r'provider failed: D:\private\secret.gpx',
    ));
    final failure = await first;
    expect(failure.outcome, WindowsGpxOutcome.unavailable);
    expect(failure.items, isEmpty);
    expect(failure.toString(), isNot(contains('secret.gpx')));
    picker.select = () async => FilePickerResult([]);
    expect((await service.pick()).outcome, WindowsGpxOutcome.cancelled);
    expect(picker.calls, hasLength(2));
  });

  test('picker and cold arguments reach the same native-backed queue',
      () async {
    final f = await LaunchFixture.create();
    final a = await f.input('one.gpx');
    final b = await f.input('two.GPX');
    final picker = _Picker(() async => FilePickerResult([
          PlatformFile(name: 'not-a-path', path: a.path, size: 1),
          PlatformFile(name: b.path, size: 1),
          PlatformFile(name: 'two.GPX', path: b.path, size: 1),
        ]));
    final service = WindowsGpxImport(launch: f.launch(), picker: picker);
    final startup = await service.start([a.path]);
    expect(startup.exitCode, isNull);
    expect((await startup.result)!.outcome, WindowsGpxOutcome.imported);
    final selected = service.results
        .firstWhere((event) => event.channel == WindowsGpxChannel.picker);
    final result = await service.pick();
    expect((await selected).deliveryId, result.deliveryId);
    expect(result.outcome, WindowsGpxOutcome.partial);
    expect(result.imported, 2);
    expect(result.items[1].reason, 'ERR_WINDOWS_PATH');
    final history = await service.history();
    expect(history.map((r) => r.channel),
        [WindowsGpxChannel.picker, WindowsGpxChannel.argv]);
    await service.close();
  }, skip: !Platform.isWindows);
}
