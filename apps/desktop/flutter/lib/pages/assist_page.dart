
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app/app_state.dart';
import '../app/theme.dart';
import '../data/favorites.dart';

/// "开始协助" page: this machine's identity, its pairing code, and the field to
/// dial a partner by device ID — the same two cards the Qt shell shows.
class AssistPage extends StatefulWidget {
  const AssistPage({
    super.key,
    required this.controller,
    this.onOpenSettings,
    this.favorites,
    this.recent,
  });

  final AppController controller;
  final VoidCallback? onOpenSettings;

  /// Overridable so widget tests never touch the real user data files.
  final FavoriteStore? favorites;
  final RecentStore? recent;

  @override
  State<AssistPage> createState() => _AssistPageState();
}

class _AssistPageState extends State<AssistPage> {
  final _partner = TextEditingController();
  late final FavoriteStore _favorites;
  late final RecentStore _recentStore;
  String _connectStatus = '';
  bool _busy = false;
  bool _refreshing = false;
  int _spinTurns = 0;
  List<String> _recent = const [];
  Set<String> _starred = const {};

  @override
  void initState() {
    super.initState();
    _favorites = widget.favorites ?? FavoriteStore();
    _recentStore = widget.recent ?? RecentStore();
    unawaited(_reloadRecent());
    unawaited(_reloadFavorites());
  }

  Future<void> _reloadRecent() async {
    final recent = await _recentStore.load();
    if (!mounted) return;
    setState(() => _recent = recent);
  }

  Future<void> _reloadFavorites() async {
    final saved = await _favorites.load();
    if (!mounted) return;
    setState(() => _starred = {for (final device in saved) device.id});
  }

  @override
  void dispose() {
    _partner.dispose();
    super.dispose();
  }

