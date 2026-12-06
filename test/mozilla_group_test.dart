import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/core/desktop_vpn.dart' show DesktopVpn;
import 'package:kumo/core/mozilla/mozilla_client.dart';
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
  final asked = <String>[];

  Future<MozillaResponse> send(String method, Uri url, Map<String, String> headers, String? body) async {
    asked.add('$method ${url.host}${url.path}');
    if (url.path == '/v1/oauth/token') {
      return MozillaResponse(200, jsonEncode({'access_token': 'acc', 'refresh_token': 'refresh-token-0123456789', 'expires_in': 3600}));
    }
    if (url.path == '/api/v1/fpn/token') {
      if (failPass) return const MozillaResponse(401, '{"error":"no"}');
      passes++;
      return MozillaResponse(200, jsonEncode({'token': _pass(60, '$passes')}), const {
        'x-quota-limit': '50000000000',
        'x-quota-remaining': '40000000000',
        'x-quota-reset': '2030-01-01T00:00:00Z',
      });
    }
    if (url.host.contains('settings')) return const MozillaResponse(200, _servers);
    return const MozillaResponse(404, '{}');
  }
}

void main() {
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

    test('a token signs in: one server for each place, the recommended one the chosen one, the quota known', () async {
      expect(await c.useToken('refresh-token-0123456789'), isTrue);
      expect(c.hasAccount, isTrue);
      expect(c.enabled, isTrue);
      expect(c.errorKey, isNull);
      final names = state.mozillaGroup.configs.map((s) => s.name).toList();
      expect(names, ['Firefox VPN', 'Firefox VPN · Germany', 'Firefox VPN · Japan']);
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

    test('another place becomes the chosen server and the same one is not made twice', () async {
      await c.useToken('refresh-token-0123456789');
      await c.setCountry('JP');
      expect(c.country, 'JP');
      expect(state.selected!.name, 'Firefox VPN · Japan');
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
      expect(other.config!.name, 'Firefox VPN · Germany');
      expect(moz.asked, isEmpty);
      // The refresh token is kept; the password never is.
      final saved = File('${dir.path}${Platform.pathSeparator}mozilla_account.json').readAsStringSync();
      expect(saved.contains('refresh-token-0123456789'), isTrue);
    });
  });
}
