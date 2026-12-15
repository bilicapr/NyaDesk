import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/mobile/src/native/channel_port.dart';
import 'package:nyadesk_ui/mobile/src/native/nya_app.dart';
import 'package:nyadesk_ui/mobile/src/screens/session/session_controls.dart';

class _FakePort implements NativePort {
  final calls = <(String, Object?)>[];
  final changes = StreamController<Object?>.broadcast(sync: true);
  final files = StreamController<Snapshot>.broadcast(sync: true);
  final Snapshot state = {
    'platform': 'android',
    'canShare': true,
    'serverOnline': true,
    'engineRunning': true,
  };

  @override
  Stream<Object?> get events => changes.stream;

  @override
  Stream<Snapshot> get fileTransfers => files.stream;

  void publish(Snapshot updates) {
    state.addAll(updates);
    changes.add({
      'type': 'state',
      'state': {...state},
    });
  }

  List<(String, Object?)> get inputCalls => calls
      .where((call) => call.$1 == 'keyCombo' || call.$1 == 'keyboard')
      .toList();

  @override
  Future<Object?> invoke(String method, [Object? arguments]) async {
    calls.add((method, arguments));
    if (method == 'getState') return {...state};
    return null;
  }
}

void main() {
  testWidgets('keyboard diffs whole grapheme clusters, never UTF-16 halves', (
    tester,
  ) async {
    final port = _FakePort();
    final app = NyaApp(port: port);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      app.dispose();
      await port.changes.close();
      await port.files.close();
    });
    await app.init();
    port.publish({
      'controller': {
        'sessionId': '7',
        'state': 'connected',
        'view': true,
        'control': true,
      },
    });
    expect(app.hasControl, isTrue);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: SessionKeyboard(app: app)),
      ),
    );
    await tester.pumpAndSettle();

    Future<void> type(String text) async {
      await tester.enterText(find.byType(TextField), text);
      await tester.pumpAndSettle();
    }

    // Normalize native calls to strings: records containing maps compare by
    // identity, not structurally.
    List<String> takeInput() {
      final taken = port.inputCalls;
      port.calls.removeWhere(
        (call) => call.$1 == 'keyCombo' || call.$1 == 'keyboard',
      );
      return [
        for (final (method, arguments) in taken)
          if (method == 'keyboard')
            'text:${(arguments as Map)['text']} @${arguments['sessionId']}'
          else
            'key:${((arguments as Map)['codes'] as List).join(',')} @${arguments['sessionId']}',
      ];
    }

    String text(String value) => 'text:$value @7';
    const backspace = 'key:42 @7';

    await type('a😀');
    expect(takeInput(), [text('a😀')]);

    // Replacing an emoji must not send its lone low surrogate as new text.
    await type('a😁');
    expect(takeInput(), [backspace, text('😁')]);

    // Deleting the emoji is one backspace, not two (which erased 'a' too).
    await type('a');
    expect(takeInput(), [backspace]);

    // A ZWJ family emoji is one grapheme cluster: one backspace, one insert.
    await type('👨‍👩‍👧‍👦');
    expect(takeInput(), [backspace, text('👨‍👩‍👧‍👦')]);
    await type('👍');
    expect(takeInput(), [backspace, text('👍')]);

    // Combining marks belong to the preceding character as well.
    await type('e\u0301');
    expect(takeInput(), [backspace, text('e\u0301')]);
    await type('é');
    expect(takeInput(), [backspace, text('é')]);
    await type('');
    expect(takeInput(), [backspace]);
    expect(port.inputCalls, isEmpty);
  });
}
