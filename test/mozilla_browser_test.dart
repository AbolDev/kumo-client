import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/core/mozilla/mozilla_browser.dart';
import 'package:kumo/core/mozilla/mozilla_client.dart';

void main() {
  final good = 'cd34' * 16;

  group('the PKCE values', () {
    test('the challenge is the SHA-256 of the verifier, as RFC 7636 gives it for its own example', () {
      expect(
        MozillaBrowserFlow.challengeOf('dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk'),
        'E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM',
      );
    });

    test('verifier, challenge and state are made of the letters the server takes, and differ each time', () {
      final a = MozillaBrowserFlow.start();
      final b = MozillaBrowserFlow.start();
      for (final f in [a, b]) {
        expect(f.verifier.length, 43);
        expect(f.verifier, matches(RegExp(r'^[A-Za-z0-9_-]{43}$')));
        expect(f.challenge.length, 43);
        expect(f.challenge, matches(RegExp(r'^[A-Za-z0-9_-]{43}$')));
        expect(f.state, matches(RegExp(r'^[A-Za-z0-9_-]{16,}$')));
      }
      expect(a.verifier, isNot(b.verifier));
      expect(a.state, isNot(b.state));
    });

    test('the values follow the random source that is given', () {
      expect(MozillaBrowserFlow.start(random: Random(7)).verifier, MozillaBrowserFlow.start(random: Random(7)).verifier);
    });
  });

  group('the address of the page', () {
    test('asks for the VPN scope with PKCE, offline access and the address the client is registered with', () {
      final f = MozillaBrowserFlow.start();
      final u = f.authorizeUri;
      expect(u.scheme, 'https');
      expect(u.host, 'accounts.firefox.com');
      expect(u.path, '/authorization');
      final q = u.queryParameters;
      expect(q['client_id'], mozillaClientId);
      expect(q['scope'], mozillaScope);
      expect(q['response_type'], 'code');
      expect(q['access_type'], 'offline');
      expect(q['code_challenge'], f.challenge);
      expect(q['code_challenge_method'], 'S256');
      expect(q['state'], f.state);
      // The page refuses a redirect that is not the address of a web page, and the browser names none: so the request names none.
      expect(q.containsKey('redirect_uri'), isFalse);
      expect(f.redirectUri, isNull);
      expect(q['context'], 'oauth_webchannel_v1');
      expect(q['service'], 'vpn');
      // The secret never goes out; only its hash does.
      expect(u.toString().contains(f.verifier), isFalse);
    });

    test('the redirect is a registered shape of address: only letters the server accepts in it', () {
      final shape = RegExp(r'^[a-zA-Z0-9\-_/.:?=&]+$');
      expect(mozillaSuccessRedirect, matches(shape));
      expect(mozillaWebChannelRedirect, matches(shape));
      expect(mozillaSuccessRedirect, 'https://accounts.firefox.com/oauth/success/$mozillaClientId');
    });

    test('the second way names the success page and has no web channel context', () {
      final f = MozillaBrowserFlow.start(mode: MozillaBrowserMode.redirect);
      expect(f.redirectUri, mozillaSuccessRedirect);
      expect(f.authorizeUri.queryParameters.containsKey('context'), isFalse);
      expect(f.authorizeUri.queryParameters['redirect_uri'], mozillaSuccessRedirect);
      expect(f.authorizeUri.queryParameters['service'], 'vpn');
    });
  });

  group('what the page ended with', () {
    test('a redirect to the success page gives its code', () {
      final f = MozillaBrowserFlow.start(mode: MozillaBrowserMode.redirect);
      expect(f.codeOf('$mozillaSuccessRedirect?code=$good&state=${f.state}'), good);
    });

    test('another state, no code, a code of another shape, an error, or another address are refused', () {
      final f = MozillaBrowserFlow.start(mode: MozillaBrowserMode.redirect);
      MozillaBrowserFailure why(String text) {
        try {
          f.codeOf(text);
        } on MozillaBrowserException catch (e) {
          return e.failure;
        }
        fail('$text was taken');
      }

      expect(why('$mozillaSuccessRedirect?code=$good&state=other'), MozillaBrowserFailure.unusable);
      expect(why('$mozillaSuccessRedirect?state=${f.state}'), MozillaBrowserFailure.unusable);
      expect(why('$mozillaSuccessRedirect?code=not-hex!&state=${f.state}'), MozillaBrowserFailure.unusable);
      expect(why('$mozillaSuccessRedirect?error=access_denied&state=${f.state}'), MozillaBrowserFailure.refused);
      expect(why('https://evil.example.net/oauth/success/$mozillaClientId?code=$good&state=${f.state}'), MozillaBrowserFailure.unusable);
      expect(why('https://accounts.firefox.com/other?code=$good&state=${f.state}'), MozillaBrowserFailure.unusable);
      expect(why('http://accounts.firefox.com/oauth/success/$mozillaClientId?code=$good&state=${f.state}'), MozillaBrowserFailure.unusable);
      expect(why(''), MozillaBrowserFailure.unusable);
    });

    test('the message of the web channel gives its code, with the same checks', () {
      final f = MozillaBrowserFlow.start(mode: MozillaBrowserMode.webChannel);
      expect(f.codeOf(jsonEncode({'code': good, 'state': f.state, 'redirect': 'x'})), good);
      expect(() => f.codeOf(jsonEncode({'code': good, 'state': 'other'})), throwsA(isA<MozillaBrowserException>()));
      expect(() => f.codeOf(jsonEncode({'state': f.state})), throwsA(isA<MozillaBrowserException>()));
      expect(() => f.codeOf('{broken'), throwsA(isA<MozillaBrowserException>()));
      expect(() => f.codeOf(jsonEncode({'error': 'x', 'state': f.state})),
          throwsA(isA<MozillaBrowserException>().having((e) => e.failure, 'failure', MozillaBrowserFailure.refused)));
    });
  });

  group('the call for the tokens', () {
    test('carries the code, the verifier and the redirect, with no scope and no secret', () async {
      late Map<String, dynamic> sent;
      late Uri url;
      final client = MozillaClient((m, u, h, b) async {
        url = u;
        sent = jsonDecode(b!) as Map<String, dynamic>;
        return MozillaResponse(200, jsonEncode({'access_token': 'a', 'refresh_token': 'r', 'expires_in': 7200}));
      });
      final t = await client.exchangeCode(good, 'v' * 43, mozillaSuccessRedirect);
      expect(url.path, '/v1/oauth/token');
      expect(sent, {
        'client_id': mozillaClientId,
        'grant_type': 'authorization_code',
        'code': good,
        'code_verifier': 'v' * 43,
        'redirect_uri': mozillaSuccessRedirect,
      });
      expect(t.refreshToken, 'r');
      expect(t.accessToken, 'a');
    });

    test('names no redirect when the request named none', () async {
      late Map<String, dynamic> sent;
      final client = MozillaClient((m, u, h, b) async {
        sent = jsonDecode(b!) as Map<String, dynamic>;
        return MozillaResponse(200, jsonEncode({'access_token': 'a', 'refresh_token': 'r'}));
      });
      await client.exchangeCode(good, 'v' * 43, null);
      expect(sent.containsKey('redirect_uri'), isFalse);
    });

    test('an answer without a refresh token is no sign-in, and a 406 is the edge\'s refusal', () async {
      final client = MozillaClient((m, u, h, b) async => const MozillaResponse(200, '{"access_token":"a"}'));
      await expectLater(client.exchangeCode(good, 'v' * 43, mozillaSuccessRedirect), throwsA(isA<MozillaException>()));
      final blocked = MozillaClient((m, u, h, b) async => const MozillaResponse(406, ''));
      await expectLater(blocked.exchangeCode(good, 'v' * 43, mozillaSuccessRedirect), throwsA(isA<MozillaBlockedException>()));
    });

    test('the answer the page got is read the same way, and a failure of it is told the same way', () {
      final client = MozillaClient((m, u, h, b) async => const MozillaResponse(200, '{}'));
      final t = client.tokensOfAnswer('{"access_token":"a","refresh_token":"r","expires_in":60}');
      expect(t.refreshToken, 'r');
      expect(t.expiresIn, 60);
      expect(client.errorOfAnswer(406, ''), isA<MozillaBlockedException>());
      final e = client.errorOfAnswer(400, '{"errno":105,"message":"bad"}');
      expect(e.status, 400);
      expect(e.errno, 105);
    });
  });
}
