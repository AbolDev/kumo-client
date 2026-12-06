import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/core/mozilla/mozilla_client.dart';
import 'package:kumo/core/mozilla/mozilla_route.dart';
import 'package:kumo/core/warp/warp_register.dart' show knownCuts;

/// The network is given: which (address, cut) pairs complete a handshake, and what a call through a way does.
class _Net {
  _Net({this.passes = const {}, this.ips = const ['198.51.100.7']});

  /// The ways that complete a handshake, as `'ip|cutIndex'`, with how long they take (ms).
  final Map<String, int> passes;
  final List<String> ips;
  final probed = <String>[];
  final closed = <int>[];
  var nextPort = 40000;
  final requests = <String>[];

  /// Throws for the first call through the way of this port (a way that breaks).
  final breakPorts = <int>{};
  Object? answerWith;

  Future<List<String>> resolve(String host) async => ips;

  Future<MozillaWay?> probe(String host, String ip, MozillaCut cut) async {
    final index = mozillaCuts().indexOf(cut);
    final key = '$ip|$index';
    probed.add('$host $key');
    final delay = passes[key];
    if (delay == null) return null;
    await Future<void>.delayed(Duration(milliseconds: delay));
    final port = nextPort++;
    return MozillaWay(host, ip, cut, port, () async => closed.add(port));
  }

  Future<MozillaResponse> request(MozillaWay way, String method, Uri url, Map<String, String> headers, String? body) async {
    requests.add('${way.port} ${url.host}');
    if (breakPorts.contains(way.port)) throw const SocketException('reset');
    final a = answerWith;
    if (a != null) throw a;
    return MozillaResponse(200, '{"ok":true}');
  }

  MozillaRouter router({int rounds = 2}) =>
      MozillaRouter(resolve: resolve, probe: probe, request: request, rounds: rounds);
}

