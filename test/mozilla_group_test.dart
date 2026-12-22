import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/core/desktop_vpn.dart' show DesktopVpn;
import 'package:kumo/core/mozilla/mozilla_browser.dart';
import 'package:kumo/core/mozilla/mozilla_client.dart';
import 'package:kumo/core/net_options.dart';
import 'package:kumo/core/proxy_config.dart';
import 'package:kumo/core/singbox_config.dart';
import 'package:kumo/state/app_state.dart';
import 'package:kumo/state/mozilla_controller.dart';

String _b64(Object o) => base64Url.encode(utf8.encode(jsonEncode(o))).replaceAll('=', '');

/// A pass that runs out in [minutes] minutes.
String _pass(int minutes, [String tag = 'a']) {
  final exp = DateTime.now().add(Duration(minutes: minutes)).millisecondsSinceEpoch ~/ 1000;
  return '${_b64({'alg': 'none'})}.${_b64({'exp': exp, 'n': tag})}.sig';
}

const _servers = '''
{"data":[
 {"name":"Recommended","code":"REC","cities":[{"name":"Anycast","code":"X","servers":[{"hostname":"rec.example.net"}]}]},
 {"name":"Germany","code":"DE","cities":[{"name":"Berlin","code":"BER","servers":[{"hostname":"de1.example.net"}]}]},
 {"name":"Japan","code":"JP","cities":[{"name":"Tokyo","code":"TYO","servers":[{"hostname":"jp1.example.net","port":8443}]}]}
]}''';

/// What Mozilla would answer, by the address asked; keeps the passes it gave.
class _Mozilla {
  var passes = 0;
  var failPass = false;
  var emptyServers = false;
  var viaRelay = 0;

  /// What each account (by its access token) has left; 40 GB for the ones not named.
  final remaining = <String, int>{};
  final asked = <String>[];

  /// The calls that gave a code for tokens (the sign-in in the browser), and whether the server takes them for a program's.
  final codes = <Map<String, dynamic>>[];
  var blockCode = false;

  Future<MozillaResponse> send(String method, Uri given, Map<String, String> headers, String? body) async {
    var url = given;
    if (url.host == 'relay.example.net') {
      // The relay puts the host of Mozilla in the first part of the path.
      viaRelay++;
      url = Uri.parse('https://${url.pathSegments.first}/${url.pathSegments.skip(1).join('/')}');
    }
    asked.add('$method ${url.host}${url.path}');
    if (url.path == '/v1/oauth/token') {
      final given = jsonDecode(body!) as Map<String, dynamic>;
      if (given['grant_type'] == 'authorization_code') {
        if (blockCode) return const MozillaResponse(406, '');
        codes.add(given);
        return MozillaResponse(200, jsonEncode({'access_token': 'acc-browser', 'refresh_token': 'browser-refresh-0123456789', 'expires_in': 3600}));
      }
      final refresh = given['refresh_token'] ?? 'refresh-token-0123456789';
      return MozillaResponse(200, jsonEncode({'access_token': 'acc-$refresh', 'refresh_token': refresh, 'expires_in': 3600}));
    }
    if (url.path == '/api/v1/fpn/token') {
      if (failPass) return const MozillaResponse(401, '{"error":"no"}');
      passes++;
      final access = (headers['Authorization'] ?? '').replaceFirst('Bearer ', '');
      return MozillaResponse(200, jsonEncode({'token': _pass(60, '$passes')}), {
        'x-quota-limit': '50000000000',
        'x-quota-remaining': '${remaining[access] ?? 40000000000}',
        'x-quota-reset': '2030-01-01T00:00:00Z',
      });
    }
    if (url.host.contains('settings')) return MozillaResponse(200, emptyServers ? '{"data":[]}' : _servers);
    return const MozillaResponse(404, '{}');
  }
}

