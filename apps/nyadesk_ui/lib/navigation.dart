import 'package:flutter/material.dart';

import 'design.dart';
import 'strings.dart';

typedef PageFactory = Widget Function(bool visible, ValueChanged<String> open);

typedef Feature = ({String id, IconData icon, String label, PageFactory build});

/// Which chrome the host wants: the desktop keeps a permanent side column, the
/// phone uses the platform's bottom bar. Both live here so a page is written
/// once and neither shell has to know what it looks like.
enum NavigationStyle { sidebar, tabs }

String _local(NyaStrings t, String en, String hans, String hant, String ja) =>
    t.pick(en, hans, hant, ja);

// Every entry in the chrome comes from the host: the desktop passes the pages
// its column has always carried, the phone passes its four tabs. A new page in
// this package must never appear in a shell on its own.
/// The navigation column shared by every desktop-ish host.
///
/// Geometry is fixed on purpose: 208 dp column, 38 dp rows, 6 dp corners. The
/// layout is the one the interface shipped with, so restyling a page must not
/// drag the shell with it.
class NyaSidebar extends StatelessWidget {
  const NyaSidebar({
    super.key,
    required this.items,
    required this.selected,
    required this.onSelect,
    required this.group,
    this.footer,
    this.trailing = const [],
    this.width = 208,
  });

  final List<Feature> items;
  final String selected;
  final ValueChanged<String> onSelect;
  final String group;
  final List<Feature> trailing;
  final Widget? footer;
  final double width;

  @override
  Widget build(BuildContext context) {
    final nya = context.nya;
    return Container(
      width: width,
      decoration: BoxDecoration(
        color: nya.sidebar,
        border: Border(right: BorderSide(color: nya.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _Brand(),
          const SizedBox(height: 26),
          Padding(
            padding: const EdgeInsets.fromLTRB(23, 0, 16, 10),
            child: Text(
              group,
              style: TextStyle(
                fontFamily: NyaText.family,
                fontFamilyFallback: NyaText.fallback,
                fontSize: 11.5,
                height: 1.2,
                color: nya.textMuted,
              ),
            ),
          ),
          for (final item in items)
            SidebarItem(
              key: ValueKey('nav-${item.id}'),
              icon: item.icon,
              label: item.label,
              active: selected == item.id,
              onTap: () => onSelect(item.id),
            ),
          const Spacer(),
          ?footer,
          const SizedBox(height: 6),
          for (final item in trailing)
            SidebarItem(
              key: ValueKey('nav-${item.id}'),
              icon: item.icon,
              label: item.label,
              active: selected == item.id,
              onTap: () => onSelect(item.id),
            ),
          const SizedBox(height: 12),
        ],
      ),
    );
  }
}

class _Brand extends StatelessWidget {
  const _Brand();

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(23, 26, 16, 0),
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
  );
}

