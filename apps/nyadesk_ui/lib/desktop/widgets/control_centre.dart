import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../design.dart';
import '../../session_control.dart';

/// ToDesk-style control centre: a vertical menu of the eight groups with
/// fly-out submenus, drawn over the remote picture.
///
/// The menu itself knows nothing about the transport: it reports the command or
/// switch the user picked and the hosting page turns that into a protocol call.
class ControlCentre extends StatefulWidget {
  const ControlCentre({
    super.key,
    required this.groups,
    required this.onCommand,
    required this.onToggle,
    required this.onDismiss,
  });

  final List<SessionGroupSpec> groups;
  final ValueChanged<SessionCommand> onCommand;
  final void Function(SessionToggle toggle, bool value) onToggle;
  final VoidCallback onDismiss;

  @override
  State<ControlCentre> createState() => _ControlCentreState();
}

const double _rowHeight = 34;
const double _panelWidth = 268;
const double _flyoutWidth = 224;
const double _flyoutGap = 8;
const double _flyoutMargin = 8;

/// The pointer needs a moment to cross the gap between a row and its flyout,
/// so leaving a row only schedules the close.
const Duration _flyoutCloseDelay = Duration(milliseconds: 180);

class _ControlCentreState extends State<ControlCentre> {
  final Map<String, GlobalKey> _rowKeys = {};
  final GlobalKey _stageKey = GlobalKey(debugLabel: 'control-centre');
  Timer? _closeTimer;
  String? _open;
  double _anchorLeft = 0;
  double _anchorTop = 0;

  GlobalKey _rowKey(String key) => _rowKeys.putIfAbsent(
    key,
    () => GlobalKey(debugLabel: 'control-centre-row-$key'),
  );

  SessionItem? get _openItem {
    final key = _open;
    if (key == null) return null;
    final parts = key.split(':');
    final group = int.tryParse(parts.first);
    final item = int.tryParse(parts.last);
    if (group == null || item == null || group >= widget.groups.length) {
      return null;
    }
    final items = widget.groups[group].items;
    return item < items.length ? items[item] : null;
  }

  @override
  void dispose() {
    _closeTimer?.cancel();
    super.dispose();
  }

  /// Cancels a pending close, e.g. when the pointer reaches the flyout.
  void _cancelClose() {
    _closeTimer?.cancel();
    _closeTimer = null;
  }

  /// Closes the flyout after a short pause so the pointer can cross the gap.
  void _scheduleClose() {
    if (_open == null) return;
    _closeTimer?.cancel();
    _closeTimer = Timer(_flyoutCloseDelay, () {
      _closeTimer = null;
      if (!mounted || _open == null) return;
      setState(() => _open = null);
    });
  }

  /// Remembers where the row sits inside the menu so the flyout can be
  /// clamped to the viewport.
  void _anchorTo(String key) {
    final row = _rowKey(key).currentContext?.findRenderObject();
    final stage = _stageKey.currentContext?.findRenderObject();
    if (row is! RenderBox || stage is! RenderBox || !row.hasSize) return;
    final origin = row.localToGlobal(Offset.zero, ancestor: stage);
    _anchorLeft = origin.dx;
    _anchorTop = origin.dy;
  }

  void _openRow(String key) {
    _cancelClose();
    if (_open == key) return;
    _anchorTo(key);
    setState(() => _open = key);
  }

  void _toggleRow(String key) {
    _cancelClose();
    if (_open == key) {
      setState(() => _open = null);
      return;
    }
    _anchorTo(key);
    setState(() => _open = key);
  }

  void _pick(SessionCommand command) {
    widget.onDismiss();
    widget.onCommand(command);
  }

