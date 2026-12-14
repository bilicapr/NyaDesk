/// The interface-language choices both shells offer, and how a stored
/// preference maps onto one of them.
///
/// Labels are the languages' own names (简体中文, English, …) so they read the
/// same whichever locale is active; only "follow the system" is translated,
/// and it comes from the shared string catalog.
library;

import '../strings.dart';

/// Stored value for "follow the system language".
const String systemLanguageTag = 'system';

/// The selectable language values, in the order the settings screens list them.
const List<String> languageTags = [
  systemLanguageTag,
  'zh-Hans',
  'zh-Hant',
  'en',
  'ja',
];

const Map<String, String> _ownNames = {
  'zh-Hans': '简体中文',
  'zh-Hant': '繁體中文',
  'en': 'English',
  'ja': '日本語',
};

/// Normalizes a stored language preference to one of [languageTags].
///
/// Anything unknown — an older `zh`, the empty value the phone's native side
/// stores for "system", a non-string that slipped in from a snapshot — falls
/// back to following the system.
String languageTag(Object? preference) => switch (preference) {
  'zh' || 'zh-Hans' => 'zh-Hans',
  'zh-Hant' => 'zh-Hant',
  'ja' => 'ja',
  'en' => 'en',
  _ => systemLanguageTag,
};

/// The choices as (stored value, label) pairs for a page's own dropdown.
List<(String, String)> languageOptions(NyaStrings t) => [
  for (final tag in languageTags)
    (tag, tag == systemLanguageTag ? t.text('system') : _ownNames[tag]!),
];
