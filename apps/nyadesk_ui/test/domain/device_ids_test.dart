import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/domain/connection_target.dart';
import 'package:nyadesk_ui/domain/device_ids.dart';

void main() {
  group('isPairingCode', () {
    test('accepts six alphanumeric characters either case', () {
      expect(isPairingCode('aB1234'), isTrue);
      expect(isPairingCode('123456'), isTrue);
      expect(isPairingCode('  aB1234  '), isTrue);
    });

    test('rejects the wrong length or an illegal character', () {
      expect(isPairingCode('aB123'), isFalse);
      expect(isPairingCode('aB12345'), isFalse);
      expect(isPairingCode('aB12-4'), isFalse);
      expect(isPairingCode(''), isFalse);
    });
  });

  group('isDeviceId', () {
    test('accepts nine alphanumeric characters and upper-cases them', () {
      expect(isDeviceId('ABCDEFGHJ'), isTrue);
      expect(isDeviceId('  abcdefghj '), isTrue);
      // The desktop has always accepted the full alphabet; only the phone
      // narrows it, and that rule stays in its own ConnectionTarget.
      expect(isDeviceId('012345678'), isTrue);
    });

    test('rejects the wrong length or a separator', () {
      expect(isDeviceId('ABCDEFGH'), isFalse);
      expect(isDeviceId('ABCDEFGHJK'), isFalse);
      expect(isDeviceId('ABCD-EFGH'), isFalse);
    });
  });

  group('ConnectionTarget.parse agrees with the shared rule', () {
    test('a six-character code is a pairing code, case preserved', () {
      final target = ConnectionTarget.parse('  aB1234  ');
      expect(target?.value, 'aB1234');
      expect(target?.isPairingCode, isTrue);
      expect(isPairingCode(target!.value), isTrue);
    });

    test('a nine-character id is a device id, upper-cased and regrouped', () {
      expect(ConnectionTarget.parse('abc def ghJ')?.value, 'ABCDEFGHJ');
      expect(ConnectionTarget.parse('abc def ghJ')?.isPairingCode, isFalse);
    });

    test('anything else is not a target', () {
      expect(ConnectionTarget.parse('aB1-234'), isNull);
      expect(ConnectionTarget.parse(''), isNull);
    });
  });
}
