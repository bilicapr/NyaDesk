import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../native/nya_app.dart';
import '../strings.dart';
import '../widgets/components.dart';

class SharePage extends StatefulWidget {
  const SharePage({super.key, required this.app, required this.isVisible});
  final NyaApp app;
  final bool isVisible;

  @override
  State<SharePage> createState() => _SharePageState();
}

class _SharePageState extends State<SharePage> {
  String? revealedCode;
  NyaApp get app => widget.app;

  @override
  void didUpdateWidget(covariant SharePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.isVisible) revealedCode = null;
  }

  Future<void> _copy(String text, NyaStrings t) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(t.text('copySuccess'))));
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    return ListenableBuilder(
      listenable: app,
      builder: (context, _) {
        final pairingCode = app.activeCode;
        final codeVisible =
            pairingCode.isNotEmpty && revealedCode == pairingCode;
        return PageFrame(
          title: t.text('share'),
          children: [
            NyaCard(
              title: t.text('deviceId'),
              icon: Icons.phonelink,
              child: Row(
                children: [
                  Expanded(
                    child: SelectableText(
                      app.deviceId.isEmpty ? '—' : app.deviceId,
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                  IconButton(
                    tooltip: t.text('copy'),
                    onPressed: app.deviceId.isEmpty
                        ? null
                        : () => _copy(app.deviceId, t),
                    icon: const Icon(Icons.copy),
                  ),
                ],
              ),
            ),
            if (app.canShare)
              NyaCard(
                title: t.text('share'),
                icon: Icons.cast,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(t.text('allowShare')),
                      subtitle: Text(
                        t.text(
                          app.captureGranted
                              ? 'captureGranted'
                              : 'captureExplanation',
                        ),
                      ),
                      value: app.hosting,
                      onChanged: (enabled) {
                        if (!enabled) setState(() => revealedCode = null);
                        app.setHost(enabled);
                      },
                    ),
                    if (app.hosting) ...[
                      const Divider(),
                      Text(
                        t.text('pairing'),
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      const SizedBox(height: 6),
                      if (codeVisible)
                        SelectableText(
                          pairingCode,
                          style: Theme.of(context).textTheme.headlineSmall,
                        )
                      else
                        Text(pairingCode.isEmpty ? '—' : t.text('hidden')),
                      if (app.pairingRemaining > 0)
                        Text(
                          t.text('pairingExpires', {
                            'minutes': (app.pairingRemaining + 59) ~/ 60,
                          }),
                        ),
                      Wrap(
                        spacing: 6,
                        children: [
                          if (pairingCode.isNotEmpty)
                            IconButton(
                              tooltip: t.text(
                                codeVisible ? 'hideCode' : 'showCode',
                              ),
                              onPressed: () => setState(
                                () => revealedCode = codeVisible
                                    ? null
                                    : pairingCode,
                              ),
                              icon: Icon(
                                codeVisible
                                    ? Icons.visibility_off
                                    : Icons.visibility,
                              ),
                            ),
                          if (codeVisible)
                            IconButton(
                              tooltip: t.text('copy'),
                              onPressed: () => _copy(pairingCode, t),
                              icon: const Icon(Icons.copy),
                            ),
                          if (app.settings['pairingMode'] != 'custom')
                            IconButton(
                              tooltip: t.text('refreshCode'),
                              onPressed: app.online && !app.refreshingPairing
                                  ? () {
                                      setState(() => revealedCode = null);
                                      app.refreshPairing();
                                    }
                                  : null,
                              icon: const Icon(Icons.refresh),
                            ),
                        ],
                      ),
                      if (!app.accessibilityEnabled &&
                          app.settings['allowControl'] == true)
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(t.text('accessibility')),
                          subtitle: Text(t.text('enableAccessibility')),
                          trailing: IconButton(
                            tooltip: t.text('settings'),
                            onPressed: app.openAccessibility,
                            icon: const Icon(Icons.open_in_new),
                          ),
                        ),
                    ],
                  ],
                ),
              ),
            if (app.viewers.isNotEmpty)
              NyaCard(
                title: t.text('activeViewers', {'count': app.viewers.length}),
                icon: Icons.remove_red_eye_outlined,
                child: Column(
                  children: [
                    for (final viewer in app.viewers)
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(
                          (viewer['name'] as String?)?.isNotEmpty == true
                              ? viewer['name'] as String
                              : '${viewer['deviceId'] ?? ''}',
                        ),
                        subtitle: Text(
                          t.text(
                            viewer['control'] == true
                                ? 'fullControl'
                                : 'viewOnly',
                          ),
                        ),
                        trailing: IconButton(
                          tooltip: t.text('disconnect'),
                          onPressed: () =>
                              app.kick('${viewer['sessionId'] ?? ''}'),
                          icon: const Icon(Icons.link_off),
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
