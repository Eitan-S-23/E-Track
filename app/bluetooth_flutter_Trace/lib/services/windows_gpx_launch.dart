import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show DatabaseFactory;

import '../models/gpx_original.dart';
import 'gpx_original_store.dart';
import 'windows_gpx_directory_barrier.dart';
import 'windows_gpx_files.dart';
import 'windows_gpx_queue.dart';

/// The runner has already decoded UTF-16, removed argv[0] and split argv.
/// Never unquote, trim, expand wildcards, parse options or split paths here.
final class WindowsGpxArguments {
  WindowsGpxArguments._(this.files, this.remaining);

  factory WindowsGpxArguments(
    List<String> arguments, {
    required String workingDirectory,
  }) {
    final files = <String>[];
    final remaining = <String>[];
    for (final argument in arguments) {
      if (isFileArgument(argument, workingDirectory)) {
        files.add(argument);
      } else {
        remaining.add(argument);
      }
    }
    return WindowsGpxArguments._(
      List.unmodifiable(files),
      List.unmodifiable(remaining),
    );
  }

  final List<String> files;
  final List<String> remaining;

  bool get filesOnly => files.isNotEmpty && remaining.isEmpty;

  static bool isFileArgument(String argument, String workingDirectory) {
    if (argument.startsWith('-') ||
        argument.startsWith('/') ||
        p.windows.extension(argument).toLowerCase() != '.gpx') {
      return false;
    }
    try {
      // Lexical check only. Missing files still get a durable queue outcome.
      WindowsGpxFile.absolute(argument, workingDirectory: workingDirectory);
      return true;
    } on GpxReadAborted {
      return false;
    }
  }
}

/// Process exit codes apply only to a file-only secondary. An inbox ACK
/// means processing was attempted, not that the original was published.
enum WindowsGpxOutcome {
  imported(0),
  partial(2),
  rejected(3),
  pending(4),
  timeout(75),
  conflict(76),
  unavailable(1),
  cancelled(1),
  busy(1);

  const WindowsGpxOutcome(this.exitCode);
  final int exitCode;
}

typedef WindowsGpxItemResult = ({
  String opId,
  WindowsGpxStatus status,
  String? reason,
});

/// Path-free view for UI subscriptions. Do not put raw receipt arguments,
/// stable source keys, picker objects or exception messages into diagnostics.
final class WindowsGpxResult {
  const WindowsGpxResult._(
    this.outcome, {
    this.deliveryId,
    this.sequence,
    this.channel,
    this.acknowledged = false,
    this.items = const [],
  });

  final WindowsGpxOutcome outcome;
  final String? deliveryId;
  final int? sequence;
  final WindowsGpxChannel? channel;
  final bool acknowledged;
  final List<WindowsGpxItemResult> items;

  int get imported =>
      items.where((i) => i.status == WindowsGpxStatus.committed).length;

  static final _code = RegExp(r'^ERR_[A-Z0-9_]{1,80}$');
  static final _hash = RegExp(r'^[0-9a-f]{64}$');

  // The store owns publication and hash verification. At the launch boundary
  // check that the receipt actually names this file, not just any source.
  static bool _bound(WindowsGpxItem item, WindowsGpxChannel channel) {
    final file = item.file;
    final key = item.sourceKey;
    if (file == null || key == null || item.reason != null) return false;
    try {
      final fields = jsonDecode(key);
      if (fields is! List || fields.length != 5) return false;
      final hash = fields.last;
      return hash is String &&
          _hash.hasMatch(hash) &&
          GpxOrigin.sourceKey(file.origin(channel.name).originMeta(item.opId),
                  hash) ==
              key;
    } on FormatException {
      return false;
    } on ArgumentError {
      return false;
    }
  }

