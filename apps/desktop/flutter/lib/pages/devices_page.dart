import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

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
                  Text('设备', style: context.nya.display),
                  const SizedBox(height: 6),
                  Text(
                    '本机身份与信令状态，配对后可被其他设备发现。',
                    style: context.nya.body,
                  ),
                ],
              ),
              const Spacer(),
              GradientButton(
                label: '连接其他设备',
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
              Expanded(flex: 2, child: _SignalCard(controller: controller, info: info)),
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
                child: Icon(Icons.computer_rounded,
                    color: context.nya.primary, size: 22),
              ),
              const SizedBox(width: 14),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(controller.deviceName, style: context.nya.title),
                  const SizedBox(height: 2),
                  Text('Windows · 桌面端',
                      style: context.nya.label.copyWith(letterSpacing: 0)),
                ],
              ),
              const Spacer(),
              StatusChip(
                label: online ? '已就绪' : '未连接',
                color: online ? context.nya.accent : context.nya.danger,
                pulse: online,
              ),
            ],
          ),
          const SizedBox(height: 22),
          Text('设备 ID', style: context.nya.label),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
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
                tooltip: '复制设备 ID',
                onTap: () {
                  Clipboard.setData(ClipboardData(text: controller.deviceId));
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('设备 ID 已复制'),
                      duration: Duration(seconds: 2),
                      behavior: SnackBarBehavior.floating,
                    ),
                  );
                },
              ),
            ],
          ),
          const SizedBox(height: 18),
          Text(controller.lastError ?? '守护进程已就绪，等待对方发起连接。',
              style: context.nya.body.copyWith(
                color: controller.lastError != null
                    ? context.nya.warning
                    : context.nya.textMuted,
              )),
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
    final connected = controller.serverConnected;
    return Panel(
      padding: const EdgeInsets.all(22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.hub_rounded,
                  size: 18,
                  color: connected ? context.nya.accent : context.nya.textMuted),
              const SizedBox(width: 8),
              Text('信令服务', style: context.nya.title.copyWith(fontSize: 15)),
            ],
          ),
          const SizedBox(height: 16),
          _KeyValue(
            label: '状态',
            value: connected ? '已连接' : '未连接',
            tone: connected ? context.nya.accent : context.nya.danger,
          ),
          _KeyValue(
            label: '服务器',
            value: '${info['server_url'] ?? '—'}',
            mono: true,
          ),
          _KeyValue(
            label: 'STUN',
            value: '${info['stun'] ?? '—'}',
            mono: true,
          ),
          _KeyValue(label: '版本', value: controller.version),
          const SizedBox(height: 14),
          GhostButton(
            label: '刷新状态',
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
            child: Text(label,
                style: context.nya.label.copyWith(letterSpacing: 0, fontSize: 11.5)),
          ),
          Expanded(
            child: Text(
              value,
              style: (mono ? context.nya.mono.copyWith(fontSize: 12) : context.nya.body)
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
    final entries = controller.log.take(8).toList();
    return Panel(
      padding: const EdgeInsets.all(22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text('活动', style: context.nya.title.copyWith(fontSize: 15)),
              const Spacer(),
              Text('${controller.log.length} 条',
                  style: context.nya.label.copyWith(letterSpacing: 0)),
            ],
          ),
          const SizedBox(height: 14),
          if (entries.isEmpty)
            Text('暂无活动记录。', style: context.nya.body)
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
                          fontFamily: 'Consolas', letterSpacing: 0),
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
    final incoming = controller.incoming;
    return Panel(
      padding: const EdgeInsets.all(22),
      glow: incoming == null ? null : context.nya.accent,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('快捷操作', style: context.nya.title.copyWith(fontSize: 15)),
          const SizedBox(height: 16),
          if (incoming != null) ...[
            StatusChip(label: '有设备请求连接', color: context.nya.accent, pulse: true),
            const SizedBox(height: 12),
            Text('${incoming['name'] ?? incoming['device_id'] ?? '未知设备'}',
                style: context.nya.title.copyWith(fontSize: 15)),
            const SizedBox(height: 4),
            Text('${incoming['platform'] ?? ''}', style: context.nya.body),
            const SizedBox(height: 14),
            Row(
              children: [
                GradientButton(
                  label: '接受',
                  icon: Icons.check_rounded,
                  onPressed: controller.accept,
                  tone: context.nya.accent,
                ),
                const SizedBox(width: 10),
                GhostButton(
                  label: '拒绝',
                  icon: Icons.close_rounded,
                  onPressed: controller.reject,
                  tone: context.nya.danger,
                ),
              ],
            ),
          ] else ...[
            Text('当前没有待处理的连接请求。', style: context.nya.body),
            const SizedBox(height: 14),
            GhostButton(
              label: '重新连接守护进程',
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
              color: _hover ? context.nya.surfaceHover : context.nya.surfaceRaised,
              border: Border.all(color: context.nya.borderStrong),
            ),
            child: Icon(widget.icon,
                size: 17,
                color: _hover ? context.nya.text : context.nya.textSoft),
          ),
        ),
      ),
    );
  }
}
