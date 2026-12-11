import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../native/nya_app.dart';
import '../strings.dart';
import 'session/remote_viewport.dart';
import 'session/session_controls.dart';
import 'session/session_display.dart';
import 'session/session_status.dart';

class RemoteSessionPage extends StatefulWidget {
  const RemoteSessionPage({super.key, required this.app});
  final NyaApp app;

  @override
  State<RemoteSessionPage> createState() => _RemoteSessionPageState();
}

class _RemoteSessionPageState extends State<RemoteSessionPage> {
  static const _autoHideDelay = Duration(seconds: 4);
  final _elapsed = Stopwatch();
  Timer? _hideTimer;
  var _quality = SessionQuality();
  bool _immersive = false;
  bool _pipImmersive = false;
  bool _toolsOpen = false;
  bool _pointerOpen = false;
  bool _mouseBarOpen = false;
  bool _exiting = false;
  bool _changedOrientation = false;
  bool _autoHideReady = false;
  bool _disposing = false;
  String _session = '';
  SessionPanel? _panel;
  ModalBottomSheetRoute<void>? _sheet;
  NyaApp get app => widget.app;

  @override
  void initState() {
    super.initState();
    app.addListener(_sessionChanged);
    _sessionChanged();
    // Android controllers start in auto-rotate so the system picks the
    // landscape side; iOS keeps its portrait-only flow.
    if (!app.isIOS && !app.inPip) {
      _changedOrientation = true;
      unawaited(
        SystemChrome.setPreferredOrientations(const [
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]),
      );
    }
  }

