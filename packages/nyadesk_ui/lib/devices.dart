import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'strings.dart';

/// The model deliberately contains no credentials. The application owns actions.
class DeviceEntry {
  const DeviceEntry({
    required this.id,
    required this.onPick,
    this.label = '',
    this.alias = '',
    this.favorite = false,
    this.lastUsed = 0,
    this.details = '',
    this.onStar,
    this.onRemove,
    this.onEdit,
    this.connect = false,
  });
  final String id, label, alias, details;
  final bool favorite, connect;
  final int lastUsed;
  final VoidCallback? onPick, onRemove, onEdit;
  final Future<void> Function()? onStar;
  String get title => alias.isNotEmpty
      ? alias
      : label.isNotEmpty
      ? label
      : id;
}

class DeviceDirectory {
  DeviceDirectory(Iterable<DeviceEntry> source)
    : entries = List.unmodifiable(source.where((item) => item.id.isNotEmpty));
  final List<DeviceEntry> entries;
  List<DeviceEntry> visible({
    bool favorites = false,
    int? limit,
    bool byTime = true,
  }) {
    final rows = entries
        .where((it) => favorites ? it.favorite : it.lastUsed > 0)
        .toList();
    if (byTime) {
      rows.sort((a, b) => b.lastUsed.compareTo(a.lastUsed));
    }
    return limit == null ? rows : rows.take(limit).toList();
  }
}

class DeviceIdentity extends StatelessWidget {
  const DeviceIdentity({
    super.key,
    required this.id,
    required this.strings,
    this.style,
  });
  final String id;
  final NyaStrings strings;
  final TextStyle? style;
  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(
        child: SelectableText(
          id.isEmpty ? '—' : id,
          style: style ?? Theme.of(context).textTheme.titleLarge,
        ),
      ),
      IconButton(
        tooltip: strings.text('copy'),
        icon: const Icon(Icons.copy),
        onPressed: id.isEmpty
            ? null
            : () async {
                await Clipboard.setData(ClipboardData(text: id));
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text(strings.text('copySuccess'))),
                  );
                }
              },
      ),
    ],
  );
}

class DeviceList extends StatelessWidget {
  const DeviceList({
    super.key,
    required this.items,
    required this.strings,
    this.empty,
    this.scrollable = false,
  });
  final List<DeviceEntry> items;
  final NyaStrings strings;
  final Widget? empty;
  final bool scrollable;
  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return empty ?? Text(strings.text('emptyRecent'));
    Widget tile(DeviceEntry d) =>
        _DeviceTile(key: ValueKey(d.id), item: d, strings: strings);
    if (scrollable)
      return ListView.builder(
        itemCount: items.length,
        itemBuilder: (_, i) => tile(items[i]),
      );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: items.map(tile).toList(),
    );
  }
}

class _DeviceTile extends StatefulWidget {
  const _DeviceTile({super.key, required this.item, required this.strings});
  final DeviceEntry item;
  final NyaStrings strings;
  @override
  State<_DeviceTile> createState() => _DeviceTileState();
}

class _DeviceTileState extends State<_DeviceTile> {
  bool pending = false;
  Future<void> _toggle() async {
    final action = widget.item.onStar;
    if (pending || action == null) return;
    setState(() => pending = true);
    try {
      await action();
    } finally {
      if (mounted) setState(() => pending = false);
    }
  }

