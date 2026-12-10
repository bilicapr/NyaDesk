import 'package:flutter/material.dart';

import '../native/nya_app.dart';
import '../strings.dart';

class IncomingDialog extends StatelessWidget {
  const IncomingDialog({super.key, required this.app, required this.offer});
  final NyaApp app;
  final Map<String, Object?> offer;
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: app,
    builder: (context, _) => _dialog(context, app.incoming),
  );

  Widget _dialog(BuildContext context, Map<String, Object?> currentOffer) {
    final t = NyaStrings(Localizations.localeOf(context));
    final id = '${offer['sessionId'] ?? ''}';
    final isCurrent = currentOffer['sessionId'] == offer['sessionId'];
    return PopScope(
      canPop: false,
      child: AlertDialog(
        scrollable: true,
        icon: const Icon(Icons.verified_user_outlined),
        title: Text(t.text('incoming')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${offer['name'] ?? offer['deviceId']}'),
            Text('${offer['platform'] ?? ''} · ${offer['deviceId'] ?? ''}'),
            const SizedBox(height: 12),
            Text(
              t.text(
                offer['verified'] == true ? 'verifiedCode' : 'unverifiedPeer',
              ),
            ),
            if (offer['ip'] != null && '${offer['ip']}'.isNotEmpty)
              Text('${offer['ip']}'),
          ],
        ),
        actions: [
          TextButton(
            onPressed: isCurrent ? () => app.reject(id) : null,
            child: Text(t.text('reject')),
          ),
          OutlinedButton(
            onPressed: isCurrent ? () => app.approve(id, false) : null,
            child: Text(t.text('viewOnly')),
          ),
          if (currentOffer['allowControl'] == true)
            FilledButton(
              onPressed: isCurrent ? () => app.approve(id, true) : null,
              child: Text(t.text('allowControl')),
            ),
        ],
      ),
    );
  }
}
