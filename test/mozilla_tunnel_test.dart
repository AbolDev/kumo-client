import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/core/mozilla/mozilla_route.dart';
import 'package:kumo/core/mozilla/mozilla_tunnel.dart';

/// A server on the loopback that answers each connection with `echo:` and the bytes it was given.
Future<ServerSocket> _echo({String tag = 'echo'}) async {
  final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  s.listen((c) {
    c.listen((d) => c.add([...utf8.encode('$tag:'), ...d]), onError: (_) {}, onDone: c.destroy);
  });
  return s;
}

/// Sends [request] to the proxy and returns everything it answers until [until] has been read (or the end).
Future<String> _ask(int port, String request, {String until = '', Duration wait = const Duration(seconds: 3)}) async {
  final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
  final got = StringBuffer();
  final done = Completer<void>();
  socket.listen((d) {
    got.write(latin1.decode(d));
    if (until.isNotEmpty && got.toString().contains(until) && !done.isCompleted) done.complete();
  }, onDone: () {
    if (!done.isCompleted) done.complete();
  }, onError: (_) {
    if (!done.isCompleted) done.complete();
  });
  socket.add(latin1.encode(request));
  await done.future.timeout(wait, onTimeout: () {});
  socket.destroy();
  return got.toString();
}

void main() {
  group('the target of a CONNECT', () {
    test('is the host and the port of the request line', () {
      expect(MozillaTunnelProxy.targetOf('CONNECT accounts.firefox.com:443 HTTP/1.1\r\nHost: x\r\n\r\n'), ('accounts.firefox.com', 443));
      expect(MozillaTunnelProxy.targetOf('connect a.example.net:8443 HTTP/1.1'), ('a.example.net', 8443));
    });

    test('is null for another method, no port, a port out of range or a name that is not one', () {
      expect(MozillaTunnelProxy.targetOf('GET http://a.example.net/ HTTP/1.1'), isNull);
      expect(MozillaTunnelProxy.targetOf('CONNECT a.example.net HTTP/1.1'), isNull);
      expect(MozillaTunnelProxy.targetOf('CONNECT a.example.net:0 HTTP/1.1'), isNull);
      expect(MozillaTunnelProxy.targetOf('CONNECT a.example.net:99999 HTTP/1.1'), isNull);
      expect(MozillaTunnelProxy.targetOf('CONNECT :443 HTTP/1.1'), isNull);
      expect(MozillaTunnelProxy.targetOf(''), isNull);
    });
  });

  group('the tunnel proxy', () {
    late ServerSocket way; // what the way of the router leads to
    late ServerSocket direct; // what a port other than 443 leads to
    late MozillaRouter router;
    late MozillaTunnelProxy proxy;
    final asked = <String>[];
    final directAsked = <String>[];

    setUp(() async {
      asked.clear();
      directAsked.clear();
      way = await _echo(tag: 'way');
      direct = await _echo(tag: 'direct');
      router = MozillaRouter(
        resolve: (host) async {
          asked.add(host);
          return ['198.51.100.7'];
        },
        probe: (host, ip, cut) async => MozillaWay(host, ip, cut, way.port, () async {}),
      );
      proxy = MozillaTunnelProxy(router, direct: (host, port) {
        directAsked.add('$host:$port');
        return Socket.connect(InternetAddress.loopbackIPv4, direct.port);
      });
      await proxy.start();
    });
    tearDown(() async {
      await proxy.close();
      await router.close();
      await way.close();
      await direct.close();
    });

    test('a CONNECT to port 443 is answered 200 and then carries the bytes through the way of the router', () async {
      final r = await _ask(proxy.port, 'CONNECT accounts.firefox.com:443 HTTP/1.1\r\nHost: accounts.firefox.com:443\r\n\r\nhello', until: 'way:hello');
      expect(r, startsWith('HTTP/1.1 200'));
      expect(r, contains('way:hello'));
      expect(asked, ['accounts.firefox.com']);
      expect(directAsked, isEmpty);
    });

    test('bytes that come after the head, in a later packet, are carried too', () async {
      final socket = await Socket.connect(InternetAddress.loopbackIPv4, proxy.port);
      final got = StringBuffer();
      final seen = Completer<void>();
      socket.listen((d) {
        got.write(latin1.decode(d));
        if (got.toString().contains('way:second') && !seen.isCompleted) seen.complete();
      });
      socket.add(latin1.encode('CONNECT api.accounts.firefox.com:443 HTTP/1.1\r\n\r\n'));
      await Future<void>.delayed(const Duration(milliseconds: 150));
      socket.add(latin1.encode('second'));
      await seen.future.timeout(const Duration(seconds: 3), onTimeout: () {});
      socket.destroy();
      expect(got.toString(), contains('200'));
      expect(got.toString(), contains('way:second'));
    });

    test('the way of a host is found once for all its connections', () async {
      await _ask(proxy.port, 'CONNECT accounts.firefox.com:443 HTTP/1.1\r\n\r\nx', until: 'way:x');
      await _ask(proxy.port, 'CONNECT accounts.firefox.com:443 HTTP/1.1\r\n\r\ny', until: 'way:y');
      expect(asked, ['accounts.firefox.com']);
    });

    test('a port other than 443 goes straight, not through the way', () async {
      final r = await _ask(proxy.port, 'CONNECT other.example.net:8443 HTTP/1.1\r\n\r\nhi', until: 'direct:hi');
      expect(r, contains('direct:hi'));
      expect(directAsked, ['other.example.net:8443']);
      expect(asked, isEmpty);
    });

    test('a request that is not a CONNECT is answered 405', () async {
      final r = await _ask(proxy.port, 'GET http://example.net/ HTTP/1.1\r\nHost: example.net\r\n\r\n', until: '\r\n\r\n');
      expect(r, startsWith('HTTP/1.1 405'));
    });

    test('a host with no way is answered 502, and nothing is kept', () async {
      final none = MozillaRouter(resolve: (_) async => const [], probe: (h, i, c) async => null);
      final p = MozillaTunnelProxy(none);
      await p.start();
      final r = await _ask(p.port, 'CONNECT accounts.firefox.com:443 HTTP/1.1\r\n\r\n', until: '\r\n\r\n');
      expect(r, startsWith('HTTP/1.1 502'));
      expect(none.wayOf('accounts.firefox.com'), isNull);
      await p.close();
    });

    test('a way that does not accept a connection is dropped, so that the next one finds another', () async {
      final dead = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = dead.port;
      await dead.close();
      final broken = MozillaRouter(
        resolve: (_) async => ['198.51.100.7'],
        probe: (host, ip, cut) async => MozillaWay(host, ip, cut, port, () async {}),
      );
      final p = MozillaTunnelProxy(broken);
      await p.start();
      final r = await _ask(p.port, 'CONNECT accounts.firefox.com:443 HTTP/1.1\r\n\r\n', until: '\r\n\r\n');
      expect(r, startsWith('HTTP/1.1 502'));
      expect(broken.wayOf('accounts.firefox.com'), isNull);
      await p.close();
    });
  });
}
