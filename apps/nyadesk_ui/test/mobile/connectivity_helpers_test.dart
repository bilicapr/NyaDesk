import 'dart:ui' show Locale;

import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/mobile/src/domain/connect_error.dart';
import 'package:nyadesk_ui/mobile/src/domain/recent_time.dart';
import 'package:nyadesk_ui/mobile/src/domain/signaling_endpoint.dart';
import 'package:nyadesk_ui/mobile/src/strings.dart';

void main() {
  group('SignalingEndpoint.normalize', () {
    test('keeps empty input empty', () {
      expect(SignalingEndpoint.normalize('   '), '');
    });

    test('adds a scheme for host and port input', () {
      expect(
        SignalingEndpoint.normalize(' 192.168.1.10:8787 '),
        'http://192.168.1.10:8787',
      );
      expect(
        SignalingEndpoint.normalize('localhost:8787'),
        'http://localhost:8787',
      );
      expect(
        SignalingEndpoint.normalize('signal.example.com:8787'),
        'http://signal.example.com:8787',
      );
    });

    test('uses https for public hosts without a port', () {
      expect(
        SignalingEndpoint.normalize('signal.example.com'),
        'https://signal.example.com',
      );
      expect(
        SignalingEndpoint.normalize('signal.example.com:443'),
        'https://signal.example.com',
      );
    });

    test('lowercases and strips a trailing slash', () {
      expect(
        SignalingEndpoint.normalize('HTTPS://Signal.Example.com/'),
        'https://signal.example.com',
      );
      expect(
        SignalingEndpoint.normalize('http://127.0.0.1:8787/'),
        'http://127.0.0.1:8787',
      );
    });

    test('leaves unparseable input untouched', () {
      expect(SignalingEndpoint.normalize('not a url'), 'not a url');
    });
  });

  group('SignalingEndpoint.needsSetup', () {
    test('flags empty, loopback and default addresses', () {
      for (final value in const [
        '',
        'http://127.0.0.1:8787',
        '127.0.0.1:8787',
        'localhost:8787',
        'http://0.0.0.0:8787',
        'http://[::1]:8787',
      ]) {
        expect(SignalingEndpoint.needsSetup(value), isTrue, reason: value);
      }
    });

    test('accepts LAN and public servers', () {
      for (final value in const [
        'https://signal.example.com',
        '192.168.1.10:8787',
        '10.0.2.2:8787',
        'http://myserver:8787',
      ]) {
        expect(SignalingEndpoint.needsSetup(value), isFalse, reason: value);
        expect(SignalingEndpoint.isConfigured(value), isTrue);
      }
    });
  });

  group('connectErrorKey', () {
    test('maps protocol codes', () {
      expect(
        connectErrorKey('AUTH_FAILED: password rejected'),
        'errorAuthFailed',
      );
      expect(connectErrorKey('DEVICE_OFFLINE'), 'errorPeerOffline');
      expect(
        connectErrorKey('PEER_IDENTITY_MISMATCH'),
        'errorIdentityMismatch',
      );
      expect(connectErrorKey('PROTO_UNSUPPORTED'), 'errorVersionMismatch');
      expect(connectErrorKey('PAIR_CODE_INVALID'), 'errorPairingInvalid');
      expect(connectErrorKey('QUIC_WRITE_TIMEOUT'), 'errorNetworkLost');
      expect(connectErrorKey('RELAY_UNAVAILABLE'), 'errorRelayUnavailable');
      expect(connectErrorKey('SIGNAL_REJECTED: busy'), 'errorSignalRejected');
    });

    test('maps Go network phrases', () {
      expect(
        connectErrorKey(
          'dial tcp 127.0.0.1:8787: connect: connection refused',
        ),
        'errorServerUnreachable',
      );
      expect(
        connectErrorKey('lookup signal.example.com: no such host'),
        'errorServerUnreachable',
      );
      expect(
        connectErrorKey('Go net engine is not running'),
        'engineUnavailable',
      );
      expect(connectErrorKey('peer is offline'), 'errorPeerOffline');
      expect(
        connectErrorKey('password mismatch'),
        'errorAuthFailed',
      );
      expect(
        connectErrorKey(
          'server_url requires HTTPS outside loopback (or enable allow_insecure_http for testing)',
        ),
        'errorInsecureHttp',
      );
    });

    test('returns null for unknown text', () {
      expect(connectErrorKey(''), isNull);
      expect(connectErrorKey('something odd happened'), isNull);
    });
  });

  test('connectErrorText localizes known errors and keeps unknown text', () {
    final zh = NyaStrings(NyaStrings.localeFor('zh-Hans')!);
    expect(connectErrorText(zh, 'AUTH_FAILED'), zh.text('errorAuthFailed'));
    expect(
      connectErrorText(zh, 'AUTH_FAILED'),
      isNot(contains('AUTH_FAILED')),
    );
    expect(connectErrorText(zh, 'custom native error'), 'custom native error');
  });

  group('formatLastUsed', () {
    final now = DateTime(2026, 12, 11, 12);
    final t = NyaStrings(const Locale('en'));

    String at(DateTime value) => formatLastUsed(
      t,
      value.millisecondsSinceEpoch,
      now: now,
    );

    test('returns an empty label for unused entries', () {
      expect(formatLastUsed(t, 0, now: now), '');
    });

    test('formats relative times', () {
      expect(at(now.subtract(const Duration(seconds: 30))), 'just now');
      expect(at(now.subtract(const Duration(minutes: 5))), '5 min ago');
      expect(at(now.add(const Duration(minutes: 5))), 'just now');
    });

    test('formats today and yesterday with a clock time', () {
      expect(at(DateTime(2026, 12, 11, 9, 5)), 'today 09:05');
      expect(at(DateTime(2026, 12, 10, 22)), 'yesterday 22:00');
    });

    test('formats the last week and older dates', () {
      expect(at(DateTime(2026, 12, 8, 12)), '3 days ago');
      expect(at(DateTime(2026, 11, 1, 8, 5)), '2026-11-01');
    });
  });

  test('all locales define the new strings', () {
    for (final preference in ['en', 'zh-Hans', 'zh-Hant', 'ja']) {
      final t = NyaStrings(NyaStrings.localeFor(preference)!);
      for (final key in const [
        'serverSetupTitle',
        'serverSetupHint',
        'openSettings',
        'serverUrlHint',
        'connectingElapsed',
        'connectTimeoutHint',
        'lastUsed',
        'lastUsedJustNow',
        'removeRecentTitle',
        'removeRecentDescription',
        'errorServerUnreachable',
        'errorAuthFailed',
        'errorPeerOffline',
        'errorVersionMismatch',
      ]) {
        expect(t.text(key), isNot(key), reason: '$preference/$key');
      }
    }
  });
}
