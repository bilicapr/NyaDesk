import 'dart:async';

import 'package:flutter/material.dart';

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
  const SettingsPage({super.key, required this.controller, this.store});

  final AppController controller;

  /// Overridable so widget tests never touch the real user settings file.
  final UiSettingsStore? store;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  static const _tabs = ['常规', '安全', '画质', '网络'];

  static const List<(String, String)> _resolutions = [
    ('auto', '智能（自动）'),
    ('native', '跟随屏幕'),
    ('2160p', '4K · 3840×2160'),
    ('1440p', '2K · 2560×1440'),
    ('1080p', '1080P'),
    ('720p', '720P'),
  ];

  static const List<(String, String)> _codecs = [
    ('h264', 'H.264'),
    ('hevc', 'H.265'),
  ];

  static const List<(String, String)> _fpsRates = [
    ('240', '240 fps'),
    ('180', '180 fps'),
    ('165', '165 fps'),
    ('144', '144 fps'),
    ('120', '120 fps'),
    ('90', '90 fps'),
    ('60', '60 fps'),
    ('30', '30 fps'),
  ];

  static const List<(String, String)> _bitrates = [
    ('4', '4 Mbps'),
    ('8', '8 Mbps'),
    ('14', '14 Mbps'),
    ('24', '24 Mbps'),
  ];

  static const List<(String, String)> _pairingModes = [
    ('temporary', '仅临时验证码'),
    ('custom', '仅固定验证码'),
    ('both', '临时 + 固定验证码'),
  ];

  int _tab = 0;
  late final UiSettingsStore _store;
  UiSettings _ui = UiSettings(captureDir: UiSettings.defaultCaptureDir());

  // Daemon-owned mirrors, kept in step with device.info.
  String _resolution = 'auto';
  String _codec = 'h264';
  String _fps = '60';
  String _bitrate = '8';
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
    _store = widget.store ?? UiSettingsStore();
    final info = widget.controller.deviceInfo;
    _server = TextEditingController(text: '${info['server_url'] ?? ''}');
    _stun = TextEditingController(text: _stunText(info['stun']));
    _syncFromDaemon(info);
    widget.controller.addListener(_onController);
    unawaited(_store.load().then((value) {
      if (mounted) setState(() => _ui = value);
    }));
  }

  @override
  void dispose() {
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
    if (fps is num) _fps = '${fps.round()}';
    final bitrate = info['bitrate_kbps'];
    if (bitrate is num) _bitrate = '${(bitrate / 1000).round()}';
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
        SnackBar(content: Text('设置未生效：${describeDaemonError(error)}')),
      );
    }
  }

  Future<void> _applyUi(UiSettings next) async {
    setState(() => _ui = next);
    try {
      await _store.save(next);
    } on Object {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('本地设置未能写入磁盘')),
      );
    }
  }

  Future<void> _setPairingMode(String mode) async {
    setState(() => _pairingMode = mode);
    await _apply({'pairing_mode': mode});
    if (!mounted) return;
    // The daemon falls back to temporary codes while no custom code exists, so
    // ask for one right away instead of leaving a mode that silently does not
    // apply.
    if (mode != 'temporary' && _customCode.isEmpty) await _editCustomCode();
  }

  Future<void> _editCustomCode() async {
    final value = await showDialog<String>(
      context: context,
      builder: (_) => _TextPromptDialog(
        title: '修改自定义验证码',
        hint: '6 位字母或数字，区分大小写',
        initial: _customCode,
        maxLength: 6,
        validator: isPairingCode,
        invalidMessage: '需要 6 位字母或数字',
      ),
    );
    if (value == null || !mounted) return;
    setState(() => _customCode = value);
    await _apply({'pairing_custom_code': value});
  }

  Future<void> _editCaptureDir() async {
    final value = await showDialog<String>(
      context: context,
      builder: (_) => _TextPromptDialog(
        title: '截图与文件存储路径',
        hint: '例如 C:\\Users\\Public\\Pictures',
        initial: _ui.captureDir,
        maxLength: 240,
        validator: (text) => text.trim().isNotEmpty,
        invalidMessage: '路径不能为空',
      ),
    );
    if (value == null || !mounted) return;
    await _applyUi(_ui.copyWith(captureDir: value));
  }

  void _queueNetworkWrite() {
    _networkTimer?.cancel();
    _networkTimer = Timer(const Duration(milliseconds: 700), () {
      if (!mounted) return;
      unawaited(_apply({
        'server_url': _server.text.trim(),
        'stun': splitStunServers(_stun.text),
      }));
    });
  }

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(28, 22, 28, 26),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('设置', style: NyaText.display),
          const SizedBox(height: 16),
          _TabStrip(
            tabs: _tabs,
            index: _tab,
            onSelect: (index) => setState(() => _tab = index),
          ),
          const SizedBox(height: 18),
          switch (_tab) {
            0 => _generalTab(),
            1 => _securityTab(),
            2 => _qualityTab(),
            _ => _networkTab(),
          },
        ],
      ),
    );
  }

  Widget _generalTab() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SettingsGroup(rows: [
          _SettingRow(
            icon: Icons.language_rounded,
            title: '界面语言',
            trailing: _dropdown(
              value: const [
                ('system', '跟随系统'),
                ('zh', '简体中文'),
                ('en', 'English'),
              ],
              actual: _ui.language,
              onChanged: (value) => _applyUi(_ui.copyWith(language: value)),
            ),
          ),
          _SettingRow(
            icon: Icons.brightness_6_outlined,
            title: '外观',
            trailing: _dropdown(
              value: const [
                ('system', '跟随系统'),
                ('dark', '深色'),
                ('light', '浅色'),
              ],
              actual: _ui.appearance,
              onChanged: (value) => _applyUi(_ui.copyWith(appearance: value)),
            ),
          ),
        ]),
        const SizedBox(height: 14),
        _SettingsGroup(rows: [
          _SettingRow(
            icon: Icons.monitor_outlined,
            title: '开机自动启动',
            trailing: _switch(
              value: _ui.autoStart,
              onChanged: (value) => _applyUi(_ui.copyWith(autoStart: value)),
            ),
          ),
        ]),
        const SizedBox(height: 14),
        _SettingsGroup(rows: [
          _SettingRow(
            icon: Icons.desktop_windows_outlined,
            title: '防止电脑休眠',
            subtitle: '休眠将导致电脑无法远程控制（强烈推荐开启）',
            trailing: _switch(
              value: _ui.preventSleep,
              onChanged: (value) => _applyUi(_ui.copyWith(preventSleep: value)),
            ),
          ),
        ]),
        const SizedBox(height: 14),
        _SettingsGroup(rows: [
          _SettingRow(
            icon: Icons.content_paste_rounded,
            title: '远程协助剪贴板识别',
            subtitle: '开启后，可检测剪贴板中邀请协助的信息，快速发起远控',
            trailing: _switch(
              value: _ui.clipboardWatch,
              onChanged: (value) =>
                  _applyUi(_ui.copyWith(clipboardWatch: value)),
            ),
          ),
        ]),
        const SizedBox(height: 14),
        _SettingsGroup(rows: [
          _SettingRow(
            icon: Icons.folder_open_rounded,
            title: '截图与文件存储路径',
            subtitle: _ui.captureDir.isEmpty ? '未设置' : _ui.captureDir,
            trailing: OutlinedButton(
              onPressed: _editCaptureDir,
              child: const Text('修改'),
            ),
          ),
        ]),
        const SizedBox(height: 14),
        _SettingsGroup(rows: [
          _SettingRow(
            icon: Icons.logout_rounded,
            title: '关闭窗口时',
            trailing: _dropdown(
              value: const [
                ('tray', '隐藏至系统托盘'),
                ('quit', '退出程序'),
              ],
              actual: _ui.closeAction,
              onChanged: (value) => _applyUi(_ui.copyWith(closeAction: value)),
            ),
          ),
        ]),
      ],
    );
  }

  Widget _securityTab() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SettingsGroup(rows: [
          _SettingRow(
            icon: Icons.shield_outlined,
            title: '允许他人远程协助',
            trailing: _switch(
              value: _allowRemote,
              onChanged: (value) {
                setState(() => _allowRemote = value);
                widget.controller.setLocalFlag('allow_connections', value);
              },
            ),
          ),
          _SettingRow(
            icon: Icons.keyboard_outlined,
            title: '允许远程控制（键鼠）',
            subtitle: '关闭后，其他设备连接本机时默认仅能观看屏幕，无法使用键盘和鼠标',
            trailing: _switch(
              value: _allowControl,
              onChanged: (value) {
                setState(() => _allowControl = value);
                unawaited(_apply({'allow_control': value}));
              },
            ),
          ),
        ]),
        const SizedBox(height: 14),
        _SettingsGroup(rows: [
          _SettingRow(
            icon: Icons.lock_outline_rounded,
            title: '验证方式',
            subtitle: '通过本机【设备 ID】和【设备验证码】即可发起远程协助',
            trailing: _dropdown(
              value: _pairingModes,
              actual: _pairingMode,
              onChanged: (value) => unawaited(_setPairingMode(value)),
            ),
          ),
          _SettingRow(
            icon: Icons.badge_outlined,
            title: '自定义验证码',
            subtitle: _customCode.isEmpty ? '未设置' : _customCode,
            trailing: OutlinedButton(
              onPressed: _editCustomCode,
              child: const Text('修改'),
            ),
          ),
        ]),
        const SizedBox(height: 14),
        _SettingsGroup(rows: [
          _SettingRow(
            icon: Icons.warning_amber_rounded,
            title: '允许不安全 HTTP 信令',
            subtitle: '仅测试环境使用：明文传输设备令牌（http 默认仅允许回环地址）',
            trailing: _switch(
              value: _allowInsecureHttp,
              onChanged: (value) {
                setState(() => _allowInsecureHttp = value);
                unawaited(_apply({'allow_insecure_http': value}));
              },
            ),
          ),
          _SettingRow(
            icon: Icons.lock_clock_outlined,
            title: '客户端锁定',
            subtitle: '防止客户端设置被修改，保障数据与使用安全',
            trailing: _switch(
              value: _ui.clientLock,
              onChanged: (value) => _applyUi(_ui.copyWith(clientLock: value)),
            ),
          ),
        ]),
      ],
    );
  }

  Widget _qualityTab() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SettingsGroup(rows: [
          _SettingRow(
            icon: Icons.desktop_windows_outlined,
            title: '分辨率',
            subtitle: '画质在对方接受连接时生效（本机作为被控端）',
            trailing: _dropdown(
              value: _withCurrent(_resolutions, _resolution, (v) => v),
              actual: _resolution,
              onChanged: (value) {
                setState(() => _resolution = value);
                unawaited(_apply({'resolution': value}));
              },
            ),
          ),
          _SettingRow(
            icon: Icons.graphic_eq_rounded,
            title: '视频编码',
            subtitle: '优先使用硬件编码器，兼容性最佳推荐 H.264',
            trailing: _dropdown(
              value: _withCurrent(_codecs, _codec, (v) => v.toUpperCase()),
              actual: _codec,
              onChanged: (value) {
                setState(() => _codec = value);
                unawaited(_apply({'codec': value}));
              },
            ),
          ),
          _SettingRow(
            icon: Icons.speed_rounded,
            title: '目标帧率',
            subtitle: '高帧率建议配合 720p 与硬件解码使用',
            trailing: _dropdown(
              value: _withCurrent(_fpsRates, _fps, (v) => '$v fps'),
              actual: _fps,
              onChanged: (value) {
                setState(() => _fps = value);
                unawaited(_apply({'fps': int.tryParse(value) ?? 60}));
              },
            ),
          ),
          _SettingRow(
            icon: Icons.tune_rounded,
            title: '目标码率',
            subtitle: '弱网环境下会自动触发动态码率平滑降档',
            trailing: _dropdown(
              value: _withCurrent(_bitrates, _bitrate, (v) => '$v Mbps'),
              actual: _bitrate,
              onChanged: (value) {
                setState(() => _bitrate = value);
                final mbps = int.tryParse(value) ?? 8;
                unawaited(_apply({'bitrate_kbps': mbps * 1000}));
              },
            ),
          ),
        ]),
      ],
    );
  }

  Widget _networkTab() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SettingsGroup(
          title: '连接与打洞设置',
          rows: [
            _SettingRow(
              icon: Icons.cloud_outlined,
              title: '信令服务器',
              trailing: SizedBox(
                width: 300,
                height: 32,
                child: TextField(
                  controller: _server,
                  focusNode: _serverFocus,
                  style: NyaText.body.copyWith(fontSize: 12.5),
                  decoration: const InputDecoration(
                    isDense: true,
                    contentPadding:
                        EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  ),
                  onChanged: (_) => _queueNetworkWrite(),
                  onSubmitted: (_) => _queueNetworkWrite(),
                ),
              ),
            ),
            _SettingRow(
              icon: Icons.router_outlined,
              title: 'STUN 服务器',
              trailing: SizedBox(
                width: 300,
                height: 68,
                child: TextField(
                  controller: _stun,
                  focusNode: _stunFocus,
                  maxLines: 3,
                  style: NyaText.body.copyWith(fontSize: 12),
                  decoration: const InputDecoration(
                    isDense: true,
                    contentPadding:
                        EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  ),
                  onChanged: (_) => _queueNetworkWrite(),
                ),
              ),
            ),
            _SettingRow(
              icon: Icons.lan_outlined,
              title: 'P2P 优先使用实体网卡',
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

  /// Keeps a dropdown from asserting when the daemon holds a value the fixed
  /// list does not cover (a CLI-set fps, an older 540p resolution, ...).
  List<(String, String)> _withCurrent(
    List<(String, String)> items,
    String value,
    String Function(String) label,
  ) {
    if (items.any((item) => item.$1 == value)) return items;
    return [...items, (value, label(value))];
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
        dropdownColor: NyaColors.surfaceRaised,
        icon: const Icon(Icons.keyboard_arrow_down_rounded,
            size: 16, color: NyaColors.textMuted),
        style: NyaText.body.copyWith(fontSize: 12.5, color: NyaColors.text),
        items: [
          for (final (key, label) in value)
            DropdownMenuItem(value: key, child: Text(label)),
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
  late final TextEditingController _text =
      TextEditingController(text: widget.initial);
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
      backgroundColor: NyaColors.surfaceRaised,
      title: Text(
        widget.title,
        style: NyaText.body.copyWith(fontSize: 15, fontWeight: FontWeight.w600),
      ),
      content: SizedBox(
        width: 320,
        child: TextField(
          controller: _text,
          autofocus: true,
          maxLength: widget.maxLength,
          style: NyaText.body.copyWith(fontSize: 13),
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
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: const Text('保存')),
      ],
    );
  }
}

class _TabStrip extends StatelessWidget {
  const _TabStrip({
    required this.tabs,
    required this.index,
    required this.onSelect,
  });

  final List<String> tabs;
  final int index;
  final ValueChanged<int> onSelect;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        for (var i = 0; i < tabs.length; i += 1)
          Padding(
            padding: const EdgeInsets.only(right: 30),
            child: InkWell(
              onTap: () => onSelect(i),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    tabs[i],
                    style: NyaText.body.copyWith(
                      fontSize: 14,
                      color: i == index ? NyaColors.text : NyaColors.textMuted,
                      fontWeight:
                          i == index ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Container(
                    height: 2,
                    width: 26,
                    color: i == index ? NyaColors.primary : Colors.transparent,
                  ),
                ],
              ),
            ),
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
            child: Text(heading,
                style: NyaText.body.copyWith(
                    fontSize: 13, fontWeight: FontWeight.w600)),
          ),
        ],
        Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: NyaColors.border),
          ),
          child: Column(
            children: [
              for (var i = 0; i < rows.length; i += 1) ...[
                rows[i],
                if (i != rows.length - 1)
                  const Divider(height: 1, color: NyaColors.border),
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
          Icon(icon, size: 16, color: NyaColors.textMuted),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title,
                    style: NyaText.body.copyWith(
                        fontSize: 13.5, color: NyaColors.text)),
                if (detail != null) ...[
                  const SizedBox(height: 4),
                  Text(detail, style: NyaText.label),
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

