import 'package:nyadesk_ui/navigation.dart';
import 'package:nyadesk_ui/strings.dart';
import '../data/ui_settings.dart';
import 'package:flutter/material.dart';

import '../pages/assist_page.dart';
import '../pages/debug_log_page.dart';
import '../pages/favorites_page.dart';
import '../pages/session_page.dart';
import '../pages/settings_page.dart';
import '../widgets/title_bar.dart';
import 'app_state.dart';
import '../win/shell_window.dart';
import 'theme.dart';

class AppShell extends StatelessWidget {
  const AppShell({
    super.key,
    required this.controller,
    required this.window,
    required this.prefs,
  });
  final AppController controller;
  final ShellWindow window;
  final DesktopPreferences prefs;
  @override
  Widget build(BuildContext context) => Material(
    child: Column(
      children: [
        TitleBar(window: window),
        Expanded(
          child: ListenableBuilder(
            listenable: controller,
            builder: (context, _) => SharedHome(
              assist: (_, open) => AssistPage(
                controller: controller,
                onOpenSettings: () => open('settings'),
              ),
              favorites: (_, _) => FavoritesPage(controller: controller),
              session: controller.hasSession
                  ? (_, _) => SessionPage(
                      key: ValueKey(controller.sessionId),
                      controller: controller,
                    )
                  : null,
              settings: (_, _) =>
                  SettingsPage(controller: controller, prefs: prefs),
              logs: (_, open) => DebugLogPage(
                controller: controller,
                onBack: () => open('assist'),
              ),
              footer: _SignalStatus(controller: controller),
            ),
          ),
        ),
      ],
    ),
  );
}

class _SignalStatus extends StatelessWidget {
  const _SignalStatus({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final connected = controller.serverConnected;
    final color = connected ? context.nya.accent : context.nya.textMuted;
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 0, 16, 10),
      child: Row(
        children: [
          Icon(Icons.wifi_rounded, size: 15, color: color),
          const SizedBox(width: 9),
          Flexible(
            child: Text(
              connected
                  ? context.l10n.pick('Signalling connected', '信令已连接', '信令已連線', 'シグナリング接続済み')
                  : context.l10n.pick('Signalling offline', '信令未连接', '信令未連線', 'シグナリング未接続'),
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: NyaText.family,
                fontFamilyFallback: NyaText.fallback,
                fontSize: 12.5,
                height: 1.2,
                color: color,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
