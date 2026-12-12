import 'dart:io';

/// Append-only log file with rotation.
///
/// One file covers [window] (three days), and the directory keeps at most
/// [maxFiles] files, so a month of history survives without growing forever.
/// The file name carries the day it was started: `nyadesk-YYYYMMDD.log`, which
/// also makes pruning a plain name sort.
final class LogFile {
  LogFile._(this.path);

  final String path;

  static const Duration window = Duration(days: 3);
  static const int maxFiles = 10;
  static const String _prefix = 'nyadesk-';
  static const String _suffix = '.log';

  /// Opens the current file, starting a new one when the newest is older than
  /// [window]. Returns null when the directory cannot be used, so callers can
  /// carry on without diagnostics.
  static LogFile? open({String? root}) {
    try {
      final directory = Directory(root ?? defaultRoot());
      directory.createSync(recursive: true);
      final file = _select(directory);
      _prune(directory);
      return LogFile._(file.path);
    } on Object {
      return null;
    }
  }

  /// `%APPDATA%\NyaDesk\logs` on Windows, the XDG data dir elsewhere.
  static String defaultRoot() {
    if (Platform.isWindows) {
      final appData = Platform.environment['APPDATA'];
      if (appData != null && appData.isNotEmpty) {
        return '$appData${Platform.pathSeparator}NyaDesk'
            '${Platform.pathSeparator}logs';
      }
    }
    final home = Platform.environment['HOME'];
    return '${home ?? '.'}/.local/share/nyadesk/logs';
  }

  /// Appends one line and flushes it, so a crash keeps the tail.
  void write(String line) {
    try {
      File(path).writeAsStringSync(line, mode: FileMode.append, flush: true);
    } on Object {
      // Diagnostics must never break the UI.
    }
  }

  static File _select(Directory directory) {
    final files = _files(directory);
    if (files.isNotEmpty) {
      final newest = files.last;
      final stamp = _stamp(newest);
      if (stamp != null && DateTime.now().difference(stamp) < window) {
        return newest;
      }
    }
    final separator = Platform.pathSeparator;
    return File('${directory.path}$separator$_prefix${_date(DateTime.now())}$_suffix');
  }

  static List<File> _files(Directory directory) {
    final files = <File>[];
    for (final entity in directory.listSync()) {
      if (entity is! File) continue;
      final name = _basename(entity.path);
      if (name.startsWith(_prefix) && name.endsWith(_suffix)) files.add(entity);
    }
    files.sort((a, b) => a.path.compareTo(b.path));
    return files;
  }

  static void _prune(Directory directory) {
    final files = _files(directory);
    for (var index = 0; index < files.length - maxFiles; index++) {
      try {
        files[index].deleteSync();
      } on Object {
        // A locked file is not worth failing the launch over.
      }
    }
  }

  static String _basename(String path) =>
      path.split(Platform.pathSeparator).last;

  static String _date(DateTime time) => '${time.year.toString().padLeft(4, '0')}'
      '${time.month.toString().padLeft(2, '0')}'
      '${time.day.toString().padLeft(2, '0')}';

  static DateTime? _stamp(File file) {
    final name = _basename(file.path);
    final digits = name.substring(
      _prefix.length,
      name.length - _suffix.length,
    );
    if (digits.length != 8) return null;
    final year = int.tryParse(digits.substring(0, 4));
    final month = int.tryParse(digits.substring(4, 6));
    final day = int.tryParse(digits.substring(6, 8));
    if (year == null || month == null || day == null) return null;
    return DateTime(year, month, day);
  }
}
