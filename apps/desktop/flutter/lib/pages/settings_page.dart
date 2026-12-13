import 'dart:async';

import 'package:flutter/material.dart';
import 'package:nyadesk_ui/settings.dart';
import 'package:nyadesk_ui/strings.dart';
import '../app/app_state.dart';
import '../app/theme.dart';
import '../data/favorites.dart' show isPairingCode;
import '../data/ui_settings.dart';

/// 设置: the four tabs the Qt dialog exposes (常规 / 安全 / 画质 / 网络).
///
/// Every control writes through immediately: daemon-owned values go to
/// settings.update (then are re-read from device.info), client-only values go
/// to [UiSettingsStore]. There is no save button to forget to press.
class SettingsPage extends StatefulWidget {
  const SettingsPage({
    super.key,
    required this.controller,
    required this.prefs,
  });

  final AppController controller;

  final DesktopPreferences prefs;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  NyaStrings get _strings => NyaStrings(Localizations.localeOf(context));
  UiSettings get _ui => widget.prefs.value;
  void _onUi() => setState(() {});

  // Daemon-owned mirrors, kept in step with device.info.
  String _resolution = 'auto';
  String _codec = 'h264';
  int _fps = 60;
  int _bitrateKbps = 8000;
  bool _allowRemote = true;
  bool _allowControl = true;
  bool _allowInsecureHttp = false;
  bool _preferPhysicalUdp = true;
  String _pairingMode = 'temporary';
  String _customCode = '';

  late final TextEditingController _server;
  late final TextEditingController _stun;
  final _serverFocus = FocusNode();
  final _stunFocus = FocusNode();
  Timer? _networkTimer;

  @override
  void initState() {
    super.initState();
    widget.prefs.addListener(_onUi);
    final info = widget.controller.deviceInfo;
    _server = TextEditingController(text: '${info['server_url'] ?? ''}');
    _stun = TextEditingController(text: _stunText(info['stun']));
    _syncFromDaemon(info);
    widget.controller.addListener(_onController);
  }

  @override
  void dispose() {
    widget.prefs.removeListener(_onUi);
    widget.controller.removeListener(_onController);
    _networkTimer?.cancel();
    _server.dispose();
    _stun.dispose();
    _serverFocus.dispose();
    _stunFocus.dispose();
    super.dispose();
  }

  void _onController() {
    if (!mounted) return;
    final info = widget.controller.deviceInfo;
    if (info.isEmpty) return;
    setState(() {
      _syncFromDaemon(info);
      // Text fields are only rewritten while the user is not typing in them.
      if (!_serverFocus.hasFocus) {
        _server.text = '${info['server_url'] ?? _server.text}';
      }
      if (!_stunFocus.hasFocus) _stun.text = _stunText(info['stun']);
    });
  }

  void _syncFromDaemon(Map<String, dynamic> info) {
    final resolution = info['resolution'];
    if (resolution is String && resolution.isNotEmpty) _resolution = resolution;
    final codec = info['codec'];
    if (codec is String && codec.isNotEmpty) _codec = codec;
    final fps = info['fps'];
    if (fps is num) _fps = fps.round();
    final bitrate = info['bitrate_kbps'];
    if (bitrate is num) _bitrateKbps = bitrate.round();
    _allowRemote = info['allow_connections'] != false;
    _allowControl = info['allow_control'] != false;
    _allowInsecureHttp = info['allow_insecure_http'] == true;
    _preferPhysicalUdp = info['prefer_physical_udp'] != false;
    final mode = info['pairing_mode'];
    _pairingMode = (mode is String && mode.isNotEmpty) ? mode : 'temporary';
    _customCode = '${info['pairing_custom_code'] ?? ''}'.trim();
  }

  static String _stunText(Object? value) {
    if (value is List) {
      return [
        for (final entry in value)
          if (entry is String && entry.trim().isNotEmpty) entry.trim(),
      ].join('\n');
    }
    return '${value ?? ''}';
  }

