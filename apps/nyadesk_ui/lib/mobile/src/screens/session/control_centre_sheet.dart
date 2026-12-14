import 'dart:async';

import 'package:flutter/material.dart';
import 'package:nyadesk_ui/session_control.dart';

/// Control centre for the phone: the same groups the desktop shell builds,
/// rendered as sheet sections instead of a fly-out menu.
///
/// The menu content is not duplicated here on purpose. [buildSessionGroups]
/// decides what exists from the capability flags, so a feature that the host
/// cannot serve is absent on both shells at once.
class SessionControlSheet extends StatelessWidget {
  const SessionControlSheet({
    super.key,
    required this.groups,
    required this.onCommand,
    required this.onToggle,
  });

  final List<SessionGroupSpec> groups;
  final ValueChanged<SessionCommand> onCommand;
  final void Function(SessionToggle toggle, bool value) onToggle;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        // The tools panel scrolls this sheet inside its own view. Claiming the
        // drag here would keep the panel from scrolling over these rows, so an
        // embedded sheet leaves the gesture to its host and never scrolls a
        // list that a parent already scrolls. A bounded host gets a real list.
        final embedded = !constraints.hasBoundedHeight;
        return ListView(
          shrinkWrap: embedded,
          physics: embedded ? const NeverScrollableScrollPhysics() : null,
          padding: const EdgeInsets.only(bottom: 12),
          children: [
            for (final group in groups) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 14, 20, 6),
                child: Row(
                  children: [
                    Icon(group.icon, size: 16, color: theme.colorScheme.primary),
                    const SizedBox(width: 8),
                    Text(
                      group.label.toUpperCase(),
                      style: theme.textTheme.labelSmall?.copyWith(
                        letterSpacing: 0.9,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              for (final item in group.items)
                _ControlRow(
                  item: item,
                  onCommand: onCommand,
                  onToggle: onToggle,
                ),
            ],
          ],
        );
      },
    );
  }
}

class _ControlRow extends StatelessWidget {
  const _ControlRow({
    required this.item,
    required this.onCommand,
    required this.onToggle,
  });

  final SessionItem item;
  final ValueChanged<SessionCommand> onCommand;
  final void Function(SessionToggle toggle, bool value) onToggle;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final icon = item.icon;
    final leading = Icon(
      icon ?? Icons.chevron_right,
      size: 20,
      color: item.danger ? scheme.error : scheme.onSurfaceVariant,
    );
    final title = Text(
      item.label,
      style: theme.textTheme.bodyMedium?.copyWith(
        color: item.danger ? scheme.error : null,
      ),
    );
    final subtitle = item.detail == null
        ? null
        : Text(item.detail!, style: theme.textTheme.bodySmall);

    final toggle = item.toggle;
    if (toggle != null) {
      return SwitchListTile(
        dense: true,
        secondary: leading,
        value: item.checked,
        onChanged: item.enabled
            ? (_) => onToggle(toggle, item.nextToggleValue)
            : null,
        title: title,
        subtitle: subtitle,
      );
    }
    if (item.isSubmenu) {
      return ListTile(
        dense: true,
        leading: leading,
        title: title,
        subtitle: subtitle,
        trailing: const Icon(Icons.chevron_right, size: 18),
        onTap: () => unawaited(_openChildren(context)),
      );
    }
    final command = item.command;
    final row = ListTile(
      dense: true,
      leading: leading,
      title: title,
      subtitle: subtitle,
      trailing: item.checked ? const Icon(Icons.check, size: 18) : null,
      enabled: item.enabled && command != null,
      onTap: command == null ? null : () => onCommand(command),
    );
    // Destructive rows keep a tooltip so the label is reachable by tooltip
    // lookup and by accessibility services, matching the icon grid.
    return item.danger ? Tooltip(message: item.label, child: row) : row;
  }

  /// One group's children as a nested modal sheet: a long monitor list or the
  /// resolution set stays scrollable instead of stretching the tools panel.
  Future<void> _openChildren(BuildContext context) {
    return showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _SubmenuSheet(
        item: item,
        onCommand: onCommand,
        onToggle: onToggle,
      ),
    );
  }
}

/// The children of one control-centre group, shown in their own sheet.
class _SubmenuSheet extends StatefulWidget {
  const _SubmenuSheet({
    required this.item,
    required this.onCommand,
    required this.onToggle,
  });

  final SessionItem item;
  final ValueChanged<SessionCommand> onCommand;
  final void Function(SessionToggle toggle, bool value) onToggle;

  @override
  State<_SubmenuSheet> createState() => _SubmenuSheetState();
}

class _SubmenuSheetState extends State<_SubmenuSheet> {
  /// A second tap while the sheet is closing must not report twice.
  bool _reported = false;

  void _choose(SessionItem child) {
    if (_reported) return;
    _reported = true;
    Navigator.of(context).pop();
    final command = child.command;
    if (command != null) widget.onCommand(command);
    final toggle = child.toggle;
    if (toggle != null) widget.onToggle(toggle, child.nextToggleValue);
  }

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.6,
      ),
      child: ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.only(bottom: 8),
        children: [
          for (final child in widget.item.children)
            ListTile(
              dense: true,
              enabled: child.enabled,
              selected: child.checked,
              leading: Icon(
                child.checked ? Icons.check : Icons.check_box_outline_blank,
                size: 18,
              ),
              title: Text(child.label),
              subtitle: child.detail == null ? null : Text(child.detail!),
              onTap: child.enabled ? () => _choose(child) : null,
            ),
        ],
      ),
    );
  }
}
