import 'dart:async';

import 'package:flutter/gestures.dart';

/// Tracks input forwarded to one session, not globally pressed hardware keys.
final class SessionInput {
  SessionInput(this._send);

  final Future<void> Function(Map<String, dynamic>) _send;
  final _keys = <int>{};
  final _pointers = <int, int>{};
  static const _buttons = {
    kPrimaryMouseButton: 1,
    kSecondaryMouseButton: 2,
    kMiddleMouseButton: 3,
  };
  static const _step = 120.0;
  double _dx = 0;
  double _dy = 0;

  void key(int code, bool down) {
    if (code == 0) return;
    final changed = down ? _keys.add(code) : _keys.remove(code);
    if (changed) {
      unawaited(_send({'kind': 'key', 'code': code, 'down': down}));
    }
  }

  void pointerDown(int pointer, int buttons) => _update(pointer, buttons);

  // Flutter reports changes within a chord as moves, not new downs.
  void pointerMove(int pointer, int buttons) {
    if (_pointers.containsKey(pointer)) _update(pointer, buttons);
  }

  /// Both up and cancel end the pointer. Neither needs a button mask.
  void pointerUp(int pointer) => _update(pointer, null);

  int get _held => _pointers.values.fold<int>(0, (mask, value) => mask | value);

  void _update(int pointer, int? buttons) {
    if (_pointers[pointer] == buttons) return;
    // Multiple pointers may hold the same logical host button.
    final before = _held;
    if (buttons == null) {
      _pointers.remove(pointer);
    } else {
      _pointers[pointer] = buttons;
    }
    final after = _held;
    final changed = before ^ after;
    for (final entry in _buttons.entries) {
      if ((changed & entry.key) == 0) continue;
      unawaited(
        _send({
          'kind': 'mouse_button',
          'button': entry.value,
          'down': (after & entry.key) != 0,
        }),
      );
    }
  }

  /// Accepts raw Flutter scroll deltas. Keep signed remainders per axis.
  void wheel(double dx, double dy) {
    if (!dx.isFinite || !dy.isFinite) return;
    _dx -= dx;
    _dy -= dy;
    final x = _dx ~/ _step;
    final y = _dy ~/ _step;
    if (x == 0 && y == 0) return;
    _dx -= x * _step;
    _dy -= y * _step;
    unawaited(_send({'kind': 'wheel', 'dx': x, 'dy': y}));
  }

  /// Release before leaving a still-connected session, e.g. on focus loss.
  void releaseAll() {
    for (final pointer in _pointers.keys.toList()) {
      pointerUp(pointer);
    }
    for (final code in _keys.toList().reversed) {
      key(code, false);
    }
    reset();
  }

  /// Forget the previous session without sending releases to a new peer.
  void reset() {
    _keys.clear();
    _pointers.clear();
    _dx = _dy = 0;
  }
}
