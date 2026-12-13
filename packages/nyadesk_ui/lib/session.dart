import 'package:flutter/material.dart';
import 'package:nyadesk_ui/strings.dart';

/// Connection summary provided by the host; no permissions are inferred from it.
@immutable
class SessionConnectionState {
  const SessionConnectionState({
    required this.phase,
    required bool connected,
    this.videoReady = false,
    this.canView,
    this.hasControl,
    this.latency,
  }) : connected = connected && phase == 'connected';

  final String phase;
  final bool connected;
  final bool videoReady;
  // Desktop does not report permission flags. An unknown mode is not view-only.
  final bool? canView, hasControl;
  final Object? latency;

  num? get measuredLatency => connected ? sessionMetric(latency) : null;

  SessionStage get stage => SessionStage.resolve(
    phase: phase,
    connected: connected,
    canView: canView,
    videoReady: videoReady,
    hasControl: hasControl,
  );
}

/// Presentation only. Never use the displayed stage to grant input or view access.
enum SessionStage {
  connecting('connecting', Icons.sync),
  authorizing('waitingApproval', Icons.lock_clock_outlined),
  waitingPermission('waitingPermission', Icons.lock_outline),
  waitingVideo('waitingVideo', Icons.monitor_outlined),
  streaming('connected', Icons.monitor_outlined),
  viewing('viewOnly', Icons.visibility_outlined),
  controlling('fullControl', Icons.touch_app_outlined),
  failed('sessionFailed', Icons.link_off),
  closed('sessionEnded', Icons.link_off);

  const SessionStage(this.label, this.icon);
  final String label;
  final IconData icon;

  static SessionStage resolve({
    required String phase,
    bool connected = true,
    required bool? canView,
    required bool videoReady,
    required bool? hasControl,
  }) => switch (phase) {
    'authorizing' => authorizing,
    'failed' => failed,
    'closed' || 'ended' => closed,
    'connected' when !connected => connecting,
    'connected' when canView == false => waitingPermission,
    'connected' when !videoReady => waitingVideo,
    'connected' when canView == null || hasControl == null => streaming,
    'connected' when hasControl == true => controlling,
    'connected' => viewing,
    _ => connecting,
  };

  bool get showingVideo =>
      this == streaming || this == viewing || this == controlling;
  bool get terminal => this == closed || this == failed;
}

num? sessionMetric(Object? value) =>
    value is num && value.isFinite && value > 0 ? value : null;

/// The caller mounts its own renderer, including while awaiting the first frame.
class SessionLayout extends StatelessWidget {
  const SessionLayout({
    super.key,
    required this.viewport,
    this.toolbar,
    this.notice,
    this.overlays = const [],
    this.docked = false,
    this.gap = 0,
  });
  final Widget? viewport, toolbar, notice;
  final List<Widget> overlays;
  final bool docked;
  final double gap;
  @override
  Widget build(BuildContext context) {
    final canvas = Stack(
      fit: StackFit.expand,
      children: [
        if (viewport != null) viewport!,
        if (notice != null) notice!,
        if (!docked && toolbar != null)
          Positioned(top: 0, left: 0, right: 0, child: toolbar!),
        ...overlays,
      ],
    );
    if (!docked) return canvas;
    return Column(
      children: [
        if (toolbar != null) ...[toolbar!, SizedBox(height: gap)],
        Expanded(child: canvas),
      ],
    );
  }
}

/// Actions stay reachable while the status and measurements share the remaining space.
class SessionToolbar extends StatelessWidget {
  const SessionToolbar({
    super.key,
    this.leading,
    required this.status,
    this.metrics = const [],
    required this.actions,
  });
  final Widget? leading;
  final Widget status;
  final List<Widget> metrics, actions;
  @override
  Widget build(BuildContext context) => Row(
    children: [
      if (leading != null) ...[leading!, const SizedBox(width: 2)],
      Expanded(
        child: metrics.isEmpty
            ? status
            : SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [status, const SizedBox(width: 16), ...metrics],
                ),
              ),
      ),
      ...actions,
    ],
  );
}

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
        child: SessionToolbar(
          leading: IconButton(
            tooltip: t.text('back'),
            icon: const BackButtonIcon(),
            onPressed: onExit,
          ),
          status: Column(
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
          actions: [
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
                tooltip: t.text('fullscreen'),
                icon: const Icon(Icons.fullscreen),
                onPressed: onHide,
              ),
          ],
        ),
      ),
    );
  }
}
