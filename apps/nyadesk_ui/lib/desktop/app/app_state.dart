import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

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
    this.audioFrames = const Stream<Uint8List>.empty(),
  });

  final Map<String, dynamic> helloResult;
  final Stream<DaemonEvent> events;
  final Stream<Object> closed;
  final Stream<Uint8List> videoFrames;

  /// Encoded audio frames from the media pipe; empty for test doubles.
  final Stream<Uint8List> audioFrames;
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
/// Clipboard access used by the controller's clipboard sync. Injectable so
/// tests (and hosts without a platform clipboard) can drive it directly.
abstract interface class ClipboardIo {
  Future<String?> readText();
  Future<void> writeText(String text);
}

final class PlatformClipboardIo implements ClipboardIo {
  const PlatformClipboardIo();

  @override
  Future<String?> readText() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    return data?.text;
  }

  @override
  Future<void> writeText(String text) =>
      Clipboard.setData(ClipboardData(text: text));
}

/// Clipboard sync is on by default, matching the host daemon's default.
const bool kClipboardSyncDefault = true;

/// Largest clipboard body the controller sends in one control frame. The
/// remaining headroom below the host's 48 KiB limit is for the JSON envelope.
const int kClipboardMaxBytes = 48 * 1024 - 1024;

final class AppController extends ChangeNotifier {
  AppController({this.profile = 'default', ClipboardIo? clipboard})
      : _connect = null,
        _clipboard = clipboard ?? const PlatformClipboardIo();

  @visibleForTesting
  AppController.forTesting(this._connect, {ClipboardIo? clipboard})
      : profile = 'test',
        _clipboard = clipboard ?? const PlatformClipboardIo();

  final Future<DaemonLink> Function()? _connect;
  final ClipboardIo _clipboard;

  final String profile;

  late final DaemonLauncher _launcher = DaemonLauncher(log: debugLog);

  DaemonLink? _client;
  Timer? _signalTimer;
  int _refreshId = 0;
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
  // F-40: session.stats arrives at 1 Hz while a session is live. It has its
  // own listenable so the shell, settings and assist pages are not rebuilt
  // once per second just to repaint two latency labels.
  final ValueNotifier<Map<String, dynamic>> _stats = ValueNotifier(const {});
  List<SessionMonitor> _monitors = const [];
  int _currentMonitor = 0;
  int? _requestedFps;
  int? _requestedBitrate;
  String? _requestedResolution;
  String? _requestedCodec;
  final List<Map<String, dynamic>> _log = [];

  // Session-scoped permission and clipboard state. None of it survives a
  // hang-up, a disconnect or the start of another session.
  bool _viewAllowed = true;
  bool _controlAllowed = true;
  bool _clipboardSync = kClipboardSyncDefault;
  Timer? _clipboardTimer;
  bool _clipboardPollBusy = false;
  String? _clipboardSeen;
  String? _clipboardFromHost;
  final Set<String> _decidedIncoming = {};
  // The id returned by the most recent `session.connect` and a flag recording
  // a Cancel pressed while that RPC was still in flight.
  String? _connectSessionId;
  bool _connectCancelRequested = false;

  DaemonState get state => _state;
  String? get lastError => _lastError;
  String get deviceId => '${_identity['device_id'] ?? '—'}';
  String get deviceName => '${_identity['name'] ?? 'NyaDesk'}';
  String get version => '${_identity['version'] ?? '0.0.0'}';
  bool get serverConnected => online && _deviceInfo['server_connected'] == true;
  Map<String, dynamic> get deviceInfo => _deviceInfo;
  Map<String, dynamic>? get incoming => _incoming;
  Map<String, dynamic> get sessionState => _sessionState;
  Map<String, dynamic> get lastStats => _stats.value;

  /// Listens only to `session.stats` updates (latency, loss, ...).
  ValueListenable<Map<String, dynamic>> get statsListenable => _stats;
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

  /// True when the local user is the one sharing their screen (the daemon's
  /// `host` role). A host session must never be rendered as a control page.
  bool get isHostSession => hasSession && _sessionState['role'] == 'host';

  /// Whether the session was granted view permission (defaults to true until
  /// the daemon's `session.permission` event says otherwise).
  bool get viewAllowed => _viewAllowed;

