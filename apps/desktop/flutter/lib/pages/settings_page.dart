import 'package:flutter/material.dart';

import '../app/app_state.dart';
import '../app/theme.dart';

/// 设置: the four tabs the Qt dialog exposes (常规 / 安全 / 画质 / 网络).
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, required this.controller});

  final AppController controller;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  static const _tabs = ['常规', '安全', '画质', '网络'];
  int _tab = 0;

  bool _autoStart = false;
  bool _preventSleep = true;
  bool _clipboardWatch = true;
  bool _allowRemote = true;
  bool _allowControl = true;
  bool _allowInsecureHttp = false;
  bool _clientLock = false;
  bool _preferPhysicalUdp = true;

  String _language = 'system';
  String _appearance = 'system';
  String _closeAction = 'tray';
  String _connectMode = 'code';
  String _codeMode = 'temp';
  String _resolution = 'auto1080';
  String _codec = 'h264';
  String _fps = '60';
  String _bitrate = '8';

  late final TextEditingController _server = TextEditingController(
    text: '${widget.controller.deviceInfo['server_url'] ?? 'https://nyadesk.capr.eu.org'}',
  );
  late final TextEditingController _stun = TextEditingController(
    text: 'stun.cloudflare.com:3478\n'
        'stun.miwifi.com:3478\n'
        'stun.l.google.com:19302',
  );
  late final TextEditingController _savePath = TextEditingController(
    text: 'C:\\Users\\bilicapr\\Pictures',
  );

  @override
  void dispose() {
    _server.dispose();
    _stun.dispose();
    _savePath.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final payload = <String, Object?>{
      'language': _language,
      'appearance': _appearance,
      'autostart': _autoStart,
      'prevent_sleep': _preventSleep,
      'clipboard_watch': _clipboardWatch,
      'allow_connections': _allowRemote,
      'allow_control': _allowControl,
      'allow_insecure_http': _allowInsecureHttp,
      'client_lock': _clientLock,
      'prefer_physical_udp': _preferPhysicalUdp,
      'close_action': _closeAction,
      'connect_mode': _connectMode,
      'code_mode': _codeMode,
      'resolution': _resolution,
      'codec': _codec,
      'fps': _fps,
      'bitrate_mbps': _bitrate,
      'server_url': _server.text.trim(),
      'stun_servers': _stun.text.trim(),
      'capture_dir': _savePath.text.trim(),
    };
    try {
      await widget.controller.call('settings.set', payload);
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('设置已保存'), duration: Duration(seconds: 2)),
      );
    } on Object catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('保存失败：${describeDaemonError(error)}')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(36, 26, 36, 30),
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
              value: _language,
              items: const [('system', '跟随系统'), ('zh', '简体中文'), ('en', 'English')],
              onChanged: (value) => setState(() => _language = value),
            ),
          ),
          _SettingRow(
            icon: Icons.brightness_6_outlined,
            title: '外观',
            trailing: _dropdown(
              value: _appearance,
              items: const [
                ('system', '跟随系统'),
                ('dark', '深色'),
                ('light', '浅色'),
              ],
              onChanged: (value) => setState(() => _appearance = value),
            ),
          ),
        ]),
        const SizedBox(height: 14),
        _SettingsGroup(rows: [
          _SettingRow(
            icon: Icons.monitor_outlined,
            title: '开机自动启动',
            trailing: _switch(
              value: _autoStart,
              onChanged: (value) => setState(() => _autoStart = value),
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
              value: _preventSleep,
              onChanged: (value) => setState(() => _preventSleep = value),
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
              value: _clipboardWatch,
              onChanged: (value) => setState(() => _clipboardWatch = value),
            ),
          ),
        ]),
        const SizedBox(height: 14),
        _SettingsGroup(rows: [
          _SettingRow(
            icon: Icons.folder_open_rounded,
            title: '截图与文件存储路径',
            subtitle: _savePath.text,
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: const [
                Icon(Icons.edit_outlined, size: 15, color: NyaColors.textMuted),
                SizedBox(width: 12),
                Icon(Icons.folder_outlined, size: 15, color: NyaColors.textMuted),
              ],
            ),
          ),
        ]),
        const SizedBox(height: 14),
        _SettingsGroup(rows: [
          _SettingRow(
            icon: Icons.logout_rounded,
            title: '关闭窗口时',
            trailing: _dropdown(
              value: _closeAction,
              items: const [
                ('tray', '隐藏至系统托盘'),
                ('quit', '退出程序'),
              ],
              onChanged: (value) => setState(() => _closeAction = value),
            ),
          ),
        ]),
        const SizedBox(height: 16),
        Align(
          alignment: Alignment.centerRight,
          child: FilledButton(onPressed: _save, child: const Text('保存')),
        ),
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
              onChanged: (value) => setState(() => _allowRemote = value),
            ),
          ),
          _SettingRow(
            icon: Icons.keyboard_outlined,
            title: '允许远程控制（键鼠）',
            subtitle: '关闭后，其他设备连接本机时默认仅能观看屏幕，无法使用键盘和鼠标',
            trailing: _switch(
              value: _allowControl,
              onChanged: (value) => setState(() => _allowControl = value),
            ),
          ),
        ]),
        const SizedBox(height: 14),
        _SettingsGroup(rows: [
          _SettingRow(
            icon: Icons.lock_outline_rounded,
            title: '远程协助连接本设备的方式',
            subtitle: '通过本机【设备 ID】和【设备验证码】即可发起远程协助',
            trailing: _dropdown(
              value: _connectMode,
              items: const [('code', '验证码连接'), ('password', '固定密码')],
              onChanged: (value) => setState(() => _connectMode = value),
            ),
          ),
          _SettingRow(
            icon: Icons.pin_outlined,
            title: '验证码连接',
            trailing: _dropdown(
              value: _codeMode,
              items: const [
                ('temp', '仅使用临时验证码'),
                ('both', '临时验证码 + 自定义'),
              ],
              onChanged: (value) => setState(() => _codeMode = value),
            ),
          ),
          _SettingRow(
            icon: Icons.badge_outlined,
            title: '自定义验证码',
            subtitle: '未设置',
            trailing: OutlinedButton(onPressed: () {}, child: const Text('修改')),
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
              onChanged: (value) => setState(() => _allowInsecureHttp = value),
            ),
          ),
          _SettingRow(
            icon: Icons.lock_clock_outlined,
            title: '客户端锁定',
            subtitle: '防止客户端设置被修改，保障数据与使用安全',
            trailing: _switch(
              value: _clientLock,
              onChanged: (value) => setState(() => _clientLock = value),
            ),
          ),
        ]),
        const SizedBox(height: 16),
        Align(
          alignment: Alignment.centerRight,
          child: FilledButton(onPressed: _save, child: const Text('保存')),
        ),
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
              value: _resolution,
              items: const [
                ('auto1080', '智能 1080P（自动）'),
                ('p720', '720P'),
                ('p1080', '1080P'),
                ('native', '跟随屏幕'),
              ],
              onChanged: (value) => setState(() => _resolution = value),
            ),
          ),
          _SettingRow(
            icon: Icons.graphic_eq_rounded,
            title: '视频编码',
            subtitle: '优先使用硬件编码器，兼容性最佳推荐 H.264',
            trailing: _dropdown(
              value: _codec,
              items: const [('h264', 'H.264'), ('hevc', 'H.265')],
              onChanged: (value) => setState(() => _codec = value),
            ),
          ),
          _SettingRow(
            icon: Icons.speed_rounded,
            title: '目标帧率',
            subtitle: '240 fps 建议配合 720p/540p 与硬件解码使用',
            trailing: _dropdown(
              value: _fps,
              items: const [
                ('30', '30 fps'),
                ('60', '60 fps'),
                ('120', '120 fps'),
                ('240', '240 fps'),
              ],
              onChanged: (value) => setState(() => _fps = value),
            ),
          ),
          _SettingRow(
            icon: Icons.tune_rounded,
            title: '目标码率',
            subtitle: '弱网环境下会自动触发动态码率平滑降档',
            trailing: _dropdown(
              value: _bitrate,
              items: const [
                ('4', '4 Mbps'),
                ('8', '8 Mbps'),
                ('14', '14 Mbps'),
                ('24', '24 Mbps'),
              ],
              onChanged: (value) => setState(() => _bitrate = value),
            ),
          ),
        ]),
        const SizedBox(height: 12),
        Row(
          children: [
            Text('修改后点击保存立即写入守护进程配置', style: NyaText.label),
            const Spacer(),
            FilledButton(onPressed: _save, child: const Text('保存')),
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
                  style: NyaText.body.copyWith(fontSize: 12.5),
                  decoration: const InputDecoration(
                    isDense: true,
                    contentPadding:
                        EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  ),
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
                  maxLines: 3,
                  style: NyaText.body.copyWith(fontSize: 12),
                  decoration: const InputDecoration(
                    isDense: true,
                    contentPadding:
                        EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  ),
                ),
              ),
            ),
            _SettingRow(
              icon: Icons.lan_outlined,
              title: 'P2P 优先使用实体网卡',
              trailing: _switch(
                value: _preferPhysicalUdp,
                onChanged: (value) => setState(() => _preferPhysicalUdp = value),
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        _SettingsGroup(
          title: '诊断日志',
          rows: [
            _SettingRow(
              icon: Icons.article_outlined,
              title: '最近事件',
              trailing: const SizedBox(),
            ),
          ],
        ),
        const SizedBox(height: 16),
        Align(
          alignment: Alignment.centerRight,
          child: FilledButton(onPressed: _save, child: const Text('保存')),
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
    required String value,
    required List<(String, String)> items,
    required ValueChanged<String> onChanged,
  }) {
    return DropdownButtonHideUnderline(
      child: DropdownButton<String>(
        value: value,
        isDense: true,
        dropdownColor: NyaColors.surfaceRaised,
        icon: const Icon(Icons.keyboard_arrow_down_rounded,
            size: 16, color: NyaColors.textMuted),
        style: NyaText.body.copyWith(fontSize: 12.5, color: NyaColors.text),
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

