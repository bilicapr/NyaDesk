import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../native/nya_app.dart';

/// Keeps the host session alive when BACK arrives while this phone is sharing.
///
/// A remote BACK is `GLOBAL_ACTION_BACK`, which normally finishes the activity
/// when NyaDesk itself is in front. Finishing unbinds the accessibility service
/// and silently kills all further remote input, so instead we move the task to
/// the background while sharing is active.
class HostBackGuard extends StatelessWidget {
  const HostBackGuard({super.key, required this.app, required this.child});

  final NyaApp app;
  final Widget child;

  static const _channel = MethodChannel('nyadesk/host');

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: app,
    builder: (context, _) {
      // A controller session owns the back gesture on its own route; never
      // steer it to the background just because this phone is also sharing.
      final guard = app.isSharing && !app.sessionActive;
      return PopScope(
        canPop: !guard,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop || !guard) return;
          unawaited(_moveToBackground());
        },
        child: child,
      );
    },
  );

  Future<void> _moveToBackground() async {
    try {
      await _channel.invokeMethod<void>('moveTaskToBack');
    } on MissingPluginException {
      // Non-Android host UI never reaches this path; stay put rather than finish.
    } on PlatformException catch (error) {
      debugPrint('HostBackGuard: moveTaskToBack failed: ${error.code}');
    }
  }
}
