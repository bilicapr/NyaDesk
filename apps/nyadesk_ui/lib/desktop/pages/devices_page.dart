import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nyadesk_ui/strings.dart';

import '../app/app_state.dart';
import '../app/theme.dart';

/// Landing page: what this machine is, whether the signal server is reachable,
/// and the pairing code another device can type in.
class DevicesPage extends StatelessWidget {
  const DevicesPage({
    super.key,
    required this.controller,
    required this.onConnect,
  });

  final AppController controller;
  final VoidCallback onConnect;

  @override
  Widget build(BuildContext context) {
    final strings = context.l10n;
    final info = controller.deviceInfo;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(28, 22, 28, 26),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(strings.text('devices'), style: context.nya.display),
                  const SizedBox(height: 6),
                  Text(
                    strings.pick(
                      'Local identity and signalling state. Pair to become discoverable.',
                      '本机身份与信令状态，配对后可被其他设备发现。',
                      '本機身分與信令狀態，配對後可供其他裝置探索。',
                      '端末の識別情報とシグナリング状態。ペアリングすると検出可能になります。',
                    ),
                    style: context.nya.body,
                  ),
                ],
              ),
              const Spacer(),
              GradientButton(
                label: strings.pick(
                  'Connect another device',
                  '连接其他设备',
                  '連線其他裝置',
                  '別のデバイスに接続',
                ),
                icon: Icons.link_rounded,
                onPressed: onConnect,
              ),
            ],
          ),
          const SizedBox(height: 24),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(flex: 3, child: _IdentityCard(controller: controller)),
              const SizedBox(width: 16),
              Expanded(
                flex: 2,
                child: _SignalCard(controller: controller, info: info),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(flex: 3, child: _ActivityCard(controller: controller)),
              const SizedBox(width: 16),
              Expanded(flex: 2, child: _QuickActions(controller: controller)),
            ],
          ),
        ],
      ),
    );
  }
}

class _IdentityCard extends StatelessWidget {
  const _IdentityCard({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final strings = context.l10n;
    final online = controller.online;
    return Panel(
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 46,
                height: 46,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(13),
                  gradient: const LinearGradient(
                    colors: [Color(0xFF1E3A6E), Color(0xFF12213C)],
                  ),
                  border: Border.all(color: context.nya.borderStrong),
                ),
                child: Icon(
                  Icons.computer_rounded,
                  color: context.nya.primary,
                  size: 22,
                ),
              ),
              const SizedBox(width: 14),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(controller.deviceName, style: context.nya.title),
                  const SizedBox(height: 2),
                  Text(
                    strings.pick(
                      'Windows · desktop',
                      'Windows · 桌面端',
                      'Windows · 桌面版',
                      'Windows · デスクトップ',
                    ),
                    style: context.nya.label.copyWith(letterSpacing: 0),
                  ),
                ],
              ),
              const Spacer(),
              StatusChip(
                label: online
                    ? strings.pick('Ready', '已就绪', '已就緒', '準備完了')
                    : strings.pick('Offline', '未连接', '未連線', '未接続'),
                color: online ? context.nya.accent : context.nya.danger,
                pulse: online,
              ),
            ],
          ),
          const SizedBox(height: 22),
          Text(strings.text('deviceId'), style: context.nya.label),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 12,
                  ),
                  decoration: BoxDecoration(
                    color: context.nya.background.withValues(alpha: 0.6),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: context.nya.border),
                  ),
                  child: SelectableText(
                    controller.deviceId,
                    style: context.nya.mono.copyWith(fontSize: 17),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              _IconAction(
                icon: Icons.copy_rounded,
                tooltip: strings.pick(
                  'Copy device ID',
                  '复制设备 ID',
                  '複製裝置 ID',
                  'デバイス ID をコピー',
                ),
                onTap: () {
                  Clipboard.setData(ClipboardData(text: controller.deviceId));
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        strings.pick(
                          'Device ID copied',
                          '设备 ID 已复制',
                          '裝置 ID 已複製',
                          'デバイス ID をコピーしました',
                        ),
                      ),
                      duration: const Duration(seconds: 2),
                      behavior: SnackBarBehavior.floating,
                    ),
                  );
                },
              ),
            ],
          ),
          const SizedBox(height: 18),
          Text(
            controller.lastError ??
                strings.pick(
                  'Daemon ready, waiting for a peer to connect.',
                  '守护进程已就绪，等待对方发起连接。',
                  '常駐程序已就緒，等待對方發起連線。',
                  'デーモンの準備ができました。相手からの接続を待っています。',
                ),
            style: context.nya.body.copyWith(
              color: controller.lastError != null
                  ? context.nya.warning
                  : context.nya.textMuted,
            ),
          ),
        ],
      ),
    );
  }
}

class _SignalCard extends StatelessWidget {
  const _SignalCard({required this.controller, required this.info});

  final AppController controller;
  final Map<String, dynamic> info;

  @override
  Widget build(BuildContext context) {
    final strings = context.l10n;
    final connected = controller.serverConnected;
    return Panel(
      padding: const EdgeInsets.all(22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.hub_rounded,
                size: 18,
                color: connected ? context.nya.accent : context.nya.textMuted,
              ),
              const SizedBox(width: 8),
              Text(
                strings.pick(
                  'Signalling service',
                  '信令服务',
                  '信令服務',
                  'シグナリングサービス',
                ),
                style: context.nya.title.copyWith(fontSize: 15),
              ),
            ],
          ),
          const SizedBox(height: 16),
          _KeyValue(
            label: strings.pick('Status', '状态', '狀態', '状態'),
            value: connected
                ? strings.pick('Connected', '已连接', '已連線', '接続済み')
                : strings.pick('Offline', '未连接', '未連線', '未接続'),
            tone: connected ? context.nya.accent : context.nya.danger,
          ),
          _KeyValue(
            label: strings.pick('Server', '服务器', '伺服器', 'サーバー'),
            value: '${info['server_url'] ?? '—'}',
            mono: true,
          ),
          _KeyValue(
            label: 'STUN',
            value: '${info['stun'] ?? '—'}',
            mono: true,
          ),
          _KeyValue(
            label: strings.pick('Version', '版本', '版本', 'バージョン'),
            value: controller.version,
          ),
          const SizedBox(height: 14),
          GhostButton(
            label: strings.pick(
              'Refresh status',
              '刷新状态',
              '重新整理狀態',
              '状態を更新',
            ),
            icon: Icons.refresh_rounded,
            onPressed: controller.refresh,
          ),
        ],
      ),
    );
  }
}

