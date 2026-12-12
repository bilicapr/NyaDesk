import 'package:flutter/material.dart';

import '../app/theme.dart';
import '../win/shell_window.dart';
import '../win/win32.dart';

/// The window's own caption bar.
///
/// The shell creates the top-level window as a borderless popup, so this row
/// is the only thing that looks like a title bar. Dragging is done by moving
/// the window from the pointer deltas instead of handing the click to
/// `WM_NCLBUTTONDOWN`: the Flutter view covers the whole client area, so the
/// shell never sees a non-client hit test for this strip.
class TitleBar extends StatefulWidget {
  const TitleBar({super.key, required this.window});

  final ShellWindow window;

  static const double height = 36;

  @override
  State<TitleBar> createState() => _TitleBarState();
}

class _TitleBarState extends State<TitleBar> {
  ({int left, int top})? _origin;
  Offset _travelled = Offset.zero;

  Win32Window? get _native {
    final window = widget.window;
    return window is Win32Window ? window : null;
  }

  void _startDrag() {
    final origin = _native?.origin;
    if (origin == null) return;
    _origin = origin;
    _travelled = Offset.zero;
  }

  void _drag(DragUpdateDetails details, double scale) {
    final native = _native;
    final origin = _origin;
    if (native == null || origin == null) return;
    _travelled += details.delta;
    native.moveTo(
      origin.left + (_travelled.dx * scale).round(),
      origin.top + (_travelled.dy * scale).round(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final native = _native;
    final scale = MediaQuery.maybeOf(context)?.devicePixelRatio ?? 1.0;
    return SizedBox(
      height: TitleBar.height,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onPanStart: (_) => _startDrag(),
        onPanUpdate: (details) => _drag(details, scale),
        onDoubleTap: () => native?.toggleMaximize(),
        child: Container(
          color: NyaColors.background,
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
              const Text(
                'NyaDesk',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: NyaColors.text,
                ),
              ),
              const Spacer(),
              _WindowButton(
                icon: Icons.remove,
                onTap: () => native?.minimize(),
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
        ? (widget.danger ? const Color(0xFFC42B1C) : NyaColors.sidebar)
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
            color: NyaColors.text,
          ),
        ),
      ),
    );
  }
}
