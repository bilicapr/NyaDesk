import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/desktop/data/favorites.dart';

/// t-desktop-settings (t3): P3 — favourites/recent file IO is guarded.
void main() {
  late Directory temp;
  late String blocker;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('nyadesk-fav-');
    // A regular file where a directory is needed makes every write below fail
    // with a real filesystem error (ENOTDIR / PathNotFoundException).
    blocker = '${temp.path}${Platform.pathSeparator}not-a-directory';
    await File(blocker).writeAsString('x');
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  String under(String name) =>
      '$blocker${Platform.pathSeparator}$name';

  test('favourites round-trip and malformed entries are tolerated', () async {
    final store = FavoriteStore(path: '${temp.path}${Platform.pathSeparator}f.json');
    expect(await store.load(), isEmpty);
    await store.save(const [
      FavoriteDevice(id: 'abcdefghi', alias: 'Desk', code: 'AbC123'),
      FavoriteDevice(id: '123456789'),
    ]);
    final loaded = await store.load();
    expect(loaded.map((d) => d.id), ['ABCDEFGHI', '123456789']);
    expect(loaded.first.alias, 'Desk');
    expect(loaded.first.code, 'AbC123');
    expect(loaded.first.label, 'Desk');
  });

  test('favourites load tolerates corrupt, non-list and badly typed files', () async {
    final path = '${temp.path}${Platform.pathSeparator}corrupt.json';
    final store = FavoriteStore(path: path);
    await File(path).writeAsString('{not json');
    expect(await store.load(), isEmpty);
    await File(path).writeAsString('{"a":1}');
    expect(await store.load(), isEmpty);
    await File(path).writeAsString(
      '[{"id":42,"alias":"x"},{"id":"abcdefghi","alias":7,"code":["x"]},"junk",null]',
    );
    final loaded = await store.load();
    expect(loaded, hasLength(1));
    expect(loaded.single.id, 'ABCDEFGHI');
    expect(loaded.single.alias, '');
    expect(loaded.single.code, '');
  });

  test('favourites save reports an explicit LocalStoreException', () async {
    final path = under('favorites.json');
    final store = FavoriteStore(path: path);
    await expectLater(
      store.save(const [FavoriteDevice(id: 'abcdefghi')]),
      throwsA(
        isA<LocalStoreException>()
            .having((e) => e.path, 'path', path)
            .having((e) => e.cause, 'cause', isNotNull),
      ),
    );
  });

  test('favourites load on an unreadable path returns empty instead of throwing', () async {
    // blocker is a file, so it exists but cannot be read as a directory entry.
    final store = FavoriteStore(path: blocker);
    expect(await store.load(), isEmpty);
  });

  test('recent history add/clear report LocalStoreException on write failure', () async {
    final store = RecentStore(path: under('recent.json'));
    await expectLater(
      store.add('abcdefghi'),
      throwsA(isA<LocalStoreException>().having((e) => e.path, 'path', under('recent.json'))),
    );
    await expectLater(store.clear(), throwsA(isA<LocalStoreException>()));
    expect(await store.load(), isEmpty);
  });

  test('recent history keeps newest first, deduplicates and caps at eight', () async {
    final store = RecentStore(path: '${temp.path}${Platform.pathSeparator}r.json');
    expect(await store.add('  abcdefghi '), ['ABCDEFGHI']);
    expect(await store.add('not-an-id'), ['ABCDEFGHI']);
    final ids = [for (var i = 1; i <= 9; i++) 'AAAAAAA0$i'];
    for (final id in ids) {
      await store.add(id);
    }
    var loaded = await store.load();
    expect(loaded, hasLength(RecentStore.maxEntries));
    expect(loaded.first, 'AAAAAAA09');
    expect(loaded.contains('AAAAAAA01'), isFalse);
    final again = await store.add('AAAAAAA05');
    expect(again.first, 'AAAAAAA05');
    expect(again.where((e) => e == 'AAAAAAA05'), hasLength(1));
    loaded = await store.load();
    expect(loaded.first, 'AAAAAAA05');
    await store.clear();
    expect(await store.load(), isEmpty);
  });

  test('recent history load tolerates corrupt and badly typed files', () async {
    final path = '${temp.path}${Platform.pathSeparator}rc.json';
    final store = RecentStore(path: path);
    await File(path).writeAsString('truncated');
    expect(await store.load(), isEmpty);
    await File(path).writeAsString('[42, "bad", "abcdefghi", {"id":"AAAAAAAAA"}]');
    expect(await store.load(), ['ABCDEFGHI']);
  });
}
