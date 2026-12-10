import 'package:flutter/material.dart';
import '../domain/signaling_endpoint.dart';
import '../native/nya_app.dart';
import '../strings.dart';
import '../widgets/components.dart';

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key, required this.app});
  final NyaApp app;
  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    return AnimatedBuilder(
      animation: app,
      builder: (context, _) {
        final s = app.settings;
        return PageFrame(
          title: t.text('settings'),
          children: [
            NyaCard(
              title: t.text('appearance'),
              icon: Icons.palette_outlined,
              child: Column(
                children: [
                  _select<ThemeMode>(
                    context,
                    title: t.text('theme'),
                    value: switch (app.theme) {
                      'light' => ThemeMode.light,
                      'dark' => ThemeMode.dark,
                      _ => ThemeMode.system,
                    },
                    items: {
                      ThemeMode.system: t.text('system'),
                      ThemeMode.light: t.text('light'),
                      ThemeMode.dark: t.text('dark'),
                    },
                    onChanged: (v) => app.setTheme(switch (v) {
                      ThemeMode.light => 'light',
                      ThemeMode.dark => 'dark',
                      _ => 'system',
                    }),
                  ),
                  _select<String>(
                    context,
                    title: t.text('language'),
                    value: app.language,
                    items: {
                      'system': t.text('system'),
                      'zh-Hans': '简体中文',
                      'zh-Hant': '繁體中文',
                      'en': 'English',
                      'ja': '日本語',
                    },
                    onChanged: app.setLanguage,
                  ),
                ],
              ),
            ),
            NyaCard(
              title: t.text('network'),
              icon: Icons.cloud_outlined,
              child: Column(
                children: [
                  _LiveText(
                    label: t.text('serverUrl'),
                    hint: t.text('serverUrlHint'),
                    initial: '${s['serverUrl'] ?? ''}',
                    onChanged: (v) => app.update('serverUrl', v),
                    keyboard: TextInputType.url,
                    normalize: SignalingEndpoint.normalize,
                  ),
                  if (app.serverNeedsSetup)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Text(
                        t.text('serverLoopbackWarning'),
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    ),
                  _LiveText(
                    label: t.text('stun'),
                    initial: '${s['stun'] ?? ''}',
                    onChanged: (v) => app.update('stun', v),
                    lines: 2,
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(t.text('relay')),
                    value: s['enableRelay'] == true,
                    onChanged: (v) => app.update('enableRelay', v),
                  ),
                  if (s['enableRelay'] == true)
                    _LiveText(
                      label: t.text('relayUrl'),
                      initial: '${s['relayUrl'] ?? ''}',
                      onChanged: (v) => app.update('relayUrl', v),
                      keyboard: TextInputType.url,
                      normalize: SignalingEndpoint.normalize,
                    ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(t.text('insecureHttp')),
                    value: s['allowInsecureHttp'] == true,
                    onChanged: (v) => app.update('allowInsecureHttp', v),
                  ),
                ],
              ),
            ),
            if (app.canShare)
              NyaCard(
                title: t.text('privacy'),
                icon: Icons.security_outlined,
                child: Column(
                  children: [
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(t.text('autoAccept')),
                      value: s['autoAccept'] == true,
                      onChanged: (v) => app.update('autoAccept', v),
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(t.text('allowInput')),
                      value: s['allowControl'] == true,
                      onChanged: (v) => app.update('allowControl', v),
                    ),
                    _select<String>(
                      context,
                      title: t.text('pairing'),
                      value: '${s['pairingMode'] ?? 'temporary'}',
                      items: {
                        'temporary': t.text('temporaryCode'),
                        'custom': t.text('customCode'),
                      },
                      onChanged: (v) => app.update('pairingMode', v),
                    ),
                    if (s['pairingMode'] == 'custom')
                      _LiveText(
                        label: t.text('customCode'),
                        hint: t.text('customCodeHint'),
                        initial: '${s['pairingCustomCode'] ?? ''}',
                        onChanged: (v) => app.update('pairingCustomCode', v),
                        secret: true,
                      ),
                  ],
                ),
              ),
            if (app.canShare)
              NyaCard(
                title: t.text('videoQuality'),
                icon: Icons.tune,
                child: Column(
                  children: [
                    _select<String>(
                      context,
                      title: t.text('resolution'),
                      value: '${s['resolution'] ?? 'auto'}',
                      items: {
                        'auto': t.text('auto'),
                        'native': t.text('native'),
                        '1080p': '1080p',
                        '720p': '720p',
                        '540p': '540p',
                      },
                      onChanged: (v) => app.update('resolution', v),
                    ),
                    _select<String>(
                      context,
                      title: t.text('codec'),
                      value: '${s['codec'] ?? 'h264'}',
                      items: {'h264': 'H.264', 'hevc': 'H.265 (HEVC)'},
                      onChanged: (v) => app.update('codec', v),
                    ),
                    _select<int>(
                      context,
                      title: t.text('fps'),
                      value: (s['fps'] as num?)?.toInt() ?? 60,
                      items: {
                        30: '30 fps',
                        60: '60 fps',
                        90: '90 fps',
                        120: '120 fps',
                        144: '144 fps',
                      },
                      onChanged: (v) => app.update('fps', v),
                    ),
                    _select<int>(
                      context,
                      title: t.text('bitrate'),
                      value: (s['bitrateKbps'] as num?)?.toInt() ?? 8000,
                      items: {
                        4000: '4 Mbps',
                        8000: '8 Mbps',
                        14000: '14 Mbps',
                        20000: '20 Mbps',
                        30000: '30 Mbps',
                      },
                      onChanged: (v) => app.update('bitrateKbps', v),
                    ),
                  ],
                ),
              ),
          ],
        );
      },
    );
  }
}

