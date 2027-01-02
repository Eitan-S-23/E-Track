import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

import '../models/gpx_original.dart';
import 'gpx_import_queue.dart';
import 'gpx_original_store.dart';
import 'gpx_parser.dart';

/// Installed by showApplication, never by the headless Companion entry.
final class AndroidGpxImport {
  AndroidGpxImport({
    MethodChannel channel = const MethodChannel('trace/gpx_import'),
    Future<GpxOriginalStore> Function()? openStore,
    void Function(String code)? onIssue,
  })  : _channel = channel,
        _issue = onIssue ?? _report,
        _queue = GpxImportQueue(
          call: (method, args) => channel.invokeMethod<Object?>(method, args),
          openStore: openStore ?? _openStore,
          onInterrupted: (_) => (onIssue ?? _report)('ERR_INTAKE_UNBOUND'),
        );

  static final instance = AndroidGpxImport();

  final MethodChannel _channel;
  final GpxImportQueue _queue;
  final void Function(String code) _issue;
  bool _started = false;

  static void _report(String code) => debugPrint('GPX intake: $code');

  static Future<GpxOriginalStore> _openStore() async {
    final support = await getApplicationSupportDirectory();
    final base = await support.resolveSymbolicLinks();
    final database = await openDatabase(
      p.join(base, 'gpx-originals.sqlite'),
      singleInstance: false,
      onConfigure: (db) async {
        await db.execute('PRAGMA synchronous = FULL');
        await db.execute('PRAGMA foreign_keys = ON');
      },
    );
    try {
      return await GpxOriginalStore.open(
        database: database,
        root: Directory(p.join(base, 'gpx-originals')),
        admission: GpxParser.new,
      );
    } catch (_) {
      await database.close();
      rethrow;
    }
  }

  Future<void> start() async {
    if (_started) return;
    _started = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onQueueError') {
        _issue('ERR_INBOX');
      } else if (call.method != 'onAvailable') {
        throw MissingPluginException('Unknown GPX inbox event');
      }
      // Do not hold a native callback open while consuming that same channel.
      unawaited(refresh());
      return null;
    });
    await refresh();
  }

  Future<void> refresh() async {
    try {
      await _queue.wake();
    } on MissingPluginException {
      _issue('ERR_GPX_UNAVAILABLE');
    } on GpxPending {
      _issue('ERR_GPX_PENDING');
    } catch (_) {
      // No provider URI, document id or local path in the app logs.
      _issue('ERR_GPX_IMPORT');
    }
  }

  /// Returns the request ID, not a successful import. The result subsequently
  /// appears in the same durable FIFO as VIEW and SEND.
  Future<String> pick() {
    if (!_started) throw StateError('No Android GPX inbox attached');
    return _queue.pick();
  }
}
