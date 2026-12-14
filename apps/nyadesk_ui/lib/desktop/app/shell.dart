import 'package:flutter/material.dart';
import 'package:nyadesk_ui/navigation.dart';

import '../data/ui_settings.dart';
import '../pages/assist_page.dart';
import '../pages/debug_log_page.dart';
import '../pages/favorites_page.dart';
import '../pages/session_page.dart';
import '../pages/settings_page.dart';
import '../widgets/title_bar.dart';
import '../win/shell_window.dart';
import 'app_state.dart';
import 'theme.dart';

/// Root layout for the desktop: the caption bar on top, the fixed navigation
/// column on the left and the active page filling the rest.
///
/// The column itself comes from the shared navigation module, so this file only
/// decides which pages exist and what they are called.
class DesktopShell extends StatefulWidget {
  const DesktopShell({
    super.key,
    required this.controller,
    required this.window,
    required this.prefs,
  });

  final AppController controller;
  final ShellWindow window;
  final DesktopPreferences prefs;

  @override
  State<DesktopShell> createState() => _DesktopShellState();
}

class _DesktopShellState extends State<DesktopShell> {
  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    return Scaffold(
      backgroundColor: context.nya.background,
      body: Column(
        children: [
          ValueListenableBuilder<UiSettings>(
            valueListenable: widget.prefs,
            builder: (context, ui, _) =>
                TitleBar(window: widget.window, closeAction: ui.closeAction),
          ),
          Expanded(
            child: AnimatedBuilder(
              animation: controller,
              builder: (context, _) => SharedHome(
                style: NavigationStyle.sidebar,
                assist: (_, open) => AssistPage(
                  controller: controller,
                  onOpenSettings: () => open('settings'),
                ),
                favorites: (_, _) => FavoritesPage(controller: controller),
                session: controller.hasSession
                    ? (_, _) => SessionPage(
                        key: ValueKey(controller.sessionId),
                        controller: controller,
                        window: widget.window,
                      )
                    : null,
                settings: (_, _) =>
                    SettingsPage(controller: controller, prefs: widget.prefs),
                logs: (_, open) => DebugLogPage(
                  controller: controller,
                  onBack: () => open('assist'),
                ),
                footer: SignalStatus(connected: controller.serverConnected),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
