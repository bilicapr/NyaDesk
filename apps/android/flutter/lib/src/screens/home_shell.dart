import 'package:flutter/material.dart';
import '../native/nya_app.dart';
import '../strings.dart';
import 'device_screens.dart';
import 'settings_screen.dart';
import 'share_screen.dart';

enum _HomeTab { devices, share, assist, me }

class NyaHomeShell extends StatefulWidget {
  const NyaHomeShell({super.key, required this.app});
  final NyaApp app;
  @override
  State<NyaHomeShell> createState() => _NyaHomeShellState();
}

class _NyaHomeShellState extends State<NyaHomeShell> {
  _HomeTab tab = _HomeTab.assist;
  NyaApp get app => widget.app;

  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    void openSettings() => Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => Scaffold(body: SettingsPage(app: app)),
      ),
    );
    final tabs = <_HomeTab, (Widget, NavigationDestination)>{
      _HomeTab.devices: (
        DevicesPage(
          app: app,
          onAssist: () => setState(() => tab = _HomeTab.assist),
        ),
        NavigationDestination(
          icon: const Icon(Icons.devices_other_outlined),
          selectedIcon: const Icon(Icons.devices_other),
          label: t.text('devices'),
        ),
      ),
      if (!app.isIOS)
        _HomeTab.share: (
          SharePage(app: app, isVisible: tab == _HomeTab.share),
          NavigationDestination(
            icon: const Icon(Icons.cast_outlined),
            selectedIcon: const Icon(Icons.cast),
            label: t.text('share'),
          ),
        ),
      _HomeTab.assist: (
        AssistPage(app: app, onSettings: openSettings),
        NavigationDestination(
          icon: const Icon(Icons.support_agent_outlined),
          selectedIcon: const Icon(Icons.support_agent),
          label: t.text('assist'),
        ),
      ),
      _HomeTab.me: (
        MePage(
          app: app,
          onDevices: () => setState(() => tab = _HomeTab.devices),
          onSettings: openSettings,
        ),
        NavigationDestination(
          icon: const Icon(Icons.person_outline),
          selectedIcon: const Icon(Icons.person),
          label: t.text('me'),
        ),
      ),
    };
    final keys = tabs.keys.toList(growable: false);
    final selected = keys.indexOf(
      tabs.containsKey(tab) ? tab : _HomeTab.assist,
    );
    return Scaffold(
      body: IndexedStack(
        index: selected,
        children: [
          for (final entry in tabs.entries)
            KeyedSubtree(key: ValueKey(entry.key), child: entry.value.$1),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: selected,
        onDestinationSelected: (i) => setState(() => tab = keys[i]),
        destinations: [for (final entry in tabs.values) entry.$2],
      ),
    );
  }
}
