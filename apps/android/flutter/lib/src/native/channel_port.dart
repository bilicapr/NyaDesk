import 'package:flutter/services.dart';

typedef Snapshot = Map<String, Object?>;

Snapshot readMap(Object? value) => value is Map
    ? {
        for (final entry in value.entries)
          if (entry.key is String) entry.key as String: entry.value,
      }
    : const {};

abstract interface class NativePort {
  Future<Object?> invoke(String method, [Object? arguments]);
  Stream<Object?> get events;
}

class ChannelPort implements NativePort {
  const ChannelPort();

  static const _methods = MethodChannel('nyadesk/native');
  static const _events = EventChannel('nyadesk/state');
  static const remoteSurface = 'nyadesk/remote_surface';

  @override
  Future<Object?> invoke(String method, [Object? arguments]) =>
      _methods.invokeMethod<Object?>(method, arguments);

  @override
  Stream<Object?> get events => _events.receiveBroadcastStream();
}
