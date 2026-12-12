import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../ipc/net_client.dart';
import '../ipc/pipe_factory.dart';
import '../ipc/pipe.dart';
import 'daemon_launcher.dart';

enum DaemonState { idle, connecting, online, offline }

/// Appends a diagnostic line to the platform temp directory and stderr.
///
/// Release builds have no console, so this is the only way a field report can
/// show why the daemon link failed.
void debugLog(String message) {
  if (kDebugMode) debugPrint('[nyadesk] $message');
  try {
    stderr.writeln('[nyadesk] $message');
    final file = File(
        '${Directory.systemTemp.path}${Platform.pathSeparator}nyadesk-flutter.log');
    file.writeAsStringSync(
      '${DateTime.now().toIso8601String()} $message\n',
      mode: FileMode.append,
      flush: true,
    );
  } on Object {
    // Diagnostics must never break the UI.
  }
}

/// Owns the daemon connection and every piece of state the shell renders.
///
/// The Qt client keeps the same responsibilities split across `NetClient`,
/// `DeviceStore` and `SessionController`; here one controller keeps the Flutter
/// tree rebuildable with a single listener.
final class AppController extends ChangeNotifier {
  AppController({this.profile = 'default'});

  final String profile;

  late final DaemonLauncher _launcher = DaemonLauncher(log: debugLog);

  NetClient? _client;
  StreamSubscription<DaemonEvent>? _events;
  StreamSubscription<Object>? _closed;
  Timer? _retry;
  bool _disposed = false;

  DaemonState _state = DaemonState.idle;
  String? _lastError;
  Map<String, dynamic> _identity = const {};
  Map<String, dynamic> _deviceInfo = const {};
  Map<String, dynamic>? _incoming;
  Map<String, dynamic> _sessionState = const {};
  Map<String, dynamic> _lastStats = const {};
  final List<Map<String, dynamic>> _log = [];

  DaemonState get state => _state;
  String? get lastError => _lastError;
  String get deviceId => '${_identity['device_id'] ?? '—'}';
  String get deviceName => '${_identity['name'] ?? 'NyaDesk'}';
  String get version => '${_identity['version'] ?? '0.0.0'}';
  bool get serverConnected =>
      _identity['server_connected'] == true || _deviceInfo['server_connected'] == true;
  Map<String, dynamic> get deviceInfo => _deviceInfo;
  Map<String, dynamic>? get incoming => _incoming;
  Map<String, dynamic> get sessionState => _sessionState;
  Map<String, dynamic> get lastStats => _lastStats;
  List<Map<String, dynamic>> get log => List.unmodifiable(_log);
  bool get online => _state == DaemonState.online;

  /// Video packets from the daemon, or null while offline.
  Stream<Uint8List>? get videoFrames => _client?.videoFrames;

  /// Session id of the current (or last) remote session, if any.
  String? get sessionId => _sessionState['session_id']?.toString();

  /// True once a session exists and has not ended, so the shell can show the
  /// remote screen tab.
  bool get hasSession {
    if (sessionId == null) return false;
    final state = '${_sessionState['state'] ?? ''}';
    return state != 'closed' && state != 'failed' && state != 'ended';
  }

  /// True while the media path is up and input may be sent.
  bool get sessionConnected => '${_sessionState['state'] ?? ''}' == 'connected';

  /// Platform reported by the daemon for the controlled side.
  String? get peerPlatform => _sessionState['peer_platform']?.toString();

  /// Forwards one input event to the daemon on the media-control pipe.
  ///
  /// The envelope carries `session_id`; the daemon routes it to the session's
  /// host, which turns the HID codes into real input.
  Future<void> sendInput(Map<String, dynamic> event) async {
    final client = _client;
    final id = sessionId;
    if (client == null || id == null) return;
    try {
      await client.sendInput({'session_id': id, 'event': event});
    } on Object catch (error) {
      _note('input failed: $error');
    }
  }

  Future<void> start() async {
    if (_state == DaemonState.connecting) return;
    _set(DaemonState.connecting, null);
    debugLog('start: profile=$profile');
    try {
      final client = await _connectOrLaunch();
      if (_disposed) {
        await client.close();
        return;
      }
      _client = client;
      _identity = client.helloResult;
      debugLog('hello: $_identity');
      _events = client.events.listen(_onEvent);
      _closed = client.closed.listen((error) {
        _note('daemon link closed: $error');
        _handleDisconnect();
      });
      _set(DaemonState.online, null);
      await refresh();
    } on Object catch (error) {
      debugLog('start failed: $error');
      _set(DaemonState.offline, '$error');
      _scheduleRetry();
    }
  }

