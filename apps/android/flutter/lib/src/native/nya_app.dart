import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../domain/connection_target.dart';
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

/// Presentation state. Native owners validate and persist settings and devices;
/// pages never call platform channels directly.
class NyaApp extends ChangeNotifier {
  NyaApp({this._port = const ChannelPort()});

  final NativePort _port;
  StreamSubscription<Object?>? _subscription;
  Snapshot _state = const {};
  final _settingsTimers = <String, Timer>{};
  bool _disposed = false;
  bool _starting = false;
  bool _firstState = false;
  bool _initialized = false;
  String? _themeDraft, _languageDraft;
  int _themeRevision = 0, _languageRevision = 0;
  NyaNotice? notice;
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
  bool get online => _state['serverOnline'] == true;
  bool get engineRunning => _state['engineRunning'] == true;
  bool get connected => phase == 'connected';
  bool get sessionEnded => phase == 'failed' || phase == 'closed';
  bool get sessionActive =>
      sessionId.isNotEmpty &&
      const {'connecting', 'authorizing', 'connected'}.contains(phase);
  bool get canView => connected && controller['view'] == true;
  bool get hasControl => canView && controller['control'] == true;
  bool get videoReady => canView && controller['videoReady'] == true;
  bool get connecting => _starting || _state['connecting'] == true;
  bool get captureGranted => host['capture'] == true;
  bool get accessibilityEnabled => host['accessibility'] == true;
  bool get hosting => host['enabled'] == true;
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

  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;
    _subscription = _port.events.listen(
      _receive,
      onError: (Object error) {
        _showError(error);
      },
    );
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
        notifyListeners();
      case 'notice':
        _notice(
          '${event['key'] ?? event['message'] ?? ''}',
          key: event['key'] is String,
          error: event['error'] == true,
        );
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
        _notice(error.message!, error: true);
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
      _notice('signalingOffline', key: true, error: true);
      return;
    }
    _starting = true;
    notifyListeners();
    await _action('connect', {
      'target': target.value,
      'password': password,
      'viewOnly': viewOnly,
    });
    _starting = false;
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
  Future<bool> sendText(String value) => hasControl
      ? _action('keyboard', {'text': value, 'sessionId': sessionId})
      : Future.value(false);
  Future<bool> mouseClick(int button) => !isIOS && videoReady && hasControl
      ? _action('mouseClick', {'button': button, 'sessionId': sessionId})
      : Future.value(false);
  Future<bool> mouseScroll(int direction) => !isIOS && videoReady && hasControl
      ? _action('mouseScroll', {'direction': direction, 'sessionId': sessionId})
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
    notifyListeners();
    try {
      return await _action('retry');
    } finally {
      _starting = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<bool> keyframe() => canView
      ? _action('forceIdr', {'sessionId': sessionId})
      : Future.value(false);
  Future<bool> quality({
    String? resolution,
    String? codec,
    int? fps,
    int? bitrateKbps,
  }) => canView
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

  Future<void> setTheme(String value) async {
    final revision = ++_themeRevision;
    _themeDraft = value;
    notifyListeners();
    final applied = await _action('theme', {'value': value});
    if (_disposed || _themeRevision != revision) return;
    if (applied) _state = {..._state, 'theme': value};
    _themeDraft = null;
    notifyListeners();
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
    for (final timer in _settingsTimers.values) {
      timer.cancel();
    }
    super.dispose();
  }
}
