import 'dart:async';
import 'dart:typed_data';

import '../models/gpx_original.dart';
import 'gpx_original_files.dart';
import 'gpx_original_store.dart';

/// The StandardMethodCodec surface without a dependency on a Flutter engine.
typedef GpxInboxCall = Future<Object?> Function(
  String method,
  Map<String, Object?>? arguments,
);

typedef _Failure = ({String phase, String reason});

final class _Delivery {
  _Delivery._(this.fields, this.id, this.origin, this.status, this.length,
      this.acknowledged, this.failure);

  final Map<Object?, Object?> fields;
  final String id;
  final GpxOrigin origin;
  final String status;
  final int? length;
  final bool acknowledged;
  final _Failure? failure;
  String? get epoch => fields['processEpoch'] as String?;

  // Older peers expose only the mutually exclusive READY/EOF vs READING
  // states. A v2 peer must additionally attest to a prior process and idle
  // reader. Both paths still require the store's own writer and OS proof.
  bool get idleForReview =>
      (status == 'READY' || status == 'EOF') &&
      (epoch == null || fields['canReview'] == true);

  static final _reason = RegExp(r'^ERR_[A-Z0-9_]{1,80}$');

  factory _Delivery.parse(Object? value) {
    if (value is! Map) throw const FormatException('Expected GPX delivery');
    final fields = Map<Object?, Object?>.of(value);
    final id = fields['deliveryId'];
    final channel = fields['intakeChannel'];
    final callback = fields['callback'];
    final name = fields['displayFileName'] ?? 'document';
    final authority = fields['authority'];
    final document = fields['documentId'];
    final status = fields['status'];
    final length = fields['byteLength'] as int?;
    final acknowledged = fields['acknowledged'];
    final reason = fields['reason'];
    final epoch = fields['processEpoch'];
    final canReview = fields['canReview'];
    if (epoch != null || canReview != null) {
      if (epoch is! String || canReview is! bool) {
        throw const FormatException('Incomplete native process proof');
      }
      GpxFiles.checkOp(epoch);
    }

    if (id is! String ||
        channel is! String ||
        !const ['view', 'share', 'picker'].contains(channel) ||
        (channel == 'picker'
            ? callback != 'onActivityResult'
            : !const ['onCreate', 'onNewIntent'].contains(callback)) ||
        fields['receivedAtUtcMs'] is! int ||
        name is! String ||
        name.contains('\x00') ||
        (authority == null) != (document == null) ||
        (length != null && length < 0) ||
        acknowledged is! bool ||
        status is! String ||
        !const [
          'READY', 'READING', 'EOF', 'COMMITTED', 'ABORTED', 'REJECTED',
        ].contains(status)) {
      throw const FormatException('Malformed GPX delivery');
    }
    GpxFiles.checkOp(id);
    final failed = status == 'ABORTED' || status == 'REJECTED';
    if ((failed ? reason is! String || !_reason.hasMatch(reason) : reason != null) ||
        (acknowledged && !failed && status != 'COMMITTED') ||
        (status == 'EOF' && length == null)) {
      throw const FormatException('Invalid GPX delivery state');
    }
    final origin = authority == null
        ? GpxOrigin.ephemeral('android', name, channel)
        : GpxOrigin.persistentAndroidDocument(
            authority as String, document as String, name, channel,
          );
    return _Delivery._(
      fields, id, origin, status, length, acknowledged,
      failed ? (phase: status, reason: reason as String) : null,
    );
  }

  void checkSame(_Delivery other) {
    for (final key in const [
      'deliveryId', 'intakeChannel', 'callback', 'receivedAtUtcMs',
      'displayFileName', 'authority', 'documentId', 'mimeType', 'processEpoch',
    ]) {
      if (other.fields[key] != fields[key]) {
        throw GpxPending(id, 'Delivery changed during intake');
      }
    }
    if (length != null && other.length != length) {
      throw GpxPending(id, 'Delivery length changed');
    }
  }
}

/// One FIFO consumer. Notifications are edges, never work items. A consumer
/// that cannot prove the head's result stops until a new wake or restart.
final class GpxImportQueue {
  GpxImportQueue({
    required this.call,
    required this.openStore,
    this.onInterrupted,
    this.timeout = const Duration(seconds: 30),
  });

  final GpxInboxCall call;
  final Future<GpxOriginalStore> Function() openStore;
  final void Function(String deliveryId)? onInterrupted;
  final Duration timeout;

  GpxOriginalStore? _store;
  Completer<void>? _active;
  bool _requested = false;

  Future<Object?> _invoke(String method, [Map<String, Object?>? args]) =>
      call(method, args).timeout(timeout);

  Future<String> pick() async {
    final id = await _invoke('pick');
    if (id is! String) throw const FormatException('Missing GPX picker id');
    GpxFiles.checkOp(id);
    return id;
  }

  Future<void> wake() {
    _requested = true;
    final running = _active;
    if (running != null) return running.future;
    final done = Completer<void>();
    _active = done;
    unawaited(_drain(done));
    return done.future;
  }

