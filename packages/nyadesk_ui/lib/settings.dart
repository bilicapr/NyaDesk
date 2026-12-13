import 'package:flutter/material.dart';
import 'package:nyadesk_ui/nyadesk_ui.dart';
import 'package:nyadesk_ui/strings.dart';

/// Localize settings-specific copy not covered by the shared string catalog.
extension SettingsText on NyaStrings {
  String settingsText(String en, String hans, String hant, String ja) =>
      pick(en, hans, hant, ja);
}

/// A controlled field. The platform remains the source of persisted values.
typedef Preference<T> = ({T value, ValueChanged<T> change});

@immutable
class HostSettings {
  const HostSettings({
    required this.control,
    required this.pairing,
    required this.resolution,
    required this.codec,
    required this.fps,
    required this.bitrateKbps,
    this.extraResolutions = const {},
    this.extraRates = const [],
    this.extraBitrates = const [],
    this.bothCodes = false,
  });
  final Preference<bool> control;
  final Preference<String> pairing, resolution, codec;
  final Preference<int> fps, bitrateKbps;
  final Map<String, String> extraResolutions;
  final List<int> extraRates, extraBitrates;
  final bool bothCodes;
}

enum _Group { general, security, quality, network }

/// Embedded shells use pinned tabs. Pushed routes keep their back button and
/// continuous scroll. Both render the same fields and capability-gated groups.
class SharedSettingsPage extends StatefulWidget {
  const SharedSettingsPage({
    super.key,
    required this.language,
    required this.theme,
    required this.insecureHttp,
    required this.network,
    this.host,
    this.locale,
    this.embedded = false,
    this.generalExtras = const [],
    this.securityBefore = const [],
    this.securityAfter = const [],
    this.customCode,
  });
  final Preference<String> language, theme;
  final Preference<bool> insecureHttp;
  final HostSettings? host;
  final bool embedded;
  final Locale? locale;
  final List<Widget> network, generalExtras, securityBefore, securityAfter;
  final Widget? customCode;
  @override
  State<SharedSettingsPage> createState() => _SharedSettingsPageState();
}

