import 'dart:ui' show Offset, Rect, Size;

import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/desktop/pages/session_page.dart';
import 'package:nyadesk_ui/desktop/win/shell_window.dart';

/// Records what the page asks of the native window.
final class _RecordingWindow implements ShellWindow {
  final List<bool> fullScreen = [];

  @override
  bool get isValid => true;

  @override
  void useDarkMode() {}

  @override
  void roundCorners() {}

  @override
  void centreAndResize(
    int width,
    int height, {
    double devicePixelRatio = 1.0,
  }) {}

  @override
  void onClosing(bool Function(bool forced) callback) {}

  @override
  void hideToTray() {}

  @override
  void setFullScreen(bool on) => fullScreen.add(on);
}

void main() {
  group('SessionImageLayout in fit mode', () {
    const layout = SessionImageLayout(
      viewport: Size(1000, 1000),
      source: Size(1600, 900),
      fitWindow: true,
    );

    test('letterboxes a wide frame', () {
      expect(layout.rect, const Rect.fromLTWH(0, 218.75, 1000, 562.5));
    });

    test('maps the pointer across the whole frame', () {
      expect(layout.toSource(const Offset(500, 500)), const Offset(0.5, 0.5));
      expect(layout.toSource(const Offset(0, 218.75)), const Offset(0, 0));
    });

    test('ignores the letterbox above and below the frame', () {
      expect(layout.toSource(const Offset(500, 10)), isNull);
      expect(layout.toSource(const Offset(500, 990)), isNull);
    });
  });

  group('SessionImageLayout in actual size', () {
    test('centres a 1:1 frame with a negative origin when it overflows', () {
      const layout = SessionImageLayout(
        viewport: Size(1000, 800),
        source: Size(1600, 900),
        fitWindow: false,
      );
      expect(layout.rect, const Rect.fromLTWH(-300, -50, 1600, 900));
      // The viewport's top-left is already inside the frame, a fifth of the
      // way across: contain would have mapped it into the letterbox and the
      // pointer would never reach the remote desktop.
      final corner = layout.toSource(Offset.zero)!;
      expect(corner.dx, closeTo(0.1875, 1e-9));
      expect(corner.dy, closeTo(50 / 900, 1e-9));
      expect(layout.toSource(const Offset(500, 400)), const Offset(0.5, 0.5));
    });

    test('rejects points outside a frame smaller than the viewport', () {
      const layout = SessionImageLayout(
        viewport: Size(1000, 800),
        source: Size(400, 300),
        fitWindow: false,
      );
      expect(layout.rect, const Rect.fromLTWH(300, 250, 400, 300));
      expect(layout.toSource(const Offset(10, 10)), isNull);
      expect(layout.toSource(const Offset(500, 400)), const Offset(0.5, 0.5));
    });
  });

  test('an empty viewport is not ready and maps nothing', () {
    const layout = SessionImageLayout(
      viewport: Size.zero,
      source: Size(1920, 1080),
      fitWindow: true,
    );
    expect(layout.isReady, isFalse);
    expect(layout.rect, Rect.zero);
    expect(layout.toSource(const Offset(0, 0)), isNull);
  });

  group('sessionBallVisible', () {
    test('is always shown outside full screen', () {
      expect(sessionBallVisible(allowed: true, fullscreen: false), isTrue);
      expect(sessionBallVisible(allowed: false, fullscreen: false), isTrue);
    });

    test('is hidden only inside full screen when the user hid it', () {
      expect(sessionBallVisible(allowed: true, fullscreen: true), isTrue);
      expect(sessionBallVisible(allowed: false, fullscreen: true), isFalse);
    });
  });

  group('SessionFullscreen', () {
    test('mirrors a change into the window and never repeats it', () {
      final window = _RecordingWindow();
      final fullscreen = SessionFullscreen(window);
      expect(fullscreen.on, isFalse);

      expect(fullscreen.set(true), isTrue);
      expect(fullscreen.on, isTrue);
      expect(window.fullScreen, [true]);

      expect(fullscreen.set(true), isFalse);
      expect(window.fullScreen, [true]);
    });

    test('restore leaves full screen and is safe to call twice', () {
      final window = _RecordingWindow();
      final fullscreen = SessionFullscreen(window)..set(true);

      fullscreen.restore();
      expect(fullscreen.on, isFalse);
      expect(window.fullScreen, [true, false]);

      fullscreen.restore();
      expect(window.fullScreen, [true, false]);
    });

    test('restore leaves an untouched window alone', () {
      final window = _RecordingWindow();
      SessionFullscreen(window).restore();
      expect(window.fullScreen, isEmpty);
    });

    test('a no-op shell window is accepted', () {
      const window = NoopShellWindow();
      final fullscreen = SessionFullscreen(window)..set(true);
      expect(fullscreen.on, isTrue);
      fullscreen.restore();
      expect(fullscreen.on, isFalse);
    });
  });
}
