import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:nyadesk_ui/session_control.dart';

import '../ipc/net_client.dart';
import '../ipc/pipe_factory.dart';
import '../ipc/pipe.dart';
import 'daemon_launcher.dart';
import 'log_file.dart';

enum DaemonState { idle, connecting, online, offline }

/// Appends a diagnostic line to the rotating log file.
LogFile? _logFile;
bool _logOpened = false;

void debugLog(String message) {
  if (kDebugMode) debugPrint('[nyadesk] $message');
  if (!_logOpened) {
    _logOpened = true;
    _logFile = LogFile.open();
  }
  _logFile?.write('${DateTime.now().toIso8601String()} $message\n');
}

/// One IPC connection, including the streams and RPCs that belong to it.
final class DaemonLink {
  DaemonLink({
    required this.helloResult,
    required this.events,
    required this.closed,
    required this.videoFrames,
    required this.call,
    required this.sendInput,
    required this.close,
  });

  final Map<String, dynamic> helloResult;
  final Stream<DaemonEvent> events;
  final Stream<Object> closed;
  final Stream<Uint8List> videoFrames;
  final Future<Map<String, dynamic>> Function(String, Map<String, dynamic>)
  call;
  final Future<void> Function(Map<String, dynamic>) sendInput;
  final Future<void> Function() close;
}

/// Owns the daemon connection and every piece of state the shell renders.
///
/// The Qt client keeps the same responsibilities split across `NetClient`,
/// `DeviceStore` and `SessionController`; here one controller keeps the Flutter
/// tree rebuildable with a single listener.
final class AppController extends ChangeNotifier {
  AppController({this.profile = 'default'}) : _connect = null;

  @visibleForTesting
  AppController.forTesting(this._connect) : profile = 'test';

  final Future<DaemonLink> Function()? _connect;

  final String profile;

  late final DaemonLauncher _launcher = DaemonLauncher(log: debugLog);

  DaemonLink? _client;
  Timer? _signalTimer;
  int _refreshId = 0;
  final Map<String, bool> _localFlags = {};
  StreamSubscription<DaemonEvent>? _events;
  StreamSubscription<Object>? _closed;
  Timer? _retry;
  bool _disposed = false;
  bool _released = false;

  DaemonState _state = DaemonState.idle;
  String? _lastError;
  Map<String, dynamic> _identity = const {};
  Map<String, dynamic> _deviceInfo = const {};
  Map<String, dynamic>? _incoming;
  Map<String, dynamic> _sessionState = const {};
  Map<String, dynamic> _lastStats = const {};
  List<SessionMonitor> _monitors = const [];
  int _currentMonitor = 0;
  int? _requestedFps;
  int? _requestedBitrate;
  String? _requestedResolution;
  String? _requestedCodec;
  final List<Map<String, dynamic>> _log = [];

  DaemonState get state => _state;
  String? get lastError => _lastError;
  String get deviceId => '${_identity['device_id'] ?? '—'}';
  String get deviceName => '${_identity['name'] ?? 'NyaDesk'}';
  String get version => '${_identity['version'] ?? '0.0.0'}';
  bool get serverConnected => online && _deviceInfo['server_connected'] == true;
  Map<String, dynamic> get deviceInfo => _deviceInfo;
  Map<String, dynamic>? get incoming => _incoming;
  Map<String, dynamic> get sessionState => _sessionState;
  Map<String, dynamic> get lastStats => _lastStats;
  List<Map<String, dynamic>> get log => List.unmodifiable(_log);

  /// Displays reported by the host after a `list_monitors` request.
  List<SessionMonitor> get monitors => _monitors;

  /// Index of the display the host is currently capturing.
  int get currentMonitor => _currentMonitor;

  /// Encoder settings last requested in this session, or null while unknown.
  int? get requestedFps => _requestedFps;
  int? get requestedBitrate => _requestedBitrate;
  String? get requestedResolution => _requestedResolution;
  String? get requestedCodec => _requestedCodec;
  bool get online => _state == DaemonState.online;

  /// Video packets from the daemon, or null while offline.
  Stream<Uint8List>? get videoFrames => _client?.videoFrames;

  /// Session id of the current (or last) remote session, if any.
  String? get sessionId => _sessionState['session_id']?.toString();

  /// True once a session exists and has not ended, so the shell can show the
  /// remote screen tab.
  bool get hasSession {
    if (!online || sessionId == null) return false;
    final state = '${_sessionState['state'] ?? ''}';
    return state != 'closed' && state != 'failed' && state != 'ended';
  }

