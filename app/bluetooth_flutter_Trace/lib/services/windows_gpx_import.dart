import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';

import 'windows_gpx_launch.dart';

export 'windows_gpx_launch.dart'
    show WindowsGpxItemResult, WindowsGpxOutcome, WindowsGpxResult, WindowsGpxStartup;

/// Windows UI entry. Subscribe to results before reading history; use the
/// delivery id to update an existing row, not the event as a new import.
final class WindowsGpxImport {
  WindowsGpxImport({WindowsGpxLaunch? launch, FilePicker? picker})
      : _launch = launch ??
            WindowsGpxLaunch(supportDirectory: getApplicationSupportDirectory),
        _picker = picker;

  static final instance = WindowsGpxImport();

  final WindowsGpxLaunch _launch;
  final FilePicker? _picker;

  Future<WindowsGpxStartup> start(List<String> arguments) =>
      _launch.start(arguments);

  Stream<WindowsGpxResult> get results => _launch.results;
  WindowsGpxResult? get latest => _launch.latest;

  Future<List<WindowsGpxResult>> history({
    int? beforeSequence,
    int limit = 10,
  }) =>
      _launch.history(beforeSequence: beforeSequence, limit: limit);

  Future<WindowsGpxResult> pick() => _launch.pick(() async {
        if (_picker == null && !Platform.isWindows) {
          throw UnsupportedError('Windows GPX picker only');
        }
        final selection = await (_picker ?? FilePicker.platform).pickFiles(
          type: FileType.custom,
          allowedExtensions: const ['gpx'],
          allowMultiple: true,
          withData: false,
          withReadStream: false,
          dialogTitle: '\u9009\u62e9\u8def\u4e66\u6587\u4ef6',
        );
        return selection?.files.map((file) => file.path).toList(growable: false);
      });

  Future<void> close() => _launch.close();
}
