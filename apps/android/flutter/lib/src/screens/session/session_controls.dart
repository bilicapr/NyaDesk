import 'dart:async';

import 'package:flutter/material.dart';

import '../../native/nya_app.dart';
import '../../strings.dart';

enum SessionPanel {
  details('connectionDetails'),
  keyboard('keyboard'),
  shortcuts('shortcuts'),
  navigation('navigation'),
  display('sessionDisplay');

  const SessionPanel(this.label);
  final String label;

  bool get needsInput => switch (this) {
    keyboard || shortcuts || navigation => true,
    details || display => false,
  };
}

/// Compact translucent entry pinned to the video edge; opens the tools panel.
class SessionToolsEntry extends StatelessWidget {
  const SessionToolsEntry({
    super.key,
    required this.open,
    required this.dimmed,
    required this.onPressed,
  });

  final bool open;
  final bool dimmed;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    final scheme = Theme.of(context).colorScheme;
    final label = t.text(open ? 'collapseTools' : 'expandTools');
    return Opacity(
      opacity: dimmed ? 0.48 : 0.92,
      child: Material(
        color: scheme.surface.withValues(alpha: 0.72),
        elevation: 4,
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: Tooltip(
          message: label,
          child: Semantics(
            button: true,
            label: label,
            child: InkWell(
              onTap: onPressed,
              customBorder: const CircleBorder(),
              child: SizedBox.square(
                dimension: 46,
                child: Icon(
                  open ? Icons.close : Icons.tune,
                  size: 22,
                  color: scheme.onSurface,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Floating tools panel shown over the video. It never takes layout space.
class SessionToolsPanel extends StatelessWidget {
  const SessionToolsPanel({
    super.key,
    required this.app,
    required this.openPanel,
    required this.togglePointer,
    required this.pointerOpen,
    required this.mouseBarVisible,
    required this.toggleMouseBar,
    required this.onClose,
    required this.onHide,
    this.onInteraction,
  });

  final NyaApp app;
  final ValueChanged<SessionPanel> openPanel;
  final VoidCallback togglePointer;
  final bool pointerOpen;
  final bool mouseBarVisible;
  final VoidCallback toggleMouseBar;
  final VoidCallback onClose;
  final VoidCallback onHide;
  final VoidCallback? onInteraction;

  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final inputEnabled = app.videoReady && app.hasControl;
    final trackpad = app.controller['touchMode'] == 'trackpad';
    final actions = <Widget>[
      if (inputEnabled) ...[
        if (!app.isIOS)
          _ControlButton(
            icon: trackpad ? Icons.mouse_outlined : Icons.touch_app_outlined,
            label: t.text(trackpad ? 'trackpad' : 'directTouch'),
            onTap: togglePointer,
          ),
        if (!app.isIOS)
          _ControlButton(
            icon: mouseBarVisible ? Icons.mouse : Icons.mouse_outlined,
            label: t.text('mouseBar'),
            onTap: toggleMouseBar,
          ),
        _ControlButton(
          icon: Icons.keyboard_outlined,
          label: t.text('keyboard'),
          onTap: () => openPanel(SessionPanel.keyboard),
        ),
        _ControlButton(
          icon: Icons.bolt_outlined,
          label: t.text('quickKeys'),
          onTap: () => openPanel(SessionPanel.shortcuts),
        ),
        if (app.peerIsAndroid)
          _ControlButton(
            icon: Icons.navigation_outlined,
            label: t.text('navigation'),
            onTap: () => openPanel(SessionPanel.navigation),
          ),
      ],
      if (app.hasControl)
        _ControlButton(
          icon: Icons.upload_file_outlined,
          label: t.text('sendFile'),
          onTap: () => unawaited(app.pickAndSendFile()),
        ),
      if (app.hasControl)
        _ControlButton(
          icon: app.privacyScreenOn
              ? Icons.desktop_access_disabled
              : Icons.desktop_access_disabled_outlined,
          label: t.text('privacyScreen'),
          onTap: () => unawaited(app.monitorPower(!app.privacyScreenOn)),
        ),
      if (app.hasControl && !app.isIOS)
        _ControlButton(
          icon: app.clipboardSync
              ? Icons.content_paste
              : Icons.content_paste_off_outlined,
          label: t.text(
            app.clipboardSync ? 'clipboardSyncOn' : 'clipboardSyncOff',
          ),
          onTap: () => unawaited(app.setClipboardSync(!app.clipboardSync)),
        ),
      if (app.canView)
        _ControlButton(
          icon: app.audioMuted
              ? Icons.volume_off_outlined
              : Icons.volume_up_outlined,
          label: t.text(app.audioMuted ? 'unmuteAudio' : 'muteAudio'),
          onTap: () => unawaited(app.setAudioMuted(!app.audioMuted)),
        ),
      _ControlButton(
        icon: Icons.tune,
        label: t.text('sessionDisplay'),
        onTap: () => openPanel(SessionPanel.display),
      ),
      _ControlButton(
        icon: Icons.network_check,
        label: t.text('connectionDetails'),
        onTap: () => openPanel(SessionPanel.details),
      ),
      _ControlButton(
        icon: Icons.fullscreen_exit,
        label: t.text('fullscreen'),
        onTap: onHide,
      ),
    ];
    return Listener(
      onPointerDown: (_) => onInteraction?.call(),
      child: Material(
        color: scheme.surface.withValues(alpha: 0.94),
        elevation: 8,
        borderRadius: BorderRadius.circular(20),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 320),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(10, 6, 10, 10),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.only(left: 8),
                        child: Text(
                          t.text('sessionActions'),
                          style: theme.textTheme.titleMedium,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: t.text('collapseTools'),
                      onPressed: onClose,
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
                if (pointerOpen) ...[
                  SessionPointerControls(
                    app: app,
                    onClose: togglePointer,
                    embedded: true,
                  ),
                  const Divider(height: 12),
                ],
                Wrap(
                  children: [
                    for (final action in actions)
                      SizedBox(width: 70, child: action),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ControlButton extends StatelessWidget {
  const _ControlButton({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Tooltip(
      message: label,
      excludeFromSemantics: true,
      child: Semantics(
        button: true,
        label: label,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(14),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 54, minWidth: 48),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 2),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: 23, color: theme.colorScheme.primary),
                  const SizedBox(height: 4),
                  ExcludeSemantics(
                    child: Text(
                      label,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.labelSmall,
                    ),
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

class SessionSheet extends StatelessWidget {
  const SessionSheet({super.key, required this.title, required this.child});

  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(title, style: theme.textTheme.titleLarge),
                  ),
                  IconButton(
                    tooltip: MaterialLocalizations.of(
                      context,
                    ).closeButtonTooltip,
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              child,
            ],
          ),
        ),
      ),
    );
  }
}

class SessionFileTransferBanner extends StatelessWidget {
  const SessionFileTransferBanner({super.key, required this.transfer});

  final NyaFileTransfer transfer;

  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    final theme = Theme.of(context);
    final preparing = transfer.preparing;
    final percent = (transfer.progress * 100).round();
    return Material(
      color: theme.colorScheme.surfaceContainerHigh,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
        child: Row(
          children: [
            Icon(
              Icons.upload_file_outlined,
              size: 20,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    preparing
                        ? t.text('filePreparing')
                        : '${t.text('fileSending')} $percent%',
                    style: theme.textTheme.labelMedium,
                  ),
                  const SizedBox(height: 4),
                  LinearProgressIndicator(
                    value: preparing ? null : transfer.progress,
                    minHeight: 4,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class SessionPrivacyBanner extends StatelessWidget {
  const SessionPrivacyBanner({
    super.key,
    required this.onExit,
    this.onInteraction,
  });

  final VoidCallback onExit;
  final VoidCallback? onInteraction;

  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final foreground = scheme.onTertiaryContainer;
    return Listener(
      onPointerDown: (_) => onInteraction?.call(),
      child: Material(
        color: scheme.tertiaryContainer,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
          child: Row(
            children: [
              Icon(Icons.visibility_off_outlined, size: 20, color: foreground),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  t.text('privacyScreenOn'),
                  style: theme.textTheme.bodySmall?.copyWith(color: foreground),
                ),
              ),
              const SizedBox(width: 8),
              TextButton(
                onPressed: onExit,
                child: Text(t.text('exitPrivacyScreen')),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class SessionPointerControls extends StatelessWidget {
  const SessionPointerControls({
    super.key,
    required this.app,
    required this.onClose,
    this.embedded = false,
  });

  final NyaApp app;
  final VoidCallback onClose;
  final bool embedded;

  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    final trackpad = app.controller['touchMode'] == 'trackpad';
    return Material(
      color: Theme.of(context).colorScheme.surfaceContainerLow,
      borderRadius: embedded ? BorderRadius.circular(14) : null,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: embedded ? 220 : 148),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(12, 4, 4, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Wrap(
                      spacing: 8,
                      children: [
                        ChoiceChip(
                          label: Text(t.text('directTouch')),
                          selected: !trackpad,
                          onSelected: (_) => unawaited(app.setTouchMode(false)),
                        ),
                        ChoiceChip(
                          label: Text(t.text('trackpad')),
                          selected: trackpad,
                          onSelected: (_) => unawaited(app.setTouchMode(true)),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: MaterialLocalizations.of(
                      context,
                    ).closeButtonTooltip,
                    icon: const Icon(Icons.close),
                    onPressed: onClose,
                  ),
                ],
              ),
              if (trackpad)
                _mouseActions(t)
              else
                Text(t.text('directTouchHelp')),
            ],
          ),
        ),
      ),
    );
  }

  Widget _mouseActions(NyaStrings t) => Row(
    children: [
      for (final (button, label) in [
        (1, 'leftClick'),
        (3, 'middleClick'),
        (2, 'rightClick'),
      ])
        Expanded(
          child: TextButton(
            style: TextButton.styleFrom(
              minimumSize: const Size(48, 48),
              padding: const EdgeInsets.symmetric(horizontal: 2),
            ),
            onPressed: () => unawaited(app.mouseClick(button)),
            child: Text(t.text(label), textAlign: TextAlign.center),
          ),
        ),
      IconButton(
        onPressed: () => unawaited(app.mouseScroll(1)),
        icon: const Icon(Icons.arrow_upward),
        tooltip: t.text('scrollUp'),
      ),
      IconButton(
        onPressed: () => unawaited(app.mouseScroll(-1)),
        icon: const Icon(Icons.arrow_downward),
        tooltip: t.text('scrollDown'),
      ),
    ],
  );
}

class SessionNavigationKeys extends StatelessWidget {
  const SessionNavigationKeys({super.key, required this.app});

  final NyaApp app;

  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    return Row(
      children: [
        Expanded(
          child: _ControlButton(
            icon: Icons.arrow_back,
            label: t.text('navBack'),
            onTap: () => unawaited(app.key(0x29)), // HID Escape
          ),
        ),
        Expanded(
          child: _ControlButton(
            icon: Icons.home_outlined,
            label: t.text('navHome'),
            onTap: () => unawaited(app.key(0x4a)), // HID Home
          ),
        ),
        Expanded(
          child: _ControlButton(
            icon: Icons.crop_square,
            label: t.text('navRecents'),
            // Left Alt + Tab opens Android's recent tasks.
            onTap: () => unawaited(app.combo([0xe2, 0x2b])),
          ),
        ),
      ],
    );
  }
}

class SessionKeyboard extends StatefulWidget {
  const SessionKeyboard({super.key, required this.app});
  final NyaApp app;

  @override
  State<SessionKeyboard> createState() => _SessionKeyboardState();
}

class _SessionKeyboardState extends State<SessionKeyboard> {
  final _input = TextEditingController();
  Future<void> _queue = Future.value();
  String _sent = '';
  bool _suppress = false;

  @override
  void initState() {
    super.initState();
    _input.addListener(_onInputChanged);
  }

  /// Text the IME has committed; an active composition (pinyin etc.) stays local
  /// until a candidate is chosen so we never type half-composed letters remotely.
  String get _committedText {
    final value = _input.value;
    final composing = value.composing;
    if (!composing.isValid || composing.isCollapsed) return value.text;
    final start = composing.start.clamp(0, value.text.length);
    final end = composing.end.clamp(start, value.text.length);
    return value.text.replaceRange(start, end, '');
  }

  void _onInputChanged() => _flush();

  void _enqueue(Future<void> Function() action) {
    _queue = _queue.then((_) => action()).catchError((Object _) {});
  }

  /// Sends only the delta: backspace for the changed tail, then the new text.
  /// The host turns key_text into Unicode typing, so deletions must be HID keys.
  void _flush() {
    if (_suppress) return;
    final current = _committedText;
    if (current == _sent) return;

    var prefix = 0;
    final limit = current.length < _sent.length ? current.length : _sent.length;
    while (prefix < limit &&
        current.codeUnitAt(prefix) == _sent.codeUnitAt(prefix)) {
      prefix++;
    }
    final deletions = _sent.length - prefix;
    final insertion = current.substring(prefix);
    _sent = current;
    if (deletions == 0 && insertion.isEmpty) return;

    _enqueue(() async {
      for (var i = 0; i < deletions; i++) {
        await widget.app.key(0x2a); // HID Backspace
      }
      if (insertion.isNotEmpty) await widget.app.sendText(insertion);
    });
  }

  void _sendEnter() {
    final value = _input.value;
    if (value.composing.isValid && !value.composing.isCollapsed) {
      // Commit the current IME composition before the Enter keystroke.
      _input.value = value.copyWith(composing: TextRange.empty);
    }
    _flush();
    _enqueue(() => widget.app.key(0x28)); // HID Enter
  }

  /// Clears the local mirror without deleting text on the remote side, so typing
  /// can continue past the field length limit.
  void _clearMirror() {
    _suppress = true;
    _input.value = TextEditingValue.empty;
    _sent = '';
    _suppress = false;
  }

  @override
  void dispose() {
    _input.removeListener(_onInputChanged);
    _input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        TextField(
          controller: _input,
          autofocus: true,
          autocorrect: false,
          maxLength: 500,
          textInputAction: TextInputAction.send,
          onSubmitted: (_) => _sendEnter(),
          decoration: InputDecoration(
            labelText: t.text('remoteText'),
            counterText: '',
            suffixIcon: IconButton(
              icon: const Icon(Icons.restart_alt),
              tooltip: t.text('clearText'),
              onPressed: _clearMirror,
            ),
          ),
        ),
        const SizedBox(height: 12),
        FilledButton.icon(
          onPressed: _sendEnter,
          icon: const Icon(Icons.keyboard_return),
          label: Text(t.text('send')),
        ),
      ],
    );
  }
}

class SessionShortcuts extends StatefulWidget {
  const SessionShortcuts({super.key, required this.app});
  final NyaApp app;

  @override
  State<SessionShortcuts> createState() => _SessionShortcutsState();
}

class _SessionShortcutsState extends State<SessionShortcuts> {
  final _modifiers = <int>{};
  static const _modifierKeys = [
    ('Ctrl', 0xe0),
    ('Shift', 0xe1),
    ('Alt', 0xe2),
    ('Win', 0xe3),
  ];
  static const _common = [
    ('Esc', 0x29),
    ('Tab', 0x2b),
    ('Enter', 0x28),
    ('Backspace', 0x2a),
    ('Del', 0x4c),
    ('←', 0x50),
    ('↑', 0x52),
    ('↓', 0x51),
    ('→', 0x4f),
  ];
  static const _combinations = [
    ('Ctrl+A', [0xe0, 0x04]),
    ('Ctrl+C', [0xe0, 0x06]),
    ('Ctrl+V', [0xe0, 0x19]),
    ('Ctrl+Z', [0xe0, 0x1d]),
    ('Alt+Tab', [0xe2, 0x2b]),
    ('Win+D', [0xe3, 0x07]),
  ];

  void _send(List<int> keys) {
    if (_modifiers.isNotEmpty) setState(_modifiers.clear);
    unawaited(widget.app.combo(keys));
  }

  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(t.text('shortcutHelp')),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            for (final (label, code) in _modifierKeys)
              FilterChip(
                label: Text(label),
                selected: _modifiers.contains(code),
                onSelected: (selected) => setState(() {
                  if (selected) {
                    _modifiers.add(code);
                  } else {
                    _modifiers.remove(code);
                  }
                }),
              ),
          ],
        ),
        const Divider(),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            for (final (label, code) in _common)
              ActionChip(
                label: Text(label),
                tooltip: switch (code) {
                  0x50 => t.text('keyLeft'),
                  0x52 => t.text('keyUp'),
                  0x51 => t.text('keyDown'),
                  0x4f => t.text('keyRight'),
                  _ => null,
                },
                onPressed: () => _send([..._modifiers, code]),
              ),
          ],
        ),
        const Divider(),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            for (final (label, keys) in _combinations)
              ActionChip(label: Text(label), onPressed: () => _send(keys)),
          ],
        ),
        const Divider(),
        Align(
          alignment: Alignment.centerLeft,
          child: ActionChip(
            avatar: const Icon(Icons.visibility_off_outlined, size: 18),
            label: Text('${t.text('exitPrivacyScreen')} · Ctrl+Shift+F12'),
            onPressed: () => unawaited(widget.app.monitorPower(false)),
          ),
        ),
        ExpansionTile(
          tilePadding: EdgeInsets.zero,
          title: Text(t.text('functionKeys')),
          children: [
            Align(
              alignment: Alignment.centerLeft,
              child: Wrap(
                spacing: 8,
                children: [
                  for (var index = 1; index <= 12; index++)
                    ActionChip(
                      label: Text('F$index'),
                      onPressed: () => _send([..._modifiers, 0x39 + index]),
                    ),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }
}
