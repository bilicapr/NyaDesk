import 'package:nyadesk_ui/nyadesk_ui.dart';
import 'data/ui_settings.dart';
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import 'app/app_state.dart';
import 'app/shell.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:nyadesk_ui/design.dart' show NyaTheme;
import 'package:nyadesk_ui/strings.dart';
import 'win/shell_window.dart';
import 'win/win32.dart';

/// Logical window size shared with the Qt shell it replaces.
const _kWindowWidth = 980;
const _kWindowHeight = 660;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  debugLog('shell start ${Platform.operatingSystem} ${Platform.version}');
  final window = await _attachWindow();
  debugLog('window ${window.runtimeType} valid=${window.isValid}');
  final controller = AppController(profile: _profileFromEnvironment());
  unawaited(controller.start());
  final prefs = await DesktopPreferences.load(UiSettingsStore());
  // Closing the window has to release the control pipe: the engine joins the
  // isolate that is blocked reading from it, so an open pipe keeps the process
  // alive for seconds after the window is gone.
  //
  // The close button only hides the window when the settings ask for the tray
  // and no session is running; a live session would be destroyed with the
  // hidden window, so it keeps the close semantics it always had.
  window.onClosing((forced) {
    if (!forced &&
        prefs.value.closeAction == 'tray' &&
        !controller.hasSession) {
      debugLog('window closing: hiding into the tray');
      window.hideToTray();
      return true;
    }
    debugLog('window closing: releasing daemon pipe');
    controller.releaseTransport();
    return false;
  });
  runApp(NyaDeskApp(prefs: prefs, controller: controller, window: window));
  // The window exists before the engine reports its monitor DPI, so the size is
  // applied again once Flutter knows the real device pixel ratio.
  WidgetsBinding.instance.addPostFrameCallback((_) {
    final dpr =
        WidgetsBinding.instance.platformDispatcher.views.first.devicePixelRatio;
    window.centreAndResize(
      _kWindowWidth,
      _kWindowHeight,
      devicePixelRatio: dpr,
    );
  });
}

String _profileFromEnvironment() {
  final fromEnv = Platform.environment['NYADESK_PROFILE'];
  if (fromEnv != null && fromEnv.trim().isNotEmpty) return fromEnv.trim();
  const baked = String.fromEnvironment('NYADESK_PROFILE', defaultValue: '');
  if (baked.isNotEmpty) return baked;
  return 'default';
}

/// The Win32 window exists before Dart runs, but FindWindow needs the runner to
/// have published its class name; retry briefly instead of racing it.
Future<ShellWindow> _attachWindow() async {
  if (!Platform.isWindows) return const NoopShellWindow();
  for (var attempt = 0; attempt < 20; attempt++) {
    final window = Win32Window.attach();
    if (window.isValid) {
      // The reference shell keeps the native frame; only the caption colour and
      // the corners are customised.
      window.useDarkMode();
      window.roundCorners();
      window.centreAndResize(_kWindowWidth, _kWindowHeight);
      return window;
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  return Win32Window.attach();
}

class NyaDeskApp extends StatelessWidget {
  const NyaDeskApp({
    super.key,
    required this.controller,
    required this.window,
    required this.prefs,
  });

  final AppController controller;
  final ShellWindow window;
  final DesktopPreferences prefs;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<UiSettings>(
      valueListenable: prefs,
      child: DesktopShell(controller: controller, window: window, prefs: prefs),
      builder: (context, ui, child) => MaterialApp(
        title: 'NyaDesk',
        debugShowCheckedModeBanner: false,
        locale: NyaStrings.localeFor(ui.language),
        localeListResolutionCallback: NyaStrings.resolveLocales,
        supportedLocales: NyaStrings.supported,
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        theme: NyaTheme.create(Brightness.light),
        darkTheme: NyaTheme.create(Brightness.dark),
        themeMode: appearanceMode(ui.appearance),
        home: child,
      ),
    );
  }
}