  Future<void> _confirm() async {
    final d = widget.item;
    final t = widget.strings;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(t.text('removeRecentTitle')),
        content: Text(t.text('removeRecentDescription')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(t.text('cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(t.text('delete')),
          ),
        ],
      ),
    );
    if (ok == true && mounted && widget.item.id == d.id) d.onRemove?.call();
  }

  @override
  Widget build(BuildContext context) {
    final d = widget.item;
    final t = widget.strings;
    final theme = Theme.of(context);
    return Card(
      child: InkWell(
        onTap: d.onPick,
        onLongPress: d.onRemove == null || d.onEdit != null ? null : _confirm,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: LayoutBuilder(
            builder: (context, box) {
              final info = Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(d.title, style: theme.textTheme.titleSmall),
                  if (d.title != d.id)
                    Text(d.id, style: theme.textTheme.bodySmall),
                  if (d.details.isNotEmpty)
                    Text(d.details, style: theme.textTheme.bodySmall),
                ],
              );
              final actions = Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (d.onStar != null)
                    IconButton(
                      tooltip: t.text(
                        d.favorite ? 'removeFavorite' : 'addFavorite',
                      ),
                      onPressed: pending ? null : _toggle,
                      icon: Icon(
                        d.favorite
                            ? Icons.star_rounded
                            : Icons.star_border_rounded,
                        color: d.favorite ? Colors.amber.shade700 : null,
                      ),
                    ),
                  if (d.connect)
                    OutlinedButton(
                      onPressed: d.onPick,
                      child: Text(t.text('connect')),
                    ),
                  if (d.onEdit != null)
                    PopupMenuButton<String>(
                      tooltip: t.text('moreActions'),
                      onSelected: (s) {
                        if (s == 'edit') d.onEdit?.call();
                        if (s == 'remove') d.onRemove?.call();
                      },
                      itemBuilder: (_) => [
                        PopupMenuItem(
                          value: 'edit',
                          child: Text(t.text('editFavorite')),
                        ),
                        if (d.onRemove != null)
                          PopupMenuItem(
                            value: 'remove',
                            child: Text(t.text('removeFavorite')),
                          ),
                      ],
                      icon: const Icon(Icons.more_horiz),
                    )
                  else if (d.onRemove != null)
                    IconButton(
                      tooltip: t.text('delete'),
                      onPressed: d.onRemove,
                      icon: const Icon(Icons.close),
                    ),
                ],
              );
              if (box.maxWidth < 240 ||
                  MediaQuery.textScalerOf(context).scale(14) > 21)
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [info, actions],
                );
              return Row(
                children: [
                  Expanded(child: info),
                  const SizedBox(width: 6),
                  actions,
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

/// Common assist flow. The owner supplies validation and optional platform controls.
class AssistHome extends StatefulWidget {
  const AssistHome({
    super.key,
    required this.strings,
    required this.target,
    required this.directory,
    required this.onConnect,
    required this.busy,
    required this.enabled,
    required this.label,
    required this.hint,
    this.focus,
    this.options,
    this.feedback,
    this.onClearRecent,
    this.onAdd,
    this.isPairing = false,
    this.recentLimit,
    this.idOnly = false,
  });
  final NyaStrings strings;
  final TextEditingController target;
  final DeviceDirectory directory;
  final Future<void> Function() onConnect;
  final bool busy, enabled, isPairing, idOnly;
  final String label, hint;
  final FocusNode? focus;
  final Widget? options, feedback;
  final VoidCallback? onClearRecent, onAdd;
  final int? recentLimit;
  @override
  State<AssistHome> createState() => _AssistHomeState();
}

class _AssistHomeState extends State<AssistHome> {
  bool submitting = false;
  Future<void> _submit() async {
    if (submitting || widget.busy || !widget.enabled) return;
    setState(() => submitting = true);
    try {
      await widget.onConnect();
    } finally {
      if (mounted) setState(() => submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.strings;
    final recent = widget.directory.visible(limit: widget.recentLimit);
    final busy = widget.busy || submitting;
    final field = TextField(
      controller: widget.target,
      focusNode: widget.focus,
      autocorrect: false,
      enableSuggestions: false,
      textCapitalization: widget.idOnly
          ? TextCapitalization.characters
          : TextCapitalization.none,
      maxLength: widget.idOnly ? null : 64,
      decoration: InputDecoration(
        labelText: widget.label,
        hintText: widget.hint,
        counterText: '',
        suffixIcon: IconButton(
          tooltip: t.text('clearField'),
          onPressed: widget.target.clear,
          icon: const Icon(Icons.clear),
        ),
      ),
      onSubmitted: (_) => _submit(),
    );
    final button = FilledButton.icon(
      onPressed: busy || !widget.enabled ? null : _submit,
      icon: const Icon(Icons.play_arrow),
      label: Text(
        t.text(
          busy
              ? 'connecting'
              : widget.isPairing
              ? 'joinCode'
              : 'connect',
        ),
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LayoutBuilder(
          builder: (context, box) {
            if (box.maxWidth >= 480 && widget.options == null)
              return Row(
                children: [
                  Expanded(child: field),
                  const SizedBox(width: 12),
                  button,
                ],
              );
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                field,
                if (widget.options != null) widget.options!,
                const SizedBox(height: 8),
                button,
              ],
            );
          },
        ),
        if (widget.feedback != null) widget.feedback!,
        if (recent.isNotEmpty || widget.onClearRecent != null) ...[
          const Divider(height: 24),
          Row(
            children: [
              Expanded(
                child: Text(
                  t.text('recent'),
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
              if (widget.onClearRecent != null)
                TextButton(
                  onPressed: recent.isEmpty ? null : widget.onClearRecent,
                  child: Text(t.text('clearRecents')),
                ),
            ],
          ),
          DeviceList(items: recent, strings: t),
        ],
        if (widget.onAdd != null) ...[
          const Divider(height: 24),
          Text(
            t.text('favorites'),
            style: Theme.of(context).textTheme.titleSmall,
          ),
          DeviceList(
            items: widget.directory.visible(
              favorites: true,
              limit: 4,
              byTime: false,
            ),
            strings: t,
            empty: const SizedBox.shrink(),
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: widget.onAdd,
              icon: const Icon(Icons.add),
              label: Text(t.text('addFavorite')),
            ),
          ),
        ],
      ],
    );
  }
}
