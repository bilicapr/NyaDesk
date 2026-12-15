import 'package:flutter/foundation.dart';
import 'dart:convert';
import 'dart:io';

/// Client-side preferences that the daemon does not own.
///
/// The daemon owns remote-control policy (pairing, permissions, inbound
/// connections, video quality) and persists it through `settings.update`.
/// This file holds only preferences the desktop UI itself consumes:
/// - [language] / [appearance]: MaterialApp locale and theme mode;
/// - [closeAction]: read by the window close handler in `desktop/main.dart`.
///
/// F-11: controls without a native implementation (autostart, sleep
/// prevention, clipboard invitation watching, capture folder, client lock)
/// were removed from both the UI and this model instead of being persisted
/// as decorative switches. Unknown keys in older files are ignored on read.
class UiSettings {
  const UiSettings({
    this.language = 'system',
    this.appearance = 'system',
    this.closeAction = 'tray',
  });

  final String language;
  final String appearance;
  final String closeAction;

  UiSettings copyWith({
    String? language,
    String? appearance,
    String? closeAction,
  }) {
    return UiSettings(
      language: language ?? this.language,
      appearance: appearance ?? this.appearance,
      closeAction: closeAction ?? this.closeAction,
    );
  }

  Map<String, dynamic> toJson() => {
    'language': language,
    'appearance': appearance,
    'close_action': closeAction,
  };

  static UiSettings fromJson(Object? raw) {
    if (raw is! Map) return const UiSettings();
    String text(String key, String fallback) {
      final value = raw[key];
      return value is String && value.isNotEmpty ? value : fallback;
    }

    const defaults = UiSettings();
    return UiSettings(
      language: text('language', defaults.language),
      appearance: text('appearance', defaults.appearance),
      closeAction: text('close_action', defaults.closeAction),
    );
  }
}

/// Reads and writes [UiSettings] next to the daemon's own settings files.
class UiSettingsStore {
  UiSettingsStore({String? path}) : _path = path ?? _defaultPath();

  final String _path;

  static String _defaultPath() {
    final appData = Platform.environment['APPDATA'];
    final root = (appData == null || appData.isEmpty)
        ? Directory.systemTemp.path
        : appData;
    return '$root${Platform.pathSeparator}NyaDesk'
        '${Platform.pathSeparator}ui-settings.json';
  }

  Future<UiSettings> load() async {
    try {
      final file = File(_path);
      if (!await file.exists()) {
        return const UiSettings();
      }
      return UiSettings.fromJson(jsonDecode(await file.readAsString()));
    } on Object {
      // A malformed file must not break the settings page.
      return const UiSettings();
    }
  }

  Future<void> save(UiSettings settings) async {
    final file = File(_path);
    await file.parent.create(recursive: true);
    await file.writeAsString(jsonEncode(settings.toJson()), flush: true);
  }
}

class DesktopPreferences extends ValueNotifier<UiSettings> {
  DesktopPreferences._(this.store, UiSettings initial) : super(initial);
  final UiSettingsStore store;
  Future<void> _tail = Future<void>.value();
  static Future<DesktopPreferences> load(UiSettingsStore store) async =>
      DesktopPreferences._(store, await store.load());
  Future<void> update(UiSettings Function(UiSettings) change) {
    final write = _tail.then((_) async {
      final next = change(value);
      await store.save(next);
      value = next;
    });
    _tail = write.catchError((Object _) {});
    return write;
  }
}
