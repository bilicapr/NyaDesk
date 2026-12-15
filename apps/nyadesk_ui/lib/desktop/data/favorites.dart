import 'dart:convert';
import 'dart:io';

import 'package:nyadesk_ui/domain/device_ids.dart';

// The shape rules are pure domain logic and live in the shared layer; the
// desktop pages import them through this file, where they always came from.
export 'package:nyadesk_ui/domain/device_ids.dart' show isDeviceId, isPairingCode;

/// Raised when favourites or recent history cannot be written to disk.
///
/// P3: the store never lets a raw filesystem error escape unexplained; the
/// pages catch this and tell the user the list was not saved.
class LocalStoreException implements Exception {
  const LocalStoreException(this.path, this.cause);

  final String path;
  final Object cause;

  @override
  String toString() => 'could not write $path: $cause';
}

Future<void> _writeJson(String path, Object? value) async {
  final file = File(path);
  try {
    await file.parent.create(recursive: true);
    await file.writeAsString(jsonEncode(value), flush: true);
  } on Object catch (error) {
    throw LocalStoreException(path, error);
  }
}

/// A saved peer, mirroring the Qt build's `favorites/items` record: the device
/// id, an optional alias shown instead of the id, and an optional six-character
/// code that lets a connect skip the remote approval prompt.
class FavoriteDevice {
  const FavoriteDevice({required this.id, this.alias = '', this.code = ''});

  final String id;
  final String alias;
  final String code;

  String get label => alias.trim().isEmpty ? id : alias.trim();

  FavoriteDevice copyWith({String? alias, String? code}) => FavoriteDevice(
        id: id,
        alias: alias ?? this.alias,
        code: code ?? this.code,
      );

  Map<String, dynamic> toJson() => {'id': id, 'alias': alias, 'code': code};

  static FavoriteDevice? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final rawId = raw['id'];
    final id = rawId is String ? rawId.trim().toUpperCase() : '';
    if (!isDeviceId(id)) return null;
    final rawAlias = raw['alias'];
    final rawCode = raw['code'];
    return FavoriteDevice(
      id: id,
      alias: rawAlias is String ? rawAlias : '',
      code: rawCode is String ? rawCode : '',
    );
  }
}

/// Reads and writes the favourites list next to the daemon's settings.
class FavoriteStore {
  FavoriteStore({String? path}) : _path = path ?? _defaultPath();

  final String _path;

  static String _defaultPath() {
    final appData = Platform.environment['APPDATA'];
    final root = (appData == null || appData.isEmpty)
        ? Directory.systemTemp.path
        : appData;
    return '$root${Platform.pathSeparator}NyaDesk'
        '${Platform.pathSeparator}favorites.json';
  }

  Future<List<FavoriteDevice>> load() async {
    try {
      final file = File(_path);
      if (!await file.exists()) return const [];
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! List) return const [];
      return decoded
          .map(FavoriteDevice.fromJson)
          .whereType<FavoriteDevice>()
          .toList(growable: false);
    } on Object {
      // A malformed or unreadable file must not break the page.
      return const [];
    }
  }

  Future<void> save(List<FavoriteDevice> devices) async {
    await _writeJson(_path, [
      for (final device in devices) device.toJson(),
    ]);
  }
}

/// The "最近连接" list: ids only, newest first, deduplicated on write so a
/// repeated connect moves an entry back to the front instead of duplicating it.
class RecentStore {
  RecentStore({String? path}) : _path = path ?? _defaultPath();

  static const int maxEntries = 8;

  final String _path;

  static String _defaultPath() {
    final appData = Platform.environment['APPDATA'];
    final root = (appData == null || appData.isEmpty)
        ? Directory.systemTemp.path
        : appData;
    return '$root${Platform.pathSeparator}NyaDesk'
        '${Platform.pathSeparator}recent.json';
  }

  Future<List<String>> load() async {
    try {
      final file = File(_path);
      if (!await file.exists()) return const [];
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! List) return const [];
      return [
        for (final entry in decoded)
          if (entry is String && isDeviceId(entry)) entry.toUpperCase(),
      ];
    } on Object {
      return const [];
    }
  }

  Future<List<String>> add(String id) async {
    final trimmed = id.trim().toUpperCase();
    if (!isDeviceId(trimmed)) return load();
    final current = await load();
    final next = <String>[
      trimmed,
      for (final entry in current)
        if (entry != trimmed) entry,
    ];
    final capped = next.take(maxEntries).toList(growable: false);
    await _write(capped);
    return capped;
  }

  Future<void> clear() => _write(const []);

  Future<void> _write(List<String> ids) async {
    await _writeJson(_path, ids);
  }
}
