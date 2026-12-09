import 'package:flutter/material.dart';

import '../../native/nya_app.dart';
import '../../screens/remote_session.dart';
import '../../strings.dart';
import '../../widgets/incoming_dialog.dart';

/// Only enter the remote screen for a real native session. Retain a terminated
/// screen for retry, but clear it on explicit disconnect (the native idle state).
class SessionRouter extends StatefulWidget {
  const SessionRouter({
    super.key,
    required this.app,
    required this.messenger,
    required this.child,
  });
  final NyaApp app;
  final GlobalKey<ScaffoldMessengerState> messenger;
  final Widget child;

  @override
  State<SessionRouter> createState() => _SessionRouterState();
}

class _SessionRouterState extends State<SessionRouter> {
  Route<void>? _session;
  String? _shownSession;
  DialogRoute<void>? _incoming;
  String? _shownIncoming;
  NyaNotice? _shownNotice;
  bool _scheduled = false;

  @override
  void initState() {
    super.initState();
    widget.app.addListener(_schedule);
    _schedule();
  }

  @override
  void dispose() {
    widget.app.removeListener(_schedule);
    super.dispose();
  }

  void _schedule() {
    if (_scheduled) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (mounted) _sync();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _sync() {
    final app = widget.app;
    final nav = Navigator.of(context);
    final notice = app.notice;
    if (notice != null && !identical(notice, _shownNotice)) {
      _shownNotice = notice;
      final t = NyaStrings(Localizations.localeOf(context));
      widget.messenger.currentState
        ?..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              notice.isKey ? t.text(notice.message) : notice.message,
            ),
          ),
        );
    }

    if (app.phase == 'idle' && !app.connecting) {
      final route = _session;
      _session = null;
      _shownSession = null;
      if (route != null && route.isActive) nav.removeRoute(route);
    } else if (_session == null &&
        app.sessionActive &&
        app.sessionId != _shownSession) {
      _shownSession = app.sessionId;
      final route = MaterialPageRoute<void>(
        settings: const RouteSettings(name: '/remote'),
        builder: (_) => RemoteSessionPage(app: app),
      );
      _session = route;
      nav.push(route).whenComplete(() {
        if (!mounted || !identical(_session, route)) return;
        _shownSession = app.sessionId;
        _session = null;
      });
    }

    final offer = app.incoming;
    final offerId = '${offer['sessionId'] ?? ''}';
    final incoming = _incoming;
    if (incoming != null && offerId != _shownIncoming) {
      _incoming = null;
      if (incoming.isActive) nav.removeRoute(incoming);
    }
    if (offerId.isEmpty) {
      _shownIncoming = null;
    } else if (_incoming == null && _shownIncoming != offerId) {
      _shownIncoming = offerId;
      final dialog = DialogRoute<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => IncomingDialog(app: app, offer: offer),
      );
      _incoming = dialog;
      nav.push(dialog).whenComplete(() {
        if (mounted && identical(_incoming, dialog)) _incoming = null;
      });
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