class _SharedSettingsPageState extends State<SharedSettingsPage> {
  _Group selected = _Group.general;
  bool get embedded => widget.embedded;
  @override
  void didUpdateWidget(SharedSettingsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.host == null &&
        (selected == _Group.security || selected == _Group.quality)) {
      selected = _Group.general;
    }
  }

  Widget choice<T extends Object>(
    String title,
    Preference<T> pref,
    Map<T, String> options, {
    String? subtitle,
  }) {
    final entries = {...options};
    // Preserve older or externally configured values without writing a default.
    entries.putIfAbsent(pref.value, () => pref.value.toString());
    return _Row(
      label: title,
      subtitle: subtitle,
      child: DropdownButton<T>(
        isExpanded: true,
        value: pref.value,
        items: [
          for (final e in entries.entries)
            DropdownMenuItem(
              value: e.key,
              child: Text(
                e.value,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
        ],
        onChanged: (v) {
          if (v != null && v != pref.value) pref.change(v);
        },
      ),
    );
  }

  Widget toggle(String label, Preference<bool> pref, {String? subtitle}) =>
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(label),
        subtitle: subtitle == null ? null : Text(subtitle),
        value: pref.value,
        onChanged: pref.change,
      );

  @override
  Widget build(BuildContext context) {
    final locale = widget.locale ?? Localizations.localeOf(context);
    final t = NyaStrings(locale);
    final host = widget.host;
    final local = t.settingsText;
    // Keep established desktop labels for existing Simplified Chinese users.
    String field(String key, String desktopLabel) =>
        embedded && t.language == 'zh-Hans' ? desktopLabel : t.text(key);
    String? hint(String en, String hans, String hant, String ja) =>
        embedded ? local(en, hans, hant, ja) : null;

    // Both tags are in use. Show one choice without rewriting the saved tag.
    final simplified = switch (widget.language.value) {
      'zh' => 'zh',
      'zh-Hans' => 'zh-Hans',
      _ => embedded ? 'zh' : 'zh-Hans',
    };
    final language = choice(field('language', '界面语言'), widget.language, {
      'system': t.text('system'),
      simplified: '简体中文',
      'zh-Hant': '繁體中文',
      'en': 'English',
      'ja': '日本語',
    });
    final theme = _Row(
      label: t.text('theme'),
      child: AppearancePicker(
        value: widget.theme.value,
        onChanged: widget.theme.change,
        locale: locale,
      ),
    );
    final http = toggle(
      field('insecureHttp', '允许不安全 HTTP 信令'),
      widget.insecureHttp,
      subtitle: hint(
        'Testing only: HTTP sends the device token in plain text. By default, HTTP is limited to loopback addresses.',
        '仅测试环境使用：明文传输设备令牌（http 默认仅允许回环地址）',
        '僅供測試：HTTP 會以明文傳送裝置權杖，預設僅允許回送位址。',
        'テスト専用です。HTTP ではデバイストークンが平文で送信されます。既定ではループバックアドレスのみ許可されます。',
      ),
    );
    final groups = <_Group, ({String label, IconData icon, List<Widget> children})>{
      _Group.general: (
        label: embedded
            ? local('General', '常规', '一般', '一般')
            : t.text('appearance'),
        icon: Icons.palette_outlined,
        children: [
          if (embedded) language,
          theme,
          if (!embedded) language,
          ...widget.generalExtras,
        ],
      ),
      _Group.network: (
        label: embedded
            ? local('Network', '网络', '網路', 'ネットワーク')
            : t.text('network'),
        icon: Icons.cloud_outlined,
        children: [...widget.network, if (!embedded || host == null) http],
      ),
      if (host != null) ...{
        _Group.security: (
          label: embedded
              ? local('Security', '安全', '安全', 'セキュリティ')
              : t.text('privacy'),
          icon: Icons.security_outlined,
          children: [
            ...widget.securityBefore,
            toggle(
              field('allowInput', '允许远程控制（键鼠）'),
              host.control,
              subtitle: hint(
                'When off, other devices can view this screen but cannot use the keyboard or mouse by default.',
                '关闭后，其他设备连接本机时默认仅能观看屏幕，无法使用键盘和鼠标',
                '關閉後，其他裝置連線至本機時預設只能觀看畫面，無法使用鍵盤和滑鼠。',
                'オフにすると、接続したデバイスは既定で画面の閲覧のみ可能になり、キーボードやマウスは使えません。',
              ),
            ),
            choice(
              field('pairing', '验证方式'),
              host.pairing,
              {
                'temporary': embedded
                    ? local('Temporary only', '仅临时验证码', '僅臨時驗證碼', '一時コードのみ')
                    : t.text('temporaryCode'),
                'custom': embedded
                    ? local('Custom only', '仅固定验证码', '僅固定驗證碼', 'カスタムコードのみ')
                    : t.text('customCode'),
                if (host.bothCodes)
                  'both': local(
                    'Temporary + custom',
                    '临时 + 固定验证码',
                    '臨時 + 固定驗證碼',
                    '一時 + カスタムコード',
                  ),
              },
              subtitle: hint(
                'Use this device ID and pairing code to request remote assistance.',
                '通过本机【设备 ID】和【设备验证码】即可发起远程协助',
                '使用本機的裝置 ID 與驗證碼即可發起遠端協助。',
                'このデバイスの ID とペアリングコードでリモートサポートを開始できます。',
              ),
            ),
            if (widget.customCode != null) widget.customCode!,
            if (embedded) http,
            ...widget.securityAfter,
          ],
        ),
        _Group.quality: (
          label: embedded
              ? local('Video quality', '画质', '畫質', '画質')
              : t.text('videoQuality'),
          icon: Icons.tune,
          children: [
            choice(
              t.text('resolution'),
              host.resolution,
              {
                'auto': field('auto', '智能（自动）'),
                'native': field('native', '跟随屏幕'),
                ...host.extraResolutions,
                '1080p': embedded ? '1080P' : '1080p',
                '720p': embedded ? '720P' : '720p',
              },
              subtitle: hint(
                'When hosting, video quality settings apply when the connection is accepted.',
                '画质在对方接受连接时生效（本机作为被控端）',
                '本機作為受控端時，畫質設定會在接受連線時生效。',
                'このデバイスがホストの場合、接続の承認時に画質設定が適用されます。',
              ),
            ),
            choice(
              field('codec', '视频编码'),
              host.codec,
              {'h264': 'H.264', 'hevc': embedded ? 'H.265' : 'H.265 (HEVC)'},
              subtitle: hint(
                'Hardware encoding is preferred. Use H.264 for the best compatibility.',
                '优先使用硬件编码器，兼容性最佳推荐 H.264',
                '優先使用硬體編碼器。建議選擇 H.264 以獲得最佳相容性。',
                'ハードウェアエンコーダーを優先します。互換性を重視する場合は H.264 をお勧めします。',
              ),
            ),
            choice(
              field('fps', '目标帧率'),
              host.fps,
              {
                for (final fps in [
                  30,
                  60,
                  90,
                  120,
                  144,
                  ...host.extraRates,
                  host.fps.value,
                ])
                  fps: '$fps fps',
              },
              subtitle: hint(
                'For high frame rates, use 720p and hardware decoding.',
                '高帧率建议配合 720p 与硬件解码使用',
                '高影格率建議搭配 720p 與硬體解碼。',
                '高フレームレートでは 720p とハードウェアデコードをお勧めします。',
              ),
            ),
            choice(
              field('bitrate', '目标码率'),
              host.bitrateKbps,
              {
                for (final kbps in [
                  4000,
                  8000,
                  14000,
                  ...host.extraBitrates,
                  host.bitrateKbps.value,
                ])
                  kbps: kbps % 1000 == 0
                      ? '${kbps ~/ 1000} Mbps'
                      : t.text('kbpsSuffix', {'count': kbps}),
              },
              subtitle: hint(
                'The bitrate drops automatically on poor connections.',
                '弱网环境下会自动触发动态码率平滑降档',
                '網路不穩時會自動逐步降低位元率。',
                '通信が不安定な場合はビットレートを自動的に下げます。',
              ),
            ),
          ],
        ),
      },
    };
    Widget section(_Group id) {
      final group = groups[id]!;
      return Card(
        key: ValueKey(id),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!embedded) ...[
                Row(
                  children: [
                    Icon(
                      group.icon,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        group.label,
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
              ],
              ...group.children,
            ],
          ),
        ),
      );
    }

    final title = Text(
      t.text('settings'),
      style: Theme.of(context).textTheme.titleLarge,
    );
    if (!embedded)
      return Scaffold(
        appBar: AppBar(title: title),
        body: SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(12),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 900),
                child: Column(
                  children: [for (final id in groups.keys) section(id)],
                ),
              ),
            ),
          ),
        ),
      );
    return Padding(
      padding: const EdgeInsets.fromLTRB(22, 20, 22, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          title,
          const SizedBox(height: 12),
          Wrap(
            children: [
              for (final id in _Group.values.where(groups.containsKey))
                TextButton(
                  onPressed: () => setState(() => selected = id),
                  style: TextButton.styleFrom(
                    foregroundColor: selected == id
                        ? Theme.of(context).colorScheme.primary
                        : Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                  child: Text(groups[id]!.label),
                ),
            ],
          ),
          const SizedBox(height: 10),
          Expanded(
            child: SingleChildScrollView(
              key: ValueKey(selected),
              child: section(selected),
            ),
          ),
        ],
      ),
    );
  }
}

class _Row extends StatelessWidget {
  const _Row({required this.label, required this.child, this.subtitle});
  final String label;
  final String? subtitle;
  final Widget child;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 6),
    child: LayoutBuilder(
      builder: (context, c) {
        final text = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label),
            if (subtitle != null)
              Text(subtitle!, style: Theme.of(context).textTheme.bodySmall),
          ],
        );
        final field = Semantics(label: label, child: child);
        if (c.maxWidth < 440 || MediaQuery.textScalerOf(context).scale(14) > 21)
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [text, field],
          );
        return Row(
          children: [
            Expanded(child: text),
            const SizedBox(width: 16),
            SizedBox(width: 200, child: field),
          ],
        );
      },
    ),
  );
}
