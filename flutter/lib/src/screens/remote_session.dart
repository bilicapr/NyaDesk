import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../native/channel_port.dart';
import '../native/nya_app.dart';
import '../strings.dart';

class RemoteSessionPage extends StatefulWidget {
  const RemoteSessionPage({super.key, required this.app});
  final NyaApp app;

  @override
  State<RemoteSessionPage> createState() => _RemoteSessionPageState();
}

class _RemoteSessionPageState extends State<RemoteSessionPage> {
  bool tools = false;
  bool trackpad = false;
  bool keyboard = false;
  bool quick = false;
  bool confirmingDisconnect = false;
  final text = TextEditingController();
  NyaApp get app => widget.app;

  @override
  void initState() {
    super.initState();
    trackpad = app.controller['touchMode'] == 'trackpad';
    app.addListener(_sessionChanged);
  }

  void _sessionChanged() {
    if (!mounted) return;
    final mode = app.controller['touchMode'] == 'trackpad';
    if (trackpad != mode || (!app.hasControl && (keyboard || quick))) {
      setState(() {
        trackpad = mode;
        if (!app.hasControl) {
          keyboard = false;
          quick = false;
        }
      });
      if (!app.hasControl) {
        text.clear();
        FocusManager.instance.primaryFocus?.unfocus();
        unawaited(app.releaseInputs());
      }
    }
  }

  @override
  void dispose() {
    app.removeListener(_sessionChanged);
    unawaited(app.releaseInputs());
    text.dispose();
    super.dispose();
  }

