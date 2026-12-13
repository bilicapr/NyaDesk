import 'package:flutter/material.dart';
import 'package:nyadesk_ui/navigation.dart';

import '../native/nya_app.dart';
import 'device_screens.dart';
import 'settings_screen.dart';
import 'share_screen.dart';

/// Root layout for the phone: the platform's bottom bar over the active page.
///
/// Same shared chrome as the desktop column, rendered as tabs.
class NyaHomeShell extends StatelessWidget {
  const NyaHomeShell({super.key, required this.app});

  final NyaApp app;

  @override
  Widget build(BuildContext context) => SharedHome(
    style: NavigationStyle.tabs,
    pushSettings: true,
    devices: (_, open) => DevicesPage(app: app, onAssist: () => open('assist')),
    share: app.isIOS
        ? null
        : (visible, _) => SharePage(app: app, isVisible: visible),
    assist: (_, open) => AssistPage(app: app, onSettings: () => open('settings')),
    settings: (_, _) => SettingsPage(app: app),
    me: (_, open) => MePage(
      app: app,
      onDevices: () => open('devices'),
      onSettings: () => open('settings'),
    ),
  );
}
