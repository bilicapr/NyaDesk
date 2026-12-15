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
    test('round-trips the three preferences that have real consumers', () {
      const settings = UiSettings(
        language: 'zh',
        appearance: 'light',
        closeAction: 'quit',
      );
      final json = settings.toJson();
      // F-11: the five decorative switches are gone from the persisted model.
      expect(json.keys.toSet(), {'language', 'appearance', 'close_action'});
      final restored = UiSettings.fromJson(json);
      expect(restored.language, 'zh');
      expect(restored.appearance, 'light');
      expect(restored.closeAction, 'quit');
    });

    test('tolerates a truncated file', () {
      final restored = UiSettings.fromJson(const {'language': 7});
      expect(restored.language, 'system');
      expect(restored.closeAction, 'tray');
    });

    test('ignores the old decorative keys from an existing file', () {
      final restored = UiSettings.fromJson(const {
        'language': 'ja',
        'appearance': 'dark',
        'close_action': 'quit',
        'autostart': true,
        'prevent_sleep': false,
        'clipboard_watch': false,
        'client_lock': true,
        'capture_dir': 'D:/shots',
      });
      expect(restored.language, 'ja');
      expect(restored.appearance, 'dark');
      expect(restored.closeAction, 'quit');
      expect(restored.toJson().containsKey('autostart'), isFalse);
      expect(restored.toJson().containsKey('capture_dir'), isFalse);
    });

    test('copyWith keeps untouched fields', () {
      const settings = UiSettings(appearance: 'dark');
      final next = settings.copyWith(language: 'zh');
      expect(next.language, 'zh');
      expect(next.appearance, 'dark');
      expect(next.closeAction, settings.closeAction);
    });
  });
}
