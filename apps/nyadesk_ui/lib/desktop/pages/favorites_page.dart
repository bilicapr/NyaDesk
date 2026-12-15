import 'package:flutter/material.dart';
import 'package:nyadesk_ui/strings.dart';

import '../app/app_state.dart';
import '../app/theme.dart';
import '../data/favorites.dart';

/// "收藏设备" page: the saved-peer list, its add/edit dialog, and a one-click
/// connect that carries the saved code so the peer needs no approval prompt.
class FavoritesPage extends StatefulWidget {
  const FavoritesPage({super.key, required this.controller, this.store});

  final AppController controller;

  /// Overridable in tests; production uses the per-user favourites file.
  final FavoriteStore? store;

  @override
  State<FavoritesPage> createState() => _FavoritesPageState();
}

class _FavoritesPageState extends State<FavoritesPage> {
  late final FavoriteStore _store = widget.store ?? FavoriteStore();
  List<FavoriteDevice> _devices = const [];
  String _status = '';
  bool _failed = false;
  bool _busy = false;
  NyaStrings get _strings => context.l10n;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    try {
      final devices = await _store.load();
      if (!mounted) return;
      setState(() => _devices = devices);
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _failed = true;
        _status = _strings.pick('Could not read favourites: ',
                '无法读取收藏设备：', '無法讀取收藏裝置：', 'お気に入りを読み込めませんでした: ') +
            describeDaemonError(error);
      });
    }
  }

  Future<void> _edit([FavoriteDevice? device]) async {
    final result = await showDialog<FavoriteDevice>(
      context: context,
      builder: (_) => _FavoriteDialog(device: device),
    );
    if (result == null || !mounted) return;
    final next = [..._devices];
    final index = next.indexWhere((entry) => entry.id == result.id);
    if (index >= 0) {
      next[index] = result;
    } else {
      next.add(result);
    }
    try {
      await _store.save(next);
      await _reload();
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _failed = true;
        _status = _strings.pick('Could not save favourites: ',
                '无法保存收藏设备：', '無法儲存收藏裝置：', 'お気に入りを保存できませんでした: ') +
            describeDaemonError(error);
      });
    }
  }

  Future<void> _remove(FavoriteDevice device) async {
    try {
      await _store.save([
        for (final entry in _devices)
          if (entry.id != device.id) entry,
      ]);
      await _reload();
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _failed = true;
        _status = _strings.pick('Could not update favourites: ',
                '无法更新收藏设备：', '無法更新收藏裝置：', 'お気に入りを更新できませんでした: ') +
            describeDaemonError(error);
      });
    }
  }

  Future<void> _connect(FavoriteDevice device) async {
    setState(() {
      _busy = true;
      _failed = false;
      _status = _strings.pick(
        'Connecting to ${device.id}…',
        '正在连接 ${device.id}…',
        '正在連線 ${device.id}…',
        '${device.id} に接続しています…',
      );
    });
    try {
      await widget.controller.connectTo(
        deviceId: device.id,
        mode: 'control',
        password: device.code,
        pairingCode: device.code,
      );
      if (!mounted) return;
      setState(
        () => _status = _strings.pick(
          'Connection requested for ${device.id}',
          '已向 ${device.id} 发起连接',
          '已向 ${device.id} 發起連線',
          '${device.id} に接続を要求しました',
        ),
      );
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _failed = true;
        _status = _strings.pick(
          'Connection failed: ',
          '连接失败：',
          '連線失敗：',
          '接続に失敗しました: ',
        ) + describeDaemonError(error);
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final strings = context.l10n;
    return Padding(
      padding: const EdgeInsets.fromLTRB(28, 22, 28, 26),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(strings.text('favorites'), style: context.nya.display),
              const Spacer(),
              OutlinedButton(
                onPressed: () => _edit(),
                child: Text(strings.text('addFavorite')),
              ),
            ],
          ),
          const SizedBox(height: 20),
          Expanded(
            child: _devices.isEmpty
                ? _EmptyState()
                : ListView.separated(
                    itemCount: _devices.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 10),
                    itemBuilder: (_, index) => _FavoriteRow(
                      device: _devices[index],
                      busy: _busy,
                      onConnect: () => _connect(_devices[index]),
                      onEdit: () => _edit(_devices[index]),
                      onRemove: () => _remove(_devices[index]),
                    ),
                  ),
          ),
          if (_status.isNotEmpty) ...[
            const SizedBox(height: 10),
            Text(
              _status,
              style: context.nya.label.copyWith(
                color: _failed ? context.nya.danger : context.nya.textSoft,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return Container(
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: context.nya.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: context.nya.border),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.star_border, size: 34, color: context.nya.textMuted),
          const SizedBox(height: 12),
          Text(
            context.l10n.pick(
              'No favourite devices yet',
              '暂无收藏设备',
              '尚無收藏裝置',
              'お気に入りのデバイスはまだありません',
            ),
            style: context.nya.cardTitle,
          ),
          const SizedBox(height: 6),
          Text(
            context.l10n.pick(
              'Tap “Add favourite” in the top right, or star a recent connection under Assist',
              '点击右上角「添加收藏设备」，或在「开始协助」的最近连接中点亮星标收藏',
              '點擊右上角「新增收藏裝置」，或在「開始協助」的最近連線中點亮星號收藏',
              '右上の「お気に入りを追加」、またはアシストの最近の接続の星をタップします',
            ),
            style: context.nya.label,
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }
}

class _FavoriteRow extends StatelessWidget {
  const _FavoriteRow({
    required this.device,
    required this.busy,
    required this.onConnect,
    required this.onEdit,
    required this.onRemove,
  });

  final FavoriteDevice device;
  final bool busy;
  final VoidCallback onConnect;
  final VoidCallback onEdit;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final strings = context.l10n;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
      decoration: BoxDecoration(
        color: context.nya.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: context.nya.border),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(device.label, style: context.nya.body),
                const SizedBox(height: 4),
                Text(
                  device.code.isEmpty
                      ? strings.pick(
                          '${device.id} · no code saved',
                          '${device.id} · 未保存验证码',
                          '${device.id} · 未儲存驗證碼',
                          '${device.id} · コード未保存',
                        )
                      : strings.pick(
                          '${device.id} · code saved',
                          '${device.id} · 已保存验证码',
                          '${device.id} · 已儲存驗證碼',
                          '${device.id} · コード保存済み',
                        ),
                  style: context.nya.label,
                ),
              ],
            ),
          ),
          OutlinedButton(
            onPressed: busy ? null : onConnect,
            child: Text(strings.text('connect')),
          ),
          const SizedBox(width: 8),
          PopupMenuButton<String>(
            tooltip: strings.pick(
              'More actions',
              '更多操作',
              '更多操作',
              'その他の操作',
            ),
            color: context.nya.surfaceRaised,
            onSelected: (value) {
              if (value == 'edit') onEdit();
              if (value == 'remove') onRemove();
            },
            itemBuilder: (_) => [
              PopupMenuItem(
                value: 'edit',
                child: Text(
                  strings.pick(
                    'Edit favourite',
                    '编辑收藏设备',
                    '編輯收藏裝置',
                    'お気に入りを編集',
                  ),
                ),
              ),
              PopupMenuItem(
                value: 'remove',
                child: Text(
                  strings.pick(
                    'Remove favourite',
                    '取消收藏',
                    '取消收藏',
                    'お気に入りを削除',
                  ),
                ),
              ),
            ],
            child: Padding(
              padding: const EdgeInsets.all(6),
              child: Icon(
                Icons.more_horiz,
                size: 18,
                color: context.nya.textMuted,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _FavoriteDialog extends StatefulWidget {
  const _FavoriteDialog({this.device});

  final FavoriteDevice? device;

  @override
  State<_FavoriteDialog> createState() => _FavoriteDialogState();
}

class _FavoriteDialogState extends State<_FavoriteDialog> {
  late final _id = TextEditingController(text: widget.device?.id ?? '');
  late final _alias = TextEditingController(text: widget.device?.alias ?? '');
  late final _code = TextEditingController(text: widget.device?.code ?? '');
  String? _error;

  @override
  void dispose() {
    _id.dispose();
    _alias.dispose();
    _code.dispose();
    super.dispose();
  }

  void _submit() {
    final id = _id.text.trim().toUpperCase();
    final code = _code.text.trim();
    if (!isDeviceId(id)) {
      setState(
        () => _error = context.l10n.pick(
          'Enter the 9-character device ID',
          '请输入 9 位设备ID',
          '請輸入 9 位裝置ID',
          '9 桁のデバイス ID を入力してください',
        ),
      );
      return;
    }
    if (code.isNotEmpty && !isPairingCode(code)) {
      setState(
        () => _error = context.l10n.pick(
          'The code must be 6 letters or digits',
          '设备验证码需要 6 位字母或数字',
          '裝置驗證碼需為 6 位英數字',
          'コードは英数字 6 桁です',
        ),
      );
      return;
    }
    Navigator.of(context).pop(
      FavoriteDevice(id: id, alias: _alias.text.trim(), code: code),
    );
  }

  @override
  Widget build(BuildContext context) {
    final editing = widget.device != null;
    final strings = context.l10n;
    return AlertDialog(
      backgroundColor: context.nya.surfaceRaised,
      title: Text(
        editing
            ? strings.pick(
                'Edit favourite',
                '编辑收藏设备',
                '編輯收藏裝置',
                'お気に入りを編集',
              )
            : strings.pick(
                'Add favourite',
                '添加收藏设备',
                '新增收藏裝置',
                'お気に入りを追加',
              ),
        style: context.nya.cardTitle,
      ),
      content: SizedBox(
        width: 380,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              strings.pick('Device ID', '设备ID', '裝置ID', 'デバイス ID'),
              style: context.nya.label,
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _id,
              decoration: InputDecoration(
                hintText: strings.pick(
                  'Enter the 9-character device ID',
                  '请输入 9 位设备ID',
                  '請輸入 9 位裝置ID',
                  '9 桁のデバイス ID を入力',
                ),
              ),
              textCapitalization: TextCapitalization.characters,
            ),
            const SizedBox(height: 14),
            Text(
              strings.pick(
                'Note name (optional)',
                '备注名称（选填）',
                '備註名稱（選填）',
                'メモ名（任意）',
              ),
              style: context.nya.label,
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _alias,
              decoration: InputDecoration(
                hintText: strings.pick(
                  'Leave empty to show the device ID',
                  '留空则直接显示设备ID',
                  '留空則直接顯示裝置ID',
                  '空欄ならデバイス ID を表示',
                ),
              ),
            ),
            const SizedBox(height: 14),
            Text(
              strings.pick(
                'Device code (optional, enables one-tap connect)',
                '设备验证码（选填，填写后可一键免确认直连）',
                '裝置驗證碼（選填，填寫後可一鍵免確認直連）',
                'デバイスコード（任意・入力すると 1 タップ接続）',
              ),
              style: context.nya.label,
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _code,
              decoration: InputDecoration(
                hintText: strings.pick(
                  '6-character device code (optional)',
                  '6 位设备验证码（选填）',
                  '6 位裝置驗證碼（選填）',
                  'デバイスコード 6 桁（任意）',
                ),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 10),
              Text(
                _error!,
                style: context.nya.label.copyWith(color: context.nya.danger),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(strings.pick('Cancel', '取消', '取消', 'キャンセル')),
        ),
        FilledButton(
          onPressed: _submit,
          child: Text(strings.pick('Save', '保存', '儲存', '保存')),
        ),
      ],
    );
  }
}
