import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/core/warp/p256.dart';
import 'package:kumo/core/warp/warp_profile.dart';
import 'package:kumo/core/warp/warp_register.dart';

WarpProfile _profile() => WarpProfile(
      version: 1,
      issuedAt: DateTime.utc(2026, 1, 1),
      expiresAt: DateTime.utc(2030, 1, 1),
      keyId: 'k',
      message: const {},
      disabled: const {},
      fragmentSize: (1, 1),
      fragmentDelay: (1, 1),
      apiIps: const ['162.159.137.105'],
      endpoints: const [],
      methods: const [],
    );

String _pem(Uint8List der) {
  final b = base64.encode(der);
  final lines = [for (var i = 0; i < b.length; i += 64) b.substring(i, min(i + 64, b.length))];
  return '-----BEGIN PUBLIC KEY-----\n${lines.join('\n')}\n-----END PUBLIC KEY-----\n';
}

Map<String, dynamic> _config(String edgePem, {String edge = '162.159.197.2'}) => {
      'peers': [
        {
          'public_key': edgePem,
          'endpoint': {'v4': '$edge:0', 'v6': '[2606:4700:102::2]:0', 'host': 'engage.cloudflareclient.com:2408'},
        },
      ],
      'interface': {
        'addresses': {'v4': '100.96.0.3', 'v6': '2606:4700:cf1:1000::3'},
      },
    };

void main() {
  group('the team name', () {
    test('is taken from the name, the domain or a link', () {
      expect(zeroTrustTeamOf('my-team'), 'my-team');
      expect(zeroTrustTeamOf('  My-Team  '), 'my-team');
      expect(zeroTrustTeamOf('my-team.cloudflareaccess.com'), 'my-team');
      expect(zeroTrustTeamOf('https://my-team.cloudflareaccess.com/'), 'my-team');
      expect(zeroTrustTeamOf('https://my-team.cloudflareaccess.com/cdn-cgi/access/login'), 'my-team');
      expect(zeroTrustTeamOf('a'), 'a');
    });

    test('is nothing else: no dots, no spaces, no dash at an end, not empty', () {
      for (final bad in ['', ' ', 'my team', 'my.team', '-team', 'team-', 'evil.com', 'a_b', 'тим', 'x' * 64]) {
        expect(zeroTrustTeamOf(bad), isNull, reason: bad);
      }
    });
  });

  group('the sign-up of a device of an organization', () {
    test('sends the id of the organization\'s device and gives the account of the organization', () async {
      final calls = <(String, String, Map<String, dynamic>, String?)>[];
      final edge = _pem(newP256Keys(Random(8)).publicSpki);
      final account = await registerWarpZeroTrust(
        _profile(),
        'the-jwt',
        random: Random(9),
        call: (method, path, body, {String? token}) async {
          calls.add((method, path, body, token));
          if (method == 'POST') {
            return {
              'id': 't.01a24c0c-2b0c-1742-8cf7-73a5f5a2ab8a',
              'token': 'tok',
              'account': {'account_type': 'team', 'organization': 'my-team'},
              'config': _config('garbage'),
            };
          }
          return {'config': _config(edge)};
        },
      );
      expect(calls.length, 3);
      expect(calls[1].$1, 'PATCH');
      // The id has a dot and goes into the path as it is.
      expect(calls[1].$2, '/v0a4471/reg/t.01a24c0c-2b0c-1742-8cf7-73a5f5a2ab8a');
      expect(calls[1].$3['key_type'], 'secp256r1');
      expect(calls[1].$3['tunnel_type'], 'masque');
      expect(calls[1].$4, 'tok');
      expect(calls[2].$3, {'warp_enabled': true});
      expect(account.v4, '100.96.0.3');
      expect(account.endpoint, '162.159.197.2');
    });

    test('an answer of a plain account means the proof was not taken: no account is made', () async {
      var patched = false;
      await expectLater(
        registerWarpZeroTrust(_profile(), 'jwt', call: (method, path, body, {String? token}) async {
          if (method != 'POST') patched = true;
          return {
            'id': 'abcdef12-3456',
            'token': 't',
            'account': {'account_type': 'free'},
            'config': _config('x'),
          };
        }),
        throwsA(isA<WarpRegisterException>()),
      );
      expect(patched, isFalse);
    });

    test('an answer without an account, or an incomplete one, stops it', () async {
      await expectLater(
        registerWarpZeroTrust(_profile(), 'jwt', call: (m, p, b, {String? token}) async => {'id': 'x'}),
        throwsA(isA<WarpRegisterException>()),
      );
      await expectLater(
        registerWarpZeroTrust(_profile(), 'jwt', call: (m, p, b, {String? token}) async {
          return m == 'POST'
              ? {'id': 't.abcdef12-3456', 'token': 't', 'account': {'account_type': 'team'}}
              : {'config': {}};
        }),
        throwsA(isA<WarpRegisterException>()),
      );
    });

    test('the id of the plain MASQUE sign-up may have a dot too', () async {
      final edge = _pem(newP256Keys(Random(12)).publicSpki);
      final account = await registerWarpMasque(_profile(), random: Random(13),
          call: (method, path, body, {String? token}) async {
        if (method == 'POST') return {'id': 't.abcdef12-3456', 'token': 'tok', 'config': _config('garbage')};
        return {'config': _config(edge)};
      });
      expect(account.v6, '2606:4700:cf1:1000::3');
    });
  });
}
