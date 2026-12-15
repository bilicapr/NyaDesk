import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/desktop/app/app_state.dart';
import 'package:nyadesk_ui/desktop/app/theme.dart';
import 'package:nyadesk_ui/desktop/data/favorites.dart';
import 'package:nyadesk_ui/desktop/pages/favorites_page.dart';

/// In-memory store whose writes always fail, like an unwritable disk.
/// (Real filesystem failures are covered by local_store_error_test.dart; this
/// widget test stays deterministic inside the fake-async test zone.)
class _FailingStore extends FavoriteStore {
  _FailingStore() : super(path: 'C:/blocked/favorites.json');

  @override
  Future<List<FavoriteDevice>> load() async => const [];

  @override
  Future<void> save(List<FavoriteDevice> devices) async {
    throw const LocalStoreException(
      'C:/blocked/favorites.json',
      'disk full',
    );
  }
}

/// t-desktop-settings (t3): P3 — a failed favourites write is shown, not fatal.
void main() {
  testWidgets('adding a favourite reports a write failure and keeps the list', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 900);
    addTearDown(tester.view.reset);
    final controller = AppController.forTesting(
      () async => throw StateError('daemon not used in this test'),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: NyaTheme.build(),
        home: Scaffold(
          body: FavoritesPage(controller: controller, store: _FailingStore()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('No favourite devices yet'), findsOneWidget);

    await tester.tap(find.text('Add favorite device'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'abcdefghi');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.textContaining('Could not save favourites: '), findsOneWidget);
    // The unsaved entry is not shown as if it had been persisted.
    expect(find.text('No favourite devices yet'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    controller.dispose();
    await tester.pump(const Duration(seconds: 6));
  });
}
