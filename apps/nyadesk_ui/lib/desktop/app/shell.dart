import 'package:flutter/material.dart';
import 'package:nyadesk_ui/navigation.dart';
import 'package:nyadesk_ui/strings.dart';

import '../data/ui_settings.dart';
import '../pages/assist_page.dart';
import '../pages/debug_log_page.dart';
import '../pages/favorites_page.dart';
import '../pages/session_page.dart';
import '../pages/settings_page.dart';
import '../widgets/title_bar.dart';
import '../win/shell_window.dart';
import 'app_state.dart';
import 'theme.dart';

/// Root layout for the desktop: the caption bar on top, the fixed navigation
/// column on the left and the active page filling the rest.
///
/// The column itself comes from the shared navigation module, so this file only
/// decides which pages exist and what they are called.
class DesktopShell extends StatefulWidget {
  const DesktopShell({
    super.key,
    required this.controller,
    required this.window,
    required this.prefs,
  });

  final AppController controller;
  final ShellWindow window;
  final DesktopPreferences prefs;

  @override
  State<DesktopShell> createState() => _DesktopShellState();
}

class _DesktopShellState extends State<DesktopShell> {
  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    return Scaffold(
      backgroundColor: context.nya.background,
      body: Stack(
        children: [
          Column(
            children: [
              ValueListenableBuilder<UiSettings>(
                valueListenable: widget.prefs,
                builder: (context, ui, _) =>
                    TitleBar(window: widget.window, closeAction: ui.closeAction),
              ),
              Expanded(
                child: AnimatedBuilder(
                  animation: controller,
                  builder: (context, _) => SharedHome(
                    style: NavigationStyle.sidebar,
                    assist: (_, open) => AssistPage(
                      controller: controller,
                      onOpenSettings: () => open('settings'),
                    ),
                    favorites: (_, _) => FavoritesPage(controller: controller),
                    session: controller.hasSession
                        ? (_, _) => SessionPage(
                            key: ValueKey(controller.sessionId),
                            controller: controller,
                            window: widget.window,
                          )
                        : null,
                    settings: (_, _) => SettingsPage(
                      controller: controller,
                      prefs: widget.prefs,
                    ),
                    logs: (_, open) => DebugLogPage(
                      controller: controller,
                      onBack: () => open('assist'),
                    ),
                    footer: SignalStatus(connected: controller.serverConnected),
                  ),
                ),
              ),
            ],
          ),
          // Incoming help requests are modal over every page: this is the only
          // place the desktop answers `session.accept` / `session.reject`.
          AnimatedBuilder(
            animation: controller,
            builder: (context, _) {
              final incoming = controller.incoming;
              if (incoming == null) return const SizedBox.shrink();
              final id = '${incoming['session_id'] ?? ''}';
              return Positioned.fill(
                child: IncomingApprovalBarrier(
                  key: ValueKey('incoming-$id'),
                  controller: controller,
                  incoming: incoming,
                ),
              );
            },
          ),
        ],
      ),
    );
  }
}

/// Modal barrier that asks the user to approve or refuse an incoming session.
///
/// It reads only the daemon's `session.incoming` fields (`from_name`,
/// `from_device_id`, `from_platform`, `from_public_ip`). Accepting always grants
/// `allow.view: true` (the daemon rejects anything else) and either grants or
/// withholds `allow.control`. While an RPC is in flight every button is locked;
/// a failure keeps the request visible and explains why.
class IncomingApprovalBarrier extends StatefulWidget {
  const IncomingApprovalBarrier({
    super.key,
    required this.controller,
    required this.incoming,
  });

  final AppController controller;
  final Map<String, dynamic> incoming;

  @override
  State<IncomingApprovalBarrier> createState() => _IncomingApprovalBarrierState();
}

class _IncomingApprovalBarrierState extends State<IncomingApprovalBarrier> {
  bool _busy = false;
  String? _error;

  String _text(String en, String zh, String tw, String ja) =>
      NyaStrings(Localizations.localeOf(context)).pick(en, zh, tw, ja);

  String? _field(String key) {
    final value = widget.incoming[key];
    if (value == null) return null;
    final text = '$value'.trim();
    return text.isEmpty ? null : text;
  }

