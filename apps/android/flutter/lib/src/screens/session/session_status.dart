import 'dart:async';

import 'package:flutter/material.dart';

import '../../domain/connect_error.dart';
import '../../native/nya_app.dart';
import '../../strings.dart';
import '../../widgets/components.dart';

enum SessionStage {
  connecting('connecting', Icons.sync),
  authorizing('waitingApproval', Icons.lock_clock_outlined),
  waitingPermission('waitingPermission', Icons.lock_outline),
  waitingVideo('waitingVideo', Icons.monitor_outlined),
  viewing('viewOnly', Icons.visibility_outlined),
  controlling('fullControl', Icons.touch_app_outlined),
  failed('sessionFailed', Icons.link_off),
  closed('sessionEnded', Icons.link_off);

  const SessionStage(this.label, this.icon);
  final String label;
  final IconData icon;

  static SessionStage of(NyaApp app) => switch (app.phase) {
    'authorizing' => authorizing,
    'failed' => failed,
    'closed' => closed,
    'connected' when !app.canView => waitingPermission,
    'connected' when !app.videoReady => waitingVideo,
    'connected' when app.hasControl => controlling,
    'connected' => viewing,
    _ => connecting,
  };

  bool get showingVideo => this == viewing || this == controlling;
  bool get terminal => this == closed || this == failed;
}

num? sessionMetric(Object? value) =>
    value is num && value.isFinite && value > 0 ? value : null;

class SessionStatusBar extends StatelessWidget {
  const SessionStatusBar({
    super.key,
    required this.device,
    required this.stage,
    required this.latency,
    required this.onExit,
    required this.onDetails,
    required this.onHide,
  });

  final String device;
  final SessionStage stage;
  final num? latency;
  final VoidCallback onExit;
  final VoidCallback onDetails;
  final VoidCallback? onHide;

  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final status = t.text(stage.label);
    return Material(
      color: scheme.surface,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
        child: Row(
          children: [
            IconButton(
              tooltip: t.text('back'),
              icon: const BackButtonIcon(),
              onPressed: onExit,
            ),
            const SizedBox(width: 2),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    device,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall,
                  ),
                  Row(
                    children: [
                      Icon(
                        stage.icon,
                        size: 15,
                        color: stage.terminal ? scheme.error : scheme.secondary,
                      ),
                      const SizedBox(width: 5),
                      Flexible(
                        child: Text(
                          status,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            TextButton(
              key: const ValueKey('remote-connection-details'),
              onPressed: onDetails,
              style: TextButton.styleFrom(
                minimumSize: const Size(48, 48),
                padding: const EdgeInsets.symmetric(horizontal: 8),
                tapTargetSize: MaterialTapTargetSize.padded,
              ),
              child: Semantics(
                label: t.text('connectionDetails'),
                child: ExcludeSemantics(
                  child: Column(
                    children: [
                      const Icon(Icons.network_check, size: 21),
                      if (latency != null &&
                          MediaQuery.textScalerOf(context).scale(12) <= 18)
                        Text(
                          '${latency!.round()} ms',
                          style: theme.textTheme.labelSmall,
                        ),
                    ],
                  ),
                ),
              ),
            ),
            if (onHide != null)
              IconButton(
                tooltip: t.text('collapseTools'),
                icon: const Icon(Icons.fullscreen),
                onPressed: onHide,
              ),
          ],
        ),
      ),
    );
  }
}

class SessionConnectionNotice extends StatelessWidget {
  const SessionConnectionNotice({
    super.key,
    required this.stage,
    required this.app,
    required this.onExit,
  });

