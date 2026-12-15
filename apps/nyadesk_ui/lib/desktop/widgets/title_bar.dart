import 'package:flutter/material.dart';

import '../app/theme.dart';
import '../win/shell_window.dart';
import '../win/win32.dart';

/// The window's own caption bar.
///
/// The shell creates the top-level window as a borderless popup, so this row is
/// the only thing that looks like a title bar. Dragging hands the click to the
/// shell, which starts the system move loop: replaying pointer deltas from the
/// Flutter side fights the feedback the embedding reports once the window has
/// moved, so the window jitters under the cursor.
class TitleBar extends StatelessWidget {
  const TitleBar({
    super.key,
    required this.window,
    this.closeAction = 'quit',
  });

  final ShellWindow window;

  /// What the caption buttons do: 'tray' hides the window, anything else quits.
  final String closeAction;

  static const double height = 36;

  Win32Window? get _native =>
      window is Win32Window ? window as Win32Window : null;

  @override
  Widget build(BuildContext context) {
    final native = _native;
    return SizedBox(
      height: height,
      child: Container(
        color: context.nya.background,
        child: Row(
          children: [
            // The drag and double-click recognisers must not wrap the caption
            // buttons: an ancestor DoubleTapGestureRecognizer holds the gesture
            // arena for kDoubleTapTimeout, which delays every button click by
            // ~300 ms. Keep the caption gestures on the caption area only.
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onPanStart: (_) => native?.beginDrag(),
                onDoubleTap: () => native?.toggleMaximize(),
                child: Padding(
                  padding: const EdgeInsets.only(left: 12),
                  child: Row(
                    children: [
                      Image.asset(
                        'assets/logo.png',
                        height: 18,
                        fit: BoxFit.contain,
                        filterQuality: FilterQuality.high,
                      ),
                      const SizedBox(width: 8),
                      Text(
                        'NyaDesk',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: context.nya.text,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            _WindowButton(
              icon: Icons.remove,
              // A window that lives in the tray is expected to shrink there
              // rather than into the taskbar, which is where the restore
              // click already goes.
              onTap: () => closeAction == 'tray'
                  ? native?.hideToTray()
                  : native?.minimize(),
            ),
            _WindowButton(
              icon: Icons.crop_square_rounded,
              iconSize: 15,
              onTap: () => native?.toggleMaximize(),
            ),
            _WindowButton(
              icon: Icons.close,
              onTap: () => native?.close(),
              danger: true,
            ),
          ],
        ),
      ),
    );
  }
}

class _WindowButton extends StatefulWidget {
  const _WindowButton({
    required this.icon,
    required this.onTap,
    this.iconSize = 16,
    this.danger = false,
  });

  final IconData icon;
  final VoidCallback onTap;
  final double iconSize;
  final bool danger;

  @override
  State<_WindowButton> createState() => _WindowButtonState();
}

class _WindowButtonState extends State<_WindowButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final background = _hovered
        ? (widget.danger ? const Color(0xFFC42B1C) : context.nya.sidebar)
        : Colors.transparent;
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: Container(
          width: 46,
          height: TitleBar.height,
          color: background,
          child: Icon(
            widget.icon,
            size: widget.iconSize,
            color: context.nya.text,
          ),
        ),
      ),
    );
  }
}