  /// Whether the session may send control input; revoked by
  /// `session.permission {control: false}` or a `control_revoked` event.
  bool get controlAllowed => _controlAllowed;

  /// View permission is live and the peer may be watched.
  bool get canView => sessionConnected && _viewAllowed;

  /// Control input may be sent to the peer. Host sessions and view-only
  /// grants never qualify.
  bool get canControl => canView && _controlAllowed && !isHostSession;

  /// Whether the built-in clipboard sync is enabled for the next change.
  bool get clipboardSyncEnabled => _clipboardSync;

  /// Video packets from the daemon, or null while offline.
  Stream<Uint8List>? get videoFrames => _client?.videoFrames;

  /// Audio frames from the daemon's media pipe, or null while offline.
  Stream<Uint8List>? get audioFrames => _client?.audioFrames;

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

  /// True while a controller-side request started by this UI is still being
  /// negotiated (for example waiting for the host to approve it).
  bool get awaitingOutboundApproval =>
      hasSession && !sessionConnected && _sessionState['role'] != 'host';

  /// Platform reported by the daemon for the controlled side.
  String? get peerPlatform => _sessionState['peer_platform']?.toString();

  /// Forwards one input event to the daemon on the media-control pipe.
  ///
  /// The envelope carries `session_id`; the daemon routes it to the session's
  /// host, which turns the HID codes into real input.
  Future<void> sendInput(Map<String, dynamic> event) async {
    final client = _client;
    final id = sessionId;
    if (!canControl || client == null || id == null) return;
    try {
      await client.sendInput({'session_id': id, 'event': event});
    } on Object catch (error) {
      _note('input failed: $error');
    }
  }

