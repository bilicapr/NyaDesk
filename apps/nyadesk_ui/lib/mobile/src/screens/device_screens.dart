import 'package:flutter/material.dart';

import 'package:nyadesk_ui/domain/connect_error.dart';
import 'package:nyadesk_ui/domain/connection_target.dart';
import '../native/nya_app.dart';
import '../strings.dart';
import '../widgets/components.dart';

class AssistPage extends StatefulWidget {
  const AssistPage({super.key, required this.app, this.onSettings});
  final NyaApp app;
  final VoidCallback? onSettings;
  @override
  State<AssistPage> createState() => _AssistPageState();
}

class _AssistPageState extends State<AssistPage> {
  final target = TextEditingController();
  final password = TextEditingController();
  final focus = FocusNode();
  bool viewOnly = false, showPassword = false, advanced = false;
  NyaApp get app => widget.app;
  @override
  void initState() {
    super.initState();
    app.addListener(_syncTarget);
  }

  NyaRecent? _lastSelected;
  void _syncTarget() {
    final recent = app.selectedRecent;
    if (!mounted || recent == null || identical(recent, _lastSelected)) return;
    _lastSelected = recent;
    target.text = recent.target;
    password.clear();
    setState(() => viewOnly = recent.mode == 'view');
  }

  @override
  void dispose() {
    app.removeListener(_syncTarget);
    target.dispose();
    password.dispose();
    focus.dispose();
    super.dispose();
  }

  Future<void> _connect() async {
    if (app.connecting ||
        app.serverNeedsSetup ||
        ConnectionTarget.parse(target.text) == null) {
      return;
    }
    focus.unfocus();
    await app.connect(target.text, password.text, viewOnly);
  }

  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    return AnimatedBuilder(
      animation: app,
      builder: (context, _) {
        final recents =
            app.recents.where((r) => r.lastUsed > 0).toList()
              ..sort((a, b) => b.lastUsed.compareTo(a.lastUsed));
        final connectError = '${app.controller['error'] ?? ''}'.trim();
        return PageFrame(
          title: t.text('remoteAssist'),
          actions: [
            Padding(
              padding: const EdgeInsets.only(right: 12),
              child: Center(
                child: StatusPill(
                  online: app.online,
                  connecting: app.engineRunning,
                ),
              ),
            ),
            if (widget.onSettings != null)
              IconButton(
                onPressed: widget.onSettings,
                tooltip: t.text('settings'),
                icon: const Icon(Icons.settings_outlined),
              ),
            IconButton(
              onPressed: app.refresh,
              tooltip: t.text('refreshStatus'),
              icon: const Icon(Icons.refresh),
            ),
          ],
          children: [
            NyaCard(
              title: t.text('peer'),
              icon: Icons.bolt,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (app.serverNeedsSetup)
                    _ServerSetupNotice(onSettings: widget.onSettings),
                  if (app.sessionEnded && connectError.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Text(
                        connectErrorText(t, connectError),
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    ),
                  if (!app.online &&
                      !app.serverNeedsSetup &&
                      app.statusError.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Text(
                        connectErrorText(t, app.statusError),
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    ),
                  Text(
                    t.text('peerHint'),
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                const SizedBox(height: 14),
                TextField(
                  controller: target,
                  focusNode: focus,
                  autocorrect: false,
                  enableSuggestions: false,
                  textCapitalization: TextCapitalization.none,
                  maxLength: 64,
                  decoration: InputDecoration(
                    labelText: t.text('targetLabel'),
                    hintText: t.text('peerExample'),
                    counterText: '',
                    suffixIcon: IconButton(
                      tooltip: t.text('clearField'),
                      onPressed: () => setState(target.clear),
                      icon: const Icon(Icons.clear),
                    ),
                  ),
                  onChanged: (_) => setState(() {}),
                  onSubmitted: (_) => _connect(),
                ),
                if (ConnectionTarget.parse(target.text)?.isPairingCode == true)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      t.text('pairingCaseHint'),
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                const SizedBox(height: 10),
                SegmentedButton<bool>(
                  segments: [
                    ButtonSegment(
                      value: false,
                      label: Text(t.text('fullControl')),
                      icon: const Icon(Icons.touch_app),
                    ),
                    ButtonSegment(
                      value: true,
                      label: Text(t.text('viewOnly')),
                      icon: const Icon(Icons.visibility),
                    ),
                  ],
                  selected: {viewOnly},
                  onSelectionChanged: (v) => setState(() => viewOnly = v.first),
                ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: () => setState(() => advanced = !advanced),
                    icon: Icon(advanced ? Icons.expand_less : Icons.tune),
                    label: Text(t.text('connectOptions')),
                  ),
                ),
                if (advanced)
                  TextField(
                    controller: password,
                    obscureText: !showPassword,
                    decoration: InputDecoration(
                      labelText: t.text('password'),
                      suffixIcon: IconButton(
                        tooltip: t.text(showPassword ? 'hidden' : 'show'),
                        onPressed: () =>
                            setState(() => showPassword = !showPassword),
                        icon: Icon(
                          showPassword
                              ? Icons.visibility_off
                              : Icons.visibility,
                        ),
                      ),
                    ),
                  ),
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed:
                        app.connecting ||
                            app.serverNeedsSetup ||
                            ConnectionTarget.parse(target.text) == null
                        ? null
                        : _connect,
                    icon: const Icon(Icons.play_arrow),
                    label: Text(
                      app.connecting
                          ? t.text('connecting')
                          : (ConnectionTarget.parse(
                                      target.text,
                                    )?.isPairingCode ==
                                    true
                                ? t.text('joinCode')
                                : t.text('connect')),
                    ),
                  ),
                ),
                if (app.connecting) ...[
                  ConnectProgress(app: app),
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton(
                      onPressed: app.disconnect,
                      child: Text(t.text('cancel')),
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (recents.isNotEmpty)
            NyaCard(
              title: t.text('recent'),
              icon: Icons.history,
              child: Column(
                children: recents
                    .take(5)
                    .map(
                      (r) => DeviceRow(
                        device: r,
                        app: app,
                        onTap: () {
                          app.selectRecent(r);
                        },
                      ),
                    )
                    .toList(),
              ),
            ),
          NyaCard(
            title: t.text('favorites'),
            icon: Icons.star,
            child: Column(
              children: [
                ...app.recents
                    .where((r) => r.favorite)
                    .take(4)
                    .map(
                      (r) => DeviceRow(
                        device: r,
                        app: app,
                        onTap: () {
                          app.selectRecent(r);
                        },
                      ),
                    ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: () => showDialog<void>(
                      context: context,
                      builder: (_) => AddFavoriteDialog(app: app),
                    ),
                    icon: const Icon(Icons.add),
                    label: Text(t.text('addFavorite')),
                  ),
                ),
              ],
            ),
          ),
        ],
      );
      },
    );
  }
}

class _ServerSetupNotice extends StatelessWidget {
  const _ServerSetupNotice({this.onSettings});
  final VoidCallback? onSettings;

  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
      decoration: BoxDecoration(
        color: scheme.errorContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.dns_outlined,
                size: 20,
                color: scheme.onErrorContainer,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  t.text('serverSetupTitle'),
                  style: theme.textTheme.titleSmall?.copyWith(
                    color: scheme.onErrorContainer,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            t.text('serverSetupHint'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onErrorContainer,
            ),
          ),
          if (onSettings != null)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: onSettings,
                icon: const Icon(Icons.settings_outlined),
                label: Text(t.text('openSettings')),
              ),
            ),
        ],
      ),
    );
  }
}

