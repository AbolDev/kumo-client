import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/core/mozilla/mozilla_client.dart';
import 'package:kumo/core/mozilla/mozilla_webview.dart';

class _Host implements MozillaWebHost {
  _Host(this.answer);
  final ({int status, String body})? answer;
  final fetched = <({String method, String url, Map<String, String> headers, String? body})>[];

  @override
  Future<bool> open({required int proxyPort}) async => true;

  @override
  Future<({int status, String body})?> fetch(String method, String url, Map<String, String> headers, String? body) async {
    fetched.add((method: method, url: url, headers: headers, body: body));
    return answer;
  }

  @override
  Future<void> close() async {}
}

void main() {
  group('the calls made by the page of the browser engine', () {
    test('the account hosts are called by the page, with the headers a page may set', () async {
      final host = _Host((status: 200, body: '{"ok":true}'));
      var rest = 0;
      final send = mozillaWebSend(host, (m, u, h, b) async {
        rest++;
        return const MozillaResponse(200, '');
      });
      final r = await send('POST', Uri.parse('https://api.accounts.firefox.com/v1/account/login'), {
        'User-Agent': 'x',
        'Accept-Encoding': 'identity',
        'Content-Type': 'application/json',
        'Authorization': 'Hawk id="a"',
        'Cookie': '_fs=v',
      }, '{"a":1}');
      expect(r.status, 200);
      expect(r.body, '{"ok":true}');
      expect(rest, 0);
      final call = host.fetched.single;
      expect(call.url, 'https://api.accounts.firefox.com/v1/account/login');
      expect(call.headers.keys.toSet(), {'Content-Type', 'Authorization'});
      expect(call.body, '{"a":1}');
    });

    test('the other hosts are called the app\'s own way', () async {
      final host = _Host((status: 200, body: ''));
      var rest = 0;
      final send = mozillaWebSend(host, (m, u, h, b) async {
        rest++;
        return const MozillaResponse(200, 'own');
      });
      final r = await send('GET', Uri.parse('https://vpn.mozilla.org/api/v1/fpn/token'), const {}, null);
      expect(r.body, 'own');
      expect(rest, 1);
      expect(host.fetched, isEmpty);
    });

    test('a call that did not finish in the page is a block', () async {
      for (final answer in <({int status, String body})?>[null, (status: 0, body: 'TypeError')]) {
        final send = mozillaWebSend(_Host(answer), (m, u, h, b) async => const MozillaResponse(200, ''));
        await expectLater(
          send('POST', Uri.parse('https://api.accounts.firefox.com/v1/oauth/token'), const {}, '{}'),
          throwsA(isA<MozillaBlockedException>()),
        );
      }
    });
  });
}
