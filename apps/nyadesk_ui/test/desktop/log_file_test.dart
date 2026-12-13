import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/desktop/app/log_file.dart';

void main() {
  late Directory root;

  setUp(() {
    root = Directory.systemTemp.createTempSync('nyadesk-log-');
  });

  tearDown(() {
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  String pathFor(String name) =>
      '${root.path}${Platform.pathSeparator}$name';

  test('writes into a day-named file under the given root', () {
    final log = LogFile.open(root: root.path);
    expect(log, isNotNull);
    log!.write('hello\n');

    final name = log.path.split(Platform.pathSeparator).last;
    final now = DateTime.now();
    final today = '${now.year.toString().padLeft(4, '0')}'
        '${now.month.toString().padLeft(2, '0')}'
        '${now.day.toString().padLeft(2, '0')}';
    expect(name, 'nyadesk-$today.log');
    expect(File(log.path).readAsStringSync(), 'hello\n');
  });

  test('appends instead of truncating', () {
    LogFile.open(root: root.path)!.write('one\n');
    LogFile.open(root: root.path)!.write('two\n');
    final log = LogFile.open(root: root.path)!;
    expect(File(log.path).readAsStringSync(), 'one\ntwo\n');
  });

  test('continues the newest file while it is inside the window', () {
    final now = DateTime.now();
    final stamp = '${now.year.toString().padLeft(4, '0')}'
        '${now.month.toString().padLeft(2, '0')}'
        '${(now.day - 1).toString().padLeft(2, '0')}';
    final yesterday = File(pathFor('nyadesk-$stamp.log'))
      ..writeAsStringSync('old\n');

    final log = LogFile.open(root: root.path)!;
    expect(log.path, yesterday.path);
    log.write('new\n');
    expect(yesterday.readAsStringSync(), 'old\nnew\n');
  });

  test('starts a fresh file when the newest is past the window', () {
    final stale = File(pathFor('nyadesk-20200101.log'))
      ..writeAsStringSync('ancient\n');
    final log = LogFile.open(root: root.path)!;
    expect(log.path, isNot(stale.path));
  });

  test('prunes down to the ten newest files', () {
    for (var index = 1; index <= 14; index++) {
      File(pathFor('nyadesk-202001${index.toString().padLeft(2, '0')}.log'))
          .writeAsStringSync('x\n');
    }
    LogFile.open(root: root.path)!;
    final kept = root
        .listSync()
        .whereType<File>()
        .map((f) => f.path.split(Platform.pathSeparator).last)
        .where((n) => n.startsWith('nyadesk-'))
        .toList()
      ..sort();
    expect(kept.length, lessThanOrEqualTo(LogFile.maxFiles));
    expect(kept, isNot(contains('nyadesk-20200101.log')));
  });

  test('ignores unrelated files in the directory', () {
    final other = File(pathFor('notes.txt'))..writeAsStringSync('keep me\n');
    LogFile.open(root: root.path)!.write('x\n');
    expect(other.existsSync(), isTrue);
  });
}
