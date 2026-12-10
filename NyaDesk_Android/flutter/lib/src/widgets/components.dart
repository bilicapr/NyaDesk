import 'package:flutter/material.dart';
import '../domain/connection_target.dart';
import '../native/nya_app.dart';
import '../strings.dart';

class NyaCard extends StatelessWidget {
  const NyaCard({
    super.key,
    required this.title,
    required this.child,
    this.icon,
  });
  final String title;
  final Widget child;
  final IconData? icon;
  @override
  Widget build(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              if (icon != null) ...[
                Icon(icon, color: Theme.of(context).colorScheme.primary),
                const SizedBox(width: 10),
              ],
              Expanded(
                child: Text(
                  title,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          child,
        ],
      ),
    ),
  );
}

class PageFrame extends StatelessWidget {
  const PageFrame({
    super.key,
    required this.title,
    required this.children,
    this.actions = const [],
  });
  final String title;
  final List<Widget> children;
  final List<Widget> actions;
  @override
  Widget build(BuildContext context) => CustomScrollView(
    slivers: [
      SliverAppBar(
        pinned: true,
        title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: actions,
        backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      ),
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        sliver: SliverList.list(
          children: children
              .map(
                (w) => Padding(
                  padding: const EdgeInsets.only(bottom: 14),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 680),
                      child: SizedBox(width: double.infinity, child: w),
                    ),
                  ),
                ),
              )
              .toList(),
        ),
      ),
    ],
  );
}

class StatusPill extends StatelessWidget {
  const StatusPill({super.key, required this.online, this.connecting = false});
  final bool online, connecting;
  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    final scheme = Theme.of(context).colorScheme;
    final (background, foreground) = online
        ? (scheme.secondaryContainer, scheme.onSecondaryContainer)
        : (scheme.surfaceContainerHighest, scheme.onSurfaceVariant);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(24),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              color: foreground,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 7),
          Text(
            t.text(
              online
                  ? 'online'
                  : connecting
                  ? 'connecting'
                  : 'offline',
            ),
            style: TextStyle(color: foreground, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }
}

class DeviceRow extends StatelessWidget {
  const DeviceRow({
    super.key,
    required this.device,
    required this.app,
    required this.onTap,
  });
  final NyaRecent device;
  final NyaApp app;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    final title = device.alias.isNotEmpty
        ? device.alias
        : device.label.isNotEmpty
        ? device.label
        : device.target;
    return Card(
      child: ListTile(
        onTap: onTap,
        leading: Icon(
          device.favorite ? Icons.star : Icons.computer,
          color: device.favorite ? Colors.amber : null,
        ),
        title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text(device.target),
        trailing: Wrap(
          spacing: 0,
          children: [
            IconButton(
              tooltip: t.text(
                device.favorite ? 'removeFavorite' : 'addFavorite',
              ),
              onPressed: () => app.toggleFavorite(device.target),
              icon: Icon(
                device.favorite ? Icons.star : Icons.star_border,
                color: device.favorite ? Colors.amber : null,
              ),
            ),
            IconButton(
              tooltip: t.text('delete'),
              onPressed: () => app.removeRecent(device.target),
              icon: const Icon(Icons.close),
            ),
          ],
        ),
      ),
    );
  }
}

class AddFavoriteDialog extends StatefulWidget {
  const AddFavoriteDialog({super.key, required this.app});
  final NyaApp app;
  @override
  State<AddFavoriteDialog> createState() => _AddFavoriteDialogState();
}

class _AddFavoriteDialogState extends State<AddFavoriteDialog> {
  final target = TextEditingController();
  final alias = TextEditingController();
  @override
  void dispose() {
    target.dispose();
    alias.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    final valid = ConnectionTarget.parse(target.text)?.isPairingCode == false;
    return AlertDialog(
      scrollable: true,
      title: Text(t.text('addFavorite')),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: target,
            autocorrect: false,
            textCapitalization: TextCapitalization.characters,
            decoration: InputDecoration(labelText: t.text('deviceId')),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: alias,
            decoration: InputDecoration(labelText: t.text('alias')),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(t.text('cancel')),
        ),
        FilledButton(
          onPressed: valid
              ? () async {
                  final added = await widget.app.addFavorite(
                    target.text,
                    alias.text,
                  );
                  if (added && context.mounted) Navigator.pop(context);
                }
              : null,
          child: Text(t.text('save')),
        ),
      ],
    );
  }
}
