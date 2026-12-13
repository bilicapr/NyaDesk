import 'package:flutter/material.dart';

import '../app/app_state.dart';
import '../app/theme.dart';
import '../data/favorites.dart';

/// "收藏设备" page: the saved-peer list, its add/edit dialog, and a one-click
/// connect that carries the saved code so the peer needs no approval prompt.
class FavoritesPage extends StatefulWidget {
  const FavoritesPage({super.key, required this.controller});

  final AppController controller;

  @override
  State<FavoritesPage> createState() => _FavoritesPageState();
}

class _FavoritesPageState extends State<FavoritesPage> {
  final _store = FavoriteStore();
  List<FavoriteDevice> _devices = const [];
  String _status = '';
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    final devices = await _store.load();
    if (!mounted) return;
    setState(() => _devices = devices);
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
    await _store.save(next);
    await _reload();
  }

  Future<void> _remove(FavoriteDevice device) async {
    await _store.save([
      for (final entry in _devices)
        if (entry.id != device.id) entry,
    ]);
    await _reload();
  }

  Future<void> _connect(FavoriteDevice device) async {
    setState(() {
      _busy = true;
      _status = '正在连接 ${device.id}…';
    });
    try {
      await widget.controller.connectTo(
        deviceId: device.id,
        mode: 'control',
        password: device.code,
        pairingCode: device.code,
      );
      if (!mounted) return;
      setState(() => _status = '已向 ${device.id} 发起连接');
    } on Object catch (error) {
      if (!mounted) return;
      setState(() => _status = '连接失败：${describeDaemonError(error)}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(28, 22, 28, 26),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text('收藏设备', style: context.nya.display),
              const Spacer(),
              OutlinedButton(
                onPressed: () => _edit(),
                child: const Text('添加收藏设备'),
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
                color: _status.startsWith('连接失败')
                    ? context.nya.danger
                    : context.nya.textSoft,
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
          Text('暂无收藏设备', style: context.nya.cardTitle),
          const SizedBox(height: 6),
          Text(
            '点击右上角「添加收藏设备」，或在「开始协助」的最近连接中点亮星标收藏',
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
                      ? '${device.id} · 未保存验证码'
                      : '${device.id} · 已保存验证码',
                  style: context.nya.label,
                ),
              ],
            ),
          ),
          OutlinedButton(
            onPressed: busy ? null : onConnect,
            child: const Text('连接'),
          ),
          const SizedBox(width: 8),
          PopupMenuButton<String>(
            tooltip: '更多操作',
            color: context.nya.surfaceRaised,
            onSelected: (value) {
              if (value == 'edit') onEdit();
              if (value == 'remove') onRemove();
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'edit', child: Text('编辑收藏设备')),
              PopupMenuItem(value: 'remove', child: Text('取消收藏')),
            ],
            child: Padding(
              padding: const EdgeInsets.all(6),
              child: Icon(Icons.more_horiz, size: 18, color: context.nya.textMuted),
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
      setState(() => _error = '请输入 9 位设备ID');
      return;
    }
    if (code.isNotEmpty && !isPairingCode(code)) {
      setState(() => _error = '设备验证码需要 6 位字母或数字');
      return;
    }
    Navigator.of(context).pop(
      FavoriteDevice(id: id, alias: _alias.text.trim(), code: code),
    );
  }

  @override
  Widget build(BuildContext context) {
    final editing = widget.device != null;
    return AlertDialog(
      backgroundColor: context.nya.surfaceRaised,
      title: Text(editing ? '编辑收藏设备' : '添加收藏设备', style: context.nya.cardTitle),
      content: SizedBox(
        width: 380,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('设备ID', style: context.nya.label),
            const SizedBox(height: 6),
            TextField(
              controller: _id,
              decoration: const InputDecoration(hintText: '请输入 9 位设备ID'),
              textCapitalization: TextCapitalization.characters,
            ),
            const SizedBox(height: 14),
            Text('备注名称（选填）', style: context.nya.label),
            const SizedBox(height: 6),
            TextField(
              controller: _alias,
              decoration: const InputDecoration(hintText: '留空则直接显示设备ID'),
            ),
            const SizedBox(height: 14),
            Text('设备验证码（选填，填写后可一键免确认直连）', style: context.nya.label),
            const SizedBox(height: 6),
            TextField(
              controller: _code,
              decoration: const InputDecoration(hintText: '6 位设备验证码（选填）'),
            ),
            if (_error != null) ...[
              const SizedBox(height: 10),
              Text(_error!,
                  style: context.nya.label.copyWith(color: context.nya.danger)),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: const Text('保存')),
      ],
    );
  }
}