  /// Writes one patch to the daemon; a rejection is shown, never swallowed.
  Future<void> _apply(Map<String, Object?> patch) async {
    try {
      await widget.controller.updateSettings(patch);
    } on Object catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(
            '${_strings.settingsText("Settings not applied: ", "设置未生效：", "設定未生效：", "設定を適用できませんでした：")}${describeDaemonError(error)}',
          ),
        ),
      );
    }
  }

  Future<void> _applyUi(UiSettings Function(UiSettings) change) async {
    try {
      await widget.prefs.update(change);
    } on Object {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(
            _strings.settingsText(
              'Could not save local settings to disk',
              '本地设置未能写入磁盘',
              '無法將本機設定寫入磁碟',
              'ローカル設定を保存できませんでした',
            ),
          ),
        ),
      );
    }
  }

  Future<void> _setPairingMode(String mode) async {
    if (mode != 'temporary' && _customCode.isEmpty) {
      await _editCustomCode(mode: mode);
      return;
    }
    await _apply({'pairing_mode': mode});
  }

  Future<void> _editCustomCode({String? mode}) async {
    final value = await showDialog<String>(
      context: context,
      builder: (_) => _TextPromptDialog(
        title: _strings.settingsText(
          'Edit custom pairing code',
          '修改自定义验证码',
          '修改自訂驗證碼',
          'カスタムコードを変更',
        ),
        hint: _strings.text('customCodeHint'),
        initial: _customCode,
        maxLength: 6,
        validator: isPairingCode,
        invalidMessage: _strings.settingsText(
          'Enter six letters or digits',
          '需要 6 位字母或数字',
          '請輸入 6 位英文字母或數字',
          '半角英数字6桁で入力してください',
        ),
      ),
    );
    if (value == null || !mounted) return;
    await _apply({'pairing_custom_code': value, 'pairing_mode': ?mode});
  }

  Future<void> _editCaptureDir() async {
    final value = await showDialog<String>(
      context: context,
      builder: (_) => _TextPromptDialog(
        title: _strings.settingsText(
          'Screenshot and file folder',
          '截图与文件存储路径',
          '螢幕擷取與檔案儲存路徑',
          'スクリーンショットとファイルの保存先',
        ),
        hint: r'C:\Users\Public\Pictures',
        initial: _ui.captureDir,
        maxLength: 240,
        validator: (text) => text.trim().isNotEmpty,
        invalidMessage: _strings.settingsText(
          'Enter a folder path',
          '路径不能为空',
          '路徑不可留空',
          '保存先を入力してください',
        ),
      ),
    );
    if (value == null || !mounted) return;
    await _applyUi((ui) => ui.copyWith(captureDir: value));
  }

  void _queueNetworkWrite() {
    _networkTimer?.cancel();
    _networkTimer = Timer(const Duration(milliseconds: 700), () {
      if (!mounted) return;
      unawaited(
        _apply({
          'server_url': _server.text.trim(),
          'stun': splitStunServers(_stun.text),
        }),
      );
    });
  }

  @override
  Widget build(BuildContext context) => SharedSettingsPage(
    embedded: true,
    locale: _strings.locale,
    language: (
      value: _ui.language,
      change: (v) => _applyUi((ui) => ui.copyWith(language: v)),
    ),
    theme: (
      value: _ui.appearance,
      change: (v) => _applyUi((ui) => ui.copyWith(appearance: v)),
    ),
    insecureHttp: (
      value: _allowInsecureHttp,
      change: (v) {
        setState(() => _allowInsecureHttp = v);
        unawaited(_apply({'allow_insecure_http': v}));
      },
    ),
    host: HostSettings(
      control: (
        value: _allowControl,
        change: (v) {
          setState(() => _allowControl = v);
          unawaited(_apply({'allow_control': v}));
        },
      ),
      pairing: (value: _pairingMode, change: _setPairingMode),
      bothCodes: true,
      resolution: (
        value: _resolution,
        change: (v) {
          setState(() => _resolution = v);
          unawaited(_apply({'resolution': v}));
        },
      ),
      codec: (
        value: _codec,
        change: (v) {
          setState(() => _codec = v);
          unawaited(_apply({'codec': v}));
        },
      ),
      fps: (
        value: _fps,
        change: (v) {
          setState(() => _fps = v);
          unawaited(_apply({'fps': v}));
        },
      ),
      bitrateKbps: (
        value: _bitrateKbps,
        change: (v) {
          setState(() => _bitrateKbps = v);
          unawaited(_apply({'bitrate_kbps': v}));
        },
      ),
      extraResolutions: const {
        '2160p': '4K · 3840×2160',
        '1440p': '2K · 2560×1440',
      },
      extraRates: const [165, 180, 240],
      extraBitrates: const [24000],
    ),
    generalExtras: [
      const SizedBox(height: 14),
      _SettingsGroup(
        rows: [
          _SettingRow(
            icon: Icons.monitor_outlined,
            title: _strings.settingsText(
              'Start at login',
              '开机自动启动',
              '開機自動啟動',
              'ログイン時に起動',
            ),
            trailing: _switch(
              value: _ui.autoStart,
              onChanged: (value) =>
                  _applyUi((ui) => ui.copyWith(autoStart: value)),
            ),
          ),
        ],
      ),
      const SizedBox(height: 14),
      _SettingsGroup(
        rows: [
          _SettingRow(
            icon: Icons.desktop_windows_outlined,
            title: _strings.settingsText(
              'Prevent sleep',
              '防止电脑休眠',
              '防止電腦休眠',
              'スリープを防ぐ',
            ),
            subtitle: _strings.settingsText(
              'Sleeping computers cannot be controlled remotely. We recommend keeping this on.',
              '休眠将导致电脑无法远程控制（强烈推荐开启）',
              '電腦休眠時無法遠端控制，建議開啟。',
              'スリープ中は遠隔操作できないため、オンをお勧めします。',
            ),
            trailing: _switch(
              value: _ui.preventSleep,
              onChanged: (value) =>
                  _applyUi((ui) => ui.copyWith(preventSleep: value)),
            ),
          ),
        ],
      ),
      const SizedBox(height: 14),
      _SettingsGroup(
        rows: [
          _SettingRow(
            icon: Icons.content_paste_rounded,
            title: _strings.settingsText(
              'Detect invitations on the clipboard',
              '远程协助剪贴板识别',
              '偵測剪貼簿中的遠端協助邀請',
              'クリップボードの招待を検出',
            ),
            subtitle: _strings.settingsText(
              'Detect copied invitations to start remote assistance quickly.',
              '开启后，可检测剪贴板中邀请协助的信息，快速发起远控',
              '偵測複製的邀請，快速啟動遠端協助。',
              'コピーした招待からリモートサポートをすぐに開始できます。',
            ),
            trailing: _switch(
              value: _ui.clipboardWatch,
              onChanged: (value) =>
                  _applyUi((ui) => ui.copyWith(clipboardWatch: value)),
            ),
          ),
        ],
      ),
      const SizedBox(height: 14),
      _SettingsGroup(
        rows: [
          _SettingRow(
            icon: Icons.folder_open_rounded,
            title: _strings.settingsText(
              'Screenshot and file folder',
              '截图与文件存储路径',
              '螢幕擷取與檔案儲存路徑',
              'スクリーンショットとファイルの保存先',
            ),
            subtitle: _ui.captureDir.isEmpty
                ? _strings.settingsText('Not set', '未设置', '未設定', '未設定')
                : _ui.captureDir,
            trailing: OutlinedButton(
              onPressed: _editCaptureDir,
              child: Text(_strings.settingsText('Edit', '修改', '修改', '変更')),
            ),
          ),
        ],
      ),
      const SizedBox(height: 14),
      _SettingsGroup(
        rows: [
          _SettingRow(
            icon: Icons.logout_rounded,
            title: _strings.settingsText(
              'When closing the window',
              '关闭窗口时',
              '關閉視窗時',
              'ウィンドウを閉じるとき',
            ),
            trailing: _dropdown(
              value: [
                (
                  'tray',
                  _strings.settingsText(
                    'Hide in system tray',
                    '隐藏至系统托盘',
                    '隱藏至系統匣',
                    'トレイに格納',
                  ),
                ),
                ('quit', _strings.settingsText('Quit', '退出程序', '結束程式', '終了')),
              ],
              actual: _ui.closeAction,
              onChanged: (value) =>
                  _applyUi((ui) => ui.copyWith(closeAction: value)),
            ),
          ),
        ],
      ),
    ],
    securityBefore: [
      _SettingRow(
        icon: Icons.shield_outlined,
        title: _strings.text('allowShare'),
        trailing: _switch(
          value: _allowRemote,
          onChanged: (value) {
            setState(() => _allowRemote = value);
            widget.controller.setLocalFlag('allow_connections', value);
          },
        ),
      ),
    ],
    customCode: _SettingRow(
      icon: Icons.badge_outlined,
      title: _strings.settingsText(
        'Custom pairing code',
        '自定义验证码',
        '自訂驗證碼',
        'カスタムコード',
      ),
      subtitle: _customCode.isEmpty
          ? _strings.settingsText('Not set', '未设置', '未設定', '未設定')
          : _customCode,
      trailing: OutlinedButton(
        onPressed: _editCustomCode,
        child: Text(_strings.settingsText('Edit', '修改', '修改', '変更')),
      ),
    ),
    securityAfter: [
      _SettingRow(
        icon: Icons.lock_clock_outlined,
        title: _strings.settingsText(
          'Lock client',
          '客户端锁定',
          '鎖定用戶端',
          'クライアントをロック',
        ),
        subtitle: _strings.settingsText(
          'Protect client settings from changes.',
          '防止客户端设置被修改，保障数据与使用安全',
          '防止用戶端設定遭到修改。',
          'クライアント設定の変更を防ぎます。',
        ),
        trailing: _switch(
          value: _ui.clientLock,
          onChanged: (value) =>
              _applyUi((ui) => ui.copyWith(clientLock: value)),
        ),
      ),
    ],
    network: [_networkTab()],
  );
  Widget _networkTab() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SettingsGroup(
          title: _strings.settingsText(
            'Connection and NAT traversal',
            '连接与打洞设置',
            '連線與 NAT 穿透設定',
            '接続と NAT 越え',
          ),
          rows: [
            _SettingRow(
              icon: Icons.cloud_outlined,
              title: _strings.settingsText(
                'Signaling server',
                '信令服务器',
                '信令伺服器',
                'シグナリングサーバー',
              ),
              trailing: SizedBox(
                width: 300,
                height: 32,
                child: TextField(
                  controller: _server,
                  focusNode: _serverFocus,
                  style: context.nya.body.copyWith(fontSize: 12.5),
                  decoration: const InputDecoration(
                    isDense: true,
                    contentPadding: EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                  ),
                  onChanged: (_) => _queueNetworkWrite(),
                  onSubmitted: (_) => _queueNetworkWrite(),
                ),
              ),
            ),
            _SettingRow(
              icon: Icons.router_outlined,
              title: _strings.settingsText(
                'STUN servers',
                'STUN 服务器',
                'STUN 伺服器',
                'STUN サーバー',
              ),
              trailing: SizedBox(
                width: 300,
                height: 68,
                child: TextField(
                  controller: _stun,
                  focusNode: _stunFocus,
                  maxLines: 3,
                  style: context.nya.body.copyWith(fontSize: 12),
                  decoration: const InputDecoration(
                    isDense: true,
                    contentPadding: EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                  ),
                  onChanged: (_) => _queueNetworkWrite(),
                ),
              ),
            ),
            _SettingRow(
              icon: Icons.lan_outlined,
              title: _strings.settingsText(
                'Prefer physical network adapters for P2P',
                'P2P 优先使用实体网卡',
                'P2P 優先使用實體網路卡',
                'P2P では物理ネットワークアダプターを優先',
              ),
              trailing: _switch(
                value: _preferPhysicalUdp,
                onChanged: (value) {
                  setState(() => _preferPhysicalUdp = value);
                  unawaited(_apply({'prefer_physical_udp': value}));
                },
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _switch({required bool value, required ValueChanged<bool> onChanged}) {
    return Transform.scale(
      scale: 0.82,
      child: Switch(
        value: value,
        onChanged: onChanged,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
    );
  }

  Widget _dropdown({
    required List<(String, String)> value,
    required String actual,
    required ValueChanged<String> onChanged,
  }) {
    return DropdownButtonHideUnderline(
      child: DropdownButton<String>(
        value: actual,
        isDense: true,
        dropdownColor: context.nya.surfaceRaised,
        icon: Icon(
          Icons.keyboard_arrow_down_rounded,
          size: 16,
          color: context.nya.textMuted,
        ),
        style: context.nya.body.copyWith(
          fontSize: 12.5,
          color: context.nya.text,
        ),
        items: [
          for (final (key, label) in value)
            DropdownMenuItem(value: key, child: Text(label)),
          if (!value.any((entry) => entry.$1 == actual))
            DropdownMenuItem(value: actual, child: Text(actual)),
        ],
        onChanged: (next) {
          if (next != null) onChanged(next);
        },
      ),
    );
  }
}

/// Splits the STUN text field into a clean list (newline or comma separated).
List<String> splitStunServers(String text) {
  final servers = <String>[];
  for (final part in text.split(RegExp(r'[,\r\n]+'))) {
    final value = part.trim();
    if (value.isNotEmpty) servers.add(value);
  }
  return servers;
}

class _TextPromptDialog extends StatefulWidget {
  const _TextPromptDialog({
    required this.title,
    required this.hint,
    required this.initial,
    required this.maxLength,
    required this.validator,
    required this.invalidMessage,
  });

  final String title;
  final String hint;
  final String initial;
  final int maxLength;
  final bool Function(String) validator;
  final String invalidMessage;

  @override
  State<_TextPromptDialog> createState() => _TextPromptDialogState();
}

class _TextPromptDialogState extends State<_TextPromptDialog> {
  late final TextEditingController _text = TextEditingController(
    text: widget.initial,
  );
  String? _error;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _submit() {
    final value = _text.text.trim();
    if (!widget.validator(value)) {
      setState(() => _error = widget.invalidMessage);
      return;
    }
    Navigator.of(context).pop(value);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: context.nya.surfaceRaised,
      title: Text(
        widget.title,
        style: context.nya.body.copyWith(
          fontSize: 15,
          fontWeight: FontWeight.w600,
        ),
      ),
      content: SizedBox(
        width: 320,
        child: TextField(
          controller: _text,
          autofocus: true,
          maxLength: widget.maxLength,
          style: context.nya.body.copyWith(fontSize: 13),
          decoration: InputDecoration(hintText: widget.hint, errorText: _error),
          onChanged: (_) {
            if (_error != null) setState(() => _error = null);
          },
          onSubmitted: (_) => _submit(),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(
            NyaStrings(Localizations.localeOf(context)).text('cancel'),
          ),
        ),
        FilledButton(
          onPressed: _submit,
          child: Text(NyaStrings(Localizations.localeOf(context)).text('save')),
        ),
      ],
    );
  }
}

class _SettingsGroup extends StatelessWidget {
  const _SettingsGroup({required this.rows, this.title});

  final List<Widget> rows;
  final String? title;

  @override
  Widget build(BuildContext context) {
    final heading = title;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (heading != null) ...[
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 8),
            child: Text(
              heading,
              style: context.nya.body.copyWith(
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
        Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: context.nya.border),
          ),
          child: Column(
            children: [
              for (var i = 0; i < rows.length; i += 1) ...[
                rows[i],
                if (i != rows.length - 1)
                  Divider(height: 1, color: context.nya.border),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _SettingRow extends StatelessWidget {
  const _SettingRow({
    required this.icon,
    required this.title,
    this.subtitle,
    required this.trailing,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final Widget trailing;

  @override
  Widget build(BuildContext context) {
    final detail = subtitle;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 14, 12),
      child: Row(
        children: [
          Icon(icon, size: 16, color: context.nya.textMuted),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: context.nya.body.copyWith(
                    fontSize: 13.5,
                    color: context.nya.text,
                  ),
                ),
                if (detail != null) ...[
                  const SizedBox(height: 4),
                  Text(detail, style: context.nya.label),
                ],
              ],
            ),
          ),
          const SizedBox(width: 12),
          trailing,
        ],
      ),
    );
  }
}
