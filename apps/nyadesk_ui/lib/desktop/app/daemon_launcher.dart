import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Starts `nyadesk-net` on demand.
///
/// The daemon owns the IPC pipe and exits by itself once its UI peer goes away,
/// so the shell only has to make sure a fresh one is running before it connects.
class DaemonLauncher {
  DaemonLauncher({
    required this.log,
    this.executableOverride,
  });

  final void Function(String message) log;
  final String? executableOverride;

  Process? _process;
  String? _resolved;

  bool get isRunning => _process != null;

  String get _separator => Platform.pathSeparator;

  /// The daemon binary carries a `.exe` suffix on Windows only.
  static String get _binaryName =>
      Platform.isWindows ? 'nyadesk-net.exe' : 'nyadesk-net';

  String _join(List<String> parts) => parts.join(_separator);

  /// Locates the daemon next to the shell, then falls back to a repo checkout.
  String? locate() {
    final cached = _resolved;
    if (cached != null && File(cached).existsSync()) return cached;

    final override = executableOverride;
    if (override != null && File(override).existsSync()) {
      return _resolved = override;
    }

    final shellDir = File(Platform.resolvedExecutable).parent.path;
    final neighbours = <String>[
      _join([shellDir, 'bin', _binaryName]),
      _join([shellDir, _binaryName]),
      _join([shellDir, 'lib', 'nyadesk', 'bin', _binaryName]),
      _join([shellDir, '..', 'bin', _binaryName]),
    ];
    for (final candidate in neighbours) {
      if (File(candidate).existsSync()) return _resolved = candidate;
    }

    // Developer build: climb out of build/windows/x64/runner/Release.
    var directory = Directory(shellDir);
    for (var depth = 0; depth < 12; depth += 1) {
      final candidate = File(_join([
        directory.path,
        'apps',
        'core',
        'target',
        'release',
        _binaryName,
      ]));
      if (candidate.existsSync()) return _resolved = candidate.path;
      final parent = directory.parent;
      if (parent.path == directory.path) break;
      directory = parent;
    }
    return null;
  }

  /// Makes sure a daemon is running for [profile]; returns false when it could
  /// not be located or started.
  Future<bool> ensure(String profile) async {
    if (_process != null) return true;
    final executable = locate();
    if (executable == null) {
      log('daemon executable not found next to ${Platform.resolvedExecutable}');
      return false;
    }
    try {
      log('starting daemon: $executable --profile $profile');
      final process = await Process.start(
        executable,
        <String>['--profile', profile],
        workingDirectory: File(executable).parent.path,
        environment: _environmentFor(executable),
      );
      _process = process;
      _drain(process.stdout, 'net');
      _drain(process.stderr, 'net!');
      unawaited(process.exitCode.then((code) {
        if (identical(_process, process)) _process = null;
        log('daemon exited with code $code');
      }));
      return true;
    } on Object catch (error) {
      log('daemon start failed: $error');
      _process = null;
      return false;
    }
  }

  /// A packaged build keeps the daemon beside the shell (or in `bin/`), and the
  /// daemon only trusts a UI image from there. A checkout keeps it in
  /// `apps/core/target/release`, so developer layouts need the relaxed check.
  Map<String, String> _environmentFor(String executable) {
    final environment = Map<String, String>.of(Platform.environment);
    if (environment.containsKey('NYADESK_IPC_ALLOW_UNVERIFIED_PEERS')) {
      return environment;
    }
    final shellDir = File(Platform.resolvedExecutable).parent.path;
    final daemonDir = File(executable).parent.path;
    final packaged =
        daemonDir == shellDir || daemonDir.startsWith(shellDir + _separator);
    if (!packaged) {
      log('development layout: relaxing the daemon peer check');
      environment['NYADESK_IPC_ALLOW_UNVERIFIED_PEERS'] = '1';
    }
    return environment;
  }

  void _drain(Stream<List<int>> stream, String prefix) {
    stream
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
      if (line.isNotEmpty) log('$prefix| $line');
    }, onError: (Object error) {
      log('$prefix| stream error: $error');
    });
  }

  Future<void> stop() async {
    final process = _process;
    _process = null;
    if (process == null) return;
    process.kill();
    await process.exitCode;
  }
}
