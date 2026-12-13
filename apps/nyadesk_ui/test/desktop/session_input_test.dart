import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/desktop/media/session_input.dart';

void main() {
  late SessionInput input;
  final sent = <Map<String, dynamic>>[];
  setUp(() {
    sent.clear();
    input = SessionInput((event) async {
      sent.add(event);
    });
  });

  Map<String, dynamic> button(int id, bool down) => {
    'kind': 'mouse_button',
    'button': id,
    'down': down,
  };
  Map<String, dynamic> key(int code, bool down) => {
    'kind': 'key',
    'code': code,
    'down': down,
  };
  Map<String, dynamic> wheel(int x, int y) => {
    'kind': 'wheel',
    'dx': x,
    'dy': y,
  };

  test('up or cancel releases the original button exactly once', () {
    input.pointerDown(1, kPrimaryMouseButton);
    input.pointerUp(1);
    input.pointerDown(2, kSecondaryMouseButton);
    input.pointerUp(2);
    input.pointerUp(2);
    input.pointerDown(3, kMiddleMouseButton);
    input.pointerUp(3);
    expect(sent, [
      button(1, true),
      button(1, false),
      button(2, true),
      button(2, false),
      button(3, true),
      button(3, false),
    ]);
  });

  test('moves report only changes to a tracked chord', () {
    input.pointerMove(9, kPrimaryMouseButton);
    input.pointerDown(1, kSecondaryMouseButton);
    input.pointerMove(1, kSecondaryMouseButton | kMiddleMouseButton);
    input.pointerMove(1, kMiddleMouseButton);
    input.pointerMove(1, kMiddleMouseButton);
    input.pointerUp(1);
    expect(sent, [
      button(2, true),
      button(3, true),
      button(2, false),
      button(3, false),
    ]);
  });

  test('unsupported buttons never synthesize left clicks', () {
    input.pointerDown(1, kBackMouseButton);
    input.pointerUp(1);
    expect(sent, isEmpty);
  });

  test('a shared button stays down until the last pointer ends', () {
    input.pointerDown(1, kPrimaryMouseButton);
    input.pointerDown(2, kPrimaryMouseButton);
    input.pointerUp(1);
    expect(sent, [button(1, true)]);
    input.pointerUp(2);
    expect(sent, [button(1, true), button(1, false)]);
  });

  test('ignore unmapped keys, duplicate downs and unmatched ups', () {
    input.key(0, true);
    input.key(4, false);
    input.key(4, true);
    input.key(4, true);
    input.key(4, false);
    input.releaseAll();
    expect(sent, [key(4, true), key(4, false)]);
  });

  test('focus loss releases held inputs once and discards scroll residue', () {
    input.key(0xe0, true);
    input.key(4, true);
    input.pointerDown(2, kSecondaryMouseButton);
    input.wheel(80, -80);
    sent.clear();
    input.releaseAll();
    input.releaseAll();
    input.key(4, false);
    input.pointerMove(2, kSecondaryMouseButton);
    input.pointerUp(2);
    input.wheel(40, -40);
    expect(sent, [button(2, false), key(4, false), key(0xe0, false)]);
  });

  test('reset drops stale state without releasing into a new session', () {
    input.key(4, true);
    input.pointerDown(2, kMiddleMouseButton);
    input.wheel(100, -100);
    sent.clear();
    input.reset();
    input.key(4, false);
    input.pointerUp(2);
    input.wheel(20, -20);
    input.releaseAll();
    expect(sent, isEmpty);
    input.key(4, true);
    input.pointerDown(2, kMiddleMouseButton);
    expect(sent, [key(4, true), button(3, true)]);
  });

  test('six small deltas make one signed wheel step', () {
    for (var i = 0; i < 5; i++) {
      input.wheel(0, 20);
    }
    expect(sent, isEmpty);
    input.wheel(0, 20);
    expect(sent, [wheel(0, -1)]);
  });

  test('independent axes preserve fractions, reversals and multiple steps', () {
    input.wheel(-260.5, 60);
    input.wheel(0, -60);
    input.wheel(-99.5, 300);
    input.wheel(0, 60);
    expect(sent, [wheel(2, 0), wheel(1, -2), wheel(0, -1)]);
  });
}
