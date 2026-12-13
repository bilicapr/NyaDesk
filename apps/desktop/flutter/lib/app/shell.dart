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

enum ShellTab { assist, favorites, session, settings, debugLog }

/// Root layout: a narrow navigation column on the left and the active page on
/// the right, matching the Qt shell it replaces.
class AppShell extends StatefulWidget {
  const AppShell({super.key, required this.controller, required this.window, required this.prefs});

  final AppController controller;
  final ShellWindow window;
  final DesktopPreferences prefs;

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  ShellTab _tab = ShellTab.assist;
  bool _hadSession = false;

  @override
  void initState() {
    super.initState();
    _hadSession = widget.controller.hasSession;
    widget.controller.addListener(_onController);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onController);
    super.dispose();
  }

  /// Opens the remote screen as soon as a session comes up, and falls back to
  /// the assist page once it ends.
  void _onController() {
    final hasSession = widget.controller.hasSession;
    if (hasSession == _hadSession) return;
    _hadSession = hasSession;
    if (!mounted) return;
    if (hasSession) {
      _select(ShellTab.session);
    } else if (_tab == ShellTab.session) {
      _select(ShellTab.assist);
    }
  }

  void _select(ShellTab tab) {
    if (!mounted) {
      _tab = tab;
      return;
    }
    setState(() => _tab = tab);
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.controller,
      builder: (context, _) {
        final controller = widget.controller;
        return Scaffold(
          backgroundColor: context.nya.background,
          body: Column(
            children: [
              TitleBar(window: widget.window),
              Expanded(
                child: Row(
                  // Stretch, not the Row default of centre: pages that are
                  // shorter than the window must still start at the top edge,
                  // or the settings header drifts down on the 画质/网络 tabs.
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _Sidebar(
                      tab: _tab,
                      onSelect: _select,
                      controller: controller,
                    ),
                    Expanded(child: _page(controller)),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _page(AppController controller) {
    return switch (_tab) {
      ShellTab.assist => AssistPage(
        controller: controller,
        onOpenSettings: () => _select(ShellTab.settings),
      ),
      ShellTab.favorites => FavoritesPage(controller: controller),
      ShellTab.session when controller.hasSession => SessionPage(
        key: ValueKey(controller.sessionId),
        controller: controller,
      ),
      ShellTab.session => const SizedBox.shrink(),
      ShellTab.settings => SettingsPage(controller: controller,prefs:widget.prefs),
      ShellTab.debugLog => DebugLogPage(
        controller: controller,
        onBack: () => _select(ShellTab.assist),
      ),
    };
  }
}

class _Sidebar extends StatelessWidget {
  const _Sidebar({
    required this.tab,
    required this.onSelect,
    required this.controller,
  });

  final ShellTab tab;
  final ValueChanged<ShellTab> onSelect;
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 208,
      decoration: BoxDecoration(
        color: context.nya.sidebar,
        border: Border(right: BorderSide(color: context.nya.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(23, 26, 16, 0),
            child: Text(
              'NyaDesk',
              style: TextStyle(
                fontFamily: NyaText.family,
                fontFamilyFallback: NyaText.fallback,
                fontSize: 21,
                height: 1.15,
                fontWeight: FontWeight.w700,
                letterSpacing: -0.4,
                color: context.nya.primary,
              ),
            ),
          ),
          const SizedBox(height: 26),
          Padding(
            padding: EdgeInsets.fromLTRB(23, 0, 16, 10),
            child: Text(
              '远程协助',
              style: TextStyle(
                fontFamily: NyaText.family,
                fontFamilyFallback: NyaText.fallback,
                fontSize: 11.5,
                height: 1.2,
                color: context.nya.textMuted,
              ),
            ),
          ),
          _SidebarItem(
            icon: Icons.link_rounded,
            label: '开始协助',
            active: tab == ShellTab.assist,
            onTap: () => onSelect(ShellTab.assist),
          ),
          _SidebarItem(
            icon: Icons.bookmark_border_rounded,
            label: '收藏设备',
            active: tab == ShellTab.favorites,
            onTap: () => onSelect(ShellTab.favorites),
          ),
          if (controller.hasSession)
            _SidebarItem(
              icon: Icons.desktop_windows_outlined,
              label: '远程会话',
              active: tab == ShellTab.session,
              onTap: () => onSelect(ShellTab.session),
            ),
          const Spacer(),
          _SignalStatus(controller: controller),
          const SizedBox(height: 6),
          _SidebarItem(
            icon: Icons.bug_report_outlined,
            label: '调试日志',
            active: tab == ShellTab.debugLog,
            onTap: () => onSelect(ShellTab.debugLog),
          ),
          _SidebarItem(
            icon: Icons.settings_outlined,
            label: '设置',
            active: tab == ShellTab.settings,
            onTap: () => onSelect(ShellTab.settings),
          ),
          const SizedBox(height: 12),
        ],
      ),
    );
  }
}

class _SidebarItem extends StatefulWidget {
  const _SidebarItem({
    required this.icon,
    required this.label,
    required this.active,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  State<_SidebarItem> createState() => _SidebarItemState();
}

class _SidebarItemState extends State<_SidebarItem> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final active = widget.active;
    final color = active
        ? context.nya.text
        : (_hover ? context.nya.textSoft : context.nya.textMuted);
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 1, 14, 1),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          behavior: HitTestBehavior.opaque,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            height: 38,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(6),
              color: active
                  ? context.nya.selected
                  : (_hover ? context.nya.surfaceHover : Colors.transparent),
            ),
            child: Row(
              children: [
                Icon(widget.icon, size: 16, color: color),
                const SizedBox(width: 10),
                Text(
                  widget.label,
                  style: TextStyle(
                    fontFamily: NyaText.family,
                    fontFamilyFallback: NyaText.fallback,
                    fontSize: 13.5,
                    height: 1.2,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                    color: color,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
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
          Text(
            connected ? '信令已连接' : '信令未连接',
            style: TextStyle(
              fontFamily: NyaText.family,
              fontFamilyFallback: NyaText.fallback,
              fontSize: 12.5,
              height: 1.2,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}