  void _restartHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = null;
    if (!mounted ||
        _disposing ||
        _immersive ||
        _toolsOpen ||
        _panel != null ||
        !_autoHideReady) {
      return;
    }
    _hideTimer = Timer(_autoHideDelay, () {
      _hideTimer = null;
      if (!mounted ||
          _disposing ||
          _immersive ||
          _toolsOpen ||
          _panel != null ||
          !_autoHideReady) {
        return;
      }
      setState(() => _immersive = true);
    });
  }

  void _toggleTools() {
    if (!mounted || _disposing || !app.canView || app.inPip) return;
    _hideTimer?.cancel();
    _hideTimer = null;
    setState(() {
      _toolsOpen = !_toolsOpen;
      if (_toolsOpen) {
        _immersive = false;
      } else {
        _pointerOpen = false;
      }
    });
    if (!_toolsOpen) _restartHideTimer();
  }

  void _hideControls() {
    _hideTimer?.cancel();
    setState(() {
      _immersive = true;
      _toolsOpen = false;
      _pointerOpen = false;
    });
  }

  /// Collapses the floating tools panel without treating it as a toggle, so a
  /// panel action can dismiss the overlay before opening its own surface.
  /// [keepPointer] leaves the embedded pointer section armed for the next open.
  void _closeTools({bool keepPointer = false}) {
    if (!mounted || !_toolsOpen) return;
    _hideTimer?.cancel();
    _hideTimer = null;
    setState(() {
      _toolsOpen = false;
      if (!keepPointer) _pointerOpen = false;
    });
    _restartHideTimer();
  }

  /// Leaves landscape locking as soon as the session is dismantled. Android
  /// would otherwise keep the whole app sideways after the session route pops.
  void _restoreOrientation() {
    if (!_changedOrientation) return;
    _changedOrientation = false;
    unawaited(SystemChrome.setPreferredOrientations(const []));
  }

  void _sessionChanged() {
    final sessionChanged = _session != app.sessionId;
    if (sessionChanged) {
      _session = app.sessionId;
      _elapsed.reset();
      _quality = SessionQuality();
    }
    if (app.connected) {
      _elapsed.start();
    } else {
      _elapsed.stop();
    }
    if (!app.videoReady) _immersive = false;
    // Picture-in-Picture shows a tiny window: hide every Flutter/overlay control so
    // only the video surface remains.
    if (app.inPip) {
      _removeSheet();
      _toolsOpen = false;
      _pointerOpen = false;
      if (_mouseBarOpen) {
        _mouseBarOpen = false;
        unawaited(app.setMouseBar(false));
      }
      if (!_immersive) {
        _immersive = true;
        _pipImmersive = true;
      }
    } else if (_pipImmersive) {
      _immersive = false;
      _pipImmersive = false;
    }
    if (sessionChanged || !app.canView) {
      _toolsOpen = false;
      _pointerOpen = false;
    }
    if (sessionChanged || !app.hasControl || !app.videoReady) {
      _pointerOpen = false;
      if (_mouseBarOpen) {
        _mouseBarOpen = false;
        unawaited(app.setMouseBar(false));
      }
    }

    final panel = _panel;
    if (panel != null &&
        (sessionChanged ||
            app.sessionEnded ||
            (panel != SessionPanel.details && !app.canView) ||
            (panel.needsInput && (!app.hasControl || !app.videoReady)))) {
      _removeSheet();
    }

    final autoHideReady = app.videoReady && !app.inPip;
    if (autoHideReady != _autoHideReady) {
      _autoHideReady = autoHideReady;
      if (autoHideReady && !_immersive) {
        _restartHideTimer();
      } else {
        _hideTimer?.cancel();
        _hideTimer = null;
      }
    }
  }

  void _removeSheet() {
    final sheet = _sheet;
    _sheet = null;
    _panel = null;
    if (sheet == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (sheet.isActive) sheet.navigator?.removeRoute(sheet);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
    if (mounted) _restartHideTimer();
  }

  @override
  void dispose() {
    _disposing = true;
    _hideTimer?.cancel();
    app.removeListener(_sessionChanged);
    _removeSheet();
    if (_mouseBarOpen) unawaited(app.setMouseBar(false));
    if (_session.isNotEmpty && app.sessionId == _session) {
      unawaited(app.releaseInputs());
    }
    if (_changedOrientation) {
      _restoreOrientation();
    }
    super.dispose();
  }

  Future<void> _exit() async {
    if (_exiting) return;
    _exiting = true;
    try {
      if (app.connected) {
        final t = NyaStrings(Localizations.localeOf(context));
        final session = app.sessionId;
        final confirm = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(t.text('disconnect')),
            content: Text(t.text('confirmDisconnect')),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: Text(t.text('cancel')),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(t.text('disconnect')),
              ),
            ],
          ),
        );
        if (confirm != true || !mounted || session != app.sessionId) return;
      }
      // Restore the system orientation before native teardown: dispose() cannot
      // await the platform call, and the route may be removed the same frame.
      _restoreOrientation();
      await app.disconnect();
    } finally {
      _exiting = false;
    }
  }

  void _openPanel(SessionPanel panel) {
    if (_sheet?.isActive == true) return;
    _hideTimer?.cancel();
    _hideTimer = null;
    if (_toolsOpen || _pointerOpen) {
      setState(() {
        _toolsOpen = false;
        _pointerOpen = false;
      });
    }
    final t = NyaStrings(Localizations.localeOf(context));
    final navigator = Navigator.of(context);
    final sheet = ModalBottomSheetRoute<void>(
      capturedThemes: InheritedTheme.capture(
        from: context,
        to: navigator.context,
      ),
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (context) => ListenableBuilder(
        listenable: app,
        builder: (context, _) => SessionSheet(
          title: t.text(panel.label),
          child: switch (panel) {
            SessionPanel.details => SessionConnectionDetails(
              app: app,
              elapsed: _elapsed,
            ),
            SessionPanel.keyboard => SessionKeyboard(app: app),
            SessionPanel.shortcuts => SessionShortcuts(app: app),
            SessionPanel.navigation => SessionNavigationKeys(app: app),
            SessionPanel.display => SessionDisplayControls(
              app: app,
              quality: _quality,
              onRotate: app.isIOS ? null : _rotate,
            ),
          },
        ),
      ),
    );
    _sheet = sheet;
    _panel = panel;
    unawaited(app.releaseInputs());
    unawaited(
      navigator.push(sheet).whenComplete(() {
        if (_sheet == sheet) {
          _sheet = null;
          _panel = null;
        }
        _restartHideTimer();
      }),
    );
  }

  void _togglePointer() {
    _restartHideTimer();
    if (_pointerOpen || (app.hasControl && app.videoReady)) {
      setState(() => _pointerOpen = !_pointerOpen);
    }
  }

  Future<void> _toggleMouseBar() async {
    if (!app.hasControl || !app.videoReady) return;
    _restartHideTimer();
    final next = !_mouseBarOpen;
    setState(() => _mouseBarOpen = next);
    final applied = await app.setMouseBar(next);
    if (!mounted || applied || _mouseBarOpen != next) return;
    setState(() => _mouseBarOpen = !next);
  }

  Future<void> _exitPrivacyScreen() async {
    _restartHideTimer();
    await app.monitorPower(false);
  }

  Future<void> _rotate() async {
    _restartHideTimer();
    final portrait = MediaQuery.orientationOf(context) == Orientation.portrait;
    _removeSheet();
    _changedOrientation = true;
    await SystemChrome.setPreferredOrientations(
      portrait
          ? const [
              DeviceOrientation.landscapeLeft,
              DeviceOrientation.landscapeRight,
            ]
          : const [DeviceOrientation.portraitUp],
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: app,
    builder: (context, _) {
      final t = NyaStrings(Localizations.localeOf(context));
      final stage = SessionStage.of(app);
      final controller = app.controller;
      final label = controller['label']?.toString().trim() ?? '';
      final deviceId = controller['deviceId']?.toString().trim() ?? '';
      final device = label.isNotEmpty
          ? label
          : deviceId.isNotEmpty
          ? deviceId
          : t.text('remoteView');
      return PopScope(
        canPop: false,
        onPopInvokedWithResult: (popped, _) {
          if (!popped) unawaited(_exit());
        },
        child: AnnotatedRegion<SystemUiOverlayStyle>(
          value: SystemUiOverlayStyle.light,
          child: Scaffold(
            backgroundColor: Colors.black,
            resizeToAvoidBottomInset: false,
            body: SafeArea(
              child: LayoutBuilder(
                builder: (context, bounds) {
                  final showChrome = app.canView && !app.inPip;
                  final showStatus = !app.inPip && !_immersive;
                  return Stack(
                    key: const ValueKey('remote-canvas'),
                    fit: StackFit.expand,
                    children: [
                      if (app.canView)
                        RemoteViewport(
                          key: ValueKey(app.sessionId),
                          isIOS: app.isIOS,
                          sessionId: app.sessionId,
                        ),
                      if (!stage.showingVideo)
                        SessionConnectionNotice(
                          stage: stage,
                          app: app,
                          onExit: _exit,
                        ),
                      if (!app.inPip)
                        Positioned(
                          top: 0,
                          left: 0,
                          right: 0,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (showStatus)
                                SessionStatusBar(
                                  device: device,
                                  stage: stage,
                                  latency: app.connected
                                      ? sessionMetric(controller['rtt'])
                                      : null,
                                  onExit: _exit,
                                  onDetails: () {
                                    _restartHideTimer();
                                    _openPanel(SessionPanel.details);
                                  },
                                  onHide: stage.showingVideo
                                      ? _hideControls
                                      : null,
                                ),
                              if (app.canView && app.privacyScreenOn)
                                SessionPrivacyBanner(
                                  onExit: () => unawaited(_exitPrivacyScreen()),
                                  onInteraction: _restartHideTimer,
                                ),
                            ],
                          ),
                        ),
                      if (showChrome && app.fileTransfer != null)
                        Positioned(
                          left: 12,
                          right: 72,
                          bottom: 16,
                          child: SessionFileTransferBanner(
                            transfer: app.fileTransfer!,
                          ),
                        ),
                      if (showChrome && _toolsOpen)
                        Positioned.fill(
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: Padding(
                              padding: const EdgeInsets.only(right: 64),
                              child: ConstrainedBox(
                                constraints: BoxConstraints(
                                  maxHeight: (bounds.maxHeight - 96)
                                      .clamp(160.0, bounds.maxHeight)
                                      .toDouble(),
                                ),
                                child: SessionToolsPanel(
                                  app: app,
                                  openPanel: _openPanel,
                                  togglePointer: _togglePointer,
                                  pointerOpen: _pointerOpen,
                                  mouseBarVisible: _mouseBarOpen,
                                  toggleMouseBar: () =>
                                      unawaited(_toggleMouseBar()),
                                  onClose: _toggleTools,
                                  onDismiss: () => _closeTools(),
                                  onModeSelected: () =>
                                      _closeTools(keepPointer: true),
                                  onDisconnect: () => unawaited(_exit()),
                                  onHide: _hideControls,
                                  onInteraction: _restartHideTimer,
                                ),
                              ),
                            ),
                          ),
                        ),
                      if (showChrome)
                        Positioned.fill(
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: Padding(
                              padding: const EdgeInsets.only(right: 8),
                              child: SessionToolsEntry(
                                open: _toolsOpen,
                                dimmed: !app.hasControl,
                                onPressed: _toggleTools,
                              ),
                            ),
                          ),
                        ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      );
    },
  );
}