  Future<void> _connect() async {
    final target = _partner.text.trim().toUpperCase();
    if (target.isEmpty) {
      setState(() => _connectStatus = '请输入对方的设备 ID');
      return;
    }
    // A saved favourite carries its code, which is what lets a connect skip the
    // remote approval prompt; devices the user never saved go the prompt route.
    var savedCode = '';
    for (final device in await _favorites.load()) {
      if (device.id == target) {
        savedCode = device.code.trim();
        break;
      }
    }
    if (!mounted) return;
    setState(() {
      _busy = true;
      _connectStatus = savedCode.isEmpty ? '正在连接…' : '正在用验证码直接连接…';
    });
    try {
      await widget.controller.connectTo(
        deviceId: target,
        mode: 'control',
        password: savedCode,
        pairingCode: savedCode,
      );
      final recent = await _recentStore.add(target);
      if (!mounted) return;
      setState(() {
        _connectStatus =
            savedCode.isEmpty ? '已发送连接请求，等待对方同意' : '已验证码发起，等待对方建立通道';
        _recent = recent;
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() => _connectStatus = '连接失败：${describeDaemonError(error)}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Stars toggle: a starred device lands in 收藏设备, and the icon turns amber
  /// right away instead of only writing a status line.
  Future<void> _star(String id) async {
    final saved = await _favorites.load();
    final wasSaved = saved.any((device) => device.id == id);
    final next = wasSaved
        ? [
            for (final device in saved)
              if (device.id != id) device,
          ]
        : [...saved, FavoriteDevice(id: id)];
    await _favorites.save(next);
    if (!mounted) return;
    setState(() {
      _starred = {for (final device in next) device.id};
      _connectStatus = wasSaved ? '已取消收藏 $id' : '已收藏 $id';
    });
  }

  Future<void> _clearRecent() async {
    await _recentStore.clear();
    if (!mounted) return;
    setState(() => _recent = const []);
  }

  /// Switches the pairing mode on the daemon. A mode that needs a custom code
  /// falls back to temporary codes while none exists, so send the user to the
  /// settings tab instead of writing a mode that silently does nothing.
  Future<void> _setPairingMode(String mode) async {
    final custom =
        '${widget.controller.deviceInfo['pairing_custom_code'] ?? ''}'.trim();
    if (mode != 'temporary' && custom.isEmpty) {
      setState(() => _connectStatus = '请先填写自定义验证码');
      widget.onOpenSettings?.call();
      return;
    }
    try {
      await widget.controller.updateSettings({'pairing_mode': mode});
    } on Object catch (error) {
      if (!mounted) return;
      setState(() => _connectStatus = '验证方式未生效：${describeDaemonError(error)}');
    }
  }

  /// Spins the sync icon for one full turn, then asks the daemon for a fresh
  /// code — the rotation is what tells the user the click did something.
  Future<void> _refreshCode() async {
    if (_refreshing) return;
    setState(() {
      _refreshing = true;
      _spinTurns += 1;
    });
    try {
      await widget.controller.refreshPairing();
    } on Object catch (error) {
      if (mounted) {
        setState(() => _connectStatus = '刷新验证码失败：${describeDaemonError(error)}');
      }
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(28, 22, 28, 26),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('远程协助', style: context.nya.display),
          const SizedBox(height: 20),
          _ThisDeviceCard(
            controller: controller,
            onOpenSettings: widget.onOpenSettings,
            onModeChanged: (mode) => unawaited(_setPairingMode(mode)),
            onRefresh: () => unawaited(_refreshCode()),
            refreshing: _refreshing,
            turns: _spinTurns.toDouble(),
          ),
          const SizedBox(height: 16),
          _PartnerCard(
            controller: controller,
            partner: _partner,
            busy: _busy,
            status: _connectStatus,
            recent: _recent,
            starred: _starred,
            onConnect: _connect,
            onStar: _star,
            onClearRecent: _clearRecent,
          ),
        ],
      ),
    );
  }
}

class _ThisDeviceCard extends StatelessWidget {
  const _ThisDeviceCard({
    required this.controller,
    required this.onModeChanged,
    required this.onRefresh,
    required this.refreshing,
    required this.turns,
    this.onOpenSettings,
  });

  final AppController controller;
  final ValueChanged<String> onModeChanged;
  final VoidCallback onRefresh;
  final bool refreshing;
  final double turns;
  final VoidCallback? onOpenSettings;

  static const List<(String, String)> _modes = [
    ('temporary', '仅临时验证码'),
    ('custom', '仅固定验证码'),
    ('both', '临时 + 固定验证码'),
  ];

  @override
  Widget build(BuildContext context) {
    final info = controller.deviceInfo;
    final code = '${info['code'] ?? info['pairing_code'] ?? ''}'.trim();
    final allow = info['allow_connections'] != false;
    final rawMode = '${info['pairing_mode'] ?? ''}'.trim();
    final mode =
        _modes.any((item) => item.$1 == rawMode) ? rawMode : 'temporary';
    final hint = switch (mode) {
      'custom' => '固定验证码，可在设置中修改',
      'both' => '临时验证码自动刷新，固定验证码在设置中管理',
      _ => '连接信令服务器后自动生成验证码',
    };
    return _Card(
      header: Row(
        children: [
          Text('本设备', style: context.nya.cardTitle),
          const Spacer(),
          Text('允许他人远程协助', style: context.nya.body.copyWith(fontSize: 12.5)),
          const SizedBox(width: 8),
          Transform.scale(
            scale: 0.82,
            child: Switch(
              value: allow,
              onChanged: (value) =>
                  controller.setLocalFlag('allow_connections', value),
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                flex: 5,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('本设备ID', style: context.nya.label),
                    const SizedBox(height: 10),
                    SelectableText(
                      controller.deviceId,
                      style: context.nya.code.copyWith(fontSize: 22),
                    ),
                  ],
                ),
              ),
              Expanded(
                flex: 6,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text('验证方式：', style: context.nya.label),
                        const SizedBox(width: 6),
                        _InlineDropdown(
                          value: mode,
                          items: _modes,
                          onChanged: onModeChanged,
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Text(
                          code.isEmpty ? '获取中…' : code,
                          style: context.nya.code.copyWith(fontSize: 18),
                        ),
                        const SizedBox(width: 6),
                        Tooltip(
                          message: '刷新验证码',
                          child: IconButton(
                            onPressed: refreshing ? null : onRefresh,
                            iconSize: 16,
                            visualDensity: VisualDensity.compact,
                            color: context.nya.textMuted,
                            icon: AnimatedRotation(
                              turns: turns,
                              duration: const Duration(milliseconds: 700),
                              curve: Curves.easeInOut,
                              child: const Icon(Icons.sync_rounded, size: 16),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(hint, style: context.nya.label),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Column(
                children: [
                  _IconAction(
                    icon: Icons.settings_outlined,
                    tooltip: '连接设置',
                    onTap: onOpenSettings,
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton(
                    onPressed: () => _copyShare(context, controller.deviceId),
                    child: const Text('复制并分享'),
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }

  void _copyShare(BuildContext context, String deviceId) {
    Clipboard.setData(ClipboardData(text: deviceId));
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      const SnackBar(content: Text('设备 ID 已复制'), duration: Duration(seconds: 2)),
    );
  }
}

class _PartnerCard extends StatelessWidget {
  const _PartnerCard({
    required this.controller,
    required this.partner,
    required this.busy,
    required this.status,
    required this.recent,
    required this.starred,
    required this.onConnect,
    required this.onStar,
    required this.onClearRecent,
  });

  final AppController controller;
  final TextEditingController partner;
  final bool busy;
  final String status;
  final List<String> recent;
  final Set<String> starred;
  final Future<void> Function() onConnect;
  final Future<void> Function(String id) onStar;
  final Future<void> Function() onClearRecent;

  @override
  Widget build(BuildContext context) {
    return _Card(
      header: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('远控伙伴设备', style: context.nya.cardTitle),
          const SizedBox(height: 6),
          Text('通过其他设备的【设备ID】及【设备验证码】启动远程控制',
              style: context.nya.label),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('伙伴的设备ID', style: context.nya.label),
          const SizedBox(height: 10),
          Row(
            children: [
              SizedBox(
                width: 184,
                height: 34,
                child: TextField(
                  controller: partner,
                  textCapitalization: TextCapitalization.characters,
                  style: context.nya.body.copyWith(fontSize: 13),
                  decoration: const InputDecoration(
                    hintText: '请输入设备ID',
                    isDense: true,
                    contentPadding:
                        EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                  ),
                  onSubmitted: (_) => onConnect(),
                ),
              ),
              const SizedBox(width: 12),
              SizedBox(
                width: 130,
                height: 34,
                child: OutlinedButton(
                  onPressed: busy || !controller.online ? null : onConnect,
                  style: OutlinedButton.styleFrom(
                    foregroundColor:
                        controller.online ? context.nya.accent : context.nya.textMuted,
                    side: BorderSide(
                        color: controller.online
                            ? context.nya.accent.withValues(alpha: 0.55)
                            : context.nya.borderStrong),
                    minimumSize: const Size(130, 34),
                    padding: EdgeInsets.zero,
                  ),
                  child: Text(busy ? '取消' : '连接'),
                ),
              ),
              const Spacer(),
            ],
          ),
          if (status.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              status,
              style: context.nya.label.copyWith(
                color: status.startsWith('连接失败')
                    ? context.nya.danger
                    : context.nya.textSoft,
              ),
            ),
          ],
          const SizedBox(height: 18),
          Divider(height: 1, color: context.nya.border),
          const SizedBox(height: 14),
          Row(
            children: [
              Text('最近连接', style: context.nya.label),
              const Spacer(),
              TextButton(
                onPressed: recent.isEmpty ? null : onClearRecent,
                child: const Text('清除记录'),
              ),
            ],
          ),
          const SizedBox(height: 4),
          if (recent.isEmpty)
            Text('暂无最近连接', style: context.nya.label)
          else
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final id in recent)
                  _RecentChip(
                    label: id,
                    starred: starred.contains(id),
                    onStar: () => onStar(id),
                    onPick: () => partner.text = id,
                  ),
              ],
            ),
        ],
      ),
    );
  }
}

class _RecentChip extends StatelessWidget {
  const _RecentChip({
    required this.label,
    required this.starred,
    required this.onStar,
    required this.onPick,
  });

  final String label;
  final bool starred;
  final VoidCallback onStar;
  final VoidCallback onPick;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
      decoration: BoxDecoration(
        color: context.nya.surfaceHover,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: context.nya.border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            onTap: onStar,
            borderRadius: BorderRadius.circular(4),
            child: Tooltip(
              message: starred ? '取消收藏' : '收藏此设备',
              child: Padding(
                padding: const EdgeInsets.all(3),
                child: Icon(
                  starred ? Icons.star_rounded : Icons.star_border_rounded,
                  size: 14,
                  color: starred ? context.nya.warning : context.nya.textMuted,
                ),
              ),
            ),
          ),
          const SizedBox(width: 3),
          InkWell(
            onTap: onPick,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
              child: Text(label, style: context.nya.code.copyWith(fontSize: 12.5)),
            ),
          ),
          const SizedBox(width: 6),
        ],
      ),
    );
  }
}

/// A bordered block whose header is separated by a hairline, like the Qt
/// QGroupBox cards.
class _Card extends StatelessWidget {
  const _Card({required this.header, required this.child});

