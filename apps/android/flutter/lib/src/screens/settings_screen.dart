import 'package:flutter/material.dart';
import 'package:nyadesk_ui/settings.dart';
import 'package:nyadesk_ui/strings.dart';
import '../domain/signaling_endpoint.dart';
import '../native/nya_app.dart';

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
        return SharedSettingsPage(
          locale: t.locale,
          theme: (value: app.theme, change: app.setTheme),
          language: (value: app.language, change: app.setLanguage),
          insecureHttp: (
            value: s['allowInsecureHttp'] == true,
            change: (v) => app.update('allowInsecureHttp', v),
          ),
          network: [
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
          ],
          securityBefore: [
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(t.text('autoAccept')),
              value: s['autoAccept'] == true,
              onChanged: (v) => app.update('autoAccept', v),
            ),
          ],
          customCode: s['pairingMode'] == 'custom'
              ? _LiveText(
                  label: t.text('customCode'),
                  hint: t.text('customCodeHint'),
                  initial: '${s['pairingCustomCode'] ?? ''}',
                  onChanged: (v) => app.update('pairingCustomCode', v),
                  secret: true,
                )
              : null,
          host: !app.canShare
              ? null
              : HostSettings(
                  control: (
                    value: s['allowControl'] == true,
                    change: (v) => app.update('allowControl', v),
                  ),
                  pairing: (
                    value: (s['pairingMode'] ?? 'temporary').toString(),
                    change: (v) => app.update('pairingMode', v),
                  ),
                  resolution: (
                    value: (s['resolution'] ?? 'auto').toString(),
                    change: (v) => app.update('resolution', v),
                  ),
                  codec: (
                    value: (s['codec'] ?? 'h264').toString(),
                    change: (v) => app.update('codec', v),
                  ),
                  fps: (
                    value: (s['fps'] as num?)?.toInt() ?? 60,
                    change: (v) => app.update('fps', v),
                  ),
                  bitrateKbps: (
                    value: (s['bitrateKbps'] as num?)?.toInt() ?? 8000,
                    change: (v) => app.update('bitrateKbps', v),
                  ),
                  extraResolutions: const {'540p': '540p'},
                  extraBitrates: const [20000, 30000],
                ),
        );
      },
    );
  }
}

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
