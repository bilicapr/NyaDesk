import '../strings.dart';

/// Maps native connection failures to actionable localization keys.
///
/// The engine reports protocol codes (e.g. `AUTH_FAILED`) and wrapped Go
/// network errors; both are matched loosely so a combined message resolves.
String? connectErrorKey(String raw) {
  final text = raw.trim();
  if (text.isEmpty) return null;
  final upper = text.toUpperCase();
  if (upper.contains('ENGINE IS NOT RUNNING')) return 'engineUnavailable';
  if (text.toLowerCase().contains('signaling answer timed out')) {
    return 'errorConnectTimeout';
  }
  for (final entry in _codeKeys.entries) {
    if (upper.contains(entry.key)) return entry.value;
  }
  final lower = text.toLowerCase();
  if (lower.contains('requires https') ||
      (lower.contains('insecure http') && lower.contains('enable'))) {
    return 'errorInsecureHttp';
  }
  if (_unreachable.any(lower.contains)) return 'errorServerUnreachable';
  if (lower.contains('password') &&
      (lower.contains('mismatch') ||
          lower.contains('reject') ||
          lower.contains('wrong') ||
          lower.contains('incorrect'))) {
    return 'errorAuthFailed';
  }
  if (lower.contains('offline')) return 'errorPeerOffline';
  if (lower.contains('timed out') || lower.contains('timeout')) {
    return 'errorConnectTimeout';
  }
  if (lower.contains('version') || lower.contains('unsupported')) {
    return 'errorVersionMismatch';
  }
  return null;
}

/// Localized text for a native error; unknown messages are shown unchanged.
String connectErrorText(NyaStrings t, String raw) {
  final key = connectErrorKey(raw);
  return key == null ? raw : t.text(key);
}

const _codeKeys = <String, String>{
  'PAIR_CODE_INVALID': 'errorPairingInvalid',
  'PAIR_CODE_TAKEN': 'errorPairingUnavailable',
  'RATE_LIMITED': 'errorRateLimited',
  'DEVICE_OFFLINE': 'errorPeerOffline',
  'AUTH_FAILED': 'errorAuthFailed',
  'CANDIDATES_EMPTY': 'errorCandidatesEmpty',
  'PROBE_TIMEOUT': 'errorConnectTimeout',
  'QUIC_HANDSHAKE_FAILED': 'errorHandshakeFailed',
  'PEER_IDENTITY_MISMATCH': 'errorIdentityMismatch',
  'RELAY_UNAVAILABLE': 'errorRelayUnavailable',
  'QUIC_WRITE_TIMEOUT': 'errorNetworkLost',
  'NETWORK_LOST': 'errorNetworkLost',
  'PROTO_UNSUPPORTED': 'errorVersionMismatch',
  'TOKEN_INVALID': 'errorServerAuth',
  'RELAY_CREDENTIAL_REQUIRED': 'errorServerAuth',
  'SIGNAL_REJECTED': 'errorSignalRejected',
};

const _unreachable = <String>[
  'connection refused',
  'no such host',
  'network is unreachable',
  'server unreachable',
  'signaling offline',
  'signaling server is offline',
  'dial tcp',
  'failed to connect',
  'bad handshake',
];
