import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Starts `nyadesk-net` on demand.
///
/// The daemon owns the IPC pipe and exits by itself once its UI peer goes away,
/// so the shell only has to make sure a fresh one is running before it connects.
class DaemonLauncher {
  DaemonLauncher({required this.log, this.executableOverride});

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
      final candidate = File(
        _join([
          directory.path,
          'apps',
          'core',
          'target',
          'release',
          _binaryName,
        ]),
      );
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
        environment: daemonEnvironment(),
      );
      _process = process;
      _drain(process.stdout, 'net');
      _drain(process.stderr, 'net!');
      unawaited(
        process.exitCode.then((code) {
          if (identical(_process, process)) _process = null;
          log('daemon exited with code $code');
        }),
      );
      return true;
    } on Object catch (error) {
      log('daemon start failed: $error');
      _process = null;
      return false;
    }
  }

  /// Server-side escape hatch understood by `ipc/peercheck.go`. It disables
  /// all local peer checks, so the launcher never sets it and never lets an
  /// inherited copy (user shell, IDE, test harness) reach the daemon.
  static const allowUnverifiedPeersVariable =
      'NYADESK_IPC_ALLOW_UNVERIFIED_PEERS';

  /// Variable through which the daemon learns which UI image launched it.
  static const uiExecutableVariable = 'NYADESK_UI_EXE';

  /// Environment for the daemon child process.
  ///
  /// The daemon trusts the UI image named by [uiExecutableVariable] and still
  /// requires that image to be called `nyadesk` (or `nyadesk-bin`); this is the
  /// narrow, image-pinned path that works for both packaged and developer
  /// layouts. The blanket verification opt-out is removed from the inherited
  /// environment unconditionally, so peer checks stay on by default.
  Map<String, String> daemonEnvironment({
    Map<String, String>? inherited,
    String? shellExecutable,
  }) {
    final environment = Map<String, String>.of(
      inherited ?? Platform.environment,
    );
    environment.remove(allowUnverifiedPeersVariable);
    environment[uiExecutableVariable] =
        shellExecutable ?? Platform.resolvedExecutable;
    return environment;
  }

  void _drain(Stream<List<int>> stream, String prefix) {
    stream
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) {
            if (line.isNotEmpty) log('$prefix| $line');
          },
          onError: (Object error) {
            log('$prefix| stream error: $error');
          },
        );
  }

  Future<void> stop() async {
    final process = _process;
    _process = null;
    if (process == null) return;
    process.kill();
    await process.exitCode;
  }
}