  /// True while the media path is up and input may be sent.
  bool get sessionConnected =>
      hasSession && _sessionState['state'] == 'connected';

  /// Platform reported by the daemon for the controlled side.
  String? get peerPlatform => _sessionState['peer_platform']?.toString();

  /// Forwards one input event to the daemon on the media-control pipe.
  ///
  /// The envelope carries `session_id`; the daemon routes it to the session's
  /// host, which turns the HID codes into real input.
  Future<void> sendInput(Map<String, dynamic> event) async {
    final client = _client;
    final id = sessionId;
    if (!sessionConnected || client == null || id == null) return;
    try {
      await client.sendInput({'session_id': id, 'event': event});
    } on Object catch (error) {
      _note('input failed: $error');
    }
  }

  /// Releases the daemon pipe when the window is closing. The reader isolate
  /// waits inside a blocking ReadFile; the engine joins that isolate on exit, so
  /// without this the process lingers for seconds after the window disappears.
  void releaseTransport() {
    if (_released) return;
    _released = true;
    _retry?.cancel();
    _detach();
  }

  Future<void> start() async {
    if (_disposed || online || _state == DaemonState.connecting) return;
    _retry?.cancel();
    _set(DaemonState.connecting, null);
    if (_connect == null) debugLog('start: profile=$profile');
    try {
      final client = await (_connect ?? _connectOrLaunch)();
      if (_disposed) {
        await client.close();
        return;
      }
      _client = client;
      _identity = client.helloResult;
      _deviceInfo = {
        ..._localFlags,
        'server_connected': _identity['server_connected'] == true,
      };
      _events = client.events.listen((event) {
        if (identical(client, _client)) _onEvent(event);
      });
      _closed = client.closed.listen((error) {
        if (!identical(client, _client)) return;
        _note('daemon link closed: $error');
        _handleDisconnect();
      });
      _set(DaemonState.online, null);
      await refresh();
    } on Object catch (error) {
      if (_disposed) return;
      _detach();
      if (_connect == null) debugLog('start failed: $error');
      _set(DaemonState.offline, '$error');
      _scheduleRetry();
    }
  }

  /// Connects to the daemon, starting one when nothing is listening yet.
  Future<DaemonLink> _connectOrLaunch() async {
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
    final client = await NetClient.connect(profile: profile);
    return DaemonLink(
      helloResult: client.helloResult,
      events: client.events,
      closed: client.closed,
      videoFrames: client.videoFrames,
      call: client.call,
      sendInput: client.sendInput,
      close: client.close,
    );
  }

  Future<void> refresh() => _refresh(signalOnly: false);