  final SessionStage stage;
  final NyaApp app;
  final VoidCallback onExit;

  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    final error = app.controller['error']?.toString().trim() ?? '';
    final description = switch (stage) {
      SessionStage.authorizing => t.text('pleaseApprove'),
      SessionStage.waitingPermission => t.text('pleaseAllowView'),
      SessionStage.failed => error.isEmpty
          ? t.text('peerOffline')
          : connectErrorText(t, error),
      SessionStage.closed => t.text('sessionClosedHint'),
      _ => null,
    };
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 380),
          child: Card(
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (stage == SessionStage.connecting)
                    ConnectProgress(app: app)
                  else if (stage == SessionStage.waitingVideo)
                    const SizedBox.square(
                      dimension: 26,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  else
                    Icon(stage.icon, size: 27),
                  const SizedBox(height: 12),
                  Semantics(
                    liveRegion: true,
                    child: Text(
                      t.text(stage.label),
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  ),
                  if (description != null) ...[
                    const SizedBox(height: 6),
                    Text(description, textAlign: TextAlign.center),
                  ],
                  if (stage.terminal || stage == SessionStage.waitingVideo)
                    Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: Wrap(
                        alignment: WrapAlignment.center,
                        spacing: 8,
                        children: [
                          if (stage.terminal)
                            FilledButton.icon(
                              onPressed: app.online && !app.connecting
                                  ? app.retry
                                  : null,
                              icon: const Icon(Icons.refresh),
                              label: Text(t.text('reconnect')),
                            )
                          else
                            OutlinedButton.icon(
                              onPressed: app.keyframe,
                              icon: const Icon(Icons.refresh),
                              label: Text(t.text('refreshVideo')),
                            ),
                          TextButton(
                            onPressed: onExit,
                            child: Text(t.text('cancel')),
                          ),
                        ],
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

class SessionConnectionDetails extends StatelessWidget {
  const SessionConnectionDetails({
    super.key,
    required this.app,
    required this.elapsed,
  });

  final NyaApp app;
  final Stopwatch elapsed;

  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    final controller = app.controller;
    final rtt = sessionMetric(controller['rtt']);
    final frames = sessionMetric(controller['decodeFps']);
    final receiveKbps = sessionMetric(controller['receiveKbps']);
    final width = sessionMetric(controller['width']);
    final height = sessionMetric(controller['height']);
    final transport = switch (controller['transport']) {
      'quic' => t.text('directConnection'),
      'relay' => t.text('relayConnection'),
      _ => null,
    };
    final details = <(String, String)>[
      (t.text('connectionState'), t.text(SessionStage.of(app).label)),
      if (app.peerPlatform.isNotEmpty)
        (t.text('peerPlatform'), app.peerPlatform),
      if (app.connected && transport != null)
        (t.text('connectionType'), transport),
      if (rtt != null) (t.text('latency'), '${rtt.round()} ms'),
      if (width != null && height != null)
        (t.text('resolution'), '${width.toInt()} × ${height.toInt()}'),
      if (controller['codec'] case final String codec when app.videoReady)
        (t.text('codec'), codec),
      if (frames != null)
        (t.text('fps'), t.text('fpsSuffix', {'count': frames.round()})),
      if (receiveKbps != null)
        (
          t.text('receiveBitrate'),
          t.text('kbpsSuffix', {'count': receiveKbps.round()}),
        ),
    ];
    return Column(
      children: [
        for (final (name, value) in details)
          _DetailRow(name: name, value: value),
        if (app.connected) _DurationRow(elapsed: elapsed),
      ],
    );
  }
}

class _DetailRow extends StatelessWidget {
  const _DetailRow({required this.name, required this.value});

  final String name;
  final String value;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 9),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(child: Text(name)),
        const SizedBox(width: 16),
        Flexible(
          child: Text(
            value,
            textAlign: TextAlign.end,
            style: Theme.of(context).textTheme.labelLarge,
          ),
        ),
      ],
    ),
  );
}

class _DurationRow extends StatefulWidget {
  const _DurationRow({required this.elapsed});

  final Stopwatch elapsed;

  @override
  State<_DurationRow> createState() => _DurationRowState();
}

class _DurationRowState extends State<_DurationRow> {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    final seconds = widget.elapsed.elapsed.inSeconds;
    final values = [seconds ~/ 3600, seconds ~/ 60 % 60, seconds % 60];
    return _DetailRow(
      name: t.text('connectionTime'),
      value: values.map((value) => value.toString().padLeft(2, '0')).join(':'),
    );
  }
}