  final Widget header;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: context.nya.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: context.nya.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 14, 18, 14),
            child: header,
          ),
          Divider(height: 1, color: context.nya.border),
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 18, 18, 18),
            child: child,
          ),
        ],
      ),
    );
  }
}

class _InlineDropdown extends StatelessWidget {
  const _InlineDropdown({
    required this.value,
    required this.items,
    required this.onChanged,
  });

  final String value;
  final List<(String, String)> items;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    return DropdownButtonHideUnderline(
      child: DropdownButton<String>(
        value: value,
        isDense: true,
        dropdownColor: context.nya.surface,
        icon: Icon(Icons.keyboard_arrow_down_rounded,
            size: 16, color: context.nya.textMuted),
        style: context.nya.body.copyWith(fontSize: 12.5),
        items: [
          for (final (key, label) in items)
            DropdownMenuItem(value: key, child: Text(label)),
        ],
        onChanged: (next) {
          if (next != null) onChanged(next);
        },
      ),
    );
  }
}

class _IconAction extends StatelessWidget {
  const _IconAction({
    required this.icon,
    required this.tooltip,
    this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: IconButton(
        onPressed: onTap,
        iconSize: 16,
        visualDensity: VisualDensity.compact,
        color: context.nya.textMuted,
        icon: Icon(icon),
      ),
    );
  }
}