  factory WindowsGpxResult.fromReceipt(WindowsGpxReceipt receipt) {
    final confirmed = receipt.acknowledged && (receipt.receiverPid ?? 0) > 0;
    final items = <WindowsGpxItemResult>[];
    for (final item in receipt.items) {
      final reason = item.reason;
      final status = item.status == WindowsGpxStatus.committed &&
              (!confirmed || !_bound(item, receipt.channel))
          ? WindowsGpxStatus.pending
          : item.status;
      items.add((
        opId: item.opId,
        status: status,
        reason: reason != null && _code.hasMatch(reason) ? reason : null,
      ));
    }
    final committed = items.where((i) => i.status == WindowsGpxStatus.committed);
    final WindowsGpxOutcome outcome;
    if (!confirmed || items.isEmpty) {
      outcome = WindowsGpxOutcome.pending;
    } else if (committed.length == items.length) {
      outcome = WindowsGpxOutcome.imported;
    } else if (committed.isNotEmpty) {
      outcome = WindowsGpxOutcome.partial;
    } else if (items.any((i) =>
        i.status == WindowsGpxStatus.pending ||
        i.status == WindowsGpxStatus.queued)) {
      outcome = WindowsGpxOutcome.pending;
    } else {
      outcome = WindowsGpxOutcome.rejected;
    }
    return WindowsGpxResult._(
      outcome,
      deliveryId: receipt.deliveryId,
      sequence: receipt.sequence,
      channel: receipt.channel,
      acknowledged: confirmed,
      items: List.unmodifiable(items),
    );
  }
}

final class WindowsGpxStartup {
  const WindowsGpxStartup._(
    this.isPrimary,
    this.remainingArguments,
    this.result, {
    this.exitCode,
  });

  /// Unknown means startup failed before a role could be established.
  final bool? isPrimary;
  final List<String> remainingArguments;

  /// A primary need not keep its first frame waiting for file imports.
  final Future<WindowsGpxResult?> result;

  /// Null always continues the existing application entry.
  final int? exitCode;
}

typedef WindowsGpxSelection = Future<List<String?>?> Function();

/// Use the embedder's required exit first. Even an accepted request is
/// not proof the window loop actually stopped. The fallback can run only
/// if this isolate is still alive after the grace period.
Future<void> finishWindowsGpxSecondary(
  int code,
  Future<bool> Function() requestExit, {
  Duration grace = const Duration(seconds: 2),
  void Function(int) forceExit = exit,
}) async {
  final elapsed = Stopwatch()..start();
  try {
    final accepted = await requestExit().timeout(grace);
    if (accepted && elapsed.elapsed < grace) {
      await Future<void>.delayed(grace - elapsed.elapsed);
    }
  } catch (_) {
    // A missing response must not strand an invisible secondary.
  }
  forceExit(code);
}

/// One instance per process. The trusted support provider is independent of
/// argv, the sender's working directory and the file selector.
final class WindowsGpxLaunch {
  WindowsGpxLaunch({
    required this.supportDirectory,
    this.factory,
    this.openTimeout = const Duration(seconds: 8),
    this.handoffTimeout = const Duration(seconds: 30),
  });

  final Future<Directory> Function() supportDirectory;
  final DatabaseFactory? factory;
  final Duration openTimeout;
  final Duration handoffTimeout;

  final _events = StreamController<WindowsGpxResult>.broadcast();
  WindowsGpxResult? _latest;
  WindowsGpxQueue? _queue;
  Future<WindowsGpxQueue>? _opening;
  Future<WindowsGpxStartup>? _starting;
  StreamSubscription<WindowsGpxReceipt>? _listener;
  Future<void>? _closing;
  bool _picking = false;

  Stream<WindowsGpxResult> get results => _events.stream;
  WindowsGpxResult? get latest => _latest;

  WindowsGpxResult _publish(WindowsGpxResult result) {
    if (!_events.isClosed) {
      _latest = result;
      _events.add(result);
    }
    return result;
  }

  WindowsGpxResult _issue(WindowsGpxOutcome outcome, [String? id]) =>
      _publish(WindowsGpxResult._(outcome, deliveryId: id));