void main() {
  // The Firefox VPN is switched off for people in this release; these tests are of the code that stays.
  final wasAvailable = mozillaAvailable;
  setUpAll(() => mozillaAvailable = true);
  tearDownAll(() => mozillaAvailable = wasAvailable);

  group('the link of a server', () {
    const pass = 'aaaaaaaaaaaa.bbbbbbbbbbbbbbbb.cccccccccccc';

    test('is an HTTPS proxy with the pass as its proof and the hello of Firefox', () {
      final c = parseLink('mozilla://edge.example.net:8443?pass=$pass&cc=DE#Firefox%20VPN%20%C2%B7%20Germany')!;
      expect(c.name, 'Firefox VPN · Germany');
      expect(c.host, 'edge.example.net');
      expect(c.port, 8443);
      final config = jsonDecode(buildSingBoxConfig([c])) as Map<String, dynamic>;
      final out = (config['outbounds'] as List).cast<Map<String, dynamic>>().firstWhere((o) => o['type'] == 'http');
      expect(out['server'], 'edge.example.net');
      expect((out['headers'] as Map)['Proxy-Authorization'], 'Bearer $pass');
      expect((out['tls'] as Map)['alpn'], ['http/1.1']);
      expect(((out['tls'] as Map)['utls'] as Map)['fingerprint'], 'firefox');
    });

    test('has the hello cut by the core, unless the link says frag=0', () {
      final cut = parseLink('mozilla://edge.example.net:2499?pass=$pass')!;
      final plain = parseLink('mozilla://edge.example.net:2499?pass=$pass&frag=0')!;
      Map<String, dynamic> tls(ProxyConfig c) {
        final config = jsonDecode(buildSingBoxConfig([c])) as Map<String, dynamic>;
        final out = (config['outbounds'] as List).cast<Map<String, dynamic>>().firstWhere((o) => o['type'] == 'http');
        return out['tls'] as Map<String, dynamic>;
      }

      expect(tls(cut)['fragment'], true);
      expect(tls(cut)['record_fragment'], true);
      expect(tls(plain).containsKey('fragment'), isFalse);
      expect(tls(plain).containsKey('record_fragment'), isFalse);
    });

    test('takes port 443 when it has none, and is refused without a pass or with one that is not a token', () {
      expect(parseLink('mozilla://edge.example.net?pass=$pass')!.port, 443);
      expect(parseLink('mozilla://edge.example.net'), isNull);
      expect(parseLink('mozilla://edge.example.net?pass=short'), isNull);
      expect(parseLink('mozilla://edge.example.net?pass=${'a b ' * 10}'), isNull);
    });
  });

  group('the Firefox VPN group', () {
    late Directory dir;
    late _Mozilla moz;
    late AppState state;
    late MozillaController c;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('kumo-moz');
      DesktopVpn.dataDirOverride = dir.path;
      moz = _Mozilla();
      state = AppState();
      c = MozillaController(state, send: moz.send);
    });
    tearDown(() {
      c.dispose();
      DesktopVpn.dataDirOverride = null;
      dir.deleteSync(recursive: true);
    });

    test('is not in the list until it is turned on', () {
      expect(state.mozillaGroup.configs, isEmpty);
      expect(state.groups.contains(state.mozillaGroup), isFalse);
    });

    test('an empty list of servers does not take the place of the one there is', () async {
      expect(await c.useToken('refresh-token-0123456789'), isTrue);
      final before = state.mozillaGroup.configs.length;
      moz.emptyServers = true;
      await c.refreshNow();
      expect(c.errorKey, isNull);
      expect(c.servers, isNotEmpty);
      expect(state.mozillaGroup.configs.length, before);
    });

    test('a token signs in: one server for each place, the recommended one the chosen one, the quota known', () async {
      expect(await c.useToken('refresh-token-0123456789'), isTrue);
      expect(c.hasAccount, isTrue);
      expect(c.enabled, isTrue);
      expect(c.errorKey, isNull);
      final names = state.mozillaGroup.configs.map((s) => s.name).toList();
      expect(names, ['Firefox VPN', '🇩🇪 Firefox VPN · Germany', '🇯🇵 Firefox VPN · Japan']);
      expect(state.mozillaGroup.configs.every((s) => s.link.startsWith('mozilla://')), isTrue);
      expect(identical(state.selected, state.mozillaGroup.configs.first), isTrue);
      expect(c.pass!.quota!.remaining, 40000000000);
      // The list on the main screen shows the group once the controller of the app itself is on.
      state.mozilla.enabled = true;
      expect(state.groups.contains(state.mozillaGroup), isTrue);
      expect(c.locations.map((l) => l.code), ['REC', 'DE', 'JP']);
    });

    test('a token that is not one is refused before anything is asked', () async {
      expect(await c.useToken('no'), isFalse);
      expect(c.errorKey, 'mozTokenBad');
      expect(moz.asked, isEmpty);
    });

    group('the sign-in in the browser', () {
      final goodCode = 'ab12' * 16;

      /// What the page ends with: the message of the web channel when it has no redirect address, the redirect otherwise.
      String back(String redirect, String st) =>
          redirect.isEmpty ? jsonEncode({'code': goodCode, 'state': st}) : '$redirect?code=$goodCode&state=$st';
      String backError(String redirect, String st) =>
          redirect.isEmpty ? jsonEncode({'error': 'access_denied', 'state': st}) : '$redirect?error=access_denied&state=$st';

      /// A browser that opens the page, and answers with what [answer] makes of the page's address and the state.
      MozillaBrowserRun page(Map<String, dynamic>? Function(Uri url, String redirect, String state) answer, {List<Map<String, dynamic>>? seen}) {
        return ({
          required String url,
          required String redirect,
          required String mode,
          required String state,
          required int proxyPort,
          required String title,
          required String close,
          String exchangeUrl = '',
          String exchangeBody = '',
        }) async {
          seen?.add({'url': url, 'redirect': redirect, 'mode': mode, 'proxyPort': proxyPort, 'exchangeUrl': exchangeUrl, 'exchangeBody': exchangeBody});
          return answer(Uri.parse(url), redirect, state);
        };
      }

      MozillaController with_(MozillaBrowserRun run) => MozillaController(state, send: moz.send, browser: run);

      test('gives the code with the verifier of the same flow, and the account is added', () async {
        final seen = <Map<String, dynamic>>[];
        final b = with_(page((url, redirect, st) => {'status': 'ok', 'url': back(redirect, st), 'exchangeStatus': -1}, seen: seen));
        addTearDown(b.dispose);
        expect(b.canSignInInBrowser, isTrue);
        expect(await b.signInWithBrowser(title: 'Firefox', close: 'Close'), isTrue);
        expect(b.hasAccount, isTrue);
        expect(b.refreshToken, 'browser-refresh-0123456789');
        expect(b.errorKey, isNull);
        expect(state.mozillaGroup.configs, isNotEmpty);
        // The page was asked with PKCE and the redirect the flow says; the call for the tokens carries the matching verifier.
        final page0 = Uri.parse(seen.single['url'] as String);
        expect(page0.host, 'accounts.firefox.com');
        expect(page0.queryParameters['code_challenge_method'], 'S256');
        expect(page0.queryParameters['access_type'], 'offline');
        expect(page0.queryParameters['client_id'], mozillaClientId);
        expect(seen.single['mode'], 'redirect');
        expect(seen.single['redirect'], mozillaSuccessRedirect);
        expect(page0.queryParameters['redirect_uri'], mozillaSuccessRedirect);
        expect(page0.queryParameters['service'], 'vpn');
        expect(page0.queryParameters.containsKey('context'), isFalse);
        expect(seen.single['proxyPort'], 0);
        final call = moz.codes.single;
        expect(call['code'], goodCode);
        expect(call['redirect_uri'], page0.queryParameters['redirect_uri']);
        expect(MozillaBrowserFlow.challengeOf(call['code_verifier'] as String), page0.queryParameters['code_challenge']);
      });

      test('takes the tokens that the page itself got, and makes no call of its own', () async {
        final b = with_(page((url, redirect, st) => {
              'status': 'ok',
              'url': back(redirect, st),
              'exchangeStatus': 200,
              'exchangeBody': jsonEncode({'access_token': 'acc-page', 'refresh_token': 'page-refresh-0123456789', 'expires_in': 3600}),
            }));
        addTearDown(b.dispose);
        expect(await b.signInWithBrowser(title: 't', close: 'c'), isTrue);
        expect(b.refreshToken, 'page-refresh-0123456789');
        expect(moz.codes, isEmpty);
      });

      test('an answer of the server to the page\'s own call ends it, since the code is spent', () async {
        final b = with_(page((url, redirect, st) => {
              'status': 'ok',
              'url': back(redirect, st),
              'exchangeStatus': 400,
              'exchangeBody': '{"code":400,"errno":117,"message":"Invalid code"}',
            }));
        addTearDown(b.dispose);
        expect(await b.signInWithBrowser(title: 't', close: 'c'), isFalse);
        expect(b.errorKey, 'mozFailed');
        expect(moz.codes, isEmpty);
        expect(b.hasAccount, isFalse);
      });

      test('a page call that did not finish is made again by the app', () async {
        final b = with_(page((url, redirect, st) => {'status': 'ok', 'url': back(redirect, st), 'exchangeStatus': 0, 'exchangeBody': ''}));
        addTearDown(b.dispose);
        expect(await b.signInWithBrowser(title: 't', close: 'c'), isTrue);
        expect(moz.codes.length, 1);
      });

      test('closing the page is no error and adds nothing', () async {
        final b = with_(page((url, redirect, st) => {'status': 'cancel', 'url': ''}));
        addTearDown(b.dispose);
        expect(await b.signInWithBrowser(title: 't', close: 'c'), isFalse);
        expect(b.errorKey, isNull);
        expect(b.hasAccount, isFalse);
        expect(b.busy, isFalse);
      });

      test('an answer that is not this flow\'s, an error of the page and a device without the screen are said apart', () async {
        final wrong = with_(page((url, redirect, st) => {'status': 'ok', 'url': back(redirect, 'another')}));
        addTearDown(wrong.dispose);
        expect(await wrong.signInWithBrowser(title: 't', close: 'c'), isFalse);
        expect(wrong.errorKey, 'mozBrowserFailed');

        final refused = with_(page((url, redirect, st) => {'status': 'ok', 'url': backError(redirect, st)}));
        addTearDown(refused.dispose);
        expect(await refused.signInWithBrowser(title: 't', close: 'c'), isFalse);
        expect(refused.errorKey, 'mozBrowserRefused');

        final none = with_(page((url, redirect, st) => null));
        addTearDown(none.dispose);
        expect(await none.signInWithBrowser(title: 't', close: 'c'), isFalse);
        expect(none.errorKey, 'mozBrowserNone');

        final broken = with_(page((url, redirect, st) => {'status': 'error', 'url': ''}));
        addTearDown(broken.dispose);
        expect(await broken.signInWithBrowser(title: 't', close: 'c'), isFalse);
        expect(broken.errorKey, 'mozBrowserFailed');
        expect(moz.codes, isEmpty);
      });

      test('the other way is the web channel, which names no redirect', () async {
        final seen = <Map<String, dynamic>>[];
        final b = with_(page((url, redirect, st) => {'status': 'ok', 'url': back(redirect, st), 'exchangeStatus': -1}, seen: seen));
        addTearDown(b.dispose);
        expect(await b.signInWithBrowser(title: 't', close: 'c', other: true), isTrue);
        expect(seen.single['mode'], 'webChannel');
        expect(seen.single['redirect'], '');
        final page0 = Uri.parse(seen.single['url'] as String);
        expect(page0.queryParameters.containsKey('redirect_uri'), isFalse);
        expect(page0.queryParameters['context'], 'oauth_webchannel_v1');
        expect(moz.codes.single['redirect_uri'], isNull);
      });
      test('a program\'s call that the edge refuses names both ways out', () async {
        moz.blockCode = true;
        final b = with_(page((url, redirect, st) => {'status': 'ok', 'url': back(redirect, st), 'exchangeStatus': -1}));
        addTearDown(b.dispose);
        expect(await b.signInWithBrowser(title: 't', close: 'c'), isFalse);
        expect(b.errorKey, 'mozBlocked');
      });

      test('a second sign-in is not started while one is running', () async {
        final gate = Completer<Map<String, dynamic>?>();
        final b = with_(({required String url, required String redirect, required String mode, required String state, required int proxyPort, required String title, required String close, String exchangeUrl = '', String exchangeBody = ''}) => gate.future);
        addTearDown(b.dispose);
        final first = b.signInWithBrowser(title: 't', close: 'c');
        expect(await b.signInWithBrowser(title: 't', close: 'c'), isFalse);
        gate.complete({'status': 'cancel', 'url': ''});
        expect(await first, isFalse);
      });
    });
    test('another place becomes the chosen server and the same one is not made twice', () async {
      await c.useToken('refresh-token-0123456789');
      await c.setCountry('JP');
      expect(c.country, 'JP');
      expect(state.selected!.name, '🇯🇵 Firefox VPN · Japan');
      expect(state.selected!.port, 8443);
      expect(state.mozillaGroup.configs.length, 3);
    });

    test('a renewed pass takes the place of the old one and the choice moves to the new server', () async {
      await c.useToken('refresh-token-0123456789');
      await c.setCountry('DE');
      final before = state.selected!;
      await c.refreshNow();
      expect(state.selected, isNot(same(before)));
      expect(state.selected!.name, before.name);
      expect(state.selected!.link, isNot(before.link));
      expect(state.mozillaGroup.configs.length, 3);
    });

    test('a pass that is about to run out is renewed before a connection, one that is fresh is left', () async {
      await c.useToken('refresh-token-0123456789');
      final used = moz.passes;
      await c.ensureFresh();
      expect(moz.passes, used);
      c.pass = MozillaPass(token: c.pass!.token, expiresAt: DateTime.now().add(const Duration(seconds: 30)), quota: c.pass!.quota);
      await c.ensureFresh();
      expect(moz.passes, used + 1);
    });

    test('a failure to renew keeps the old servers and says why', () async {
      await c.useToken('refresh-token-0123456789');
      final before = state.mozillaGroup.configs.map((s) => s.link).toList();
      moz.failPass = true;
      c.pass = MozillaPass(token: c.pass!.token, expiresAt: DateTime.now().add(const Duration(seconds: 30)), quota: null);
      await c.ensureFresh();
      expect(c.errorKey, 'mozSignInAgain');
      expect(state.mozillaGroup.configs.map((s) => s.link).toList(), before);
    });

    test('turning off takes the servers out and the choice with them; turning on puts them back', () async {
      await c.useToken('refresh-token-0123456789');
      await c.disable();
      expect(c.enabled, isFalse);
      expect(state.mozillaGroup.configs, isEmpty);
      expect(state.selected, isNull);
      expect(c.hasAccount, isTrue);
      await c.enable();
      expect(c.enabled, isTrue);
      expect(state.mozillaGroup.configs.length, 3);
    });

    test('signing out forgets the account and what was kept of it', () async {
      await c.useToken('refresh-token-0123456789');
      await c.remove();
      expect(c.hasAccount, isFalse);
      expect(state.mozillaGroup.configs, isEmpty);
      expect(File('${dir.path}${Platform.pathSeparator}mozilla_account.json').existsSync(), isFalse);
    });

    test('a failure of the network says which call it was in; with the cut tried, that too', () async {
      final bare = MozillaController(state, send: (m, u, h, b) => throw const SocketException('reset'));
      addTearDown(bare.dispose);
      expect(await bare.useToken('refresh-token-0123456789'), isFalse);
      expect(bare.errorKey, 'mozNetToken');
      expect(bare.errorDetail, 'SocketException');
      expect(bare.errorTriedCut, isFalse);
      final cut = MozillaController(state, send: (m, u, h, b) => throw const MozillaNoRouteException(10));
      addTearDown(cut.dispose);
      expect(await cut.useToken('refresh-token-0123456789'), isFalse);
      expect(cut.errorKey, 'mozNetToken');
      expect(cut.errorTriedCut, isTrue);
      expect(cut.hasAccount, isFalse);
    });

    const tokenA = 'refresh-token-aaaaaaaaaaaa';
    const tokenB = 'refresh-token-bbbbbbbbbbbb';

    test('a second account is added, becomes the one in use, and the same one twice is only one', () async {
      await c.useToken(tokenA);
      await c.useToken(tokenB);
      expect(c.accounts.map((a) => a.refreshToken), [tokenA, tokenB]);
      expect(c.active!.refreshToken, tokenB);
      await c.useToken(tokenA);
      expect(c.accounts.length, 2);
      expect(c.active!.refreshToken, tokenA);
      expect(state.mozillaGroup.configs.length, 3);
    });

    test('the account in use is picked by the user, and its pass is in the servers', () async {
      await c.useToken(tokenA);
      await c.useToken(tokenB);
      final idOfA = c.accounts.first.id;
      await c.setActive(idOfA);
      expect(c.active!.refreshToken, tokenA);
      final pass = Uri.parse(state.mozillaGroup.configs.first.link).queryParameters['pass'];
      expect(pass, c.active!.pass!.token);
    });

    test('an account that is used up gives way to another one before a connection', () async {
      await c.useToken(tokenA);
      await c.useToken(tokenB);
      expect(c.active!.refreshToken, tokenB);
      c.pass = MozillaPass(
          token: c.pass!.token,
          expiresAt: DateTime.now().add(const Duration(minutes: 30)),
          quota: const MozillaQuota(limit: 50000000000, remaining: 1000));
      await c.ensureFresh();
      expect(c.active!.refreshToken, tokenA);
      expect(Uri.parse(state.mozillaGroup.configs.first.link).queryParameters['pass'], c.active!.pass!.token);
    });

    test('with the switch off the account in use stays, used up or not', () async {
      await c.useToken(tokenA);
      await c.useToken(tokenB);
      await c.setAutoSwitch(false);
      c.pass = MozillaPass(
          token: c.pass!.token,
          expiresAt: DateTime.now().add(const Duration(minutes: 30)),
          quota: const MozillaQuota(limit: 50000000000, remaining: 1000));
      await c.ensureFresh();
      expect(c.active!.refreshToken, tokenB);
    });

    test('one account is signed out and the other takes its place; the last one signs out of everything', () async {
      await c.useToken(tokenA);
      await c.useToken(tokenB);
      await c.removeAccount(c.accounts.last.id);
      expect(c.accounts.map((a) => a.refreshToken), [tokenA]);
      expect(c.active!.refreshToken, tokenA);
      expect(state.mozillaGroup.configs.length, 3);
      await c.removeAccount(c.accounts.single.id);
      expect(c.hasAccount, isFalse);
      expect(state.mozillaGroup.configs, isEmpty);
    });

    test('what an earlier version kept, one account at the top of the file, is still read', () async {
      await DesktopVpn.instance.writeFile(
        'mozilla_account.json',
        jsonEncode({'refresh': tokenA, 'email': 'me@example.com', 'enabled': false, 'country': 'DE'}),
      );
      await c.load();
      expect(c.accounts.single.refreshToken, tokenA);
      expect(c.email, 'me@example.com');
      expect(c.country, 'DE');
      expect(c.autoSwitch, isTrue);
    });

    test('with a relay the calls to Mozilla go through it, and it is kept', () async {
      expect(await c.setRelay('http://relay.example.net'), isFalse);
      expect(await c.setRelay('https://relay.example.net/'), isTrue);
      expect(c.relay, 'https://relay.example.net');
      await c.useToken(tokenA);
      expect(moz.viaRelay, 3);
      expect(c.errorKey, isNull);
      final saved = File('${dir.path}${Platform.pathSeparator}mozilla_account.json').readAsStringSync();
      expect(jsonDecode(saved)['relay'], 'https://relay.example.net');
      expect(await c.setRelay(''), isTrue);
      expect(c.relay, '');
    });

    test('what was kept comes back at the next start, with the servers in their group and no call made', () async {
      await c.useToken('refresh-token-0123456789');
      await c.setCountry('DE');
      final again = AppState();
      final other = MozillaController(again, send: moz.send);
      addTearDown(other.dispose);
      moz.asked.clear();
      await other.restoreServer();
      expect(other.hasAccount, isTrue);
      expect(other.country, 'DE');
      expect(again.mozillaGroup.configs.length, 3);
      expect(other.config!.name, '🇩🇪 Firefox VPN · Germany');
      expect(moz.asked, isEmpty);
      // The refresh token is kept; the password never is.
      final saved = File('${dir.path}${Platform.pathSeparator}mozilla_account.json').readAsStringSync();
      expect(saved.contains('refresh-token-0123456789'), isTrue);
    });
  });
  group('the configuration of the core', () {
    Map<String, dynamic> build(List<String> links) =>
        jsonDecode(buildSingBoxConfig([for (final l in links) parseLink(l)!], options: NetOptions()..tun = true))
            as Map<String, dynamic>;
    final pass = _pass(30);

    test('a Mozilla server gets made-up addresses and no UDP, so that names open and QUIC falls back at once', () {
      final cfg = build(['mozilla://edge.example.net:443?pass=$pass&cc=DE']);
      final servers = ((cfg['dns'] as Map)['servers'] as List).cast<Map>();
      expect(servers.any((s) => s['type'] == 'fakeip'), isTrue);
      final rules = ((cfg['route'] as Map)['rules'] as List).cast<Map>();
      expect(rules.any((r) => r['network'] == 'udp' && r['action'] == 'reject'), isTrue);
      final dnsRules = (((cfg['dns'] as Map)['rules']) as List).cast<Map>();
      expect(dnsRules.any((r) => r['query_type'] is List && (r['query_type'] as List).contains('AAAA') && r['action'] == 'predefined'),
          isTrue);
    });

    group('with the helper', () {
      final saved = mozillaHelper;
      final savedFile = mozillaPassFile;
      final savedH2 = mozillaH2;
      tearDown(() {
        mozillaH2 = savedH2;
        mozillaHelper = saved;
        mozillaPassFile = savedFile;
      });

      test('kumo-dns is told the server, the pass and the file the renewed pass is written to', () {
        mozillaHelper = true;
        mozillaPassFile = '/data/mozilla_pass.txt';
        final c = parseLink('mozilla://edge.example.net:443?pass=$pass&cc=DE')!;
        expect(c.isMozilla && c.canXray && c.canSingBox, isTrue);
        expect(c.useXray('singbox'), isTrue);
        final j = jsonDecode(buildXrayConfig(c, 1080)) as Map<String, dynamic>;
        expect(j['mode'], 'mozilla');
        expect(j['listen'], '127.0.0.1:1080');
        final m = j['mozilla'] as Map;
        expect(m['host'], 'edge.example.net');
        expect(m['port'], 443);
        expect(m['pass'], pass);
        expect(m['pass_file'], '/data/mozilla_pass.txt');
        expect(m['frag'], isTrue);
        expect(m['h2'], isTrue);
      });

      test('engine=http and the computers without the helper keep the outbound of the core', () {
        mozillaHelper = true;
        final a = parseLink('mozilla://edge.example.net:443?pass=$pass&engine=http')!;
        expect(a.canXray, isFalse);
        expect(a.useXray('singbox'), isFalse);
        mozillaHelper = false;
        final b = parseLink('mozilla://edge.example.net:443?pass=$pass')!;
        expect(b.canXray, isFalse);
        expect(b.canSingBox, isTrue);
      });

      test('while the helper does not use HTTP/2 all the UDP is refused', () {
        mozillaHelper = true;
        mozillaH2 = false;
        final c = parseLink('mozilla://edge.example.net:443?pass=$pass&cc=DE')!;
        final cfg = jsonDecode(buildSingBoxConfig([c], viaXray: true, xrayPort: 1080, options: NetOptions()..tun = true))
            as Map<String, dynamic>;
        final rules = ((cfg['route'] as Map)['rules'] as List).cast<Map>();
        final refuse = rules.where((r) => r['network'] == 'udp' && r['action'] == 'reject').toList();
        expect(refuse, hasLength(1));
        expect(refuse.single.containsKey('port_range'), isFalse);
      });

      test('with HTTP/2 only the UDP ports the proxy does not carry are refused', () {
        mozillaHelper = true;
        mozillaH2 = true;
        final c = parseLink('mozilla://edge.example.net:443?pass=$pass&cc=DE')!;
        final cfg = jsonDecode(buildSingBoxConfig([c], viaXray: true, xrayPort: 1080, options: NetOptions()..tun = true))
            as Map<String, dynamic>;
        final rules = ((cfg['route'] as Map)['rules'] as List).cast<Map>();
        final refuse = rules.where((r) => r['network'] == 'udp' && r['action'] == 'reject').toList();
        expect(refuse, hasLength(1));
        final ranges = (refuse.single['port_range'] as List).cast<String>();
        expect(ranges, isNot(contains('443:443')));
        expect(ranges.first, '1:79');
        expect(ranges.last, '65535:65535');
      });
    });

    test('a server that carries UDP keeps its own way', () {
      final cfg = build(['trojan://pw@edge.example.net:443#t']);
      final servers = ((cfg['dns'] as Map)['servers'] as List).cast<Map>();
      expect(servers.any((s) => s['type'] == 'fakeip'), isFalse);
      final rules = ((cfg['route'] as Map)['rules'] as List).cast<Map>();
      expect(rules.any((r) => r['network'] == 'udp' && r['action'] == 'reject'), isFalse);
    });
  });
}
