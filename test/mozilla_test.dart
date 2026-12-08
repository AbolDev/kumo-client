import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/core/mozilla/mozilla_challenge.dart' show MozillaCaptchaCancelled, MozillaCaptchaRequired;
import 'package:kumo/core/mozilla/mozilla_client.dart';
import 'package:kumo/core/mozilla/mozilla_crypto.dart';

typedef _Call = ({String method, Uri url, Map<String, String> headers, String? body});

/// Answers in the order they were given and keeps what was asked.
class _Fake {
  _Fake(this.answers);
  final List<MozillaResponse> answers;
  final calls = <_Call>[];

  Future<MozillaResponse> send(String method, Uri url, Map<String, String> headers, String? body) async {
    calls.add((method: method, url: url, headers: headers, body: body));
    if (answers.isEmpty) throw StateError('no answer left for $method $url');
    return answers.removeAt(0);
  }
}

MozillaResponse _ok(Object body, [Map<String, String> headers = const {}]) => MozillaResponse(200, jsonEncode(body), headers);

MozillaResponse _fail(int status, Map<String, Object> body) => MozillaResponse(status, jsonEncode(body));

String _b64(Object o) => base64Url.encode(utf8.encode(jsonEncode(o))).replaceAll('=', '');

Uint8List _utf8(String s) => Uint8List.fromList(utf8.encode(s));

final _sessionToken = 'ab' * 32;

