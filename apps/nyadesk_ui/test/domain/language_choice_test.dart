import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/domain/language_choice.dart';
import 'package:nyadesk_ui/strings.dart';

void main() {
  test('normalizes stored preferences to a selectable tag', () {
    expect(languageTag('zh'), 'zh-Hans');
    expect(languageTag('zh-Hans'), 'zh-Hans');
    expect(languageTag('zh-Hant'), 'zh-Hant');
    expect(languageTag('en'), 'en');
    expect(languageTag('ja'), 'ja');
    expect(languageTag('system'), 'system');
    expect(languageTag(''), 'system');
    expect(languageTag(null), 'system');
    expect(languageTag(7), 'system');
  });

  test('options follow the tag order and localize only the system entry', () {
    for (final locale in NyaStrings.supported) {
      final t = NyaStrings(locale);
      final options = languageOptions(t);
      expect(options.map((option) => option.$1), languageTags);
      expect(options.first.$2, t.text('system'));
      expect(options.map((option) => option.$2).skip(1), [
        '简体中文',
        '繁體中文',
        'English',
        '日本語',
      ]);
    }
  });

  test('every tag resolves back to its own locale', () {
    for (final tag in languageTags.skip(1)) {
      expect(NyaStrings(NyaStrings.localeFor(tag)!).language, tag);
    }
    expect(NyaStrings.localeFor(systemLanguageTag), isNull);
  });
}
