import 'package:flutter/material.dart';

ThemeMode appearanceMode(String? value) => switch (value) {
  'light' => ThemeMode.light,
  'dark' => ThemeMode.dark,
  _ => ThemeMode.system,
};

Map<ThemeMode, String> _labels(Locale locale) {
  final traditional =
      locale.scriptCode == 'Hant' ||
      (locale.scriptCode == null &&
          const {'TW', 'HK', 'MO'}.contains(locale.countryCode));
  return switch (locale.languageCode) {
    'zh' when traditional => const {
      ThemeMode.system: '跟隨系統',
      ThemeMode.light: '淺色',
      ThemeMode.dark: '深色',
    },
    'zh' => const {
      ThemeMode.system: '跟随系统',
      ThemeMode.light: '浅色',
      ThemeMode.dark: '深色',
    },
    'ja' => const {
      ThemeMode.system: 'システム設定に従う',
      ThemeMode.light: 'ライト',
      ThemeMode.dark: 'ダーク',
    },
    _ => const {
      ThemeMode.system: 'Follow system',
      ThemeMode.light: 'Light',
      ThemeMode.dark: 'Dark',
    },
  };
}

/// The three appearance choices in the order the settings pages show them,
/// as (stored value, label) pairs for the calling page's own dropdown.
List<(String, String)> appearanceOptions(Locale locale) {
  final labels = _labels(locale);
  return [
    for (final mode in ThemeMode.values) (mode.name, labels[mode]!),
  ];
}

class AppearancePicker extends StatelessWidget {
  const AppearancePicker({
    super.key,
    required this.value,
    required this.onChanged,
    this.locale,
  });
  final String value;
  final ValueChanged<String>? onChanged;
  final Locale? locale;

  @override
  Widget build(BuildContext context) {
    final labels = _labels(locale ?? Localizations.localeOf(context));
    final current = appearanceMode(value);
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 200),
      child: DropdownButton<ThemeMode>(
        value: current,
        isExpanded: true,
        items: [
          for (final mode in ThemeMode.values)
            DropdownMenuItem(
              value: mode,
              child: Text(
                labels[mode]!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
        ],
        onChanged: onChanged == null
            ? null
            : (mode) {
                if (mode != null && mode != current) onChanged!(mode.name);
              },
      ),
    );
  }
}
