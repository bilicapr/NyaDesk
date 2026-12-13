import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'package:nyadesk_ui/domain/connect_error.dart';
import 'package:nyadesk_ui/domain/connection_target.dart';
import 'package:nyadesk_ui/domain/signaling_endpoint.dart';
import 'channel_port.dart';

class NyaRecent {
  NyaRecent(Snapshot map)
    : target = '${map['target'] ?? ''}',
      label = '${map['label'] ?? ''}',
      alias = '${map['alias'] ?? ''}',
      favorite = map['favorite'] == true,
      lastUsed = (map['lastUsed'] is num ? map['lastUsed'] as num : 0).toInt(),
      mode = map['mode'] == 'view' ? 'view' : 'control';

  final String target, label, alias, mode;
  final bool favorite;
  final int lastUsed;
}

class NyaNotice {
  const NyaNotice(this.message, {this.isKey = false, this.error = false});
  final String message;
  final bool isKey, error;
}

/// Progress of the one controller-side file transfer currently in flight.
class NyaFileTransfer {
  const NyaFileTransfer(this.phase, this.sent, this.total);
  final String phase;
  final int sent, total;

  bool get preparing => phase == 'preparing';
  double get progress =>
      total > 0 ? (sent / total).clamp(0.0, 1.0).toDouble() : 0;
}

/// Presentation state. Native owners validate and persist settings and devices;
/// pages never call platform channels directly.
class NyaApp extends ChangeNotifier {
  NyaApp({this._port = const ChannelPort()});

  final NativePort _port;
  StreamSubscription<Object?>? _subscription;
  StreamSubscription<Snapshot>? _fileSubscription;
  Snapshot _state = const {};
  final _settingsTimers = <String, Timer>{};
  bool _disposed = false;
  bool _starting = false;
  bool _firstState = false;
  bool _initialized = false;
  String? _themeDraft, _languageDraft;
  DateTime? _connectStartedAt;
  int _themeRevision = 0, _languageRevision = 0;
  bool _audioMuted = false;
  String _audioSessionId = '';
  bool _privacyScreenOn = false;
  NyaNotice? notice;
  NyaFileTransfer? _fileTransfer;
  NyaRecent? selectedRecent;

  Snapshot get device => readMap(_state['device']);
  Snapshot get controller => readMap(_state['controller']);
  Snapshot get host => readMap(_state['host']);
  Snapshot get settings => readMap(_state['settings']);
  List<NyaRecent> get recents => _records(
    _state['recents'],
  ).map(NyaRecent.new).where((r) => r.target.isNotEmpty).toList();
  List<Snapshot> get viewers => _records(host['viewers']);
  Snapshot get incoming => readMap(host['incoming']);
  List<Snapshot> _records(Object? raw) =>
      raw is List ? raw.whereType<Map>().map(readMap).toList() : const [];

  String get theme => switch (_themeDraft ?? _state['theme']) {
    'dark' => 'dark',
    'light' => 'light',
    _ => 'system',
  };
  String get language {
    final value = _languageDraft ?? _state['language'];
    return switch (value) {
      'en' || 'ja' || 'zh-Hans' || 'zh-Hant' => value as String,
      _ => 'system',
    };
  }

  String get sessionId => '${controller['sessionId'] ?? ''}';
  String get phase => '${controller['state'] ?? 'idle'}';
  String get peerPlatform => '${controller['peerPlatform'] ?? ''}'.trim();
  bool get peerIsAndroid => peerPlatform.toLowerCase() == 'android';
  bool get online => _state['serverOnline'] == true;
  bool get engineRunning => _state['engineRunning'] == true;
  bool get inPip => _state['inPip'] == true;
  bool get connected => phase == 'connected';
  bool get sessionEnded => phase == 'failed' || phase == 'closed';
  bool get sessionActive =>
      sessionId.isNotEmpty &&
      const {'connecting', 'authorizing', 'connected'}.contains(phase);
  bool get canView => connected && controller['view'] == true;
  bool get hasControl => canView && controller['control'] == true;
  bool get clipboardSync => controller['clipboardSync'] == true;
  bool get audioMuted => _audioMuted;
  bool get privacyScreenOn => _privacyScreenOn;
  bool get videoReady => canView && controller['videoReady'] == true;
  bool get connecting => _starting || _state['connecting'] == true;
  bool get captureGranted => host['capture'] == true;
  bool get accessibilityEnabled => host['accessibility'] == true;
  bool get hosting => host['enabled'] == true;

