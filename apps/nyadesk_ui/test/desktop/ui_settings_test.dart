
import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/desktop/data/ui_settings.dart';
import 'package:nyadesk_ui/desktop/pages/settings_page.dart'
    show splitStunServers;

void main() {
  group('STUN text field', () {
    test('splits on newlines and commas and drops blanks', () {
      expect(
        splitStunServers(' stun:a.example:3478\r\n\r\nstun:b.example:3478,\n'
            'stun:c.example:3478 , '),
        [
          'stun:a.example:3478',
          'stun:b.example:3478',
          'stun:c.example:3478',
        ],
      );
    });

    test('empty text yields an empty list', () {
      expect(splitStunServers(''), isEmpty);
      expect(splitStunServers('  \n\n , '), isEmpty);
    });
  });

  group('UiSettings', () {
    test('round-trips through JSON', () {
      const settings = UiSettings(
        language: 'zh',
        appearance: 'light',
        autoStart: true,
        preventSleep: false,
        clipboardWatch: false,
        clientLock: true,
        closeAction: 'quit',
        captureDir: 'D:\\\\shots',
      );
      final restored = UiSettings.fromJson(settings.toJson());
      expect(restored.language, 'zh');
      expect(restored.appearance, 'light');
      expect(restored.autoStart, isTrue);
      expect(restored.preventSleep, isFalse);
      expect(restored.clipboardWatch, isFalse);
      expect(restored.clientLock, isTrue);
      expect(restored.closeAction, 'quit');
      expect(restored.captureDir, 'D:\\\\shots');
    });

    test('tolerates a truncated file', () {
      final restored = UiSettings.fromJson(const {'language': 7});
      expect(restored.language, 'system');
      expect(restored.closeAction, 'tray');
    });

    test('copyWith keeps untouched fields', () {
      const settings = UiSettings(captureDir: 'C:\\\\shots');
      final next = settings.copyWith(autoStart: true);
      expect(next.autoStart, isTrue);
      expect(next.captureDir, 'C:\\\\shots');
      expect(next.language, settings.language);
    });
  });
}
