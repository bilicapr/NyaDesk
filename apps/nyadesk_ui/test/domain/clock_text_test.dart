import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/domain/clock_text.dart';

void main() {
  test('clock text pads to two digits and can include seconds', () {
    final at = DateTime(2026, 1, 2, 3, 4, 5);
    expect(clockText(at), '03:04');
    expect(clockText(at, seconds: true), '03:04:05');
    expect(clockText(DateTime(2026, 1, 2, 23, 59, 59), seconds: true),
        '23:59:59');
  });

  test('elapsed text splits hours, minutes and seconds', () {
    expect(elapsedText(0), '00:00:00');
    expect(elapsedText(59), '00:00:59');
    expect(elapsedText(61), '00:01:01');
    expect(elapsedText(3600), '01:00:00');
    expect(elapsedText(3661), '01:01:01');
    expect(elapsedText(360000), '100:00:00');
  });

  test('day stamp is the sortable yyyyMMdd form', () {
    expect(dayStamp(DateTime(2026, 1, 2)), '20260102');
    expect(dayStamp(DateTime(2026, 12, 31)), '20261231');
  });
}