  // There is no signaling-state event. Poll only after the previous request
  // finishes; a manual refresh supersedes any older response.
  Future<void> _refresh({required bool signalOnly}) async {
    final client = _client;
    if (client == null) return;
    _signalTimer?.cancel();
    final request = ++_refreshId;
    bool current() => identical(client, _client) && request == _refreshId;
    try {
      final info = await client.call('device.info', const {});
      if (!current()) return;
      if (signalOnly) {
        final connected = info['server_connected'] == true;
        if (connected == serverConnected) return;
        _deviceInfo = {..._deviceInfo, 'server_connected': connected};
      } else {
        _deviceInfo = {...info, ..._localFlags};
        _identity = {..._identity, ...info};
      }
      notifyListeners();
    } on Object catch (error) {
      if (!current()) return;
      _note('device.info failed: $error');
      if (serverConnected) {
        _deviceInfo = {..._deviceInfo, 'server_connected': false};
        notifyListeners();
      }
    } finally {
      if (current()) {
        _signalTimer = Timer(const Duration(seconds: 5), () {
          if (current()) unawaited(_refresh(signalOnly: true));
        });
      }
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

  /// Writes a settings patch to the daemon and reloads the cached values.
  ///
  /// All settings controls write through here, so what the page shows is what
  /// the daemon stored in settings.json rather than a local guess. A failure
  /// surfaces to the caller instead of being swallowed.
  Future<void> updateSettings(Map<String, dynamic> patch) async {
    if (patch.isEmpty) return;
    await call('settings.update', patch);
    await refresh();
  }

  /// Asks the signaling server for a fresh temporary pairing code.
  Future<void> refreshPairing() async {
    await call('pairing.create', const {});
    await refresh();
  }

  /// Mirrors a client-only preference so widgets rebuild immediately.
  ///
  /// These keys have no daemon field; callers persist them in the UI settings
  /// store. The daemon must not be asked to store a setting it does not have,
  /// which is what previously produced a silent NOT_SUPPORTED failure.
  void setLocalFlag(String key, bool value) {
    _localFlags[key] = value;
    _deviceInfo = {..._deviceInfo, key: value};
    notifyListeners();
  }

  Future<void> accept() async {
    final client = _client;
    final session = _incoming;
    final id = session?['session_id'] ?? _sessionState['session_id'];
    if (id == null) return;
    await call('session.accept', {'session_id': '$id', 'control': true});
    if (!identical(client, _client) || !identical(session, _incoming)) return;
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
    final client = _client;
    final id = sessionId;
    if (client == null || id == null) return;
    await call('session.close', {'session_id': id});
    if (!identical(client, _client) || id != sessionId) return;
    _sessionState = const {};
    _lastStats = const {};
    _monitors = const [];
    _currentMonitor = 0;
    notifyListeners();
  }

  void _onEvent(DaemonEvent event) {
    final data = event.asMap;
    final id = data['session_id'];
    switch (event.name) {
      case 'session.incoming':
        _incoming = data;
        _note('incoming session from ${data['name'] ?? data['device_id']}');
      case 'session.state':
        final state = data['state'];
        if (id is! String || id.isEmpty || state is! String || state.isEmpty) {
          return;
        }
        final ended =
            state == 'closed' || state == 'failed' || state == 'ended';
        if (ended && _incoming?['session_id'] == id) _incoming = null;
        if (ended && id != sessionId) break;
        if (id != sessionId || ended) _lastStats = const {};
        _sessionState = data;
        _note('session state: $state');
      case 'session.stats':
        if (!sessionConnected || id != sessionId) return;
        _lastStats = data;
      case 'session.control':
        _onControl(data);
      case 'session.permission':
        _note('permission: ${event.asMap}');
      case 'pairing.updated':
        _deviceInfo = {..._deviceInfo, ...event.asMap};
      default:
        _note('${event.name} ${event.data}');
    }
    if (!_disposed) notifyListeners();
  }

  /// Control bodies the host pushes back, such as its display list.
  void _onControl(Map<String, dynamic> data) {
    if (data['action'] != 'monitors') {
      _note('control: ${data['action']}');
      return;
    }
    final raw = data['monitors'];
    if (raw is! List) return;
    final monitors = [
      for (final item in raw)
        if (item is Map)
          SessionMonitor.fromJson(Map<String, dynamic>.from(item)),
    ];
    _monitors = monitors;
    final current = sessionInt(data['current']);
    if (current != null) _currentMonitor = current;
    _note('host reported ${monitors.length} display(s)');
  }

  /// Asks the host for its display list; the answer arrives as a control event.
  Future<void> refreshMonitors() async {
    final id = sessionId;
    if (!sessionConnected || id == null) return;
    try {
      await call('session.control', {
        'session_id': id,
        'action': 'list_monitors',
      });
    } on Object catch (error) {
      _note('list_monitors failed: $error');
    }
  }

  /// Remembers the encoder settings the user picked so the menu can show them.
  void noteQuality({
    int? fps,
    int? bitrateKbps,
    String? resolution,
    String? codec,
  }) {
    _requestedFps = fps ?? _requestedFps;
    _requestedBitrate = bitrateKbps ?? _requestedBitrate;
    _requestedResolution = resolution ?? _requestedResolution;
    _requestedCodec = codec ?? _requestedCodec;
    notifyListeners();
  }

  void _note(String message) {
    _log.insert(0, {'at': DateTime.now(), 'message': message});
    if (_log.length > 200) _log.removeLast();
  }

  void _detach() {
    final client = _client;
    _client = null;
    _signalTimer?.cancel();
    _signalTimer = null;
    _incoming = null;
    _sessionState = const {};
    _lastStats = const {};
    _identity = const {};
    _deviceInfo = {..._localFlags, 'server_connected': false};
    _events?.cancel();
    _closed?.cancel();
    _events = null;
    _closed = null;
    unawaited(client?.close());
  }

  void _handleDisconnect() {
    _detach();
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
    _detach();
    _state = DaemonState.offline;
    if (_connect == null) unawaited(_launcher.stop());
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
