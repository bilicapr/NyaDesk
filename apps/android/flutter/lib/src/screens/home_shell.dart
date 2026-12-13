import 'package:nyadesk_ui/navigation.dart';
import 'package:flutter/material.dart';
import '../native/nya_app.dart';

import 'device_screens.dart';
import 'settings_screen.dart';
import 'share_screen.dart';

class NyaHomeShell extends StatelessWidget {
  const NyaHomeShell({super.key, required this.app});
  final NyaApp app;
  @override
  Widget build(BuildContext context) => SharedHome(
    pushSettings: true,
    devices: (_, open) => DevicesPage(app: app, onAssist: () => open('assist')),
    share: app.isIOS
        ? null
        : (visible, _) => SharePage(app: app, isVisible: visible),
    assist: (_, open) =>
        AssistPage(app: app, onSettings: () => open('settings')),
    settings: (_, _) => SettingsPage(app: app),
    me: (_, open) => MePage(
      app: app,
      onDevices: () => open('devices'),
      onSettings: () => open('settings'),
    ),
  );
}
