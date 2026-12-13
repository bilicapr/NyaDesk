
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/desktop/app/app_state.dart';
import 'package:nyadesk_ui/desktop/app/theme.dart';
import 'package:nyadesk_ui/desktop/data/favorites.dart';
import 'package:nyadesk_ui/desktop/ipc/net_client.dart';
import 'package:nyadesk_ui/desktop/pages/assist_page.dart';

const String _peer = 'ABCDE1234';

class _Daemon {
  final events = StreamController<DaemonEvent>.broadcast(sync: true);
  final closed = StreamController<Object>.broadcast(sync: true);
  final patches = <Map<String, dynamic>>[];
  final info = <String, dynamic>{
    'server_connected': true,
    'device_id': 'UJXPZEQB4',
    'code': '170396',
    'pairing_mode': 'temporary',
    'pairing_custom_code': '',
    'allow_connections': true,
  };

  Future<DaemonLink> connect() async => DaemonLink(
    helloResult: const {'server_connected': true},
    events: events.stream,
    closed: closed.stream,
    videoFrames: const Stream.empty(),
    sendInput: (_) async {},
    close: () async {},
    call: (method, params) async {
      if (method == 'device.info') return Map<String, dynamic>.from(info);
      if (method == 'settings.update') {
        final patch = Map<String, dynamic>.from(params);
        patches.add(patch);
        info.addAll(patch);
        return <String, dynamic>{};
      }
      return <String, dynamic>{};
    },
  );
}

/// In-memory stand-ins: real file IO does not complete inside the fake-async
/// zone a widget test runs in, so the page must be handed memory stores.
class _MemoryFavorites extends FavoriteStore {
  _MemoryFavorites() : super(path: 'C:/nonexistent/favorites-test.json');
  final List<FavoriteDevice> items = [];

  @override
  Future<List<FavoriteDevice>> load() async => List.of(items);

  @override
  Future<void> save(List<FavoriteDevice> devices) async {
    items
      ..clear()
      ..addAll(devices);
  }
}

class _MemoryRecent extends RecentStore {
  _MemoryRecent() : super(path: 'C:/nonexistent/recent-test.json');
  final List<String> ids = [];

  @override
  Future<List<String>> load() async => List.of(ids);

  @override
  Future<List<String>> add(String id) async {
    ids
      ..remove(id)
      ..insert(0, id);
    return List.of(ids);
  }

  @override
  Future<void> clear() async => ids.clear();
}

class _Harness {
  _Harness(this.daemon, this.controller, this.favorites);
  final _Daemon daemon;
  final AppController controller;
  final _MemoryFavorites favorites;
  bool openedSettings = false;
}

/// Pumps a bounded number of frames: the status dot on this page animates
/// forever, so pumpAndSettle would never return.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 120));
  }
}

Future<_Harness> _pump(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 1100);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  final favorites = _MemoryFavorites();
  final recent = _MemoryRecent();
  await recent.add(_peer);
  final daemon = _Daemon();
  final controller = AppController.forTesting(daemon.connect);
  await controller.start();
  final harness = _Harness(daemon, controller, favorites);
  await tester.pumpWidget(
    MaterialApp(
      theme: NyaTheme.build(),
      home: Scaffold(
        body: AssistPage(
          controller: controller,
          favorites: favorites,
          recent: recent,
          onOpenSettings: () => harness.openedSettings = true,
        ),
      ),
    ),
  );
  await _settle(tester);
  return harness;
}

void main() {
  Future<void> finish(WidgetTester tester, _Harness h) async {
    await tester.pumpWidget(const SizedBox());
    h.controller.dispose();
    await tester.pump();
  }

  testWidgets('star toggles the icon and the saved favourites', (tester) async {
    final h = await _pump(tester);

    expect(find.text(_peer), findsOneWidget);
    expect(find.byIcon(Icons.star_border_rounded), findsOneWidget);

    await tester.tap(find.byIcon(Icons.star_border_rounded));
    await _settle(tester);
    expect(find.byIcon(Icons.star_rounded), findsOneWidget);
    expect(find.byIcon(Icons.star_border_rounded), findsNothing);
    expect(h.favorites.items.map((d) => d.id), contains(_peer));

    await tester.tap(find.byIcon(Icons.star_rounded));
    await _settle(tester);
    expect(find.byIcon(Icons.star_border_rounded), findsOneWidget);
    expect(h.favorites.items, isEmpty);

    await finish(tester, h);
  });

  testWidgets('a custom-only mode without a code sends the user to settings', (
    tester,
  ) async {
    final h = await _pump(tester);

    // The page localises its pairing modes; the test harness runs in English.
    await tester.tap(find.text('Temporary code only'));
    await _settle(tester);
    await tester.tap(find.text('Fixed code only').last);
    await _settle(tester);

    expect(h.openedSettings, isTrue);
    // Nothing may reach the daemon when the mode cannot take effect.
    expect(h.daemon.patches, isEmpty);

    await finish(tester, h);
  });
}