void main() {
  test('over a socket the factory gives, an https call starts with a TLS hello and not with plain text', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final first = Completer<int>();
    server.listen((s) {
      s.listen((data) {
        if (!first.isCompleted) first.complete(data.first);
        s.destroy();
      }, onError: (_) {});
    });
    final send = mozillaHttpSend(
      timeout: const Duration(seconds: 3),
      connect: (uri, h, p) => Socket.startConnect(InternetAddress.loopbackIPv4, server.port),
    );
    try {
      await send('GET', Uri.parse('https://api.accounts.firefox.com/'), const {}, null);
    } catch (_) {
      // The server only listens: the call fails, what matters is how it began.
    }
    // 0x16 is a TLS handshake record; plain text would begin with 'G' of GET.
    expect(await first.future.timeout(const Duration(seconds: 3)), 0x16);
    await server.close();
  });

  group('the key stretching', () {
    test('PBKDF2 with SHA-256 gives the published result', () {
      final out = pbkdf2Sha256(_utf8('password'), _utf8('salt'), 1, 32);
      expect(hexOf(out), '120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b');
    });

    test('HKDF with SHA-256 gives the published result (RFC 5869, case 1)', () {
      final out = hkdfSha256(
        Uint8List.fromList(List.filled(22, 0x0b)),
        bytesOfHex('000102030405060708090a0b0c'),
        bytesOfHex('f0f1f2f3f4f5f6f7f8f9'),
        42,
      );
      expect(hexOf(out), '3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865');
    });

    test('the proof of a password is 32 bytes, the same each time, and depends on the e-mail', () {
      final a = mozillaAuthPw('user@example.com', 'secret');
      expect(a.length, 32);
      expect(hexOf(mozillaAuthPw('user@example.com', 'secret')), hexOf(a));
      expect(hexOf(mozillaAuthPw('User@example.com', 'secret')), isNot(hexOf(a)));
      expect(hexOf(mozillaAuthPw('user@example.com', 'secret2')), isNot(hexOf(a)));
    });

    test('hex is read both ways and a bad one is refused', () {
      expect(hexOf(bytesOfHex('00ff10')), '00ff10');
      expect(() => bytesOfHex('abc'), throwsFormatException);
      expect(() => bytesOfHex('zz'), throwsFormatException);
    });

    test('the Hawk id and key of a token are 32 bytes each and depend on the purpose', () {
      final a = mozillaHawkCredentials(_sessionToken, 'sessionToken');
      expect(a.id.length, 64);
      expect(a.key.length, 32);
      final again = mozillaHawkCredentials(_sessionToken, 'sessionToken');
      expect(again.id, a.id);
      expect(mozillaHawkCredentials(_sessionToken, 'other').id, isNot(a.id));
      expect(() => mozillaHawkCredentials('nothex', 'sessionToken'), throwsFormatException);
    });
  });

  group('the Hawk signature', () {
    final cred = mozillaHawkCredentials(_sessionToken, 'sessionToken');
    final url = Uri.parse('https://api.accounts.firefox.com/v1/session/verify_code?x=1');
    final now = DateTime.fromMillisecondsSinceEpoch(1700000000000, isUtc: true);
    const body = '{"code":"1"}';

    test('is written as the standard says, base64 by default', () {
      final header = mozillaHawkHeader('post', url, cred.id, cred.key, body, now: now, nonce: 'n0nce');
      final hash = base64.encode(sha256Of(_utf8('hawk.1.payload\napplication/json\n$body\n')));
      final normalized =
          'hawk.1.header\n1700000000\nn0nce\nPOST\n/v1/session/verify_code?x=1\napi.accounts.firefox.com\n443\n$hash\n\n';
      final mac = base64.encode(hmacSha256(cred.key, _utf8(normalized)));
      expect(header, 'Hawk id="${cred.id}", ts="1700000000", nonce="n0nce", mac="$mac", hash="$hash"');
    });

    test('can be written in hex, which is longer', () {
      final header = mozillaHawkHeader('post', url, cred.id, cred.key, body,
          now: now, nonce: 'n0nce', encoding: HawkEncoding.hex);
      expect(RegExp(r'mac="[0-9a-f]{64}"').hasMatch(header), isTrue);
      expect(RegExp(r'hash="[0-9a-f]{64}"').hasMatch(header), isTrue);
    });

    test('has no hash without a body, and takes the port of the address', () {
      final header = mozillaHawkHeader('GET', Uri.parse('http://localhost:8080/a'), cred.id, cred.key, '', now: now, nonce: 'x');
      expect(header.contains('hash='), isFalse);
      final normalized = 'hawk.1.header\n1700000000\nx\nGET\n/a\nlocalhost\n8080\n\n\n';
      final mac = base64.encode(hmacSha256(cred.key, _utf8(normalized)));
      expect(header, endsWith('mac="$mac"'));
    });
  });

  group('the account', () {
    test('a sign-in sends the proof, not the password, and gives the session', () async {
      final fake = _Fake([_ok({'sessionToken': _sessionToken, 'verified': false})]);
      final session = await MozillaClient(fake.send).signIn('user@example.com', 'secret');
      expect(session.sessionToken, _sessionToken);
      expect(session.verified, isFalse);
      expect(session.email, 'user@example.com');
      final call = fake.calls.single;
      expect(call.method, 'POST');
      expect(call.url.toString(), '$mozillaAccountApi/account/login');
      expect(call.body!.contains('secret'), isFalse);
      final sent = jsonDecode(call.body!) as Map<String, dynamic>;
      expect(sent['email'], 'user@example.com');
      expect((sent['authPW'] as String).length, 64);
      expect(sent['verificationMethod'], 'email-2fa');
      expect(sent.containsKey('originalLoginEmail'), isFalse);
    });

    test('a wrong letter case of the e-mail is put right once, naming the typed one', () async {
      final fake = _Fake([
        _fail(400, {'errno': 120, 'email': 'User@Example.com', 'message': 'Incorrect email case'}),
        _ok({'sessionToken': _sessionToken, 'verified': true}),
      ]);
      final session = await MozillaClient(fake.send).signIn('user@example.com', 'secret');
      expect(session.email, 'User@Example.com');
      expect(session.verified, isTrue);
      final first = jsonDecode(fake.calls[0].body!) as Map<String, dynamic>;
      final second = jsonDecode(fake.calls[1].body!) as Map<String, dynamic>;
      expect(second['email'], 'User@Example.com');
      expect(second['originalLoginEmail'], 'user@example.com');
      expect(second['authPW'], isNot(first['authPW']));
    });

    test('a blocked sign-in is told by its number and is not repeated', () async {
      final fake = _Fake([_fail(400, {'errno': mozillaErrnoBlocked, 'message': 'Request blocked'})]);
      await expectLater(
        MozillaClient(fake.send).signIn('user@example.com', 'secret'),
        throwsA(isA<MozillaException>().having((e) => e.errno, 'errno', mozillaErrnoBlocked)),
      );
      expect(fake.calls.length, 1);
    });

    test('an unblock code goes in capitals', () async {
      final fake = _Fake([_ok({'sessionToken': _sessionToken, 'verified': true})]);
      await MozillaClient(fake.send).signIn('user@example.com', 'secret', unblockCode: 'abc12345');
      expect((jsonDecode(fake.calls.single.body!) as Map<String, dynamic>)['unblockCode'], 'ABC12345');
    });

    test('the answer of an edge that takes the client for a program (406) is its own error', () async {
      final fake = _Fake([const MozillaResponse(406, '')]);
      await expectLater(MozillaClient(fake.send).signIn('a@b.c', 'x'), throwsA(isA<MozillaBlockedException>()));
    });

    test('the code of the e-mail is signed with the session and its spaces are taken out', () async {
      final fake = _Fake([_ok(const <String, dynamic>{})]);
      await MozillaClient(fake.send).verifyCode(_sessionToken, '123 456');
      final call = fake.calls.single;
      expect(call.url.path, '/v1/session/verify_code');
      expect(call.headers['Authorization'], startsWith('Hawk id="'));
      expect(jsonDecode(call.body!), {'code': '123456'});
    });

    test('a signature the server does not take (401) is written the other way once, and that way is kept', () async {
      final fake = _Fake([_fail(401, {'errno': 109}), _ok(const <String, dynamic>{}), _ok({'verified': true})]);
      final client = MozillaClient(fake.send);
      expect(client.hawkEncoding, HawkEncoding.base64);
      await client.verifyCode(_sessionToken, '1');
      expect(client.hawkEncoding, HawkEncoding.hex);
      expect(RegExp(r'mac="[0-9a-f]{64}"').hasMatch(fake.calls[1].headers['Authorization']!), isTrue);
      expect(await client.sessionVerified(_sessionToken), isTrue);
      expect(fake.calls.length, 3);
      expect(RegExp(r'mac="[0-9a-f]{64}"').hasMatch(fake.calls[2].headers['Authorization']!), isTrue);
    });

    test('a token that is refused either way is an error, and the way is not changed', () async {
      final fake = _Fake([_fail(401, {'errno': 110}), _fail(401, {'errno': 110})]);
      final client = MozillaClient(fake.send);
      await expectLater(
        client.verifyCode(_sessionToken, '1'),
        throwsA(isA<MozillaException>().having((e) => e.status, 'status', 401)),
      );
      expect(client.hawkEncoding, HawkEncoding.base64);
    });

    test('the session is turned into the tokens of the VPN service', () async {
      final fake = _Fake([
        _ok({'access_token': 'acc', 'refresh_token': 'ref', 'expires_in': 3600}),
      ]);
      final tokens = await MozillaClient(fake.send).tokensOfSession(_sessionToken);
      expect(tokens.accessToken, 'acc');
      expect(tokens.refreshToken, 'ref');
      expect(tokens.expiresIn, 3600);
      final sent = jsonDecode(fake.calls.single.body!) as Map<String, dynamic>;
      expect(sent['grant_type'], 'fxa-credentials');
      expect(sent['client_id'], mozillaClientId);
      expect(sent['scope'], mozillaScope);
      expect(sent['access_type'], 'offline');
    });

    test('a renewal keeps the old refresh token when the answer has no new one', () async {
      final fake = _Fake([_ok({'access_token': 'acc2', 'expires_in': 100})]);
      final tokens = await MozillaClient(fake.send).refresh('old');
      expect(tokens.accessToken, 'acc2');
      expect(tokens.refreshToken, 'old');
      final sent = jsonDecode(fake.calls.single.body!) as Map<String, dynamic>;
      expect(sent['grant_type'], 'refresh_token');
      expect(sent['refresh_token'], 'old');
      expect(fake.calls.single.headers.containsKey('Authorization'), isFalse);
    });

    test('an incomplete token answer is an error', () async {
      final fake = _Fake([_ok({'refresh_token': 'x'})]);
      await expectLater(MozillaClient(fake.send).refresh('old'), throwsA(isA<MozillaException>()));
    });

    test('a login the server calls an invalid parameter is asked again without the verification method', () async {
      final fake = _Fake([
        _fail(400, {'errno': 107, 'message': 'Invalid parameter in request body'}),
        _ok({'sessionToken': _sessionToken, 'verified': true}),
      ]);
      final session = await MozillaClient(fake.send).signIn('user@example.com', 'secret');
      expect(session.verified, isTrue);
      expect((jsonDecode(fake.calls[0].body!) as Map<String, dynamic>)['verificationMethod'], 'email-2fa');
      expect((jsonDecode(fake.calls[1].body!) as Map<String, dynamic>).containsKey('verificationMethod'), isFalse);
    });

    test('codes and e-mails that were typed or pasted are cleaned', () {
      expect(mozillaNormalizeCode('۱۲۳ ۴۵۶'), '123456');
      expect(mozillaNormalizeCode('١٢‌3‏'), '123');
      expect(mozillaNormalizeEmail(' User@Example.com‌ '), 'User@Example.com');
    });

    test('a call asks for no compression and the OAuth calls carry the profile of Firefox', () async {
      final fake = _Fake([_ok({'access_token': 'a', 'refresh_token': 'r'})]);
      await MozillaClient(fake.send).refresh('old');
      final h = fake.calls.single.headers;
      expect(h['Content-Type'], 'application/json; charset=utf-8');
      expect(h['Accept'], 'application/json;q=0.9,*/*;q=0.2');
      expect(h['Sec-Fetch-Mode'], 'no-cors');
    });

    test('the challenge is solved on the way of the client, and its cookie goes to the account hosts only', () async {
      // The token call is refused, so is the code grant tried before the solving, then the call goes through with the cookie.
      final fake = _Fake([
        const MozillaResponse(406, ''),
        const MozillaResponse(406, ''),
        _ok({'access_token': 'acc', 'refresh_token': 'ref'}),
      ]);
      var solved = 0;
      final client = MozillaClient(fake.send, onChallenge: (send) async {
        expect(send, isNotNull);
        solved++;
        return {'_fs': Cookie('_fs', 'v')};
      });
      final tokens = await client.tokensOfSession(_sessionToken);
      expect(tokens.accessToken, 'acc');
      expect(solved, 1);
      expect(fake.calls[1].url.path, '/v1/oauth/authorization');
      expect(fake.calls.last.url.path, '/v1/oauth/token');
      expect(fake.calls.last.headers['Cookie'], '_fs=v');
      final pass = _ok({'token': 'a.b.c'});
      final more = _Fake([pass]);
      await MozillaClient(more.send, onChallenge: (_) async => {'_fs': Cookie('_fs', 'v')}).proxyPass('acc');
      expect(more.calls.single.headers.containsKey('Cookie'), isFalse);
    });

    test('a challenge that cannot be solved moves the calls to the browser transport, once', () async {
      final first = _Fake([const MozillaResponse(406, '')]);
      final browser = _Fake([
        _ok({'sessionToken': _sessionToken, 'verified': true}),
        _ok(const <String, dynamic>{}),
      ]);
      var asked = 0;
      final client = MozillaClient(first.send,
          onChallenge: (_) async => throw const MozillaCaptchaRequired(),
          onBlocked: () async {
            asked++;
            return browser.send;
          });
      final session = await client.signIn('user@example.com', 'secret');
      expect(session.verified, isTrue);
      await client.endSession(_sessionToken);
      expect(asked, 1);
      expect(first.calls.length, 1);
      expect(browser.calls.length, 2);
      // No cookie of the app's own solving goes with the page's calls.
      expect(browser.calls.first.headers.containsKey('Cookie'), isFalse);
    });

    test('an empty-bodied 400 (the edge turning the call away) moves the calls to the browser transport', () async {
      final first = _Fake([const MozillaResponse(400, '')]);
      final browser = _Fake([_ok({'sessionToken': _sessionToken, 'verified': true})]);
      var asked = 0;
      final client = MozillaClient(first.send, onBlocked: () async {
        asked++;
        return browser.send;
      });
      final session = await client.signIn('user@example.com', 'secret');
      expect(session.verified, isTrue);
      expect(asked, 1);
      expect(first.calls.length, 1);
    });

    test('a 400 with no errno says what carried it', () async {
      final fake = _Fake([const MozillaResponse(400, '<html>bad  request</html>', {'server': 'cloudflare'})]);
      await expectLater(
        MozillaClient(fake.send).signIn('user@example.com', 'secret'),
        throwsA(isA<MozillaException>().having((e) => e.message, 'message', allOf(contains('bad request'), contains('server=cloudflare')))),
      );
    });

    test('a CAPTCHA the user gives up ends the call and does not move it to the browser', () async {
      final fake = _Fake([const MozillaResponse(406, '')]);
      var asked = 0;
      final client = MozillaClient(fake.send,
          onChallenge: (_) async => throw const MozillaCaptchaCancelled(),
          onBlocked: () async {
            asked++;
            return fake.send;
          });
      await expectLater(client.signIn('user@example.com', 'secret'), throwsA(isA<MozillaCaptchaCancelled>()));
      expect(asked, 0);
    });

    test('with no browser transport the unsolved challenge stays a block', () async {
      final fake = _Fake([const MozillaResponse(406, '')]);
      final client = MozillaClient(fake.send, onChallenge: (_) async => throw const MozillaBlockedException());
      await expectLater(client.signIn('user@example.com', 'secret'), throwsA(isA<MozillaBlockedException>()));
    });

    test('a browser transport that is refused too is a block, and nothing is solved in it', () async {
      final first = _Fake([const MozillaResponse(406, '')]);
      final browser = _Fake([const MozillaResponse(406, '')]);
      var solved = 0;
      final client = MozillaClient(first.send,
          onChallenge: (_) async {
            solved++;
            throw const MozillaBlockedException();
          },
          onBlocked: () async => browser.send);
      await expectLater(client.signIn('user@example.com', 'secret'), throwsA(isA<MozillaBlockedException>()));
      expect(solved, 1);
    });

    test('the session can be ended', () async {
      final fake = _Fake([_ok(const <String, dynamic>{})]);
      await MozillaClient(fake.send).endSession(_sessionToken);
      expect(fake.calls.single.url.path, '/v1/session/destroy');
    });
  });

  group('the pass', () {
    test('is asked for with the access token and carries its expiry and the quota', () async {
      final pass = '${_b64({'alg': 'none'})}.${_b64({'exp': 1893456000})}.sig';
      final fake = _Fake([
        _ok({'token': pass}, {
          'x-quota-limit': '50000000000',
          'x-quota-remaining': '1000',
          'x-quota-reset': '2026-12-31T00:00:00Z',
        }),
      ]);
      final got = await MozillaClient(fake.send).proxyPass('acc');
      expect(got.token, pass);
      expect(got.expiresAt, DateTime.fromMillisecondsSinceEpoch(1893456000 * 1000, isUtc: true));
      expect(got.quota!.limit, 50000000000);
      expect(got.quota!.remaining, 1000);
      expect(got.quota!.reset, DateTime.utc(2026, 12, 31));
      final call = fake.calls.single;
      expect(call.method, 'GET');
      expect(call.url.toString(), '$mozillaVpnApi/api/v1/fpn/token');
      expect(call.headers['Authorization'], 'Bearer acc');
    });

    test('a refusal is an error with its status; an answer with no token is an error', () async {
      final refused = _Fake([_fail(401, {'error': 'no'})]);
      await expectLater(
        MozillaClient(refused.send).proxyPass('acc'),
        throwsA(isA<MozillaException>().having((e) => e.status, 'status', 401)),
      );
      final empty = _Fake([_ok(const <String, dynamic>{})]);
      await expectLater(MozillaClient(empty.send).proxyPass('acc'), throwsA(isA<MozillaException>()));
    });

    test('the expiry is read from a pass, and a pass that is not one has none', () {
      expect(mozillaJwtExpiry('${_b64({})}.${_b64({'exp': 100})}.s'), DateTime.fromMillisecondsSinceEpoch(100000, isUtc: true));
      expect(mozillaJwtExpiry('nope'), isNull);
      expect(mozillaJwtExpiry('a.!!!.c'), isNull);
      expect(mozillaJwtExpiry('${_b64({})}.${_b64({'sub': 'x'})}.s'), isNull);
    });

    test('the quota headers: unlimited, a date or seconds for the reset, and the ones that do not add up', () {
      expect(mozillaQuotaOf({'x-quota-unlimited': 'TRUE'})!.unlimited, isTrue);
      final seconds = mozillaQuotaOf({'x-quota-limit': '10', 'x-quota-remaining': '4', 'x-quota-reset': '1700000000'})!;
      expect(seconds.reset, DateTime.fromMillisecondsSinceEpoch(1700000000000, isUtc: true));
      expect(mozillaQuotaOf({'x-quota-limit': '10', 'x-quota-remaining': '11', 'x-quota-reset': '1700000000'}), isNull);
      expect(mozillaQuotaOf({'x-quota-limit': '10'}), isNull);
      expect(mozillaQuotaOf({'x-quota-limit': 'x', 'x-quota-remaining': '1'}), isNull);
      expect(mozillaQuotaOf(const {}), isNull);
    });
  });

  group('the servers', () {
    const list = '''
{"data":[
 {"name":"Germany","code":"DE","cities":[{"name":"Berlin","code":"BER","servers":[
   {"hostname":"de1.example.net","port":443,"quarantined":false,"protocols":[{"name":"connect","host":"edge.de1.example.net","port":8443}]},
   {"hostname":"de2.example.net","quarantined":true},
   {"hostname":"de3.example.net"}]}]},
 {"name":"Recommended","code":"REC","cities":[{"name":"Anycast","code":"X","servers":[
   {"hostname":"rec.example.net","protocols":[{"name":"masque","host":"m.example.net","port":443}]}]}]},
 {"name":"Empty","code":"ZZ","cities":[]},
 {"name":"No code","cities":[{"name":"C","servers":[{"hostname":"x.example.net"}]}]}
]}''';

    test('are read: one for each server, the quarantined left out, the way of CONNECT used when it is named', () {
      final servers = mozillaServersOf(list);
      expect(servers.map((s) => '${s.countryCode} ${s.host}:${s.port}').toList(), [
        'DE edge.de1.example.net:8443',
        'DE de3.example.net:443',
        'REC rec.example.net:443',
      ]);
      expect(servers.first.country, 'Germany');
      expect(servers.first.city, 'Berlin');
      expect(servers.last.countryCode, mozillaRecommendedCode);
    });

    test('the list as the vendor publishes it today: a port of its own, no protocols, no recommended place', () {
      const real = '{"data":[{"code":"IT","name":"Italy","cities":[{"code":"LIME","name":"Italy","servers":'
          '[{"port":2499,"hostname":"lime121.m1.fastly-masque.net"}]}],"locked":true}]}';
      final servers = mozillaServersOf(real);
      expect(servers.single.host, 'lime121.m1.fastly-masque.net');
      expect(servers.single.port, 2499);
      expect(servers.single.countryCode, 'IT');
    });

    test('a relay address is https only and has no slash at the end; the calls to Mozilla go through it, others do not', () async {
      expect(mozillaRelayAddress('https://r.example.net/'), 'https://r.example.net');
      expect(mozillaRelayAddress(' https://r.example.net:8443/a/b// '), 'https://r.example.net:8443/a/b');
      expect(mozillaRelayAddress('http://r.example.net'), isNull);
      expect(mozillaRelayAddress('https://user:pw@r.example.net'), isNull);
      expect(mozillaRelayAddress('https://r.example.net/?x=1'), isNull);
      expect(mozillaRelayAddress(''), isNull);
      final seen = <String>[];
      final send = mozillaRelayed((m, u, h, b) async {
        seen.add('$m $u ${h['Authorization']}');
        return const MozillaResponse(200, '{}');
      }, 'https://r.example.net/p');
      await send('GET', Uri.parse('https://api.accounts.firefox.com/v1/x?a=1'), {'Authorization': 'Hawk id="q"'}, null);
      await send('GET', Uri.parse('https://example.org/y'), const {}, null);
      expect(seen, [
        'GET https://r.example.net/p/api.accounts.firefox.com/v1/x?a=1 Hawk id="q"',
        'GET https://example.org/y null',
      ]);
    });

    test('a list that is not one gives none', () {
      expect(mozillaServersOf('not json'), isEmpty);
      expect(mozillaServersOf('{"data":3}'), isEmpty);
      expect(mozillaServersOf('{}'), isEmpty);
    });

    test('are fetched from the list of the browser vendor and filtered the same way', () async {
      final fake = _Fake([MozillaResponse(200, list)]);
      final servers = await MozillaClient(fake.send).servers();
      expect(servers.length, 3);
      expect(fake.calls.single.url.toString(), mozillaServerListUrl);
    });

    test('the outbound of sing-box is an HTTPS proxy with the pass as its proof and the hello of Firefox', () {
      const server = MozillaServer(country: 'Germany', countryCode: 'DE', city: 'Berlin', host: 'edge.example.net', port: 8443);
      final out = mozillaSingBoxOutbound(server, 'tok', tag: 'moz');
      expect(out['type'], 'http');
      expect(out['tag'], 'moz');
      expect(out['server'], 'edge.example.net');
      expect(out['server_port'], 8443);
      expect((out['headers'] as Map)['Proxy-Authorization'], 'Bearer tok');
      final tls = out['tls'] as Map;
      expect(tls['enabled'], true);
      expect(tls['server_name'], 'edge.example.net');
      expect(tls['alpn'], ['http/1.1']);
      expect((tls['utls'] as Map)['fingerprint'], 'firefox');
      // It must be JSON that can be written to a file.
      expect(() => jsonEncode(out), returnsNormally);
    });
  });
}