class _KeyValue extends StatelessWidget {
  const _KeyValue({
    required this.label,
    required this.value,
    this.mono = false,
    this.tone,
  });

  final String label;
  final String value;
  final bool mono;
  final Color? tone;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 58,
            child: Text(
              label,
              style: context.nya.label.copyWith(
                letterSpacing: 0,
                fontSize: 11.5,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style:
                  (mono
                          ? context.nya.mono.copyWith(fontSize: 12)
                          : context.nya.body)
                      .copyWith(color: tone ?? context.nya.text),
            ),
          ),
        ],
      ),
    );
  }
}

class _ActivityCard extends StatelessWidget {
  const _ActivityCard({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final strings = context.l10n;
    final entries = controller.log.take(8).toList();
    return Panel(
      padding: const EdgeInsets.all(22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                strings.pick('Activity', '活动', '活動', 'アクティビティ'),
                style: context.nya.title.copyWith(fontSize: 15),
              ),
              const Spacer(),
              Text(
                strings.pick(
                  '${controller.log.length} entries',
                  '${controller.log.length} 条',
                  '${controller.log.length} 筆',
                  '${controller.log.length} 件',
                ),
                style: context.nya.label.copyWith(letterSpacing: 0),
              ),
            ],
          ),
          const SizedBox(height: 14),
          if (entries.isEmpty)
            Text(
              strings.pick(
                'No activity yet.',
                '暂无活动记录。',
                '尚無活動記錄。',
                'アクティビティはまだありません。',
              ),
              style: context.nya.body,
            )
          else
            for (final entry in entries)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _clock(entry['at'] as DateTime),
                      style: context.nya.label.copyWith(
                        fontFamily: 'Consolas',
                        letterSpacing: 0,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        '${entry['message']}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: context.nya.body.copyWith(fontSize: 12.5),
                      ),
                    ),
                  ],
                ),
              ),
        ],
      ),
    );
  }

  static String _clock(DateTime at) =>
      '${at.hour.toString().padLeft(2, '0')}:${at.minute.toString().padLeft(2, '0')}:${at.second.toString().padLeft(2, '0')}';
}

class _QuickActions extends StatelessWidget {
  const _QuickActions({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final strings = context.l10n;
    final incoming = controller.incoming;
    return Panel(
      padding: const EdgeInsets.all(22),
      glow: incoming == null ? null : context.nya.accent,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            strings.pick('Quick actions', '快捷操作', '快速操作', 'クイック操作'),
            style: context.nya.title.copyWith(fontSize: 15),
          ),
          const SizedBox(height: 16),
          if (incoming != null) ...[
            StatusChip(
              label: strings.pick(
                'A device requests to connect',
                '有设备请求连接',
                '有裝置要求連線',
                'デバイスが接続を要求しています',
              ),
              color: context.nya.accent,
              pulse: true,
            ),
            const SizedBox(height: 12),
            Text(
              '${incoming['name'] ?? incoming['device_id'] ?? strings.pick('Unknown device', '未知设备', '未知裝置', '不明なデバイス')}',
              style: context.nya.title.copyWith(fontSize: 15),
            ),
            const SizedBox(height: 4),
            Text('${incoming['platform'] ?? ''}', style: context.nya.body),
            const SizedBox(height: 14),
            Row(
              children: [
                GradientButton(
                  label: strings.pick('Accept', '接受', '接受', '承諾'),
                  icon: Icons.check_rounded,
                  onPressed: controller.accept,
                  tone: context.nya.accent,
                ),
                const SizedBox(width: 10),
                GhostButton(
                  label: strings.pick('Decline', '拒绝', '拒絕', '拒否'),
                  icon: Icons.close_rounded,
                  onPressed: controller.reject,
                  tone: context.nya.danger,
                ),
              ],
            ),
          ] else ...[
            Text(
              strings.pick(
                'No pending connection requests.',
                '当前没有待处理的连接请求。',
                '目前沒有待處理的連線要求。',
                '保留中の接続要求はありません。',
              ),
              style: context.nya.body,
            ),
            const SizedBox(height: 14),
            GhostButton(
              label: strings.pick(
                'Reconnect daemon',
                '重新连接守护进程',
                '重新連線常駐程序',
                'デーモンに再接続',
              ),
              icon: Icons.restart_alt_rounded,
              onPressed: controller.start,
            ),
          ],
        ],
      ),
    );
  }
}

class _IconAction extends StatefulWidget {
  const _IconAction({
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  State<_IconAction> createState() => _IconActionState();
}

class _IconActionState extends State<_IconAction> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: widget.tooltip,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: Container(
            width: 42,
            height: 42,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              color: _hover
                  ? context.nya.surfaceHover
                  : context.nya.surfaceRaised,
              border: Border.all(color: context.nya.borderStrong),
            ),
            child: Icon(
              widget.icon,
              size: 17,
              color: _hover ? context.nya.text : context.nya.textSoft,
            ),
          ),
        ),
      ),
    );
  }
}
