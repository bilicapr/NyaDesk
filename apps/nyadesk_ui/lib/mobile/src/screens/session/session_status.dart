import 'dart:async';

import 'package:flutter/material.dart';
import 'package:nyadesk_ui/session.dart';
import 'package:nyadesk_ui/strings.dart';

import 'package:nyadesk_ui/domain/connect_error.dart';
import '../../native/nya_app.dart';
import '../../widgets/components.dart';

SessionConnectionState mobileSessionState(NyaApp app) => SessionConnectionState(
  phase: app.phase,
  connected: app.connected,
  latency: app.controller['rtt'],
  canView: app.canView,
  videoReady: app.videoReady,
  hasControl: app.hasControl,
);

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
      SessionStage.failed =>
        error.isEmpty ? t.text('peerOffline') : connectErrorText(t, error),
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
    final connection = mobileSessionState(app);
    final rtt = connection.measuredLatency;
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
      (t.text('connectionState'), t.text(connection.stage.label)),
      if (app.peerPlatform.isNotEmpty)
        (t.text('peerPlatform'), app.peerPlatform),
      if (connection.connected && transport != null)
        (t.text('connectionType'), transport),
      if (rtt != null) (t.text('latency'), '${rtt.round()} ms'),
      if (connection.videoReady && width != null && height != null)
        (t.text('resolution'), '${width.toInt()} × ${height.toInt()}'),
      if (controller['codec'] case final String codec
          when connection.videoReady)
        (t.text('codec'), codec),
      if (connection.videoReady && frames != null)
        (t.text('fps'), t.text('fpsSuffix', {'count': frames.round()})),
      if (connection.connected && receiveKbps != null)
        (
          t.text('receiveBitrate'),
          t.text('kbpsSuffix', {'count': receiveKbps.round()}),
        ),
    ];
    return Column(
      children: [
        for (final (name, value) in details)
          _DetailRow(name: name, value: value),
        if (connection.connected) _DurationRow(elapsed: elapsed),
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
