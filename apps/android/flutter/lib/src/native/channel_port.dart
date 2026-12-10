import 'dart:async';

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
  Stream<Snapshot> get fileTransfers;
}

class ChannelPort implements NativePort {
  const ChannelPort();

  static const _methods = MethodChannel('nyadesk/native');
  static const _events = EventChannel('nyadesk/state');
  static const remoteSurface = 'nyadesk/remote_surface';

  // Native -> Flutter file transfer updates share the method channel; the
  // handler is installed once when the app starts listening.
  static final _fileTransfers = StreamController<Snapshot>.broadcast();
  static var _fileHandlerInstalled = false;

  @override
  Stream<Snapshot> get fileTransfers {
    if (!_fileHandlerInstalled) {
      _fileHandlerInstalled = true;
      _methods.setMethodCallHandler(_handleMethodCall);
    }
    return _fileTransfers.stream;
  }

  static Future<Object?> _handleMethodCall(MethodCall call) async {
    if (call.method == 'fileTransferState') {
      _fileTransfers.add(readMap(call.arguments));
    }
    return null;
  }

  @override
  Future<Object?> invoke(String method, [Object? arguments]) =>
      _methods.invokeMethod<Object?>(method, arguments);

  @override
  Stream<Object?> get events => _events.receiveBroadcastStream();
}
