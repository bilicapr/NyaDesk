import 'dart:async';

import 'package:flutter/material.dart';
import 'package:nyadesk_ui/nyadesk_ui.dart' show appearanceOptions;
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

  int _tab = 0;

  List<String> get _tabs => [
    _strings.settingsText('General', '常规', '一般', '一般'),
    _strings.settingsText('Security', '安全', '安全', 'セキュリティ'),
    _strings.settingsText('Video quality', '画质', '畫質', '画質'),
    _strings.settingsText('Network', '网络', '網路', 'ネットワーク'),
  ];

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

  List<(String, String)> get _pairingModes => [
    ('temporary', _strings.settingsText('Temporary only', '仅临时验证码', '僅臨時驗證碼', '一時コードのみ')),
    ('custom', _strings.settingsText('Custom only', '仅固定验证码', '僅固定驗證碼', '固定コードのみ')),
    ('both', _strings.settingsText('Temporary + custom', '临时 + 固定验证码', '臨時 + 固定驗證碼', '一時 + 固定')),
  ];

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(28, 22, 28, 26),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(_strings.text('settings'), style: context.nya.display),
          const SizedBox(height: 16),
          _TabStrip(
            tabs: _tabs,
            index: _tab,
            onSelect: (index) => setState(() => _tab = index),
          ),
          const SizedBox(height: 18),
          Expanded(
            child: SingleChildScrollView(
              key: ValueKey(_tab),
              child: switch (_tab) {
                0 => _generalTab(),
                1 => _securityTab(),
                2 => _qualityTab(),
                _ => _networkTab(),
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _generalTab() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SettingsGroup(
          rows: [
            _SettingRow(
              icon: Icons.language_rounded,
              title: _strings.settingsText(
                'App language',
                '界面语言',
                '應用程式語言',
                'アプリの言語',
              ),
              trailing: _dropdown(
                key: const ValueKey('language-dropdown'),
                value: [
                  ('system', _strings.settingsText('Follow system', '跟随系统', '跟隨系統', 'システム設定に従う')),
                  ('zh-Hans', '简体中文'),
                  ('zh-Hant', '繁體中文'),
                  ('en', 'English'),
                  ('ja', '日本語'),
                ],
                actual: _languageTag,
                onChanged: (value) =>
                    _applyUi((ui) => ui.copyWith(language: value)),
              ),
            ),
            _SettingRow(
              icon: Icons.brightness_6_outlined,
              title: _strings.settingsText('Appearance', '外观', '外觀', '外観'),
              // Same control as the language row above: the shared picker is a
              // bare Material dropdown, while the settings page has always drawn
              // its own underlined-free one with the small chevron.
              trailing: _dropdown(
                key: const ValueKey('appearance-dropdown'),
                value: appearanceOptions(_strings.locale),
                actual: _ui.appearance,
                onChanged: (value) =>
                    _applyUi((ui) => ui.copyWith(appearance: value)),
              ),
            ),
          ],
        ),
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
    );
  }

  String get _languageTag => switch (_ui.language) {
    'zh' || 'zh-Hans' => 'zh-Hans',
    'zh-Hant' => 'zh-Hant',
    'ja' => 'ja',
    'en' => 'en',
    _ => 'system',
  };

  Widget _securityTab() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SettingsGroup(
          rows: [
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
            _SettingRow(
              icon: Icons.keyboard_outlined,
              title: _strings.settingsText(
                'Allow remote control (keyboard and mouse)',
                '允许远程控制（键鼠）',
                '允許遠端控制（鍵盤與滑鼠）',
                '遠隔操作（キーボードとマウス）を許可',
              ),
              subtitle: _strings.settingsText(
                'When off, other devices can view this screen but cannot use the keyboard or mouse by default.',
                '关闭后，其他设备连接本机时默认仅能观看屏幕，无法使用键盘和鼠标',
                '關閉後，其他裝置連線至本機時預設只能觀看畫面，無法使用鍵盤和滑鼠。',
                'オフにすると、接続したデバイスは既定で画面の閲覧のみ可能になり、キーボードやマウスは使えません。',
              ),
              trailing: _switch(
                value: _allowControl,
                onChanged: (value) {
                  setState(() => _allowControl = value);
                  unawaited(_apply({'allow_control': value}));
                },
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        _SettingsGroup(
          rows: [
            _SettingRow(
              icon: Icons.lock_outline_rounded,
              title: _strings.settingsText(
                'Pairing method',
                '验证方式',
                '驗證方式',
                'ペアリング方式',
              ),
              subtitle: _strings.settingsText(
                'Use this device ID and pairing code to request remote assistance.',
                '通过本机【设备 ID】和【设备验证码】即可发起远程协助',
                '使用本機的裝置 ID 與驗證碼即可發起遠端協助。',
                'このデバイスの ID とペアリングコードでリモートサポートを開始できます。',
              ),
              trailing: _dropdown(
                value: _pairingModes,
                actual: _pairingMode,
                onChanged: (value) => unawaited(_setPairingMode(value)),
              ),
            ),
            _SettingRow(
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
          ],
        ),
        const SizedBox(height: 14),
        _SettingsGroup(
          rows: [
            _SettingRow(
              icon: Icons.warning_amber_rounded,
              title: _strings.settingsText(
                'Allow insecure HTTP signalling',
                '允许不安全 HTTP 信令',
                '允許不安全的 HTTP 信令',
                '安全でない HTTP シグナリングを許可',
              ),
              subtitle: _strings.settingsText(
                'Testing only: HTTP sends the device token in plain text. By default, HTTP is limited to loopback addresses.',
                '仅测试环境使用：明文传输设备令牌（http 默认仅允许回环地址）',
                '僅供測試：HTTP 會以明文傳送裝置權杖，預設僅允許回送位址。',
                'テスト専用です。HTTP ではデバイストークンが平文で送信されます。既定ではループバックアドレスのみ許可されます。',
              ),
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
        ),
      ],
    );
  }

  Widget _qualityTab() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SettingsGroup(
          rows: [
            _SettingRow(
              icon: Icons.desktop_windows_outlined,
              title: _strings.text('resolution'),
              subtitle: _strings.settingsText(
                'Video quality settings apply when the connection is accepted.',
                '画质在对方接受连接时生效（本机作为被控端）',
                '本機作為受控端時，畫質設定會在接受連線時生效。',
                'このデバイスがホストの場合、接続の承認時に画質設定が適用されます。',
              ),
              trailing: _dropdown(
                value: _resolutions,
                actual: _resolution,
                onChanged: (value) {
                  setState(() => _resolution = value);
                  unawaited(_apply({'resolution': value}));
                },
                label: (v) => v,
              ),
            ),
            _SettingRow(
              icon: Icons.graphic_eq_rounded,
              title: _strings.settingsText(
                'Video codec',
                '视频编码',
                '視訊編碼',
                'ビデオコーデック',
              ),
              subtitle: _strings.settingsText(
                'Hardware encoding is preferred. Use H.264 for the best compatibility.',
                '优先使用硬件编码器，兼容性最佳推荐 H.264',
                '優先使用硬體編碼器。建議選擇 H.264 以獲得最佳相容性。',
                'ハードウェアエンコーダーを優先します。互換性を重視する場合は H.264 をお勧めします。',
              ),
              trailing: _dropdown(
                value: _codecs,
                actual: _codec,
                onChanged: (value) {
                  setState(() => _codec = value);
                  unawaited(_apply({'codec': value}));
                },
                label: (v) => v.toUpperCase(),
              ),
            ),
            _SettingRow(
              icon: Icons.speed_rounded,
              title: _strings.settingsText(
                'Target frame rate',
                '目标帧率',
                '目標影格率',
                '目標フレームレート',
              ),
              subtitle: _strings.settingsText(
                'For high frame rates, use 720p and hardware decoding.',
                '高帧率建议配合 720p 与硬件解码使用',
                '高影格率建議搭配 720p 與硬體解碼。',
                '高フレームレートでは 720p とハードウェアデコードをお勧めします。',
              ),
              trailing: _dropdown(
                value: _fpsRates,
                actual: '$_fps',
                onChanged: (value) {
                  setState(() => _fps = int.tryParse(value) ?? 60);
                  unawaited(_apply({'fps': int.tryParse(value) ?? 60}));
                },
                label: (v) => '$v fps',
              ),
            ),
            _SettingRow(
              icon: Icons.tune_rounded,
              title: _strings.settingsText(
                'Target bitrate',
                '目标码率',
                '目標位元率',
                '目標ビットレート',
              ),
              subtitle: _strings.settingsText(
                'The bitrate drops automatically on poor connections.',
                '弱网环境下会自动触发动态码率平滑降档',
                '網路不穩時會自動逐步降低位元率。',
                '通信が不安定な場合はビットレートを自動的に下げます。',
              ),
              trailing: _dropdown(
                value: _bitrates,
                actual: '${_bitrateKbps ~/ 1000}',
                onChanged: (value) {
                  final mbps = int.tryParse(value) ?? 8;
                  setState(() => _bitrateKbps = mbps * 1000);
                  unawaited(_apply({'bitrate_kbps': mbps * 1000}));
                },
                label: (v) => '$v Mbps',
              ),
            ),
          ],
        ),
      ],
    );
  }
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
    Key? key,
    required List<(String, String)> value,
    required String actual,
    required ValueChanged<String> onChanged,
    String Function(String)? label,
  }) {
    final items = value.any((entry) => entry.$1 == actual)
        ? value
        : [...value, (actual, (label ?? (v) => v).call(actual))];
    return DropdownButtonHideUnderline(
      child: DropdownButton<String>(
        key: key,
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
          for (final (key, text) in items)
            DropdownMenuItem(value: key, child: Text(text)),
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

/// The underline tab strip the desktop settings page shipped with: the
/// active tab is a 14px w600 label over a 26×2 primary bar.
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
                    style: context.nya.body.copyWith(
                      fontSize: 14,
                      color: i == index ? context.nya.text : context.nya.textMuted,
                      fontWeight:
                          i == index ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Container(
                    height: 2,
                    width: 26,
                    color: i == index
                        ? context.nya.primary
                        : Colors.transparent,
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