  /// True while this phone is acting as a host: sharing is enabled or a remote
  /// viewer is already connected. Used to keep the sharing session alive when
  /// the remote peer sends BACK.
  bool get isSharing => hosting || viewers.isNotEmpty;
  bool get refreshingPairing => _state['refreshingPairing'] == true;
  int get pairingRemaining =>
      (_state['pairingRemaining'] as num?)?.toInt() ?? 0;
  String get deviceId => '${device['id'] ?? ''}';
  String get activeCode => '${_state['pairingCode'] ?? ''}';
  String get platform => '${_state['platform'] ?? defaultTargetPlatform.name}';
  bool get isIOS => platform == 'ios';
  bool get canShare => _state['canShare'] == true;
  String get version => '${_state['version'] ?? ''}';
  String get statusError => '${_state['statusError'] ?? ''}';
  NyaFileTransfer? get fileTransfer => _fileTransfer;

  /// Device info arrives asynchronously; server checks wait for it so the
  /// first-run notice does not flash before the snapshot is loaded.
  bool get deviceInfoLoaded => deviceId.isNotEmpty;
  String get serverUrl => '${settings['serverUrl'] ?? ''}';
  bool get serverNeedsSetup =>
      deviceInfoLoaded && SignalingEndpoint.needsSetup(serverUrl);

