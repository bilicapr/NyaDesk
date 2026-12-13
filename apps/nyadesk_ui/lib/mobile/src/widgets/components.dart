import 'dart:async';

import 'package:flutter/material.dart';
import 'package:nyadesk_ui/domain/connection_target.dart';
import 'package:nyadesk_ui/domain/recent_time.dart';
import '../native/nya_app.dart';
import '../strings.dart';

export 'package:nyadesk_ui/design.dart' show NyaCard, PageFrame, StatusPill;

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

  Future<void> _confirmRemove(BuildContext context) async {
    final t = NyaStrings(Localizations.localeOf(context));
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(t.text('removeRecentTitle')),
        content: Text(t.text('removeRecentDescription')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: Text(t.text('cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(t.text('delete')),
          ),
        ],
      ),
    );
    if (confirmed == true) await app.removeRecent(device.target);
  }

  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    final scheme = Theme.of(context).colorScheme;
    final title = device.alias.isNotEmpty
        ? device.alias
        : device.label.isNotEmpty
        ? device.label
        : device.target;
    final lastUsed = formatLastUsed(t, device.lastUsed);
    final hasMeta = device.mode == 'view' || lastUsed.isNotEmpty;
    return Card(
      child: ListTile(
        onTap: onTap,
        onLongPress: () => _confirmRemove(context),
        isThreeLine: hasMeta,
        leading: Icon(
          device.favorite ? Icons.star : Icons.computer,
          color: device.favorite ? Colors.amber : null,
        ),
        title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(device.target, maxLines: 1, overflow: TextOverflow.ellipsis),
            if (hasMeta)
              Padding(
                padding: const EdgeInsets.only(top: 3),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 2,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (device.mode == 'view')
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 1,
                        ),
                        decoration: BoxDecoration(
                          color: scheme.secondaryContainer,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          t.text('viewOnly'),
                          style: Theme.of(context).textTheme.labelSmall
                              ?.copyWith(color: scheme.onSecondaryContainer),
                        ),
                      ),
                    if (lastUsed.isNotEmpty)
                      Text(
                        '${t.text('lastUsed')} $lastUsed',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                  ],
                ),
              ),
          ],
        ),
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

/// Live connection timer shown while a connect attempt is in flight.
///
/// After 40 seconds it surfaces an actionable network/server hint. The timer
/// stops at the timeout so it never schedules frames indefinitely.
class ConnectProgress extends StatefulWidget {
  const ConnectProgress({super.key, required this.app});
  final NyaApp app;
  @override
  State<ConnectProgress> createState() => _ConnectProgressState();
}

class _ConnectProgressState extends State<ConnectProgress> {
  static const timeoutSeconds = 40;
  Timer? _timer;
  DateTime? _fallbackStart;
  int _ticks = 0;

  @override
  void initState() {
    super.initState();
    _syncTimer();
  }

  @override
  void didUpdateWidget(covariant ConnectProgress old) {
    super.didUpdateWidget(old);
    _syncTimer();
  }

  void _syncTimer() {
    if (!widget.app.connecting) {
      _timer?.cancel();
      _timer = null;
      _fallbackStart = null;
      _ticks = 0;
      return;
    }
    _fallbackStart ??= DateTime.now();
    _timer ??= Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      _ticks++;
      setState(() {});
      if (!widget.app.connecting ||
          _ticks >= timeoutSeconds ||
          _elapsed >= timeoutSeconds) {
        _timer?.cancel();
        _timer = null;
      }
    });
  }

  int get _elapsed {
    final started = widget.app.connectStartedAt ?? _fallbackStart;
    return started == null ? 0 : DateTime.now().difference(started).inSeconds;
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final app = widget.app;
    if (!app.connecting) return const SizedBox.shrink();
    final t = NyaStrings(Localizations.localeOf(context));
    final theme = Theme.of(context);
    final seconds = _elapsed < timeoutSeconds ? _elapsed : timeoutSeconds;
    final timedOut = seconds >= timeoutSeconds && app.phase != 'authorizing';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 4),
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: LinearProgressIndicator(
            value: seconds / timeoutSeconds,
            minHeight: 4,
          ),
        ),
        const SizedBox(height: 6),
        Text(
          t.text('connectingElapsed', {'seconds': seconds}),
          style: theme.textTheme.bodySmall,
        ),
        if (timedOut) ...[
          const SizedBox(height: 4),
          Text(
            t.text('connectTimeoutHint'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.error,
            ),
          ),
        ],
      ],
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