void main() {
  final cuts = mozillaCuts();

  test('the ways are the plain one first and then the cuts that are known to pass', () {
    expect(cuts.first, mozillaUncut);
    expect(cuts.skip(1).toList(), knownCuts);
  });

  group('the way to a host', () {
    test('is the first that completes a handshake, every way is started, and it is kept for the next call', () async {
      final net = _Net(passes: {'198.51.100.7|1': 10, '198.51.100.7|3': 5});
      final router = net.router();
      final r = await router.send('GET', Uri.parse('https://api.accounts.firefox.com/v1/x'), const {}, null);
      expect(r.status, 200);
      expect(net.probed.length, cuts.length);
      // The way of index 3 answered first (5 ms), the other one that got through later was closed.
      expect(router.wayOf('api.accounts.firefox.com')!.cut, cuts[3]);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(net.closed.length, 1);
      await router.send('GET', Uri.parse('https://api.accounts.firefox.com/v1/y'), const {}, null);
      expect(net.probed.length, cuts.length, reason: 'the second call used the way that was kept');
      expect(net.requests.length, 2);
    });

    test('a network with no filter is served by the plain way', () async {
      final net = _Net(passes: {for (var i = 0; i < cuts.length; i++) '198.51.100.7|$i': i == 0 ? 1 : 30});
      final router = net.router();
      await router.send('GET', Uri.parse('https://vpn.mozilla.org/api/v1/fpn/token'), const {}, null);
      expect(router.wayOf('vpn.mozilla.org')!.cut, mozillaUncut);
    });

    test('two calls at the same time to one host search once', () async {
      final net = _Net(passes: {'198.51.100.7|1': 15});
      final router = net.router();
      final url = Uri.parse('https://api.accounts.firefox.com/v1/x');
      await Future.wait([router.send('GET', url, const {}, null), router.send('GET', url, const {}, null)]);
      expect(net.probed.length, cuts.length);
    });

    test('each host has its own way', () async {
      final net = _Net(passes: {'198.51.100.7|2': 1});
      final router = net.router();
      await router.send('GET', Uri.parse('https://api.accounts.firefox.com/v1/x'), const {}, null);
      await router.send('GET', Uri.parse('https://vpn.mozilla.org/api/v1/fpn/token'), const {}, null);
      expect(router.wayOf('api.accounts.firefox.com'), isNot(same(router.wayOf('vpn.mozilla.org'))));
      expect(net.probed.length, cuts.length * 2);
    });

    test('a way that breaks is dropped and another is found once; the answer then comes', () async {
      final net = _Net(passes: {'198.51.100.7|1': 1});
      final router = net.router();
      final url = Uri.parse('https://api.accounts.firefox.com/v1/x');
      await router.send('GET', url, const {}, null);
      final first = router.wayOf('api.accounts.firefox.com')!;
      net.breakPorts.add(first.port);
      final r = await router.send('GET', url, const {}, null);
      expect(r.status, 200);
      expect(router.wayOf('api.accounts.firefox.com')!.port, isNot(first.port));
      expect(net.closed, contains(first.port));
      expect(net.probed.length, cuts.length * 2);
    });

    test('an answer of the server, an error too, does not drop the way', () async {
      final net = _Net(passes: {'198.51.100.7|1': 1});
      final router = net.router();
      final url = Uri.parse('https://api.accounts.firefox.com/v1/x');
      await router.send('GET', url, const {}, null);
      net.answerWith = const MozillaBlockedException();
      await expectLater(router.send('GET', url, const {}, null), throwsA(isA<MozillaBlockedException>()));
      expect(router.wayOf('api.accounts.firefox.com'), isNotNull);
      expect(net.probed.length, cuts.length);
    });

    test('when none gets through, every way is counted, in every round', () async {
      final net = _Net();
      final router = net.router(rounds: 2);
      await expectLater(
        router.send('GET', Uri.parse('https://api.accounts.firefox.com/v1/x'), const {}, null),
        throwsA(isA<MozillaNoRouteException>().having((e) => e.tried, 'tried', cuts.length * 2)),
      );
      expect(net.probed.length, cuts.length * 2);
      expect(router.wayOf('api.accounts.firefox.com'), isNull);
    });

    test('every address is tried with every cut', () async {
      final net = _Net(ips: ['198.51.100.7', '203.0.113.9'], passes: {'203.0.113.9|1': 1});
      final router = net.router(rounds: 1);
      await router.send('GET', Uri.parse('https://api.accounts.firefox.com/v1/x'), const {}, null);
      expect(net.probed.length, cuts.length * 2);
      expect(router.wayOf('api.accounts.firefox.com')!.ip, '203.0.113.9');
    });
  });

  group('what the client says about a failure', () {
    test('a network with no way is told by the call it was in, and that the cut was tried', () async {
      final router = _Net().router(rounds: 1);
      final client = MozillaClient(router.send);
      await expectLater(
        client.proxyPass('acc'),
        throwsA(isA<MozillaNetworkException>().having((e) => e.call, 'call', MozillaCall.pass).having((e) => e.triedCut, 'triedCut', isTrue)),
      );
      await expectLater(
        client.servers(),
        throwsA(isA<MozillaNetworkException>().having((e) => e.call, 'call', MozillaCall.servers)),
      );
      await expectLater(
        client.refresh('some-refresh-token-0123'),
        throwsA(isA<MozillaNetworkException>().having((e) => e.call, 'call', MozillaCall.token)),
      );
      await expectLater(
        client.signIn('a@b.c', 'x'),
        throwsA(isA<MozillaNetworkException>().having((e) => e.call, 'call', MozillaCall.signIn)),
      );
    });

    test('a name that is not resolved is a failure of the network where no cut was tried', () async {
      final router = MozillaRouter(resolve: (_) async => const []);
      await expectLater(
        MozillaClient(router.send).servers(),
        throwsA(isA<MozillaNetworkException>().having((e) => e.triedCut, 'triedCut', isFalse)),
      );
    });

    test('a reset or a timeout of a plain transport is a failure of the network too, without the cut', () async {
      Future<MozillaResponse> reset(String m, Uri u, Map<String, String> h, String? b) => throw const SocketException('reset');
      Future<MozillaResponse> slow(String m, Uri u, Map<String, String> h, String? b) => throw TimeoutException('slow');
      await expectLater(
        MozillaClient(reset).proxyPass('acc'),
        throwsA(isA<MozillaNetworkException>().having((e) => e.triedCut, 'triedCut', isFalse)),
      );
      await expectLater(MozillaClient(slow).servers(), throwsA(isA<MozillaNetworkException>()));
    });

    test('an answer of the server is not a failure of the network', () async {
      Future<MozillaResponse> refused(String m, Uri u, Map<String, String> h, String? b) async => const MozillaResponse(401, '{}');
      await expectLater(
        MozillaClient(refused).proxyPass('acc'),
        throwsA(isA<MozillaException>().having((e) => e is MozillaNetworkException, 'network', isFalse)),
      );
    });
  });
}