class DevicesPage extends StatefulWidget {
  const DevicesPage({super.key, required this.app, required this.onAssist});
  final NyaApp app;
  final VoidCallback onAssist;
  @override
  State<DevicesPage> createState() => _DevicesPageState();
}

class _DevicesPageState extends State<DevicesPage> {
  bool favorites = false;
  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    return AnimatedBuilder(
      animation: widget.app,
      builder: (context, _) {
        final items =
            widget.app.recents
                .where((r) => favorites ? r.favorite : r.lastUsed > 0)
                .toList()
              ..sort((a, b) => b.lastUsed.compareTo(a.lastUsed));
        return PageFrame(
          title: t.text(favorites ? 'favorites' : 'devices'),
          actions: [
            IconButton(
              tooltip: t.text('addFavorite'),
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) => AddFavoriteDialog(app: widget.app),
              ),
              icon: const Icon(Icons.add),
            ),
          ],
          children: [
            SegmentedButton<bool>(
              segments: [
                ButtonSegment(value: false, label: Text(t.text('recent'))),
                ButtonSegment(value: true, label: Text(t.text('favorites'))),
              ],
              selected: {favorites},
              onSelectionChanged: (v) => setState(() => favorites = v.first),
            ),
            if (items.isEmpty)
              NyaCard(
                title: t.text(favorites ? 'favorites' : 'recent'),
                icon: Icons.devices_other,
                child: Text(
                  t.text(favorites ? 'emptyFavorites' : 'emptyRecent'),
                ),
              ),
            ...items.map(
              (r) => DeviceRow(
                device: r,
                app: widget.app,
                onTap: () {
                  widget.app.selectRecent(r);
                  widget.onAssist();
                },
              ),
            ),
            if (!favorites && items.isNotEmpty)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: () async {
                    final confirmed = await showDialog<bool>(
                      context: context,
                      builder: (dialogContext) => AlertDialog(
                        title: Text(t.text('clearRecents')),
                        content: Text(t.text('clearRecentsDescription')),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(dialogContext),
                            child: Text(t.text('cancel')),
                          ),
                          FilledButton(
                            onPressed: () => Navigator.pop(dialogContext, true),
                            child: Text(t.text('clearField')),
                          ),
                        ],
                      ),
                    );
                    if (confirmed == true && mounted) {
                      await widget.app.clearRecents();
                    }
                  },
                  child: Text(t.text('clearRecents')),
                ),
              ),
          ],
        );
      },
    );
  }
}

class MePage extends StatelessWidget {
  const MePage({
    super.key,
    required this.app,
    required this.onSettings,
    required this.onDevices,
  });
  final NyaApp app;
  final VoidCallback onSettings, onDevices;
  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    return PageFrame(
      title: t.text('me'),
      children: [
        NyaCard(
          title: t.text('appName'),
          icon: Icons.account_circle,
          child: Row(
            children: [
              Image.asset(
                'assets/images/nyadesk_logo.png',
                width: 54,
                height: 54,
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${t.text('localDevice')}: ${app.device['name'] ?? ''}',
                    ),
                    Text(
                      '${t.text('deviceId')}: ${app.deviceId}',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        if (app.version.isNotEmpty)
          Text('${t.text('appVersion')} ${app.version}'),
        Card(
          child: Column(
            children: [
              ListTile(
                leading: const Icon(Icons.star_outline),
                title: Text(t.text('devices')),
                onTap: onDevices,
                trailing: const Icon(Icons.chevron_right),
              ),
              ListTile(
                leading: const Icon(Icons.settings),
                title: Text(t.text('settings')),
                onTap: onSettings,
                trailing: const Icon(Icons.chevron_right),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