  Future<void> _drain(Completer<void> done) async {
    final visited = <String>{};
    var emptyRaces = 0;
    try {
      while (true) {
        _requested = false;
        final raw = await _invoke('next');
        if (raw == null) {
          // A delivery may have arrived after the worker's empty query.
          if (!_requested) break;
          if (++emptyRaces > 3) {
            throw StateError('Repeated GPX wakeups without a delivery');
          }
          continue;
        }
        emptyRaces = 0;
        final head = _Delivery.parse(raw);
        if (head.acknowledged || !visited.add(head.id)) {
          throw GpxPending(head.id, 'Inbox did not advance');
        }
        final store = _store ??= await openStore();
        await _consume(store, head);
      }
      done.complete();
    } catch (error, stack) {
      done.completeError(error, stack);
    } finally {
      _active = null;
    }
  }

  Future<_Delivery> _receipt(_Delivery item) async {
    final row = _Delivery.parse(
      await _invoke('receipt', {'deliveryId': item.id}),
    );
    item.checkSame(row);
    return row;
  }

  static void _throwFailure(_Delivery row) {
    final failure = row.failure;
    if (failure == null) return;
    if (failure.phase == 'REJECTED') throw GpxRejected(failure.reason);
    throw GpxReadAborted(failure.reason);
  }

  Stream<List<int>> _chunks(_Delivery item) async* {
    var offset = 0;
    while (true) {
      final Object? block;
      try {
        block = await _invoke('read', {
          'deliveryId': item.id,
          'offset': offset,
        });
      } catch (_) {
        // Never retry an uncertain read. The native row, not an error
        // message from a transport, decides a provider's failure code.
        _throwFailure(await _receipt(item));
        rethrow;
      }
      if (block == null) {
        final row = await _receipt(item);
        _throwFailure(row);
        if (row.status != 'EOF' || row.acknowledged || row.length != offset) {
          throw const GpxReadAborted('ERR_INTAKE_INCOMPLETE');
        }
        return;
      }
      if (block is! Uint8List || block.isEmpty || block.length > 64 * 1024) {
        throw const GpxReadAborted('ERR_INVALID_CHUNK');
      }
      offset += block.length;
      if (offset > gpxMaxBytes) {
        throw const GpxRejected('ERR_FILE_TOO_LARGE');
      }
      if (offset > (item.length ?? gpxMaxBytes)) {
        throw const GpxReadAborted('ERR_LENGTH_MISMATCH');
      }
      yield block;
    }
  }

  Future<void> _consume(GpxOriginalStore store, _Delivery head) async {
    final id = head.id;
    final ready = head.status == 'READY';
    final failure = head.failure ??
        (ready && (head.length ?? 0) > gpxMaxBytes
            ? (phase: 'REJECTED', reason: 'ERR_FILE_TOO_LARGE')
            : null);
    var op = await store.bindDelivery(
      id,
      head.origin,
      allowCreate: ready || head.failure != null,
      byteLength: head.length,
      failure: failure,
      idleHead: head.idleForReview
          ? (status: head.status, epoch: head.epoch)
          : null,
    );
    if (op.phase == 'STAGING') {
      if (head.failure != null) {
        // Android has already aborted/rejected this stream (e.g. process
        // death mid-read). Echo that negative receipt only. The unknown
        // writer, partial file and STAGING op remain pending for review.
        await _ack(head, head.status, head.failure!.reason);
        return;
      }
      if (!ready) throw GpxPending(id, 'Incomplete intake requires review');
      try {
        // receive atomically claims the stage before subscribing. In
        // particular, never restart a crashed WRITING claim at offset zero.
        await store.receiveDelivery(id, _chunks(head), processEpoch: head.epoch);
      } catch (_) {
        op = await store.operation(id);
        if (op.phase != 'REJECTED' && op.phase != 'ABORTED') {
          rethrow;
        }
      }
      if (!op.terminal) op = await store.operation(id);
    } else if (op.phase == 'BOUND' ||
        op.phase == 'PUBLISHING' ||
        op.phase == 'COMMITTED') {
      if (head.status != 'EOF') {
        throw GpxPending(id, 'Inbox contradicts complete binding');
      }
      // This also re-verifies an already committed result after a lost ACK.
      await store.replay(id);
      op = await store.operation(id);
    }
    if (!op.terminal) throw GpxPending(id, 'No durable result');

    final current = head.failure != null ? head : await _receipt(head);
    var status = op.phase;
    var reason = op.reason;
    if (op.phase == 'COMMITTED') {
      if (current.status != 'EOF') {
        throw GpxPending(id, 'Missing native EOF');
      }
      await store.cleanCommittedStage(id);
    } else if (current.failure != null) {
      // Native can already be terminal when read throws or the app recovers.
      // Preserve its exact failure; never convert an abort into a commit.
      status = current.status;
      reason = current.failure!.reason;
    }
    await _ack(current, status, reason);
    if (status == 'ABORTED' && reason == 'ERR_INTAKE_UNBOUND') {
      onInterrupted?.call(id);
    }
  }

  Future<void> _ack(_Delivery item, String status, String? reason) async {
    void verify(_Delivery row) {
      item.checkSame(row);
      if (!row.acknowledged ||
          row.status != status ||
          row.failure?.reason != reason) {
        throw GpxPending(item.id, 'Unconfirmed delivery receipt');
      }
    }

    try {
      verify(_Delivery.parse(await _invoke('ack', {
        'deliveryId': item.id,
        'status': status,
        if (reason != null) 'reason': reason,
        if (reason == 'ERR_INTAKE_UNBOUND' && item.epoch != null)
          'processEpoch': item.epoch,
      })));
    } catch (_) {
      // A timeout does not tell us whether SQLite committed the ACK.
      // Inspect once; never spin on an unchanged or unavailable head.
      verify(await _receipt(item));
    }
  }
}