  Future<WindowsGpxQueue> _open() async {
    final support = await supportDirectory();
    if (_closing != null) throw StateError('GPX launch closed');
    final flush = await WindowsGpxDirectoryBarrier.bind(support);
    if (_closing != null) throw StateError('GPX launch closed');
    final queue = await WindowsGpxQueue.open(
      directory: support,
      factory: factory,
      windowsDirectoryBarrier: flush,
    );
    if (_closing != null) {
      await queue.close();
      throw StateError('GPX launch closed');
    }
    _queue = queue;
    if (queue.isPrimary) {
      _listener = queue.delivered.listen(
        (receipt) => _publish(WindowsGpxResult.fromReceipt(receipt)),
        onError: (Object _) => _issue(WindowsGpxOutcome.unavailable),
      );
    }
    return queue;
  }

  Future<WindowsGpxQueue> _ready() {
    if (_closing != null) throw StateError('GPX launch closed');
    final queue = _queue;
    if (queue != null) return Future.value(queue);
    final opening = _opening ??= _open().whenComplete(() {
      _opening = null;
    });
    return opening.timeout(openTimeout);
  }

  Future<WindowsGpxStartup> start(List<String> arguments) =>
      _starting ??= _start(List.unmodifiable(arguments));

  Future<WindowsGpxStartup> _start(List<String> arguments) async {
    final WindowsGpxArguments input;
    final String cwd;
    try {
      cwd = Directory.current.path;
      input = WindowsGpxArguments(arguments, workingDirectory: cwd);
    } catch (_) {
      return WindowsGpxStartup._(null, arguments,
          Future.value(_issue(WindowsGpxOutcome.unavailable)));
    }

    final WindowsGpxQueue queue;
    try {
      // Even an empty primary must listen for future Explorer launches.
      queue = await _ready();
    } catch (error) {
      // queue.open may be replaying an earlier batch. Bound the startup
      // wait, not the lifetime of that open. A late result can never exit
      // an app which has already entered its normal business startup.
      final opening = _opening;
      if (error is TimeoutException &&
          opening != null &&
          input.files.isNotEmpty) {
        unawaited(_afterOpen(opening, input.files, cwd));
      }
      final issue = _issue(error is TimeoutException
          ? WindowsGpxOutcome.timeout
          : WindowsGpxOutcome.unavailable);
      return WindowsGpxStartup._(null, arguments, Future.value(issue));
    }

    final work = input.files.isEmpty
        ? Future<WindowsGpxResult?>.value()
        : _paths(input.files, WindowsGpxChannel.argv, cwd);
    if (queue.isPrimary || !input.filesOnly) {
      return WindowsGpxStartup._(queue.isPrimary, input.remaining, work);
    }

    // Never start a second set of business services for this invocation.
    final result = await work;
    var code = result?.outcome.exitCode ?? WindowsGpxOutcome.unavailable.exitCode;
    try {
      await close().timeout(const Duration(seconds: 2));
    } catch (_) {
      if (code == 0) code = WindowsGpxOutcome.unavailable.exitCode;
    }
    return WindowsGpxStartup._(false, input.remaining, work, exitCode: code);
  }

  Future<void> _afterOpen(
    Future<WindowsGpxQueue> opening,
    List<String> files,
    String cwd,
  ) async {
    try {
      await opening;
      if (_closing == null) await _paths(files, WindowsGpxChannel.argv, cwd);
    } catch (_) {
      if (_closing == null) _issue(WindowsGpxOutcome.unavailable);
    }
  }

  Future<WindowsGpxResult> _paths(
    List<String> paths,
    WindowsGpxChannel channel,
    String cwd,
  ) async {
    try {
      return await submit(WindowsGpxRequest(
        paths,
        channel: channel,
        workingDirectory: cwd,
      ));
    } on ArgumentError {
      return _issue(WindowsGpxOutcome.rejected);
    } catch (_) {
      return _issue(WindowsGpxOutcome.unavailable);
    }
  }

