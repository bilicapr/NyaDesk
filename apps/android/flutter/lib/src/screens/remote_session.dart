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
  final _elapsed = Stopwatch();
  var _quality = SessionQuality();
  bool _immersive = false;
  bool _pipImmersive = false;
  bool _pointerOpen = false;
  bool _mouseBarOpen = false;
  bool _exiting = false;
  bool _changedOrientation = false;
  String _session = '';
  SessionPanel? _panel;
  ModalBottomSheetRoute<void>? _sheet;
  NyaApp get app => widget.app;

  @override
  void initState() {
    super.initState();
    app.addListener(_sessionChanged);
    _sessionChanged();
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
  }

  @override
  void dispose() {
    app.removeListener(_sessionChanged);
    _removeSheet();
    if (_mouseBarOpen) unawaited(app.setMouseBar(false));
    if (_session.isNotEmpty && app.sessionId == _session) {
      unawaited(app.releaseInputs());
    }
    if (_changedOrientation) {
      unawaited(SystemChrome.setPreferredOrientations(const []));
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
      await app.disconnect();
    } finally {
      _exiting = false;
    }
  }

  void _openPanel(SessionPanel panel) {
    if (_sheet?.isActive == true) return;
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
      }),
    );
  }

  void _togglePointer() {
    if (_pointerOpen || (app.hasControl && app.videoReady)) {
      setState(() => _pointerOpen = !_pointerOpen);
    }
  }

  Future<void> _toggleMouseBar() async {
    if (!app.hasControl || !app.videoReady) return;
    final next = !_mouseBarOpen;
    setState(() => _mouseBarOpen = next);
    final applied = await app.setMouseBar(next);
    if (!mounted || applied || _mouseBarOpen != next) return;
    setState(() => _mouseBarOpen = !next);
  }

  Future<void> _rotate() async {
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
                  final rail = bounds.maxWidth >= 540 && bounds.maxHeight < 480;
                  final showControls = app.canView && !_immersive;
                  return Column(
                    children: [
                      if (!_immersive)
                        SessionStatusBar(
                          device: device,
                          stage: stage,
                          latency: app.connected
                              ? sessionMetric(controller['rtt'])
                              : null,
                          onExit: _exit,
                          onDetails: () => _openPanel(SessionPanel.details),
                          onHide: stage.showingVideo
                              ? () => setState(() => _immersive = true)
                              : null,
                        ),
                      Expanded(
                        key: const ValueKey('remote-canvas'),
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                children: [
                                  Expanded(
                                    child: Stack(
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
                                        if (_immersive)
                                          Positioned(
                                            right: 10,
                                            bottom: 10,
                                            child: IconButton.filledTonal(
                                              tooltip: t.text('expandTools'),
                                              onPressed: () => setState(
                                                () => _immersive = false,
                                              ),
                                              constraints:
                                                  const BoxConstraints.tightFor(
                                                    width: 48,
                                                    height: 48,
                                                  ),
                                              icon: const Icon(
                                                Icons.fullscreen_exit,
                                              ),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                  if (showControls && _pointerOpen)
                                    SessionPointerControls(
                                      app: app,
                                      onClose: _togglePointer,
                                    ),
                                  if (showControls && app.fileTransfer != null)
                                    SessionFileTransferBanner(
                                      transfer: app.fileTransfer!,
                                    ),
                                  if (showControls && !rail)
                                    SessionControlBar(
                                      rail: false,
                                      app: app,
                                      openPanel: _openPanel,
                                      togglePointer: _togglePointer,
                                      mouseBarVisible: _mouseBarOpen,
                                      toggleMouseBar: () => unawaited(_toggleMouseBar()),
                                    ),
                                ],
                              ),
                            ),
                            if (showControls && rail)
                              SessionControlBar(
                                rail: true,
                                app: app,
                                openPanel: _openPanel,
                                togglePointer: _togglePointer,
                                mouseBarVisible: _mouseBarOpen,
                                toggleMouseBar: () => unawaited(_toggleMouseBar()),
                              ),
                          ],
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
