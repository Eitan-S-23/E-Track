import 'dart:async';
import 'dart:convert';

import 'package:ble_monitor/services/android_gpx_import.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'gpx_import_queue_test.dart' show GpxQueueFixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('trace/gpx_import');
  const codec = StandardMethodCodec();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final id = 'ab' * 16;

  Future<void> signal(String method, [Object? value]) async {
    final replied = Completer<void>();
    messenger.handlePlatformMessage(
      channel.name,
      codec.encodeMethodCall(MethodCall(method, value)),
      (ByteData? _) => replied.complete(),
    );
    await replied.future;
  }

  tearDown(() {
    channel.setMethodCallHandler(null);
    messenger.setMockMethodCallHandler(channel, null);
  });

  test('idle attach is lazy and picker returns only the request id', () async {
    final calls = <String>[];
    var valid = true;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'pick') return valid ? id : 'A' * 32;
      return null;
    });
    final intake = AndroidGpxImport(
      openStore: () async => fail('idle queue opened the store'),
      onIssue: (code) => fail(code),
    );
    expect(intake.pick, throwsStateError);
    expect(calls, isEmpty);
    await intake.start();
    await intake.start();
    expect(await intake.pick(), id);
    valid = false;
    await expectLater(intake.pick(), throwsFormatException);
    expect(calls, ['next', 'pick', 'pick']);
  });

  test('a missing channel does not kill startup or disable a later wake',
      () async {
    final issues = <String>[];
    final intake = AndroidGpxImport(onIssue: issues.add);
    await intake.start();
    expect(issues, ['ERR_GPX_UNAVAILABLE']);
    final polled = Completer<void>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'next');
      if (!polled.isCompleted) polled.complete();
      return null;
    });
    await signal('onAvailable');
    await polled.future;
    await signal('onQueueError', {'deliveryId': id, 'code': 'ERR_INBOX'});
    await intake.refresh();
    expect(issues, ['ERR_GPX_UNAVAILABLE', 'ERR_INBOX']);
  });

  test('wake during startup drains the actual codec and durable GPX store',
      () async {
    final fixture = GpxQueueFixture();
    await fixture.create();
    final issues = <String>[];
    final bytes = Uint8List.fromList(utf8.encode(
      '<gpx version="1.1" creator="test" xmlns="http://www.topografix.com/GPX/1/1">'
      '<rte><rtept lat="1" lon="2"/><rtept lat="3" lon="4"/></rte></gpx>',
    ));
    final row = <String, Object?>{
      'deliveryId': id,
      'status': 'READY',
      'receivedAtUtcMs': 42,
      'intakeChannel': 'picker',
      'callback': 'onActivityResult',
      'displayFileName': 'route',
      'byteLength': bytes.length,
      'acknowledged': false,
    };
    var empty = true;
    final offsets = <int>[];
    var acks = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'next') {
        if (empty) {
          empty = false;
          await signal('onAvailable');
          return null;
        }
        return row['acknowledged'] == true ? null : row;
      }
      final args = call.arguments as Map;
      expect(args['deliveryId'], id);
      switch (call.method) {
        case 'read':
          final offset = args['offset'] as int;
          offsets.add(offset);
          if (offset == 0) {
            row['status'] = 'READING';
            await signal('onAvailable');
            return bytes;
          }
          row['status'] = 'EOF';
          return null;
        case 'receipt':
          return row;
        case 'ack':
          acks++;
          expect((await fixture.store.operation(id)).phase, 'COMMITTED');
          expect(args['status'], 'COMMITTED');
          row['status'] = 'COMMITTED';
          row['acknowledged'] = true;
          throw PlatformException(code: 'LOST_REPLY');
        default:
          fail('Unexpected method: ${call.method}');
      }
    });
    final intake = AndroidGpxImport(
      openStore: () async => fixture.store,
      onIssue: issues.add,
    );
    await intake.start();
    expect(issues, isEmpty);
    expect(offsets, [0, bytes.length]);
    expect(acks, 1);
    final source = (await fixture.store.sources()).single;
    expect(await fixture.store.exportBytes(source.sourceKey), bytes);
  });

  for (final status in ['READY', 'EOF']) {
    test('v2 $status needs cold idle proof and echoes the new process epoch',
        () async {
      final fixture = GpxQueueFixture();
      await fixture.create();
      final previous = '1' * 32;
      final current = '2' * 32;
      final bytes = status == 'EOF'
          ? Uint8List.fromList(utf8.encode('<gpx/>'))
          : Uint8List(0);
      final stage = await fixture.priorWriter(id, previous, bytes);
      final issues = <String>[];
      final row = <String, Object?>{
        'deliveryId': id,
        'intakeChannel': 'share',
        'callback': 'onNewIntent',
        'displayFileName': 'same',
        'receivedAtUtcMs': 42,
        'byteLength': status == 'EOF' ? bytes.length : null,
        'status': status,
        'acknowledged': false,
        'processEpoch': previous,
        'canReview': false,
      };
      var reads = 0;
      final acks = <Object?>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'next':
            return row['acknowledged'] == true ? null : row;
          case 'read':
            reads++;
            throw PlatformException(code: 'NO_GRANT');
          case 'receipt':
            return row;
          case 'ack':
            acks.add(call.arguments);
            row.addAll({
              'status': 'ABORTED',
              'reason': 'ERR_INTAKE_UNBOUND',
              'acknowledged': true,
              'canReview': false,
            });
            throw PlatformException(code: 'LOST_REPLY');
          default:
            fail('Unexpected method: ${call.method}');
        }
      });
      AndroidGpxImport attach() => AndroidGpxImport(
            openStore: () async => fixture.store,
            onIssue: issues.add,
          );
      await attach().start();
      expect(issues, ['ERR_GPX_PENDING']);
      expect(acks, isEmpty);
      await fixture.restart();
      row['processEpoch'] = current;
      row['canReview'] = true;
      final cold = attach();
      await cold.start();
      await cold.refresh();
      expect(acks, [
        {
          'deliveryId': id,
          'status': 'ABORTED',
          'reason': 'ERR_INTAKE_UNBOUND',
          'processEpoch': current,
        },
      ]);
      expect(issues, ['ERR_GPX_PENDING', 'ERR_INTAKE_UNBOUND']);
      expect(reads, 0);
      expect(await fixture.store.sources(), isEmpty);
      expect((await fixture.store.operation(id)).phase, 'ABORTED');
      expect(await stage.readAsBytes(), bytes);
    });
  }
}