  /// Keep a missing provider path as an explicitly unreadable slot. Do not
  /// drop it from a mixed selection or guess a path from PlatformFile.name.
  Future<WindowsGpxResult> pick(WindowsGpxSelection select) async {
    if (_closing != null) return _issue(WindowsGpxOutcome.unavailable);
    if (_picking) return _issue(WindowsGpxOutcome.busy);
    _picking = true;
    try {
      final cwd = Directory.current.path;
      final chosen = await select();
      if (chosen == null || chosen.isEmpty) {
        return _issue(WindowsGpxOutcome.cancelled);
      }
      return await _paths([
        for (final path in chosen)
          if (path != null &&
              p.windows.isAbsolute(path) &&
              WindowsGpxArguments.isFileArgument(path, cwd))
            path
          else
            '',
      ], WindowsGpxChannel.picker, cwd);
    } catch (_) {
      return _issue(WindowsGpxOutcome.unavailable);
    } finally {
      _picking = false;
    }
  }

  static bool _matches(WindowsGpxRequest request, WindowsGpxReceipt receipt) {
    if (receipt.deliveryId != request.deliveryId ||
        receipt.channel != request.channel ||
        receipt.items.length != request.paths.length) {
      return false;
    }
    for (var i = 0; i < request.paths.length; i++) {
      if (receipt.items[i].argument != request.paths[i]) return false;
    }
    return true;
  }

  /// The caller can resubmit the same request after an uncertain outcome.
  /// Never mint a new delivery id to retry an existing handoff.
  Future<WindowsGpxResult> submit(WindowsGpxRequest request) async {
    final id = request.deliveryId;
    try {
      final queue = await _ready();
      WindowsGpxReceipt? sent;
      try {
        final sending = queue.submit(request, timeout: handoffTimeout);
        sent = queue.isPrimary
            ? await sending
            : await sending.timeout(handoffTimeout + openTimeout);
      } on TimeoutException {
        // A reply can go missing after the primary committed. Check once
        // below, without repeating the enqueue or trusting an unchecked ACK.
      }
      if (sent != null && !_matches(request, sent)) {
        return _issue(WindowsGpxOutcome.conflict, id);
      }
      if (queue.isPrimary && sent != null) {
        // The primary's delivered stream already publishes local results.
        return WindowsGpxResult.fromReceipt(sent);
      }
      final row = await queue.receipt(id).timeout(const Duration(seconds: 2));
      if (row != null && !_matches(request, row)) {
        return _issue(WindowsGpxOutcome.conflict, id);
      }
      if (row == null || !row.acknowledged) {
        return _issue(sent == null
            ? WindowsGpxOutcome.timeout
            : WindowsGpxOutcome.pending, id);
      }
      if (sent != null) {
        for (var i = 0; i < row.items.length; i++) {
          if (sent.items[i].opId != row.items[i].opId) {
            return _issue(WindowsGpxOutcome.conflict, id);
          }
        }
      }
      return _publish(WindowsGpxResult.fromReceipt(row));
    } on TimeoutException {
      return _issue(WindowsGpxOutcome.timeout, id);
    } on StateError catch (error) {
      return _issue(error.message == 'Conflicting GPX delivery id'
          ? WindowsGpxOutcome.conflict
          : WindowsGpxOutcome.unavailable, id);
    } catch (_) {
      return _issue(WindowsGpxOutcome.unavailable, id);
    }
  }

  /// Also covers receipts processed by queue.open before the first listener.
  Future<List<WindowsGpxResult>> history({
    int? beforeSequence,
    int limit = 10,
  }) async {
    final queue = await _ready();
    final rows = await queue.history(beforeSequence: beforeSequence, limit: limit);
    return rows.map(WindowsGpxResult.fromReceipt).toList(growable: false);
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    try {
      await _listener?.cancel();
    } finally {
      try {
        await _queue?.close();
      } finally {
        unawaited(_events.close());
      }
    }
  }
}
