import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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
  bool _cancelling = false;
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
    try {
      final recent = await _recentStore.load();
      if (!mounted) return;
      setState(() => _recent = recent);
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _connectFailed = true;
        _connectStatus = _strings.pick('Could not read recent connections: ',
                '无法读取最近连接：', '無法讀取最近連線：', '最近の接続履歴を読み込めませんでした: ') +
            describeDaemonError(error);
      });
    }
  }

  Future<void> _reloadFavorites() async {
    try {
      final saved = await _favorites.load();
      if (!mounted) return;
      setState(() => _starred = {for (final device in saved) device.id});
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _connectFailed = true;
        _connectStatus = _strings.pick('Could not read favourites: ',
                '无法读取收藏设备：', '無法讀取收藏裝置：', 'お気に入りを読み込めませんでした: ') +
            describeDaemonError(error);
      });
    }
  }

  @override
  void dispose() {
    _partner.dispose();
    super.dispose();
  }

  Future<void> _connect() async {
    // One shared guard for both the button and the Enter key: while a request
    // is being started (or is still waiting for the host's approval) a second
    // submit must not open another session.
    if (_busy || _cancelling || widget.controller.awaitingOutboundApproval) {
      return;
    }
    final target = _partner.text.trim().toUpperCase();
    if (target.isEmpty) {
      setState(() {
        _connectFailed = false;
        _connectStatus = _strings.pick('Enter the peer device ID',
            '请输入对方的设备 ID', '請輸入對方的裝置 ID', '相手のデバイス ID を入力してください');
      });
      return;
    }
    // A saved favourite carries its code, which is what lets a connect skip the
    // remote approval prompt; devices the user never saved go the prompt route.
    var savedCode = '';
    try {
      for (final device in await _favorites.load()) {
        if (device.id == target) {
          savedCode = device.code.trim();
          break;
        }
      }
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _connectFailed = true;
        _connectStatus = _strings.pick('Could not read favourites: ',
                '无法读取收藏设备：', '無法讀取收藏裝置：', 'お気に入りを読み込めませんでした: ') +
            describeDaemonError(error);
      });
      return;
    }
    if (!mounted) return;
    setState(() {
      _busy = true;
      _connectFailed = false;
      _connectStatus = savedCode.isEmpty
          ? _strings.pick('Connecting…', '正在连接…', '正在連線…', '接続しています…')
          : _strings.pick('Connecting directly with the saved code…',
              '正在用验证码直接连接…', '正在以驗證碼直接連線…', '保存済みのコードで直接接続しています…');
    });
    try {
      final started = await widget.controller.connectTo(
        deviceId: target,
        mode: 'control',
        password: savedCode,
        pairingCode: savedCode,
      );
      if (!mounted) return;
      if (!started) {
        setState(() {
          _connectFailed = false;
          _connectStatus = _strings.pick('Connection cancelled', '已取消连接',
              '已取消連線', '接続をキャンセルしました');
        });
        return;
      }
      final waiting = savedCode.isEmpty
          ? _strings.pick(
              'Request sent, waiting for approval',
              '已发送连接请求，等待对方同意',
              '已送出連線要求，等待對方同意',
              '接続要求を送信しました。承認を待っています')
          : _strings.pick(
              'Started with the saved code, waiting for the peer',
              '已验证码发起，等待对方建立通道',
              '已用驗證碼發起，等待對方建立通道',
              'コードで開始しました。相手の準備を待っています');
      setState(() {
        _connectFailed = false;
        _connectStatus = waiting;
      });
      // The request is already on its way; a failure to remember it in the
      // local recent list must not be reported as a connection failure.
      try {
        final recent = await _recentStore.add(target);
        if (!mounted) return;
        setState(() => _recent = recent);
      } on Object catch (error) {
        if (!mounted) return;
        setState(() {
          _connectFailed = true;
          final reason = describeDaemonError(error);
          _connectStatus =
              '$waiting · ${_strings.pick('recent history was not saved: ', '最近连接记录未保存：', '最近連線記錄未儲存：', '最近の接続履歴を保存できませんでした: ')}$reason';
        });
      }
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _connectFailed = true;
        _connectStatus = _strings.pick('Connection failed: ', '连接失败：', '連線失敗：',
                '接続に失敗しました: ') +
            describeDaemonError(error);
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Real cancellation: asks the controller to close the pending request (or
  /// to close it as soon as the in-flight `session.connect` returns its id).
  Future<void> _cancel() async {
    if (_cancelling) return;
    setState(() => _cancelling = true);
    try {
      await widget.controller.cancelConnect();
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _connectFailed = true;
        _connectStatus = _strings.pick('Could not cancel the connection: ',
                '无法取消连接：', '無法取消連線：', '接続をキャンセルできませんでした: ') +
            describeDaemonError(error);
      });
    } finally {
      if (mounted) setState(() => _cancelling = false);
    }
  }

  /// Stars toggle: a starred device lands in 收藏设备, and the icon turns amber
  /// right away instead of only writing a status line.
  Future<void> _star(String id) async {
    try {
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
            ? _strings.pick('Removed $id from favourites', '已取消收藏 $id',
                '已取消收藏 $id', 'お気に入りから $id を削除しました')
            : _strings.pick('Saved $id to favourites', '已收藏 $id', '已收藏 $id',
                'お気に入りに $id を追加しました');
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _connectFailed = true;
        _connectStatus = _strings.pick('Could not update favourites: ',
                '无法更新收藏设备：', '無法更新收藏裝置：', 'お気に入りを更新できませんでした: ') +
            describeDaemonError(error);
      });
    }
  }

  Future<void> _clearRecent() async {
    try {
      await _recentStore.clear();
      if (!mounted) return;
      setState(() => _recent = const []);
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _connectFailed = true;
        _connectStatus = _strings.pick('Could not clear recent connections: ',
                '无法清除最近连接：', '無法清除最近連線：', '最近の接続履歴を消去できませんでした: ') +
            describeDaemonError(error);
      });
    }
  }

  /// Switches the pairing mode on the daemon. A mode that needs a custom code
  /// falls back to temporary codes while none exists, so send the user to the
  /// settings tab instead of writing a mode that silently does nothing.
  Future<void> _setPairingMode(String mode) async {
    final info = widget.controller.deviceInfo;
    // D36: device.info no longer echoes the custom code. Prefer the
    // non-secret `pairing_custom_code_set` flag and keep the legacy string as
    // a fallback for older daemons.
    final custom =
        info['pairing_custom_code_set'] == true ||
        '${info['pairing_custom_code'] ?? ''}'.trim().isNotEmpty;
    if (mode != 'temporary' && !custom) {
      setState(() {
        _connectFailed = false;
        _connectStatus = _strings.pick('Set a custom code first',
            '请先填写自定义验证码', '請先填寫自訂驗證碼', '先にカスタムコードを設定してください');
      });
      widget.onOpenSettings?.call();
      return;
    }
    try {
      await widget.controller.updateSettings({'pairing_mode': mode});
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _connectFailed = true;
        _connectStatus = _strings.pick('Pairing mode was not applied: ',
                '验证方式未生效：', '驗證方式未生效：', 'ペアリング方式を適用できませんでした: ') +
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
        setState(() {
          _connectFailed = true;
          _connectStatus = _strings.pick('Refreshing the code failed: ',
                  '刷新验证码失败：', '重新整理驗證碼失敗：', 'コードの更新に失敗しました: ') +
              describeDaemonError(error);
        });
      }
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  /// Persists the incoming-request switch through settings.update. The
  /// visible switch follows device.info only, so a rejected write leaves it
  /// on the previous value and the error is shown.
  Future<void> _setAllowConnections(bool value) async {
    try {
      await widget.controller.updateSettings({'allow_connections': value});
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _connectFailed = true;
        _connectStatus = _strings.pick('Could not update sharing: ',
                '无法更新共享设置：', '無法更新分享設定：', '共有設定を更新できませんでした: ') +
            describeDaemonError(error);
      });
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
          Text(_strings.text('remoteAssist'), style: context.nya.display),
          const SizedBox(height: 20),
          _ThisDeviceCard(
            controller: controller,
            onOpenSettings: widget.onOpenSettings,
            onModeChanged: (mode) => unawaited(_setPairingMode(mode)),
            onRefresh: () => unawaited(_refreshCode()),
            onAllowChanged: (value) => unawaited(_setAllowConnections(value)),
            refreshing: _refreshing,
            turns: _spinTurns.toDouble(),
          ),
          const SizedBox(height: 16),
          _PartnerCard(
            controller: controller,
            partner: _partner,
            busy: _busy,
            awaiting: controller.awaitingOutboundApproval,
            cancelling: _cancelling,
            status: _connectStatus,
            failed: _connectFailed,
            recent: _recent,
            starred: _starred,
            onConnect: _connect,
            onCancel: _cancel,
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
    required this.onAllowChanged,
    required this.refreshing,
    required this.turns,
    this.onOpenSettings,
  });

  final AppController controller;
  final ValueChanged<String> onModeChanged;
  final VoidCallback onRefresh;
  final ValueChanged<bool> onAllowChanged;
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
    // Built here, not as a static const: these labels follow the locale.
    final modes = <(String, String)>[
      ('temporary', t.pick('Temporary code only', '仅临时验证码', '僅臨時驗證碼', '一時コードのみ')),
      ('custom', t.pick('Fixed code only', '仅固定验证码', '僅固定驗證碼', '固定コードのみ')),
      (
        'both',
        t.pick('Temporary and fixed', '临时 + 固定验证码', '臨時 + 固定驗證碼', '一時 + 固定')
      ),
    ];
    final mode =
        modes.any((item) => item.$1 == rawMode) ? rawMode : 'temporary';
    final hint = switch (mode) {
      'custom' => t.pick('Fixed code, editable in settings', '固定验证码，可在设置中修改',
          '固定驗證碼，可在設定中修改', '固定コード。設定で変更できます'),
      'both' => t.pick(
          'The temporary code refreshes itself; the fixed code lives in settings',
          '临时验证码自动刷新，固定验证码在设置中管理',
          '臨時驗證碼會自動更新，固定驗證碼於設定中管理',
          '一時コードは自動更新、固定コードは設定で管理します'),
      _ => t.pick(
          'A code is generated once the signalling server is connected',
          '连接信令服务器后自动生成验证码',
          '連線信令伺服器後自動產生驗證碼',
          'シグナリングサーバー接続後にコードを生成します'),
    };
    return _Card(
      header: Row(
        children: [
          Text(t.pick('This device', '本设备', '本裝置', 'このデバイス'),
              style: context.nya.cardTitle),
          const Spacer(),
          Text(
            t.pick('Allow others to assist remotely', '允许他人远程协助',
                '允許他人遠端協助', '他のユーザーの遠隔支援を許可'),
            style: context.nya.body.copyWith(fontSize: 12.5),
          ),
          const SizedBox(width: 8),
          Transform.scale(
            scale: 0.82,
            child: Switch(
              value: allow,
              onChanged: onAllowChanged,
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
                    Text(t.pick('This device ID', '本设备ID', '本裝置ID', 'このデバイスの ID'),
                        style: context.nya.label),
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
                          t.pick('Pairing mode: ', '验证方式：', '驗證方式：',
                              'ペアリング方式: '),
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
                          code.isEmpty
                              ? t.pick('Fetching…', '获取中…', '取得中…',
                                  '取得しています…')
                              : code,
                          style: context.nya.code.copyWith(fontSize: 18),
                        ),
                        const SizedBox(width: 6),
                        Tooltip(
                          message: t.pick('Refresh code', '刷新验证码',
                              '重新整理驗證碼', 'コードを更新'),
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
                    tooltip: t.pick('Connection settings', '连接设置', '連線設定',
                        '接続設定'),
                    onTap: onOpenSettings,
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton(
                    onPressed: () => _copyShare(context, controller.deviceId),
                    child: Text(t.pick('Copy and share', '复制并分享', '複製並分享',
                        'コピーして共有')),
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
          context.l10n.pick('Device ID copied', '设备 ID 已复制', '裝置 ID 已複製',
              'デバイス ID をコピーしました'),
        ),
        duration: const Duration(seconds: 2),
      ),
    );
  }
}

class _PartnerCard extends StatelessWidget {
  const _PartnerCard({
    required this.controller,
    required this.partner,
    required this.busy,
    required this.awaiting,
    required this.cancelling,
    required this.status,
    required this.failed,
    required this.recent,
    required this.starred,
    required this.onConnect,
    required this.onCancel,
    required this.onStar,
    required this.onClearRecent,
  });

  final AppController controller;
  final TextEditingController partner;
  final bool busy;
  final bool awaiting;
  final bool cancelling;
  final String status;
  final bool failed;
  final List<String> recent;
  final Set<String> starred;
  final Future<void> Function() onConnect;
  final Future<void> Function() onCancel;
  final Future<void> Function(String id) onStar;
  final Future<void> Function() onClearRecent;

  @override
  Widget build(BuildContext context) {
    final t = context.l10n;
    // Cancel stays available for the whole pending phase: while the connect
    // RPC is in flight and while the request waits for the host's answer.
    final canCancel = busy || awaiting;
    return _Card(
      header: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(t.pick('Remote partner', '远控伙伴设备', '遠端控制夥伴裝置', 'リモートパートナー'),
              style: context.nya.cardTitle),
          const SizedBox(height: 6),
          Text(
            t.pick(
                'Start a remote session with another device’s ID and code',
                '通过其他设备的【设备ID】及【设备验证码】启动远程控制',
                '透過其他裝置的【裝置ID】與【裝置驗證碼】啟動遠端控制',
                '他のデバイスの【デバイス ID】と【検証コード】で遠隔操作を開始します'),
            style: context.nya.label,
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(t.pick('Partner device ID', '伙伴的设备ID', '夥伴的裝置ID', '相手のデバイス ID'),
              style: context.nya.label),
          const SizedBox(height: 10),
          Row(
            children: [
              SizedBox(
                width: 184,
                height: 34,
                child: TextField(
                  key: const Key('assist-partner-id'),
                  controller: partner,
                  textCapitalization: TextCapitalization.characters,
                  style: context.nya.body.copyWith(fontSize: 13),
                  decoration: InputDecoration(
                    hintText: t.pick('Enter the device ID', '请输入设备ID',
                        '請輸入裝置ID', 'デバイス ID を入力'),
                    isDense: true,
                    contentPadding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                  ),
                  onSubmitted: (_) {
                    if (!busy && !awaiting && !cancelling) onConnect();
                  },
                ),
              ),
              const SizedBox(width: 12),
              SizedBox(
                width: 130,
                height: 34,
                child: OutlinedButton(
                  key: const Key('assist-connect-button'),
                  onPressed: canCancel
                      ? (cancelling ? null : onCancel)
                      : (controller.online ? onConnect : null),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: (controller.online || canCancel)
                        ? context.nya.accent
                        : context.nya.textMuted,
                    side: BorderSide(
                        color: (controller.online || canCancel)
                            ? context.nya.accent.withValues(alpha: 0.55)
                            : context.nya.borderStrong),
                    minimumSize: const Size(130, 34),
                    padding: EdgeInsets.zero,
                  ),
                  child: Text(
                      canCancel
                          ? t.pick('Cancel', '取消', '取消', 'キャンセル')
                          : t.pick('Connect', '连接', '連線', '接続')),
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
                color: failed ? context.nya.danger : context.nya.textSoft,
              ),
            ),
          ],
          const SizedBox(height: 18),
          Divider(height: 1, color: context.nya.border),
          const SizedBox(height: 14),
          Row(
            children: [
              Text(t.pick('Recent connections', '最近连接', '最近連線', '最近の接続'),
                  style: context.nya.label),
              const Spacer(),
              TextButton(
                onPressed: recent.isEmpty ? null : onClearRecent,
                child: Text(t.pick('Clear history', '清除记录', '清除記錄', '履歴を消去')),
              ),
            ],
          ),
          const SizedBox(height: 4),
          if (recent.isEmpty)
            Text(t.pick('No recent connections', '暂无最近连接', '暫無最近連線', '最近の接続はありません'),
                style: context.nya.label)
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
              message: starred
                  ? context.l10n.pick('Remove from favourites', '取消收藏', '取消收藏',
                      'お気に入りから削除')
                  : context.l10n.pick('Save to favourites', '收藏此设备', '收藏此裝置',
                      'お気に入りに追加'),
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