  DateTime? get connectStartedAt => connecting ? _connectStartedAt : null;
  Duration? get connectElapsed {
    final started = connectStartedAt;
    return started == null ? null : DateTime.now().difference(started);
  }

  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;
    _subscription = _port.events.listen(
      _receive,
      onError: (Object error) {
        _showError(error);
      },
    );
    _fileSubscription = _port.fileTransfers.listen(_receiveFileTransfer);
    try {
      final initial = readMap(await _port.invoke('getState'));
      if (!_disposed && !_firstState) {
        _state = initial;
        notifyListeners();
      }
    } on Exception catch (error) {
      _showError(error);
    }
  }

  void _receive(Object? raw) {
    if (_disposed) return;
    final event = readMap(raw);
    switch (event['type']) {
      case 'state':
        if (event['state'] is! Map) return;
        _state = readMap(event['state']);
        _firstState = true;
        final session = '${controller['sessionId'] ?? ''}';
        if (session != _audioSessionId) {
          _audioSessionId = session;
          _audioMuted = false;
          _fileTransfer = null;
          _privacyScreenOn = false;
        }
        // Privacy screen is a control-only state; drop it when the grant ends.
        if (!hasControl) _privacyScreenOn = false;
        if (_starting || _state['connecting'] == true) {
          _connectStartedAt ??= DateTime.now();
        } else {
          _connectStartedAt = null;
        }
        notifyListeners();
      case 'notice':
        final message = '${event['key'] ?? event['message'] ?? ''}';
        final key = event['key'] is String ? message : connectErrorKey(message);
        _notice(
          key ?? message,
          key: key != null,
          error: event['error'] == true,
        );
    }
  }

  void _receiveFileTransfer(Snapshot event) {
    if (_disposed) return;
    final phase = '${event['phase'] ?? ''}';
    if (!const {
      'preparing',
      'sending',
      'success',
      'error',
      'cancelled',
    }.contains(phase)) {
      return;
    }
    if (phase == 'preparing' || phase == 'sending') {
      _fileTransfer = NyaFileTransfer(
        phase,
        (event['sent'] as num?)?.toInt() ?? 0,
        (event['total'] as num?)?.toInt() ?? 0,
      );
      notifyListeners();
      return;
    }
    _fileTransfer = null;
    final message = event['message']?.toString() ?? '';
    switch (phase) {
      case 'success':
        _notice('fileTransferSuccess', key: true);
      case 'cancelled':
        _notice('fileTransferCancelled', key: true);
      default:
        if (message.isNotEmpty) {
          _notice(message, error: true);
        } else {
          _notice('fileTransferFailed', key: true, error: true);
        }
    }
  }

  void _notice(String message, {bool key = false, bool error = false}) {
    if (_disposed || message.isEmpty) return;
    notice = NyaNotice(message, isKey: key, error: error);
    notifyListeners();
  }

  void _showError(Object error) {
    if (error is PlatformException) {
      if (const {
        'invalidTarget',
        'signalingOffline',
        'badEndpoint',
        'engineUnavailable',
        'peerOffline',
        'actionFailed',
      }.contains(error.code)) {
        _notice(error.code, key: true, error: true);
      } else if (error.message?.isNotEmpty == true) {
        final key = connectErrorKey(error.message!);
        _notice(key ?? error.message!, key: key != null, error: true);
      } else {
        _notice('actionFailed', key: true, error: true);
      }
    } else if (error is MissingPluginException) {
      _notice('engineUnavailable', key: true, error: true);
    } else {
      _notice('actionFailed', key: true, error: true);
    }
  }

  Future<bool> _action(String method, [Object? arguments]) async {
    if (_disposed) return false;
    try {
      return await _port.invoke(method, arguments) != false;
    } on Exception catch (error) {
      _showError(error);
      return false;
    }
  }

  Future<void> connect(String raw, String password, bool viewOnly) async {
    if (connecting || sessionActive) return;
    final target = ConnectionTarget.parse(raw);
    if (target == null) {
      _notice('invalidTarget', key: true, error: true);
      return;
    }
    if (!online) {
      final key = statusError.isEmpty ? null : connectErrorKey(statusError);
      _notice(key ?? 'signalingOffline', key: true, error: true);
      return;
    }
    _starting = true;
    _connectStartedAt ??= DateTime.now();
    notifyListeners();
    await _action('connect', {
      'target': target.value,
      'password': password,
      'viewOnly': viewOnly,
    });
    _starting = false;
    if (!connecting) _connectStartedAt = null;
    if (!_disposed) notifyListeners();
  }

  void selectRecent(NyaRecent recent) {
    selectedRecent = recent;
    notifyListeners();
  }

  Future<bool> addFavorite(String id, String alias) async {
    final target = ConnectionTarget.parse(id);
    if (target == null || target.isPairingCode) return false;
    return _action('addFavorite', {'target': target.value, 'alias': alias});
  }

  Future<bool> toggleFavorite(String id) =>
      _action('toggleFavorite', {'target': id});
  Future<bool> removeRecent(String id) =>
      _action('removeRecent', {'target': id});
  Future<bool> clearRecents() => _action('clearRecents');
  Future<bool> refresh() => _action('refreshStatus');
  Future<bool> refreshPairing() => _action('refreshPairing');
  Future<bool> setHost(bool value) => _action('hostMode', {'enabled': value});
  Future<bool> requestCapture() => setHost(true);
  Future<bool> openAccessibility() => _action('openAccessibility');
  Future<bool> approve(String id, bool control) =>
      _action('approve', {'sessionId': id, 'control': control});
  Future<bool> reject(String id) => _action('reject', {'sessionId': id});
  Future<bool> kick(String id) => _action('kickViewer', {'sessionId': id});
  Future<bool> setTouchMode(bool trackpad) => !isIOS && videoReady && hasControl
      ? _action('touchMode', {
          'value': trackpad ? 'trackpad' : 'direct',
          'sessionId': sessionId,
        })
      : Future.value(false);
  Future<bool> setClipboardSync(bool value) => !isIOS && hasControl
      ? _action('clipboardSync', {'enabled': value, 'sessionId': sessionId})
      : Future.value(false);

  /// Opens the system file picker, then streams the chosen file to the host.
  Future<bool> pickAndSendFile() => hasControl
      ? _action('pickAndSendFile', {'sessionId': sessionId})
      : Future.value(false);

  /// Local playback toggle; the native player owns the only audio sink.
  Future<bool> setAudioMuted(bool value) {
    _audioMuted = value;
    notifyListeners();
    return _action('setAudioMuted', {'enabled': value});
  }

  /// Turns the host display off (`off = true`) while the remote video keeps
  /// flowing. Local state mirrors the request so the exit banner can clear it.
  Future<bool> monitorPower(bool off) async {
    if (!hasControl) return false;
    final applied = await _action('monitorPower', {
      'off': off,
      'sessionId': sessionId,
    });
    if (applied && !_disposed) {
      _privacyScreenOn = !off;
      notifyListeners();
    }
    return applied;
  }

  Future<bool> sendText(String value) => hasControl
      ? _action('keyboard', {'text': value, 'sessionId': sessionId})
      : Future.value(false);
  Future<bool> mouseClick(int button) => !isIOS && videoReady && hasControl
      ? _action('mouseClick', {'button': button, 'sessionId': sessionId})
      : Future.value(false);
  Future<bool> mouseScroll(int direction) => !isIOS && videoReady && hasControl
      ? _action('mouseScroll', {'direction': direction, 'sessionId': sessionId})
      : Future.value(false);
  Future<bool> setMouseBar(bool visible) => !isIOS && videoReady && hasControl
      ? _action('mouseBar', {'visible': visible, 'sessionId': sessionId})
      : Future.value(false);
  Future<bool> key(int code) => combo([code]);
  Future<bool> combo(List<int> codes) => hasControl
      ? _action('keyCombo', {'codes': codes, 'sessionId': sessionId})
      : Future.value(false);
  Future<bool> releaseInputs() =>
      _action('releaseInputs', {'sessionId': sessionId});
  Future<bool> resetZoom() => canView && !isIOS
      ? _action('resetZoom', {'sessionId': sessionId})
      : Future.value(false);
  Future<bool> disconnect() => _action('disconnect');
  Future<bool> retry() async {
    if (!sessionEnded || connecting || !online) return false;
    _starting = true;
    _connectStartedAt ??= DateTime.now();
    notifyListeners();
    try {
      return await _action('retry');
    } finally {
      _starting = false;
      if (!connecting) _connectStartedAt = null;
      if (!_disposed) notifyListeners();
    }
  }

  Future<bool> keyframe() => canView
      ? _action('forceIdr', {'sessionId': sessionId})
      : Future.value(false);

  // Encoder reconfiguration requires the keyboard/mouse control grant; a
  // view-only session keeps the stream as configured by the host.
  Future<bool> quality({
    String? resolution,
    String? codec,
    int? fps,
    int? bitrateKbps,
  }) => hasControl
      ? _action('quality', {
          'sessionId': sessionId,
          'resolution': ?resolution,
          if (codec != null && (!isIOS || codec == 'h264')) 'codec': codec,
          'fps': ?fps,
          'bitrateKbps': ?bitrateKbps,
        })
      : Future.value(false);

  Future<void> update(String key, Object value) async {
    if (isIOS && const {'serverUrl', 'relayUrl', 'stun'}.contains(key)) {
      _settingsTimers.remove(key)?.cancel();
      _settingsTimers[key] = Timer(const Duration(milliseconds: 450), () {
        _settingsTimers.remove(key);
        unawaited(_action('updateSetting', {'key': key, 'value': value}));
      });
    } else {
      await _action('updateSetting', {'key': key, 'value': value});
    }
  }

  Future<void> _themeWrites = Future<void>.value();
  Future<void> setTheme(String value) {
    if (_disposed || value == theme) return _themeWrites;
    final revision = ++_themeRevision;
    _themeDraft = value;
    final write = _themeWrites = _themeWrites.then((_) async {
      if (_disposed || revision != _themeRevision) return;
      Object? failure;
      try {
        final result = await _port.invoke('theme', {'value': value});
        if (result == false) failure = PlatformException(code: 'actionFailed');
      } on Exception catch (error) {
        failure = error;
      }
      if (_disposed) return;
      if (failure == null) _state = {..._state, 'theme': value};
      if (revision != _themeRevision) return;
      _themeDraft = null;
      if (failure != null) {
        _showError(failure);
      } else {
        notifyListeners();
      }
    });
    notifyListeners();
    return write;
  }

  Future<void> setLanguage(String value) async {
    final revision = ++_languageRevision;
    final tag = value == 'system' ? '' : value;
    _languageDraft = value;
    notifyListeners();
    final applied = await _action('language', {'value': tag});
    if (_disposed || _languageRevision != revision) return;
    if (applied) _state = {..._state, 'language': tag};
    _languageDraft = null;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_subscription?.cancel());
    unawaited(_fileSubscription?.cancel());
    for (final timer in _settingsTimers.values) {
      timer.cancel();
    }
    super.dispose();
  }
}