  /// Connects to the daemon, starting one when nothing is listening yet.
  Future<NetClient> _connectOrLaunch() async {
    if (!await daemonChannelListening(profile)) {
      debugLog('no daemon listening; launching one');
      if (!await _launcher.ensure(profile)) {
        throw const PipeException(
          'daemon executable is missing; reinstall NyaDesk',
          2,
        );
      }
      for (var attempt = 0; attempt < 100; attempt += 1) {
        if (await daemonChannelListening(profile)) break;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    return NetClient.connect(profile: profile);
  }

  Future<void> refresh() async {
    final client = _client;
    if (client == null) return;
    try {
      _deviceInfo = await client.call('device.info');
      _identity = {..._identity, ..._deviceInfo};
      if (!_disposed) notifyListeners();
    } on Object catch (error) {
      _note('device.info failed: $error');
    }
  }

  Future<Map<String, dynamic>> call(
    String method, [
    Map<String, dynamic> params = const {},
  ]) async {
    final client = _client;
    if (client == null) {
      throw const DaemonFault('OFFLINE', 'daemon is not connected', 'call');
    }
    return client.call(method, params);
  }

  Future<void> connectTo({
    required String deviceId,
    String mode = 'control',
    String password = '',
    String pairingCode = '',
  }) async {
    final result = await call('session.connect', {
      'device_id': deviceId,
      'mode': mode,
      if (password.isNotEmpty) 'password': password,
      if (pairingCode.isNotEmpty) 'pairing_code': pairingCode,
    });
    _note('session.connect -> $result');
  }

  /// Mirrors one boolean setting locally and forwards it to the daemon.
  ///
  /// The switch must feel instant even when the daemon does not implement the
  /// key yet, so the local copy wins and the round-trip only logs failures.
  Future<void> setFlag(String key, bool value) async {
    _deviceInfo = {..._deviceInfo, key: value};
    notifyListeners();
    try {
      await call('settings.set', {'key': key, 'value': value});
    } on Object catch (error) {
      _note('settings.set $key failed: $error');
    }
  }

  Future<void> accept() async {
    final session = _incoming;
    final id = session?['session_id'] ?? _sessionState['session_id'];
    if (id == null) return;
    await call('session.accept', {'session_id': '$id', 'control': true});
    _incoming = null;
    notifyListeners();
  }

  Future<void> reject() async {
    final session = _incoming;
    final id = session?['session_id'] ?? _sessionState['session_id'];
    _incoming = null;
    notifyListeners();
    if (id == null) return;
    await call('session.reject', {'session_id': '$id'});
  }

  Future<void> hangUp() async {
    final id = _sessionState['session_id'];
    if (id != null) {
      await call('session.close', {'session_id': '$id'});
    }
    _sessionState = const {};
    notifyListeners();
  }

  void _onEvent(DaemonEvent event) {
    switch (event.name) {
      case 'session.incoming':
        _incoming = event.asMap;
        _note('incoming session from ${event.asMap['name'] ?? event.asMap['device_id']}');
      case 'session.state':
        _sessionState = event.asMap;
        final state = _sessionState['state'];
        _note('session state: $state');
        if (state == 'closed' || state == 'failed' || state == 'ended') {
          _sessionState = {..._sessionState, 'state': state};
        }
      case 'session.stats':
        _lastStats = event.asMap;
      case 'session.permission':
        _note('permission: ${event.asMap}');
      case 'pairing.updated':
        _deviceInfo = {..._deviceInfo, ...event.asMap};
      default:
        _note('${event.name} ${event.data}');
    }
    if (!_disposed) notifyListeners();
  }

  void _note(String message) {
    _log.insert(0, {
      'at': DateTime.now(),
      'message': message,
    });
    if (_log.length > 200) _log.removeLast();
  }

  void _handleDisconnect() {
    _events?.cancel();
    _closed?.cancel();
    _events = null;
    _closed = null;
    _client = null;
    _set(DaemonState.offline, 'daemon connection lost');
    _scheduleRetry();
  }

  void _scheduleRetry() {
    _retry?.cancel();
    if (_disposed) return;
    _retry = Timer(const Duration(seconds: 3), () {
      if (!_disposed) start();
    });
  }

  void _set(DaemonState state, String? error) {
    _state = state;
    _lastError = error;
    if (error != null) _note(error);
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _retry?.cancel();
    _events?.cancel();
    _closed?.cancel();
    _client?.close();
    unawaited(_launcher.stop());
    super.dispose();
  }
}

/// Raised when the daemon is unreachable so the UI can show a retry affordance.
final class DaemonOffline implements Exception {
  const DaemonOffline(this.detail);

  final String detail;

  @override
  String toString() => 'daemon offline: $detail';
}

/// Convenience for turning a [PipeException] into a user-facing sentence.
String describeDaemonError(Object error) {
  if (error is DaemonFault) return '${error.code}: ${error.message}';
  if (error is PipeException) return error.message;
  return '$error';
}