  @override
  Widget build(BuildContext context) {
    final nya = context.nya;
    final open = _openItem;
    return Stack(
      key: _stageKey,
      clipBehavior: Clip.none,
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onDismiss,
          ),
        ),
        Positioned(
          right: 16,
          top: 16,
          child: _panel(nya),
        ),
        if (open != null)
          Positioned.fill(
            child: CustomSingleChildLayout(
              delegate: _FlyoutLayout(
                anchorLeft: _anchorLeft,
                anchorTop: _anchorTop,
              ),
              child: MouseRegion(
                onEnter: (_) => _cancelClose(),
                onExit: (_) => _scheduleClose(),
                child: _flyout(nya, open),
              ),
            ),
          ),
      ],
    );
  }

  Widget _panel(DesktopPalette nya) {
    final rows = <Widget>[];
    for (var g = 0; g < widget.groups.length; g += 1) {
      final group = widget.groups[g];
      if (group.items.isEmpty) continue;
      rows.add(
        Padding(
          padding: EdgeInsets.fromLTRB(10, rows.isEmpty ? 2 : 12, 10, 6),
          child: Row(
            children: [
              Icon(group.icon, size: 12, color: nya.textMuted),
              const SizedBox(width: 6),
              Text(
                group.label.toUpperCase(),
                style: nya.label.copyWith(
                  fontSize: 10,
                  letterSpacing: 0.8,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
      );
      for (var i = 0; i < group.items.length; i += 1) {
        final item = group.items[i];
        final key = '$g:$i';
        rows.add(
          KeyedSubtree(
            key: ValueKey('control-centre-row-$key'),
            child: _row(
              nya,
              item,
              active: _open == key,
              itemKey: key,
              rowKey: _rowKey(key),
            ),
          ),
        );
      }
    }
    return Container(
      width: _panelWidth,
      constraints: const BoxConstraints(maxHeight: 560),
      decoration: BoxDecoration(
        color: nya.surfaceRaised,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: nya.borderStrong),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.35),
            blurRadius: 28,
            offset: const Offset(0, 12),
          ),
        ],
      ),
      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
      child: SingleChildScrollView(
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: rows),
      ),
    );
  }

  Widget _row(
    DesktopPalette nya,
    SessionItem item, {
    required bool active,
    required String itemKey,
    required GlobalKey rowKey,
  }) {
    final tone = item.danger
        ? nya.danger
        : item.enabled
        ? nya.textSoft
        : nya.textMuted;
    return MouseRegion(
      key: rowKey,
      onEnter: item.isSubmenu ? (_) => _openRow(itemKey) : null,
      onExit: item.isSubmenu ? (_) => _scheduleClose() : null,
      cursor: item.enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      child: GestureDetector(
        onTap: !item.enabled
            ? null
            : item.isSubmenu
            ? () => _toggleRow(itemKey)
            : item.toggle != null
            ? () => widget.onToggle(item.toggle!, item.nextToggleValue)
            : item.command != null
            ? () => _pick(item.command!)
            : null,
        child: Container(
          height: _rowHeight,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            color: active ? nya.surfaceHover : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            children: [
              if (item.icon != null) ...[
                Icon(item.icon, size: 15, color: tone),
                const SizedBox(width: 8),
              ] else
                const SizedBox(width: 23),
              Expanded(
                child: Text(
                  item.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: nya.body.copyWith(fontSize: 12.5, color: tone),
                ),
              ),
              if (item.toggle != null)
                _Switch(value: item.checked, enabled: item.enabled),
              if (item.shortcut != null)
                Text(
                  item.shortcut!,
                  style: nya.label.copyWith(fontSize: 10.5),
                ),
              if (item.isSubmenu)
                Icon(Icons.chevron_left, size: 16, color: nya.textMuted),
            ],
          ),
        ),
      ),
    );
  }

  Widget _flyout(DesktopPalette nya, SessionItem parent) {
    return Container(
      key: const ValueKey('control-centre-flyout'),
      width: _flyoutWidth,
      constraints: const BoxConstraints(maxHeight: 420),
      decoration: BoxDecoration(
        color: nya.surfaceRaised,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: nya.borderStrong),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.35),
            blurRadius: 24,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 5),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 4, 8, 6),
            child: Text(
              parent.label,
              style: nya.label.copyWith(
                fontSize: 10,
                letterSpacing: 0.6,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          Flexible(
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final child in parent.children)
                    _flyoutRow(nya, child),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _flyoutRow(DesktopPalette nya, SessionItem item) {
    final tone = item.danger
        ? nya.danger
        : item.enabled
        ? nya.textSoft
        : nya.textMuted;
    return MouseRegion(
      cursor: item.enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      child: GestureDetector(
        onTap: !item.enabled
            ? null
            : item.toggle != null
            ? () => widget.onToggle(item.toggle!, item.nextToggleValue)
            : item.command != null
            ? () => _pick(item.command!)
            : null,
        child: Container(
          height: _rowHeight,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Row(
            children: [
              SizedBox(
                width: 20,
                child: item.checked
                    ? Icon(Icons.check, size: 15, color: nya.primary)
                    : null,
              ),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: nya.body.copyWith(fontSize: 12.5, color: tone),
                    ),
                    if (item.detail != null)
                      Text(
                        item.detail!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: nya.label.copyWith(fontSize: 10),
                      ),
                  ],
                ),
              ),
              if (item.toggle != null)
                _Switch(value: item.checked, enabled: item.enabled),
            ],
          ),
        ),
      ),
    );
  }
}