  /// Asks the host encoder for an IDR frame. The decoding pipeline calls
  /// this when it has no usable reference: at startup, after a recoverable
  /// decode error, or when its bounded queue overflowed. The daemon throttles
  /// repeated requests, so callers may ask freely.
  Future<void> requestVideoKeyframe() async {
    final client = _client;
    final id = sessionId;
    if (!sessionConnected || client == null || id == null) return;
    try {
      await client.call('session.control', {
        'session_id': id,
        'action': 'force_idr',
      });
    } on Object catch (error) {
      _note('force_idr failed: $error');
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
    // Verify both pipes against the daemon image the launcher would start.
    // locate() is null when no daemon binary sits beside the app or in the
    // source tree; verification then still requires nyadesk-net.exe by name.
    final expectedDaemon = _launcher.locate();
    final client = await NetClient.connect(
      profile: profile,
      expectedDaemonImage: expectedDaemon,
    );
    return DaemonLink(
      helloResult: client.helloResult,
      events: client.events,
      closed: client.closed,
      videoFrames: client.videoFrames,
      audioFrames: client.audioFrames,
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
        _deviceInfo = {...info};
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

  /// Starts a controller-side session. Returns false when the user cancelled
  /// the request before it finished (nothing is left pending on the daemon).
  Future<bool> connectTo({
    required String deviceId,
    String mode = 'control',
    String password = '',
    String pairingCode = '',
  }) async {
    _connectCancelRequested = false;
    final Map<String, dynamic> result;
    try {
      result = await call('session.connect', {
        'device_id': deviceId,
        'mode': mode,
        if (password.isNotEmpty) 'password': password,
        if (pairingCode.isNotEmpty) 'pairing_code': pairingCode,
      });
    } on Object {
      _connectCancelRequested = false;
      rethrow;
    }
    _note('session.connect -> $result');
    final id = result['session_id']?.toString();
    if (id == null || id.isEmpty) return true;
    _connectSessionId = id;
    if (_connectCancelRequested) {
      await cancelConnect();
      return false;
    }
    return true;
  }

  /// Cancels a controller-side connect that has not finished yet. When the
  /// `session.connect` RPC is still in flight the cancellation is remembered
  /// and applied as soon as the daemon returns the session id; otherwise the
  /// pending session is closed through the controller-owned `session.close`
  /// RPC, which makes the daemon tell the host the controller cancelled.
  Future<void> cancelConnect() async {
    _connectCancelRequested = true;
    final id = _connectSessionId;
    if (id == null) return;
    _connectSessionId = null;
    _connectCancelRequested = false;
    final client = _client;
    await call('session.close', {'session_id': id});
    if (identical(client, _client)) _note('session.connect cancelled');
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

  /// Approves the incoming view-only seed request. The daemon only accepts
  /// `allow: {view, control}` and requires `view`; a settings or native-grant
  /// ceiling may narrow `control` further on the daemon side.
  ///
  /// RPC failures propagate to the caller so the request stays visible and the
  /// dialog can show the error instead of silently dropping the request.
  ///
  /// [allowControl] is the user's choice from the approval dialog: `false`
  /// grants view only, `true` requests control (still narrowed by the
  /// request's or this device's control ceiling), and omitting it keeps the
  /// request's own `allow_control` value.
  Future<void> accept({bool? allowControl}) async {
    final session = _incoming;
    final id = session?['session_id']?.toString();
    if (session == null || id == null || id.isEmpty) return;
    final client = _client;
    final controlAllowed =
        session['allow_control'] != false && (allowControl ?? true);
    await call('session.accept', {
      'session_id': id,
      'allow': {'view': true, 'control': controlAllowed},
    });
    if (!identical(client, _client)) return;
    _decidedIncoming.add(id);
    if (!identical(session, _incoming)) return;
    _incoming = null;
    notifyListeners();
  }

  /// Declines the incoming request. The request is only cleared after the
  /// daemon acknowledged it, so a failed reject can be retried and reported.
  Future<void> reject() async {
    final session = _incoming;
    final id = session?['session_id']?.toString();
    if (session == null || id == null || id.isEmpty) return;
    final client = _client;
    await call('session.reject', {'session_id': id});
    if (!identical(client, _client)) return;
    _decidedIncoming.add(id);
    if (!identical(session, _incoming)) return;
    _incoming = null;
    notifyListeners();
  }

  /// Ends the current session. The host role (this machine is being shared)
  /// must use `session.stop_sharing`; the controller role uses `session.close`.
  ///
  /// The local view is cleared even when the RPC fails (a dead session must not
  /// linger on screen), and the RPC error is rethrown so the caller can show it.
  Future<void> hangUp() async {
    final client = _client;
    final id = sessionId;
    if (client == null || id == null) return;
    final host = isHostSession;
    Object? failure;
    StackTrace? failureStack;
    try {
      await call(host ? 'session.stop_sharing' : 'session.close', {
        'session_id': id,
      });
    } on Object catch (error, stack) {
      failure = error;
      failureStack = stack;
    }
    if (identical(client, _client) && id == sessionId) {
      _sessionState = const {};
      _stats.value = const {};
      _connectSessionId = null;
      _connectCancelRequested = false;
      _resetSessionScoped();
      _note(host ? 'stop sharing requested' : 'session closed');
      notifyListeners();
    }
    if (failure != null) {
      _note('${host ? 'session.stop_sharing' : 'session.close'} failed: $failure');
      Error.throwWithStackTrace(failure, failureStack!);
    }
  }

  void _onEvent(DaemonEvent event) {
    final data = event.asMap;
    final id = data['session_id'];
    switch (event.name) {
      case 'session.incoming':
        final incomingId = data['session_id']?.toString();
        if (incomingId != null && _decidedIncoming.contains(incomingId)) {
          // A duplicate announcement for a request the user already answered
          // must not resurrect the dialog.
          break;
        }
        if (incomingId != null && incomingId != sessionId) {
          _resetSessionScoped();
        }
        _incoming = data;
        _note('incoming session from ${data['from_name'] ?? data['from_device_id'] ?? 'unknown device'}');
      case 'session.state':
        final state = data['state'];
        if (id is! String || id.isEmpty || state is! String || state.isEmpty) {
          return;
        }
        final ended =
            state == 'closed' || state == 'failed' || state == 'ended';
        if (ended) {
          if (_incoming?['session_id'] == id) _incoming = null;
          _decidedIncoming.remove(id);
          if (_connectSessionId == id) _connectSessionId = null;
        }
        if (ended && id != sessionId) break;
        if (id != sessionId || ended) _stats.value = const {};
        if (id != sessionId) _resetSessionScoped();
        if (ended) _resetSessionScoped();
        _sessionState = data;
        _note('session state: $state');
        if (state == 'connected' && !isHostSession) _onControllerConnected();
      case 'session.stats':
        if (!sessionConnected || id != sessionId) return;
        // Only the stats listenable fires; the rest of the UI stays put.
        _stats.value = data;
        return;
      case 'session.control':
        _onControl(data);
      case 'session.permission':
        _onPermission(data);
      case 'control_revoked':
        _revokeControl('local UI revoked control');
      case 'pairing.updated':
        _deviceInfo = {..._deviceInfo, ...event.asMap};
      default:
        _note('${event.name} ${event.data}');
    }
    if (!_disposed) notifyListeners();
  }

  /// Control bodies the host pushes back, such as its display list.
  void _onControl(Map<String, dynamic> data) {
    final action = data['action'];
    if (action == 'clipboard') {
      _onRemoteClipboard(data);
      return;
    }
    if (action == 'control_revoked') {
      _revokeControl('host revoked control');
      return;
    }
    if (action != 'monitors') {
      _note('control: $action');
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

  // ---------------------------------------------------------------------
  // Permission state (F-15)
  // ---------------------------------------------------------------------

  void _onPermission(Map<String, dynamic> data) {
    final id = data['session_id'];
    if (id is String && id.isNotEmpty && id != sessionId) {
      return;
    }
    final view = data['view'];
    final control = data['control'];
    final wasEligible = canView && _controlAllowed;
    if (view is bool) _viewAllowed = view;
    if (control is bool) _controlAllowed = control;
    _note('permission: view=${_viewAllowed ? 'yes' : 'no'} control=${_controlAllowed ? 'yes' : 'no'}');
    if (!canView || !_controlAllowed) {
      _stopClipboardTimer();
    } else if (!wasEligible) {
      // View or control came (back) online: tell the host and resume sync.
      _announceClipboardSync();
      _startClipboardTimer();
    }
  }

  void _revokeControl(String why) {
    _controlAllowed = false;
    _stopClipboardTimer();
    _note('permission: $why; session is view-only');
  }

  // ---------------------------------------------------------------------
  // Clipboard sync (F-14)
  // ---------------------------------------------------------------------

  bool get _clipboardEligible =>
      _clipboardSync && canControl && sessionConnected;

  void _onControllerConnected() {
    _clipboardSync = kClipboardSyncDefault;
    _clipboardFromHost = null;
    _clipboardSeen = null;
    if (!canControl) return;
    _announceClipboardSync();
    _startClipboardTimer();
  }

  void _announceClipboardSync() {
    final id = sessionId;
    if (id == null || !sessionConnected || isHostSession) return;
    unawaited(
      _sendControl('clipboard_sync', {'enabled': _clipboardSync}).catchError(
        (Object error) {
          _note('clipboard_sync failed: $error');
        },
      ),
    );
  }

  Future<void> _sendControl(
    String action, [
    Map<String, dynamic> extra = const {},
  ]) {
    return call('session.control', {
      'session_id': sessionId,
      'action': action,
      ...extra,
    });
  }

  /// Enables or disables clipboard sync in the running session. The daemon is
  /// told first: if the RPC is refused the switch stays where it was.
  Future<void> setClipboardSync(bool enabled) async {
    final id = sessionId;
    if (id == null || !sessionConnected) {
      throw const DaemonFault('OFFLINE', 'no active session', 'session.control');
    }
    await _sendControl('clipboard_sync', {'enabled': enabled});
    if (id != sessionId) return;
    _clipboardSync = enabled;
    if (!enabled) {
      _stopClipboardTimer();
    } else {
      _startClipboardTimer(publishCurrent: true);
    }
    _note('clipboard sync ${enabled ? 'enabled' : 'disabled'}');
    notifyListeners();
  }

  void _startClipboardTimer({bool publishCurrent = false}) {
    _clipboardTimer?.cancel();
    _clipboardTimer = null;
    if (!_clipboardEligible) return;
    _clipboardTimer = Timer.periodic(
      const Duration(milliseconds: 500),
      (_) => unawaited(_pollClipboard()),
    );
    unawaited(_seedClipboard(publishCurrent: publishCurrent));
  }

  void _stopClipboardTimer() {
    _clipboardTimer?.cancel();
    _clipboardTimer = null;
  }

  /// Records the clipboard as it is when sync starts so an old clipboard
  /// (possibly a password) is not uploaded just by connecting. When the user
  /// explicitly enables the switch, the current text is published instead.
  Future<void> _seedClipboard({required bool publishCurrent}) async {
    final client = _client;
    final id = sessionId;
    try {
      final raw = await _clipboard.readText();
      if (!identical(client, _client) || id != sessionId || !_clipboardEligible) {
        return;
      }
      _clipboardSeen = raw;
      if (!publishCurrent || raw == null || raw.isEmpty) return;
      if (raw == _clipboardFromHost) return;
      final text = _clipText(raw);
      await _sendControl('clipboard', {'text': text});
      _note('clipboard sent (${text.length} chars)');
    } on Object catch (error) {
      _note('clipboard sync failed: $error');
    }
  }

  Future<void> _pollClipboard() async {
    if (_clipboardPollBusy || !_clipboardEligible) return;
    _clipboardPollBusy = true;
    final client = _client;
    final id = sessionId;
    try {
      final raw = await _clipboard.readText();
      if (!identical(client, _client) || id != sessionId) return;
      if (!_clipboardEligible) return;
      if (raw == null || raw == _clipboardSeen) return;
      _clipboardSeen = raw;
      if (raw.isEmpty || raw == _clipboardFromHost) return;
      final text = _clipText(raw);
      await _sendControl('clipboard', {'text': text});
      _note('clipboard sent (${text.length} chars)');
    } on Object catch (error) {
      _note('clipboard sync failed: $error');
    } finally {
      _clipboardPollBusy = false;
    }
  }

  void _onRemoteClipboard(Map<String, dynamic> data) {
    final text = data['text'];
    if (text is! String || text.isEmpty) {
      _note('control: clipboard without text');
      return;
    }
    if (!_clipboardEligible) {
      _note('clipboard from host ignored: sync disabled or view-only');
      return;
    }
    if (text == _clipboardFromHost) return;
    _clipboardFromHost = text;
    _clipboardSeen = text;
    unawaited(_applyRemoteClipboard(text));
  }

  Future<void> _applyRemoteClipboard(String text) async {
    try {
      await _clipboard.writeText(text);
      _note('clipboard from host applied (${text.length} chars)');
    } on Object catch (error) {
      _note('clipboard apply failed: $error');
    }
  }

  /// Truncates to [kClipboardMaxBytes] UTF-8 bytes on a rune boundary.
  static String _clipText(String text) {
    if (utf8.encode(text).length <= kClipboardMaxBytes) return text;
    final buffer = StringBuffer();
    var bytes = 0;
    for (final rune in text.runes) {
      final size = rune <= 0x7F
          ? 1
          : rune <= 0x7FF
              ? 2
              : rune <= 0xFFFF
                  ? 3
                  : 4;
      if (bytes + size > kClipboardMaxBytes) break;
      buffer.writeCharCode(rune);
      bytes += size;
    }
    return buffer.toString();
  }

  /// Drops everything that belongs to one session: encoder choices, display
  /// list, permission grant and clipboard state.
  void _resetSessionScoped() {
    _monitors = const [];
    _currentMonitor = 0;
    _requestedFps = null;
    _requestedBitrate = null;
    _requestedResolution = null;
    _requestedCodec = null;
    _viewAllowed = true;
    _controlAllowed = true;
    _stopClipboardTimer();
    _clipboardSync = kClipboardSyncDefault;
    _clipboardSeen = null;
    _clipboardFromHost = null;
    _clipboardPollBusy = false;
  }

  void _detach() {
    final client = _client;
    _client = null;
    _signalTimer?.cancel();
    _signalTimer = null;
    _incoming = null;
    _decidedIncoming.clear();
    _connectSessionId = null;
    _connectCancelRequested = false;
    _sessionState = const {};
    _stats.value = const {};
    _resetSessionScoped();
    _identity = const {};
    _deviceInfo = const {'server_connected': false};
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
    _stats.dispose();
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
