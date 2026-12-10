/// Signaling server address helpers shared by the connect and settings screens.
///
/// The native engine defaults to a loopback URL that a phone cannot reach, so
/// empty, loopback and default values are treated as "not set up yet".
class SignalingEndpoint {
  const SignalingEndpoint._();

  static const defaultServerUrl = 'http://127.0.0.1:8787';
  static final _ipv4 = RegExp(r'^\d{1,3}(\.\d{1,3}){3}$');
  static final _loopbackIpv4 = RegExp(r'^127(\.\d{1,3}){3}$');
  static final _trailingSlashes = RegExp(r'/+$');

  /// Adds a missing scheme, lowercases it and drops a trailing slash.
  ///
  /// Bare hosts that look public default to https; IP literals, loopback and
  /// single-label LAN hosts stay on http because those servers rarely have a
  /// certificate. Explicit ports keep http except for :443.
  static String normalize(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    // Whitespace inside the value cannot be a valid host; leave it untouched
    // so the settings screen saves what the user typed instead of a mangled URL.
    if (RegExp(r'\s').hasMatch(trimmed)) return trimmed;
    var value = trimmed;
    if (!value.contains('://')) {
      value = '${_guessScheme(value)}://$value';
    }
    final uri = Uri.tryParse(value);
    if (uri == null || uri.host.isEmpty) return trimmed;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return trimmed;
    final path = uri.path == '/' ? '' : uri.path;
    return uri
        .replace(scheme: scheme, path: path)
        .toString()
        .replaceFirst(_trailingSlashes, '');
  }

  /// True when no usable signaling server is configured yet.
  static bool needsSetup(String raw) {
    final normalized = normalize(raw);
    if (normalized.isEmpty) return true;
    final uri = Uri.tryParse(normalized);
    if (uri == null || uri.host.isEmpty) return false;
    return isLoopbackHost(uri.host) || normalized == defaultServerUrl;
  }

  static bool isConfigured(String raw) => !needsSetup(raw);

  static bool isLoopbackHost(String host) {
    final value = host.toLowerCase();
    return value == 'localhost' ||
        value == '::1' ||
        value == '::' ||
        value == '0.0.0.0' ||
        _loopbackIpv4.hasMatch(value);
  }

  static String _guessScheme(String input) {
    final probe = Uri.tryParse('http://$input');
    final host = probe?.host ?? '';
    final port = probe == null || !probe.hasPort ? null : probe.port;
    if (isLoopbackHost(host) || _ipv4.hasMatch(host) || host.contains(':')) {
      return 'http';
    }
    if (port != null) return port == 443 ? 'https' : 'http';
    if (!host.contains('.')) return 'http';
    return 'https';
  }
}