/// Places the flyout beside its row and shifts it up when the row is close to
/// the bottom edge, so no submenu is drawn outside the menu's viewport.
class _FlyoutLayout extends SingleChildLayoutDelegate {
  const _FlyoutLayout({required this.anchorLeft, required this.anchorTop});

  final double anchorLeft;
  final double anchorTop;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    return BoxConstraints(
      minWidth: _flyoutWidth,
      maxWidth: _flyoutWidth,
      maxHeight: math.max(0.0, constraints.maxHeight - _flyoutMargin * 2),
    );
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final left = (anchorLeft - _flyoutGap - childSize.width).clamp(
      _flyoutMargin,
      math.max(_flyoutMargin, size.width - _flyoutMargin - childSize.width),
    );
    final bottom = math.max(
      _flyoutMargin,
      size.height - _flyoutMargin - childSize.height,
    );
    return Offset(
      left.toDouble(),
      anchorTop.clamp(_flyoutMargin, bottom).toDouble(),
    );
  }

  @override
  bool shouldRelayout(_FlyoutLayout oldDelegate) =>
      anchorLeft != oldDelegate.anchorLeft || anchorTop != oldDelegate.anchorTop;
}

class _Switch extends StatelessWidget {
  const _Switch({required this.value, this.enabled = true});

  final bool value;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final nya = context.nya;
    final on = value && enabled;
    return Container(
      width: 32,
      height: 18,
      padding: const EdgeInsets.all(2),
      alignment: on ? Alignment.centerRight : Alignment.centerLeft,
      decoration: BoxDecoration(
        color: on ? nya.primary : nya.surface,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: on ? nya.primary : nya.borderStrong),
      ),
      child: Container(
        width: 12,
        height: 12,
        decoration: BoxDecoration(
          color: on ? Colors.white : nya.textMuted,
          shape: BoxShape.circle,
        ),
      ),
    );
  }
}

/// Round button that opens the control centre over the picture.
class SessionFloatingBall extends StatefulWidget {
  const SessionFloatingBall({super.key, required this.onPressed, this.label});

  final VoidCallback onPressed;
  final String? label;

  @override
  State<SessionFloatingBall> createState() => _SessionFloatingBallState();
}

class _SessionFloatingBallState extends State<SessionFloatingBall> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final nya = context.nya;
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: widget.onPressed,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          width: 44,
          height: 44,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: LinearGradient(
              colors: [nya.primary, nya.accent],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
            boxShadow: [
              BoxShadow(
                color: nya.primary.withValues(alpha: _hover ? 0.55 : 0.3),
                blurRadius: _hover ? 22 : 14,
                spreadRadius: _hover ? 3 : 0,
              ),
            ],
          ),
          child: Icon(
            _hover ? Icons.tune : Icons.blur_circular,
            size: 20,
            color: Colors.white,
          ),
        ),
      ),
    );
  }
}

/// Small translucent read-out drawn in a corner of the picture.
class SessionNetworkBadge extends StatelessWidget {
  const SessionNetworkBadge({
    super.key,
    required this.latency,
    this.fps,
    this.bitrateKbps,
    this.decoder,
  });

  final int latency;
  final int? fps;
  final int? bitrateKbps;
  final String? decoder;

  @override
  Widget build(BuildContext context) {
    final nya = context.nya;
    final parts = <String>[
      if (latency >= 0) '${latency}ms',
      if (fps != null) '$fps fps',
      if (bitrateKbps != null && bitrateKbps! > 0)
        '${(bitrateKbps! / 1000).toStringAsFixed(1)} Mbps',
      if (decoder != null && decoder!.isNotEmpty) decoder!,
    ];
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: nya.borderStrong.withValues(alpha: 0.5)),
      ),
      child: Text(
        parts.join('  ·  '),
        style: nya.mono.copyWith(fontSize: 11, color: Colors.white70),
      ),
    );
  }
}
