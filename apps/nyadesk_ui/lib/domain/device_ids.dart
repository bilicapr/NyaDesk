/// Shape rules for the two identifiers users type in: a device id and a
/// pairing code.
///
/// They are pure functions on strings, so they live with the rest of the
/// platform-neutral domain code rather than inside one shell's data layer.
library;

const int _pairingLength = 6;
const int _deviceIdLength = 9;

/// A six-character pairing code.
///
/// Case matters: the signaling service treats the code as a secret, so
/// `AbC123` and `abc123` are different codes.
bool isPairingCode(String value) {
  final trimmed = value.trim();
  return trimmed.length == _pairingLength && trimmed.codeUnits.every(_isIdChar);
}

/// A nine-character device id: letters and digits, no separators.
///
/// The phone applies a stricter alphabet than this (it drops `0`, `1`, `I`
/// and `O` so the id is unambiguous when read aloud); the desktop has always
/// accepted any alphanumeric id and keeps doing so.
bool isDeviceId(String value) {
  final trimmed = value.trim().toUpperCase();
  return trimmed.length == _deviceIdLength && trimmed.codeUnits.every(_isIdChar);
}

bool _isIdChar(int unit) =>
    (unit >= 0x30 && unit <= 0x39) ||
    (unit >= 0x41 && unit <= 0x5A) ||
    (unit >= 0x61 && unit <= 0x7A);
