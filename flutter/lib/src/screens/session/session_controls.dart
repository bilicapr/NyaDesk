import 'dart:async';

import 'package:flutter/material.dart';

import '../../native/nya_app.dart';
import '../../strings.dart';

enum SessionPanel {
  details('connectionDetails'),
  keyboard('keyboard'),
  shortcuts('shortcuts'),
  display('sessionDisplay');

  const SessionPanel(this.label);
  final String label;

  bool get needsInput => switch (this) {
    keyboard || shortcuts => true,
    details || display => false,
  };
}

class SessionControlBar extends StatelessWidget {
  const SessionControlBar({
    super.key,
    required this.rail,
    required this.app,
    required this.openPanel,
    required this.togglePointer,
  });

  final bool rail;
  final NyaApp app;
  final ValueChanged<SessionPanel> openPanel;
  final VoidCallback togglePointer;

  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    final scheme = Theme.of(context).colorScheme;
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
      ],
      _ControlButton(
        icon: Icons.tune,
        label: t.text('sessionDisplay'),
        onTap: () => openPanel(SessionPanel.display),
      ),
    ];
    return Material(
      color: scheme.surface,
      child: rail
          ? SizedBox(
              width: 92,
              child: Align(
                alignment: Alignment.center,
                child: SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Column(children: actions),
                ),
              ),
            )
          : Padding(
              padding: const EdgeInsets.fromLTRB(4, 4, 4, 2),
              child: Row(
                children: [
                  for (final action in actions) Expanded(child: action),
                ],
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

class SessionPointerControls extends StatelessWidget {
  const SessionPointerControls({
    super.key,
    required this.app,
    required this.onClose,
  });

  final NyaApp app;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    final trackpad = app.controller['touchMode'] == 'trackpad';
    return Material(
      color: Theme.of(context).colorScheme.surfaceContainerLow,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 148),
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

class SessionKeyboard extends StatefulWidget {
  const SessionKeyboard({super.key, required this.app});
  final NyaApp app;

  @override
  State<SessionKeyboard> createState() => _SessionKeyboardState();
}

class _SessionKeyboardState extends State<SessionKeyboard> {
  final _input = TextEditingController();
  bool _sending = false;

  Future<void> _send() async {
    final value = _input.text;
    if (value.isEmpty || _sending) return;
    setState(() => _sending = true);
    final sent = await widget.app.sendText(value);
    if (!mounted) return;
    if (sent && _input.text == value) _input.clear();
    setState(() => _sending = false);
  }

  @override
  void dispose() {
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
          onSubmitted: (_) => unawaited(_send()),
          decoration: InputDecoration(
            labelText: t.text('remoteText'),
            counterText: '',
          ),
        ),
        const SizedBox(height: 12),
        ValueListenableBuilder(
          valueListenable: _input,
          builder: (context, value, _) => FilledButton.icon(
            onPressed: value.text.isEmpty || _sending ? null : _send,
            icon: const Icon(Icons.send_outlined),
            label: Text(t.text('send')),
          ),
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