Widget _select<T>(
  BuildContext context, {
  required String title,
  required T value,
  required Map<T, String> items,
  required ValueChanged<T> onChanged,
}) => Padding(
  padding: const EdgeInsets.symmetric(vertical: 5),
  child: DropdownButtonFormField<T>(
    key: ValueKey((title, value)),
    initialValue: items.containsKey(value) ? value : items.keys.first,
    isExpanded: true,
    decoration: InputDecoration(labelText: title),
    items: items.entries
        .map(
          (e) => DropdownMenuItem<T>(
            value: e.key,
            child: Text(e.value, overflow: TextOverflow.ellipsis),
          ),
        )
        .toList(),
    onChanged: (v) {
      if (v != null) onChanged(v);
    },
  ),
);

class _LiveText extends StatefulWidget {
  const _LiveText({
    required this.label,
    required this.initial,
    required this.onChanged,
    this.keyboard = TextInputType.text,
    this.lines = 1,
    this.secret = false,
    this.hint = '',
    this.normalize,
  });
  final String label, initial, hint;
  final ValueChanged<String> onChanged;
  final TextInputType keyboard;
  final int lines;
  final bool secret;
  final String Function(String)? normalize;
  @override
  State<_LiveText> createState() => _LiveTextState();
}

class _LiveTextState extends State<_LiveText> {
  late final controller = TextEditingController(text: widget.initial);
  final focus = FocusNode();
  @override
  void initState() {
    super.initState();
    focus.addListener(_onFocusChanged);
  }

  void _onFocusChanged() {
    if (!focus.hasFocus) _commit();
  }

  /// Rewrites the address once editing ends so typed host:port values are
  /// stored with a scheme and without a trailing slash.
  void _commit() {
    final normalized = widget.normalize?.call(controller.text);
    if (normalized == null || normalized == controller.text) return;
    controller.text = normalized;
    widget.onChanged(normalized);
  }

  @override
  void didUpdateWidget(covariant _LiveText old) {
    super.didUpdateWidget(old);
    if (old.initial != widget.initial && !focus.hasFocus) {
      controller.text = widget.initial;
    }
  }

  @override
  void dispose() {
    focus.removeListener(_onFocusChanged);
    focus.dispose();
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 5),
    child: TextField(
      controller: controller,
      focusNode: focus,
      keyboardType: widget.keyboard,
      maxLines: widget.secret ? 1 : widget.lines,
      obscureText: widget.secret,
      autocorrect: false,
      enableSuggestions: false,
      decoration: InputDecoration(
        labelText: widget.label,
        hintText: widget.hint,
      ),
      onChanged: widget.onChanged,
      onSubmitted: (_) => _commit(),
    ),
  );
}