  Future<void> _disconnect() async {
    if (confirmingDisconnect) return;
    confirmingDisconnect = true;
    final t = NyaStrings(Localizations.localeOf(context));
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        icon: const Icon(Icons.link_off),
        title: Text(t.text('disconnect')),
        content: Text(t.text('confirmDisconnect')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(t.text('cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(t.text('disconnect')),
          ),
        ],
      ),
    );
    if (confirm == true && mounted) await app.disconnect();
    confirmingDisconnect = false;
  }

  Future<void> _sendText() async {
    final value = text.text;
    if (value.isEmpty) return;
    if (await app.sendText(value) && mounted && text.text == value) {
      text.clear();
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    return AnimatedBuilder(
      animation: app,
      builder: (context, _) {
        final controller = app.controller;
        final connected = app.connected;
        final width = MediaQuery.sizeOf(context).width;
        return PopScope(
          canPop: !app.sessionActive,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) unawaited(_disconnect());
          },
          child: Scaffold(
            backgroundColor: Colors.black,
            resizeToAvoidBottomInset: false,
            body: Stack(
              fit: StackFit.expand,
              children: [
                app.canView
                    ? _remoteViewport(app)
                    : _ConnectionState(
                        state: '${controller['state'] ?? 'connecting'}',
                        error: '${controller['error'] ?? ''}',
                        app: app,
                      ),
                Positioned(
                  top: MediaQuery.paddingOf(context).top + 8,
                  left: MediaQuery.paddingOf(context).left + 12,
                  right: MediaQuery.paddingOf(context).right + 12,
                  child: Align(
                    alignment: Alignment.topCenter,
                    child: tools
                        ? ConstrainedBox(
                            constraints: BoxConstraints(maxWidth: width - 24),
                            child: _toolbar(t, connected),
                          )
                        : _statusCapsule(controller, connected, t),
                  ),
                ),
                if (quick && connected && app.hasControl)
                  Positioned(
                    left: MediaQuery.paddingOf(context).left + 12,
                    right: MediaQuery.paddingOf(context).right + 12,
                    bottom: MediaQuery.paddingOf(context).bottom + 12,
                    child: _quickPanel(),
                  ),
                if (keyboard && connected && app.hasControl)
                  Positioned(
                    left: MediaQuery.paddingOf(context).left + 16,
                    right: MediaQuery.paddingOf(context).right + 16,
                    bottom:
                        MediaQuery.paddingOf(context).bottom +
                        MediaQuery.viewInsetsOf(context).bottom +
                        12,
                    child: Material(
                      borderRadius: BorderRadius.circular(16),
                      color: Theme.of(context).colorScheme.surface,
                      child: TextField(
                        controller: text,
                        autofocus: true,
                        textInputAction: TextInputAction.send,
                        onSubmitted: (_) => unawaited(_sendText()),
                        decoration: InputDecoration(
                          hintText: t.text('keyboard'),
                          prefixIcon: const Icon(Icons.keyboard_alt_outlined),
                          suffixIcon: IconButton(
                            tooltip: t.text('send'),
                            onPressed: _sendText,
                            icon: const Icon(Icons.send),
                          ),
                          border: InputBorder.none,
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 14,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _statusCapsule(
    Map<String, Object?> controller,
    bool connected,
    NyaStrings t,
  ) => Material(
    color: Colors.black87,
    borderRadius: BorderRadius.circular(28),
    child: Tooltip(
      message: t.text('expandTools'),
      child: InkWell(
        borderRadius: BorderRadius.circular(28),
        onTap: () => setState(() => tools = true),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                connected ? Icons.circle : Icons.sync,
                color: connected ? Colors.greenAccent : Colors.orangeAccent,
                size: 12,
              ),
              const SizedBox(width: 9),
              Flexible(
                child: Text(
                  connected
                      ? '${t.text(app.hasControl ? 'fullControl' : 'viewOnly')} · ${(controller['rtt'] as num?)?.round() ?? '--'} ms'
                      : t.text(switch (controller['state']) {
                          'authorizing' => 'waitingApproval',
                          'failed' || 'closed' => 'sessionEnded',
                          _ => 'connecting',
                        }),
                  style: const TextStyle(color: Colors.white),
                ),
              ),
              const SizedBox(width: 8),
              const Icon(Icons.expand_more, color: Colors.white),
            ],
          ),
        ),
      ),
    ),
  );

  Widget _toolbar(NyaStrings t, bool connected) => Material(
    color: Colors.black87,
    borderRadius: BorderRadius.circular(20),
    child: Padding(
      padding: const EdgeInsets.all(6),
      child: Wrap(
        alignment: WrapAlignment.center,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 2,
        runSpacing: 2,
        children: [
          if (!app.isIOS)
            _tool(
              trackpad ? Icons.mouse_outlined : Icons.touch_app_outlined,
              t.text(trackpad ? 'directTouch' : 'trackpad'),
              () {
                unawaited(app.setTouchMode(!trackpad));
              },
              enabled: app.hasControl,
              active: trackpad,
            ),
          _tool(
            Icons.keyboard_outlined,
            t.text('keyboard'),
            () => setState(() {
              keyboard = !keyboard;
              quick = false;
            }),
            enabled: connected && app.hasControl,
            active: keyboard,
          ),
          _tool(
            Icons.tune,
            t.text('sessionQuality'),
            () => unawaited(_quality()),
            enabled: app.canView,
          ),
          _tool(
            Icons.keyboard_command_key,
            t.text('quickKeys'),
            () => setState(() {
              quick = !quick;
              keyboard = false;
            }),
            enabled: connected && app.hasControl,
            active: quick,
          ),
          if (!app.isIOS)
            _tool(
              Icons.fullscreen_exit,
              t.text('resetZoom'),
              app.resetZoom,
              enabled: app.canView,
            ),
          _tool(
            Icons.refresh,
            t.text('keyframe'),
            app.keyframe,
            enabled: app.canView,
          ),
          _tool(
            Icons.call_end,
            t.text('disconnect'),
            () => unawaited(_disconnect()),
            enabled: app.sessionActive,
          ),
          _tool(
            Icons.expand_less,
            t.text('collapseTools'),
            () => setState(() => tools = false),
          ),
        ],
      ),
    ),
  );

  Widget _tool(
    IconData icon,
    String tip,
    VoidCallback action, {
    bool enabled = true,
    bool active = false,
  }) => IconButton(
    tooltip: tip,
    onPressed: enabled ? action : null,
    color: active ? Theme.of(context).colorScheme.primary : Colors.white,
    icon: Icon(icon),
  );

  Future<void> _quality() async {
    final t = NyaStrings(Localizations.localeOf(context));
    var resolution = '${app.settings['resolution'] ?? 'auto'}';
    var codec = '${app.settings['codec'] ?? 'h264'}';
    var fps = (app.settings['fps'] as num?)?.toInt() ?? 60;
    var bitrate = (app.settings['bitrateKbps'] as num?)?.toInt() ?? 8000;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) => StatefulBuilder(
        builder: (context, redraw) => SafeArea(
          top: false,
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  t.text('sessionQuality'),
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                const SizedBox(height: 12),
                _qualityChoices<String>(
                  t.text('resolution'),
                  resolution,
                  {
                    'auto': t.text('auto'),
                    'native': t.text('native'),
                    '1080p': '1080p',
                    '720p': '720p',
                    '540p': '540p',
                  },
                  (v) {
                    resolution = v;
                    unawaited(app.quality(resolution: v));
                  },
                  redraw,
                ),
                if (!app.isIOS)
                  _qualityChoices<String>(
                    t.text('codec'),
                    codec,
                    {'h264': 'H.264', 'hevc': 'H.265 (HEVC)'},
                    (v) {
                      codec = v;
                      unawaited(app.quality(codec: v));
                    },
                    redraw,
                  ),
                _qualityChoices<int>(
                  t.text('fps'),
                  fps,
                  {30: '30 fps', 60: '60 fps', 90: '90 fps', 120: '120 fps'},
                  (v) {
                    fps = v;
                    unawaited(app.quality(fps: v));
                  },
                  redraw,
                ),
                _qualityChoices<int>(
                  t.text('bitrate'),
                  bitrate,
                  {
                    4000: '4 Mbps',
                    8000: '8 Mbps',
                    14000: '14 Mbps',
                    20000: '20 Mbps',
                  },
                  (v) {
                    bitrate = v;
                    unawaited(app.quality(bitrateKbps: v));
                  },
                  redraw,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _qualityChoices<T>(
    String title,
    T value,
    Map<T, String> values,
    ValueChanged<T> changed,
    StateSetter redraw,
  ) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 6),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: Theme.of(context).textTheme.titleSmall),
        const SizedBox(height: 4),
        Wrap(
          spacing: 6,
          runSpacing: 4,
          children: values.entries
              .map(
                (entry) => ChoiceChip(
                  label: Text(entry.value),
                  selected: value == entry.key,
                  onSelected: (_) => redraw(() => changed(entry.key)),
                ),
              )
              .toList(),
        ),
      ],
    ),
  );

  Widget _quickPanel() => Material(
    color: Colors.black87,
    borderRadius: BorderRadius.circular(18),
    child: Padding(
      padding: const EdgeInsets.all(8),
      child: Wrap(
        spacing: 4,
        runSpacing: 4,
        children: <Widget>[
          for (final entry in <(String, int)>[
            ('Esc', 0x29),
            ('Tab', 0x2b),
            ('Ctrl', 0xe0),
            ('Alt', 0xe2),
            ('Enter', 0x28),
            ('Delete', 0x4c),
            ('←', 0x50),
            ('↑', 0x52),
            ('↓', 0x51),
            ('→', 0x4f),
          ])
            ActionChip(
              label: Text(entry.$1),
              onPressed: () => unawaited(app.key(entry.$2)),
            ),
        ],
      ),
    ),
  );
}

Widget _remoteViewport(NyaApp app) {
  if (app.isIOS) {
    return UiKitView(
      viewType: ChannelPort.remoteSurface,
      creationParams: const <String, Object?>{},
      creationParamsCodec: const StandardMessageCodec(),
    );
  }
  return const AndroidView(
    viewType: ChannelPort.remoteSurface,
    creationParamsCodec: StandardMessageCodec(),
  );
}

class _ConnectionState extends StatelessWidget {
  const _ConnectionState({
    required this.state,
    required this.error,
    required this.app,
  });
  final String state;
  final String error;
  final NyaApp app;

  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    final terminal = state == 'failed' || state == 'closed';
    final message = switch (state) {
      'authorizing' => t.text('waitingApproval'),
      'connecting' => t.text('connecting'),
      'failed' => error.isEmpty ? t.text('peerOffline') : error,
      'closed' => t.text('sessionEnded'),
      _ => t.text('waitingVideo'),
    };
    return SafeArea(
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 86),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: Card(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (!terminal) const CircularProgressIndicator(),
                    const SizedBox(height: 16),
                    Text(message, textAlign: TextAlign.center),
                    if (state == 'authorizing') ...[
                      const SizedBox(height: 8),
                      Text(
                        t.text('pleaseApprove'),
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                    if (terminal) ...[
                      const SizedBox(height: 12),
                      FilledButton.icon(
                        onPressed: app.online && !app.connecting
                            ? app.retry
                            : null,
                        icon: const Icon(Icons.refresh),
                        label: Text(t.text('reconnect')),
                      ),
                      TextButton(
                        onPressed: app.disconnect,
                        child: Text(t.text('cancel')),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
