import 'package:flutter/material.dart';
import 'strings.dart';

typedef PageFactory = Widget Function(bool visible, ValueChanged<String> open);
typedef Feature = ({String id, IconData icon, String label, PageFactory build});
String _local(NyaStrings t, String en, String cn, String tw, String ja) =>
    switch (t.language) {
      'zh-Hans' => cn,
      'zh-Hant' => tw,
      'ja' => ja,
      _ => en,
    };

// New portable pages belong here; neither shell has to know their IDs.
List<Feature> sharedTools(NyaStrings t) => [
  (
    id: 'display',
    icon: Icons.display_settings_outlined,
    label: _local(t, 'Display info', '显示信息', '顯示資訊', '表示情報'),
    build: (_, _) => const DisplayInfo(),
  ),
];

class DisplayInfo extends StatelessWidget {
  const DisplayInfo({super.key});
  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    final size = MediaQuery.sizeOf(context);
    final ratio = MediaQuery.devicePixelRatioOf(context);
    final dark = Theme.of(context).brightness == Brightness.dark;
    return SafeArea(
      child: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          Text(
            _local(t, 'Display info', '显示信息', '顯示資訊', '表示情報'),
            style: Theme.of(context).textTheme.headlineSmall,
          ),
          ListTile(
            title: Text(_local(t, 'Window size', '窗口尺寸', '視窗尺寸', 'ウィンドウサイズ')),
            subtitle: SelectableText(
              '${size.width.round()} × ${size.height.round()} dp',
            ),
          ),
          ListTile(
            title: Text(_local(t, 'Pixel ratio', '像素比', '像素比', 'ピクセル比')),
            subtitle: Text('${ratio.toStringAsFixed(2)}×'),
          ),
          ListTile(
            title: Text(t.text('theme')),
            subtitle: Text(t.text(dark ? 'dark' : 'light')),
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
    this.pushSettings = false,
  });
  final PageFactory assist, settings;
  final PageFactory? devices, share, me, favorites, session, logs;
  final Widget? footer;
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
        icon: Icons.support_agent_outlined,
        label: t.text('assist'),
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
      if (widget.logs != null)
        (
          id: 'logs',
          icon: Icons.bug_report_outlined,
          label: _local(t, 'Debug log', '调试日志', '偵錯記錄', 'デバッグログ'),
          build: widget.logs!,
        ),
      if (!widget.pushSettings)
        (
          id: 'settings',
          icon: Icons.settings_outlined,
          label: t.text('settings'),
          build: widget.settings,
        ),
      ...sharedTools(t),
    ];
    final index = pages.indexWhere((p) => p.id == current);
    final active = index < 0
        ? pages.indexWhere((p) => p.id == 'assist')
        : index;
    final selected = pages[active];
    return LayoutBuilder(
      builder: (context, box) {
        final wide = box.maxWidth >= 850;
        final overflow = pages.length > 5;
        final main = overflow ? pages.take(4).toList() : pages;
        final more = _local(t, 'More', '更多', '更多', 'その他');
        void choose(int i) async {
          if (i < main.length) {
            open(main[i].id);
            return;
          }
          final id = await showModalBottomSheet<String>(
            context: context,
            builder: (sheet) => SafeArea(
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final p in pages.skip(4))
                    ListTile(
                      leading: Icon(p.icon),
                      title: Text(p.label),
                      onTap: () => Navigator.pop(sheet, p.id),
                    ),
                ],
              ),
            ),
          );
          if (mounted && id != null) open(id);
        }

        return Scaffold(
          body: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                width: wide ? 208 : 0,
                child: wide
                    ? Material(
                        color: Theme.of(
                          context,
                        ).colorScheme.surfaceContainerLow,
                        child: SafeArea(
                          child: ListView(
                            padding: const EdgeInsets.all(8),
                            children: [
                              const ListTile(title: Text('NyaDesk')),
                              for (final p in pages)
                                ListTile(
                                  key: ValueKey('nav-${p.id}'),
                                  selected: current == p.id,
                                  selectedTileColor: Theme.of(
                                    context,
                                  ).colorScheme.secondaryContainer,
                                  leading: Icon(p.icon),
                                  title: Text(p.label),
                                  onTap: () => open(p.id),
                                ),
                              if (widget.footer != null) widget.footer!,
                            ],
                          ),
                        ),
                      )
                    : null,
              ),
              Expanded(
                child: widget.pushSettings
                    ? IndexedStack(
                        index: active,
                        children: [
                          for (final p in pages)
                            KeyedSubtree(
                              key: ValueKey(p.id),
                              child: TickerMode(
                                enabled: p.id == current,
                                child: p.build(p.id == current, open),
                              ),
                            ),
                        ],
                      )
                    : KeyedSubtree(
                        key: ValueKey(selected.id),
                        child: selected.build(true, open),
                      ),
              ),
            ],
          ),
          bottomNavigationBar: wide
              ? null
              : NavigationBar(
                  selectedIndex: active >= main.length ? main.length : active,
                  onDestinationSelected: choose,
                  destinations: [
                    for (final p in main)
                      NavigationDestination(
                        key: ValueKey('nav-${p.id}'),
                        icon: Icon(p.icon),
                        label: p.label,
                      ),
                    if (overflow)
                      NavigationDestination(
                        icon: const Icon(Icons.more_horiz),
                        label: more,
                      ),
                  ],
                ),
        );
      },
    );
  }
}