  Future<void> _decide({required bool accept, bool allowControl = false}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (accept) {
        await widget.controller.accept(allowControl: allowControl);
      } else {
        await widget.controller.reject();
      }
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error =
            '${_text('Could not answer the request: ', '操作未完成：', '操作未完成：', 'リクエストに応答できませんでした: ')}${describeDaemonError(error)}';
      });
      return;
    }
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final incoming = widget.incoming;
    final name = _field('from_name');
    final deviceId = _field('from_device_id');
    final platform = _field('from_platform');
    final publicIp = _field('from_public_ip');
    final allowsControl = incoming['allow_control'] != false;
    final title = name ?? deviceId ?? _text('Unknown device', '未知设备', '未知裝置', '不明なデバイス');
    final details = [
      if (deviceId != null && deviceId != title)
        '${_text('Device ID', '设备 ID', '裝置 ID', 'デバイス ID')}: $deviceId',
      if (platform != null)
        '${_text('Platform', '平台', '平台', 'プラットフォーム')}: $platform',
      if (publicIp != null)
        '${_text('Address', '地址', '位址', 'アドレス')}: $publicIp',
    ];
    return ColoredBox(
      color: const Color(0x99000000),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Material(
            color: context.nya.surfaceRaised,
            elevation: 12,
            borderRadius: BorderRadius.circular(16),
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Icon(Icons.shield_outlined, size: 36, color: context.nya.accent),
                  const SizedBox(height: 12),
                  Text(
                    _text(
                      'Incoming remote assistance request',
                      '收到远程协助请求',
                      '收到遠端協助請求',
                      'リモートサポートのリクエスト',
                    ),
                    textAlign: TextAlign.center,
                    style: context.nya.title,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    title,
                    textAlign: TextAlign.center,
                    style: context.nya.body.copyWith(
                      color: context.nya.text,
                      fontWeight: FontWeight.w600,
                      fontSize: 16,
                    ),
                  ),
                  for (final line in details) ...[
                    const SizedBox(height: 4),
                    Text(
                      line,
                      textAlign: TextAlign.center,
                      style: context.nya.body.copyWith(color: context.nya.textMuted),
                    ),
                  ],
                  const SizedBox(height: 12),
                  Text(
                    allowsControl
                        ? _text(
                            'This device wants to view and, if you allow it, control your screen. Choose how much access to grant.',
                            '对方想要查看你的屏幕，并可在你允许后控制它。请选择授予的权限。',
                            '對方想要檢視你的螢幕，並可在你允許後控制它。請選擇授予的權限。',
                            '相手はこの画面の閲覧と、許可した場合の操作を求めています。付与する権限を選んでください。',
                          )
                        : _text(
                            'This device wants to view your screen. Remote control is disabled on this device.',
                            '对方想要查看你的屏幕。本机已关闭远程控制。',
                            '對方想要檢視你的螢幕。本機已關閉遠端控制。',
                            '相手はこの画面の閲覧を求めています。このデバイスでは遠隔操作が無効です。',
                          ),
                    textAlign: TextAlign.center,
                    style: context.nya.body.copyWith(color: context.nya.textMuted),
                  ),
                  if (_error != null) ...[
                    const SizedBox(height: 12),
                    Text(
                      _error!,
                      textAlign: TextAlign.center,
                      style: context.nya.body.copyWith(color: context.nya.danger),
                    ),
                  ],
                  const SizedBox(height: 20),
                  if (allowsControl) ...[
                    FilledButton.icon(
                      key: const Key('incoming-accept-control'),
                      onPressed: _busy
                          ? null
                          : () => _decide(accept: true, allowControl: true),
                      icon: const Icon(Icons.control_camera_outlined),
                      label: Text(
                        _text('Accept and allow control', '接受并允许控制', '接受並允許控制', '承認して操作を許可'),
                      ),
                    ),
                    const SizedBox(height: 10),
                  ],
                  FilledButton.tonalIcon(
                    key: const Key('incoming-accept-view'),
                    onPressed: _busy
                        ? null
                        : () => _decide(accept: true, allowControl: false),
                    icon: const Icon(Icons.visibility_outlined),
                    label: Text(
                      _text('Accept, view only', '接受，仅观看', '接受，僅觀看', '承認して閲覧のみ'),
                    ),
                  ),
                  const SizedBox(height: 10),
                  OutlinedButton.icon(
                    key: const Key('incoming-reject'),
                    onPressed: _busy ? null : () => _decide(accept: false),
                    icon: const Icon(Icons.close_rounded),
                    label: Text(_text('Reject', '拒绝', '拒絕', '拒否')),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
