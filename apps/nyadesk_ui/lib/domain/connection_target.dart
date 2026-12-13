// The class field `isPairingCode` below shadows the top-level function of the
// same name, so the rule is reached through an alias.
import 'device_ids.dart' as ids;

/// The signaling service treats six-character codes as case-sensitive secrets.
/// Only device IDs (and older grouped numeric codes) are normalized.
class ConnectionTarget {
  const ConnectionTarget._(this.value, {required this.isPairingCode});

  final String value;
  final bool isPairingCode;

  static final _numeric = RegExp(r'^[0-9]{6}$');
  static final _device = RegExp(r'^[2-9A-HJ-NP-Z]{9}$', caseSensitive: false);
  static final _grouping = RegExp(r'[\s-]');

  static ConnectionTarget? parse(String input) {
    final trimmed = input.trim();
    if (ids.isPairingCode(trimmed)) {
      return ConnectionTarget._(trimmed, isPairingCode: true);
    }
    final compact = trimmed.replaceAll(_grouping, '');
    if (_numeric.hasMatch(compact)) {
      return ConnectionTarget._(compact, isPairingCode: true);
    }
    if (_device.hasMatch(compact)) {
      return ConnectionTarget._(compact.toUpperCase(), isPairingCode: false);
    }
    return null;
  }
}
