import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nyadesk_ui/devices.dart';
import 'package:nyadesk_ui/strings.dart';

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
  NyaStrings get _strings => context.l10n;
  final _partner = TextEditingController();
  late final FavoriteStore _favorites;
  late final RecentStore _recentStore;
  String _connectStatus = '';
  bool _connectFailed = false;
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
      setState(() => _connectStatus = _strings.pick('Enter the peer device ID', '请输入对方的设备 ID', '請輸入對方的裝置 ID', '相手のデバイス ID を入力してください'));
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
      _connectStatus = savedCode.isEmpty
          ? _strings.pick('Connecting…', '正在连接…', '正在連線…', '接続しています…')
          : _strings.pick('Connecting directly with the saved code…', '正在用验证码直接连接…', '正在以驗證碼直接連線…', '保存済みのコードで直接接続しています…');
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
        _connectStatus = savedCode.isEmpty
            ? _strings.pick('Request sent, waiting for approval', '已发送连接请求，等待对方同意', '已送出連線要求，等待對方同意', '接続要求を送信しました。承認を待っています')
            : _strings.pick('Started with the saved code, waiting for the peer', '已验证码发起，等待对方建立通道', '已用驗證碼發起，等待對方建立通道', 'コードで開始しました。相手の準備を待っています');
        _recent = recent;
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _connectFailed = true;
        _connectStatus = _strings.pick('Connection failed: ', '连接失败：', '連線失敗：', '接続に失敗しました: ') +
            describeDaemonError(error);
      });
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
      _connectFailed = false;
      _connectStatus = wasSaved
          ? _strings.pick('Removed $id from favourites', '已取消收藏 $id', '已取消收藏 $id', 'お気に入りから $id を削除しました')
          : _strings.pick('Saved $id to favourites', '已收藏 $id', '已收藏 $id', 'お気に入りに $id を追加しました');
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
      setState(() => _connectStatus = _strings.pick('Set a custom code first', '请先填写自定义验证码', '請先填寫自訂驗證碼', '先にカスタムコードを設定してください'));
      widget.onOpenSettings?.call();
      return;
    }
    try {
      await widget.controller.updateSettings({'pairing_mode': mode});
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _connectFailed = true;
        _connectStatus = _strings.pick('Pairing mode was not applied: ', '验证方式未生效：', '驗證方式未生效：', 'ペアリング方式を適用できませんでした: ') +
            describeDaemonError(error);
      });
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
        setState(
          () {
            _connectFailed = true;
            _connectStatus = _strings.pick('Refreshing the code failed: ', '刷新验证码失败：', '重新整理驗證碼失敗：', 'コードの更新に失敗しました: ') +
                describeDaemonError(error);
          },
        );
      }
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final strings = NyaStrings(Localizations.localeOf(context));
    final directory = DeviceDirectory([
      for (final (index, id) in _recent.indexed)
        DeviceEntry(
          id: id,
          // RecentStore keeps newest-first IDs, not timestamps.
          lastUsed: _recent.length - index,
          favorite: _starred.contains(id),
          onPick: () => _partner.text = id,
          onStar: () => _star(id),
        ),
    ]);
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(28, 22, 28, 26),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(strings.text('remoteAssist'), style: context.nya.display),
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
          _Card(
            header: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(_strings.pick('Remote partner', '远控伙伴设备', '遠端控制夥伴裝置', 'リモートパートナー'), style: context.nya.cardTitle),
                const SizedBox(height: 6),
                Text(
                  context.l10n.pick('Start a remote session with another device’s ID and code', '通过其他设备的【设备ID】及【设备验证码】启动远程控制', '透過其他裝置的【裝置ID】與【裝置驗證碼】啟動遠端控制', '他のデバイスの【デバイス ID】と【検証コード】で遠隔操作を開始します'),
                  style: context.nya.label,
                ),
              ],
            ),
            child: AssistHome(
              strings: strings,
              target: _partner,
              directory: directory,
              label: _strings.pick('Partner device ID', '伙伴的设备ID', '夥伴的裝置ID', '相手のデバイス ID'),
              hint: _strings.pick('Enter the device ID', '请输入设备ID', '請輸入裝置ID', 'デバイス ID を入力'),
              idOnly: true,
              enabled: controller.online,
              busy: _busy,
              onConnect: _connect,
              onClearRecent: _clearRecent,
              feedback: _connectStatus.isEmpty
                  ? null
                  : Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        _connectStatus,
                        style: context.nya.label.copyWith(
                          color: _connectFailed
                              ? context.nya.danger
                              : context.nya.textSoft,
                        ),
                      ),
                    ),
            ),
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


  @override
  Widget build(BuildContext context) {
    final info = controller.deviceInfo;
    final code = '${info['code'] ?? info['pairing_code'] ?? ''}'.trim();
    final allow = info['allow_connections'] != false;
    final rawMode = '${info['pairing_mode'] ?? ''}'.trim();
    final t = context.l10n;
    final modes = <(String, String)>[
      ('temporary', t.pick('Temporary code only', '仅临时验证码', '僅臨時驗證碼', '一時コードのみ')),
      ('custom', t.pick('Fixed code only', '仅固定验证码', '僅固定驗證碼', '固定コードのみ')),
      ('both', t.pick('Temporary and fixed', '临时 + 固定验证码', '臨時 + 固定驗證碼', '一時 + 固定')),
    ];
    final mode = modes.any((item) => item.$1 == rawMode)
        ? rawMode
        : 'temporary';
    final hint = switch (mode) {
      'custom' => t.pick('Fixed code, editable in settings', '固定验证码，可在设置中修改', '固定驗證碼，可在設定中修改', '固定コード。設定で変更できます'),
      'both' => t.pick('The temporary code refreshes itself; the fixed code lives in settings', '临时验证码自动刷新，固定验证码在设置中管理', '臨時驗證碼會自動更新，固定驗證碼於設定中管理', '一時コードは自動更新、固定コードは設定で管理します'),
      _ => t.pick('A code is generated once the signalling server is connected', '连接信令服务器后自动生成验证码', '連線信令伺服器後自動產生驗證碼', 'シグナリングサーバー接続後にコードを生成します'),
    };
    return _Card(
      header: Row(
        children: [
          Text(context.l10n.pick('This device', '本设备', '本裝置', 'このデバイス'), style: context.nya.cardTitle),
          const Spacer(),
          Text(
            context.l10n.pick('Allow others to assist remotely', '允许他人远程协助', '允許他人遠端協助', '他のユーザーの遠隔支援を許可'),
            style: context.nya.body.copyWith(fontSize: 12.5),
          ),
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
                    Text(context.l10n.pick('This device ID', '本设备ID', '本裝置ID', 'このデバイスの ID'), style: context.nya.label),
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
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          context.l10n.pick('Pairing mode: ', '验证方式：', '驗證方式：', 'ペアリング方式: '),
                          style: context.nya.label,
                        ),
                        _InlineDropdown(
                          value: mode,
                          items: modes,
                          onChanged: onModeChanged,
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Text(
                          code.isEmpty ? context.l10n.pick('Fetching…', '获取中…', '取得中…', '取得しています…') : code,
                          style: context.nya.code.copyWith(fontSize: 18),
                        ),
                        const SizedBox(width: 6),
                        Tooltip(
                          message: context.l10n.pick('Refresh code', '刷新验证码', '重新整理驗證碼', 'コードを更新'),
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
                    tooltip: context.l10n.pick('Connection settings', '连接设置', '連線設定', '接続設定'),
                    onTap: onOpenSettings,
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton(
                    onPressed: () => _copyShare(context, controller.deviceId),
                    child: Text(context.l10n.pick('Copy and share', '复制并分享', '複製並分享', 'コピーして共有')),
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
      SnackBar(
        content: Text(
          context.l10n.pick('Device ID copied', '设备 ID 已复制', '裝置 ID 已複製', 'デバイス ID をコピーしました'),
        ),
        duration: const Duration(seconds: 2),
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
        icon: Icon(
          Icons.keyboard_arrow_down_rounded,
          size: 16,
          color: context.nya.textMuted,
        ),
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
  const _IconAction({required this.icon, required this.tooltip, this.onTap});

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
