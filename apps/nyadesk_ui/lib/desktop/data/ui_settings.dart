import 'package:flutter/foundation.dart';
import 'dart:convert';
import 'dart:io';

/// Client-side preferences that the daemon does not own.
///
/// Everything in [UiSettings] is applied by this app only: the daemon has no
/// field for a window close action, an appearance mode or an autostart entry.
/// They are still persisted so a switch does not silently forget itself after
/// a restart. Daemon-owned knobs (resolution, fps, pairing mode, ...) live in
/// the daemon's settings.json and are written through `settings.update`.
class UiSettings {
  const UiSettings({
    this.language = 'system',
    this.appearance = 'system',
    this.autoStart = false,
    this.preventSleep = true,
    this.clipboardWatch = true,
    this.clientLock = false,
    this.closeAction = 'tray',
    this.captureDir = '',
  });

  final String language;
  final String appearance;
  final bool autoStart;
  final bool preventSleep;
  final bool clipboardWatch;
  final bool clientLock;
  final String closeAction;
  final String captureDir;

  UiSettings copyWith({
    String? language,
    String? appearance,
    bool? autoStart,
    bool? preventSleep,
    bool? clipboardWatch,
    bool? clientLock,
    String? closeAction,
    String? captureDir,
  }) {
    return UiSettings(
      language: language ?? this.language,
      appearance: appearance ?? this.appearance,
      autoStart: autoStart ?? this.autoStart,
      preventSleep: preventSleep ?? this.preventSleep,
      clipboardWatch: clipboardWatch ?? this.clipboardWatch,
      clientLock: clientLock ?? this.clientLock,
      closeAction: closeAction ?? this.closeAction,
      captureDir: captureDir ?? this.captureDir,
    );
  }

  Map<String, dynamic> toJson() => {
    'language': language,
    'appearance': appearance,
    'autostart': autoStart,
    'prevent_sleep': preventSleep,
    'clipboard_watch': clipboardWatch,
    'client_lock': clientLock,
    'close_action': closeAction,
    'capture_dir': captureDir,
  };

  static UiSettings fromJson(Object? raw) {
    if (raw is! Map) return const UiSettings();
    String text(String key, String fallback) {
      final value = raw[key];
      return value is String && value.isNotEmpty ? value : fallback;
    }

    bool flag(String key, bool fallback) {
      final value = raw[key];
      return value is bool ? value : fallback;
    }

    const defaults = UiSettings();
    return UiSettings(
      language: text('language', defaults.language),
      appearance: text('appearance', defaults.appearance),
      autoStart: flag('autostart', defaults.autoStart),
      preventSleep: flag('prevent_sleep', defaults.preventSleep),
      clipboardWatch: flag('clipboard_watch', defaults.clipboardWatch),
      clientLock: flag('client_lock', defaults.clientLock),
      closeAction: text('close_action', defaults.closeAction),
      captureDir: text('capture_dir', defaultCaptureDir()),
    );
  }

  /// Default screenshot folder, matching where the shell saves captures.
  static String defaultCaptureDir() {
    final profile = Platform.environment['USERPROFILE'];
    if (profile == null || profile.isEmpty) return '';
    return '$profile\\Pictures';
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
        return UiSettings(captureDir: UiSettings.defaultCaptureDir());
      }
      return UiSettings.fromJson(jsonDecode(await file.readAsString()));
    } on Object {
      // A malformed file must not break the settings page.
      return UiSettings(captureDir: UiSettings.defaultCaptureDir());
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