/// One row of [NyaSidebar]; public so a host can drop extra destinations in.
class SidebarItem extends StatefulWidget {
  const SidebarItem({
    super.key,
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
  State<SidebarItem> createState() => _SidebarItemState();
}

class _SidebarItemState extends State<SidebarItem> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final nya = context.nya;
    final active = widget.active;
    final color = active
        ? nya.text
        : (_hover ? nya.textSoft : nya.textMuted);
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
                  ? nya.selected
                  : (_hover ? nya.surfaceHover : Colors.transparent),
            ),
            child: Row(
              children: [
                Icon(widget.icon, size: 16, color: color),
                const SizedBox(width: 10),
                Flexible(
                  child: Text(
                    widget.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: NyaText.family,
                      fontFamilyFallback: NyaText.fallback,
                      fontSize: 13.5,
                      height: 1.2,
                      fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                      color: color,
                    ),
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

/// The signalling state that sits above the sidebar's bottom group.
class SignalStatus extends StatelessWidget {
  const SignalStatus({super.key, required this.connected});

  final bool connected;

  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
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
                  ? _local(
                      t,
                      'Signalling connected',
                      '信令已连接',
                      '信令已連線',
                      'シグナリング接続済み',
                    )
                  : _local(
                      t,
                      'Signalling offline',
                      '信令未连接',
                      '信令未連線',
                      'シグナリング未接続',
                    ),
              maxLines: 1,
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

class SharedHome extends StatefulWidget {
  const SharedHome({
    super.key,
    required this.assist,
    required this.settings,
    this.devices,
    this.share,
    this.me,
    this.favorites,
    this.session,
    this.logs,
    this.footer,
    this.extra = const [],
    this.style = NavigationStyle.sidebar,
    this.pushSettings = false,
  });

  final PageFactory assist, settings;
  final PageFactory? devices, share, me, favorites, session, logs;
  final Widget? footer;

  /// Extra registry entries appended after the host's own pages.
  final List<Feature> extra;

  final NavigationStyle style;
  final bool pushSettings;

  @override
  State<SharedHome> createState() => _SharedHomeState();
}

class _SharedHomeState extends State<SharedHome> {
  String current = 'assist';

  @override
  void didUpdateWidget(SharedHome old) {
    super.didUpdateWidget(old);
    if (old.session == null && widget.session != null) {
      current = 'session';
    }
    if ((current == 'session' && widget.session == null) ||
        (current == 'share' && widget.share == null)) {
      current = 'assist';
    }
  }

  void open(String id) {
    if (id == 'settings' && widget.pushSettings) {
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => Scaffold(body: widget.settings(true, open)),
        ),
      );
      return;
    }
    if (current != id) {
      setState(() => current = id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    final pages = <Feature>[
      if (widget.devices != null)
        (
          id: 'devices',
          icon: Icons.devices_other_outlined,
          label: t.text('devices'),
          build: widget.devices!,
        ),
      if (widget.share != null)
        (
          id: 'share',
          icon: Icons.cast_outlined,
          label: t.text('share'),
          build: widget.share!,
        ),
      (
        id: 'assist',
        icon: widget.style == NavigationStyle.sidebar
            ? Icons.link_rounded
            : Icons.support_agent_outlined,
        label: widget.style == NavigationStyle.sidebar
            ? _local(t, 'Start assist', '开始协助', '開始協助', 'アシストを開始')
            : t.text('assist'),
        build: widget.assist,
      ),
      if (widget.favorites != null)
        (
          id: 'favorites',
          icon: Icons.bookmark_border_rounded,
          label: _local(t, 'Favorites', '收藏设备', '收藏裝置', 'お気に入り'),
          build: widget.favorites!,
        ),
      if (widget.session != null)
        (
          id: 'session',
          icon: Icons.desktop_windows_outlined,
          label: _local(t, 'Session', '远程会话', '遠端工作階段', 'セッション'),
          build: widget.session!,
        ),
      if (widget.me != null)
        (
          id: 'me',
          icon: Icons.person_outline,
          label: t.text('me'),
          build: widget.me!,
        ),
      if (!widget.pushSettings)
        (
          id: 'settings',
          icon: Icons.settings_outlined,
          label: t.text('settings'),
          build: widget.settings,
        ),
      ...widget.extra,
    ];
    final active = pages.indexWhere((p) => p.id == current);

    if (widget.style == NavigationStyle.sidebar) {
      // The desktop keeps the trailing group (debug log, settings) below the
      // signalling line, exactly where the original column put it.
      final leading = [
        for (final page in pages)
          if (!const {'logs', 'settings'}.contains(page.id)) page,
      ];
      final trailing = [
        if (widget.logs != null)
          (
            id: 'logs',
            icon: Icons.bug_report_outlined,
            label: _local(t, 'Debug log', '调试日志', '偵錯記錄', 'デバッグログ'),
            build: widget.logs!,
          ),
        (
          id: 'settings',
          icon: Icons.settings_outlined,
          label: t.text('settings'),
          build: widget.settings,
        ),
      ];
      // The column renders two groups, so the lookup has to span both of them:
      // the trailing entries are real pages, not decoration.
      final entries = [...leading, ...trailing];
      final index = entries.indexWhere((p) => p.id == current);
      final selected = entries[index < 0
          ? entries.indexWhere((p) => p.id == 'assist')
          : index];
      return Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          NyaSidebar(
            items: leading,
            trailing: trailing,
            selected: current,
            onSelect: open,
            group: _local(t, 'Remote assist', '远程协助', '遠端協助', 'リモートアシスト'),
            footer: widget.footer,
          ),
          Expanded(
            child: KeyedSubtree(
              key: ValueKey(selected.id),
              child: selected.build(true, open),
            ),
          ),
        ],
      );
    }

    return Scaffold(
      body: IndexedStack(
        index: active < 0 ? pages.indexWhere((p) => p.id == 'assist') : active,
        children: [
          for (final page in pages)
            KeyedSubtree(
              key: ValueKey(page.id),
              child: TickerMode(
                enabled: page.id == current,
                child: page.build(page.id == current, open),
              ),
            ),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: active,
        onDestinationSelected: (i) => open(pages[i].id),
        destinations: [
          for (final page in pages)
            NavigationDestination(
              key: ValueKey('nav-${page.id}'),
              icon: Icon(page.icon),
              selectedIcon: Icon(_selectedIcon(page.icon)),
              label: page.label,
            ),
        ],
      ),
    );
  }

  static IconData _selectedIcon(IconData icon) => switch (icon) {
    Icons.devices_other_outlined => Icons.devices_other,
    Icons.cast_outlined => Icons.cast,
    Icons.support_agent_outlined => Icons.support_agent,
    Icons.person_outline => Icons.person,
    _ => icon,
  };
}
