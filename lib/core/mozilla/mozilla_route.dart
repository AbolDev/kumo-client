import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../warp/warp_register.dart' show FragmentRelay, knownCuts;
import 'mozilla_client.dart';

// How the calls to Mozilla's own hosts (the account, the VPN service, the list of servers) reach them on a network that filters
// by the name in the TLS hello. The way is found like the sign-up of WARP finds its way: a local relay for each address and each
// way of cutting the hello, the handshakes raced, the first to complete wins. The way that won is kept for the next calls.

/// How the hello is cut: the size of a piece and the pause after it, each a [min, max] range (bytes, ms).
typedef MozillaCut = ((int, int) size, (int, int) delay);

/// The first way: the hello goes out in one piece, as it would without any relay.
const mozillaUncut = ((100000, 100000), (0, 0));

/// Every way, the plain one first.
List<MozillaCut> mozillaCuts() => [mozillaUncut, ...knownCuts];

/// An open way to a host: a local relay whose [port] leads to [ip] with the hello cut as [cut] says.
class MozillaWay {
  MozillaWay(this.host, this.ip, this.cut, this.port, this.close);
  final String host;
  final String ip;
  final MozillaCut cut;
  final int port;
  final Future<void> Function() close;
}

typedef MozillaResolve = Future<List<String>> Function(String host);

/// Opens a way if the handshake with [host] through [ip] and [cut] completes (null when it does not).
typedef MozillaProbe = Future<MozillaWay?> Function(String host, String ip, MozillaCut cut);

/// Makes the call through an open way.
typedef MozillaWayRequest = Future<MozillaResponse> Function(
    MozillaWay way, String method, Uri url, Map<String, String> headers, String? body);

/// The [MozillaSend] that finds the way to each host of Mozilla's and keeps it. The parts that touch the network are given, so that
/// the choice of the way can be tested.
class MozillaRouter {
  MozillaRouter({MozillaResolve? resolve, MozillaProbe? probe, MozillaWayRequest? request, this.rounds = 2, Random? random})
      : _random = random ?? Random(),
        _resolveFn = resolve ?? mozillaResolve {
    _probe = probe ?? _realProbe;
    _request = request ?? _realRequest;
  }

  /// How many times the whole set of ways is raced before it is said that none gets through.
  final int rounds;
  final Random _random;
  final MozillaResolve _resolveFn;
  late final MozillaProbe _probe;
  late final MozillaWayRequest _request;

  final _ways = <String, MozillaWay>{};
  final _finding = <String, Future<MozillaWay>>{};

  /// The way kept for [host], if there is one.
  MozillaWay? wayOf(String host) => _ways[host];

  /// The way to [host], found when there is none yet: a local port whose connections go to the host's port 443 with the
  /// hello cut as the way says (for what connects by itself, such as a browser engine's tunnel).
  Future<MozillaWay> wayFor(String host) async => _ways[host] ?? await _find(host);

  /// Forgets [way] (it broke), so that the next call finds another.
  void drop(MozillaWay way) {
    if (identical(_ways[way.host], way)) {
      _ways.remove(way.host);
      unawaited(way.close());
    }
  }

  Future<MozillaResponse> send(String method, Uri url, Map<String, String> headers, String? body) async {
    final host = url.host;
    for (var attempt = 0;; attempt++) {
      final way = _ways[host] ?? await _find(host);
      try {
        return await _request(way, method, url, headers, body);
      } on MozillaException {
        rethrow;
      } catch (_) {
        // The way broke (a filter that lets a cut hello through with a chance, not always): forget it, and find another once.
        if (identical(_ways[host], way)) _ways.remove(host);
        unawaited(way.close());
        if (attempt >= 1) rethrow;
      }
    }
  }

  // The callback of whenComplete must not return what remove() gives (this very future): it would wait for it, and so for itself.
  Future<MozillaWay> _find(String host) => _finding.putIfAbsent(host, () => _search(host).whenComplete(() {
        _finding.remove(host);
      }));

  Future<MozillaWay> _search(String host) async {
    final ips = await _resolveFn(host);
    if (ips.isEmpty) throw const MozillaNoRouteException(0, 'the name was not resolved');
    final tries = [
      for (final ip in ips)
        for (final cut in mozillaCuts()) (ip, cut),
    ];
    for (var round = 0; round < rounds; round++) {
      final way = await _race(host, tries);
      if (way != null) {
        _ways[host] = way;
        return way;
      }
    }
    throw MozillaNoRouteException(tries.length * rounds);
  }

  /// Starts every way at the same time and returns the first that completes its handshake; the others that get through
  /// later are closed. Null when none does.
  Future<MozillaWay?> _race(String host, List<(String, MozillaCut)> tries) {
    final won = Completer<MozillaWay?>();
    var failed = 0;
    for (final (ip, cut) in tries) {
      () async {
        MozillaWay? way;
        try {
          way = await _probe(host, ip, cut);
        } catch (_) {
          way = null;
        }
        if (way != null) {
          if (won.isCompleted) {
            await way.close();
          } else {
            won.complete(way);
          }
          return;
        }
        failed++;
        if (failed == tries.length && !won.isCompleted) won.complete(null);
      }();
    }
    return won.future;
  }

  /// Closes every way that is kept.
  Future<void> close() async {
    final ways = _ways.values.toList();
    _ways.clear();
    for (final w in ways) {
      await w.close();
    }
  }

  // ---- the real network

  static const _handshake = Duration(seconds: 8);

  Future<MozillaWay?> _realProbe(String host, String ip, MozillaCut cut) async {
    FragmentRelay? relay;
    SecureSocket? tls;
    try {
      relay = await FragmentRelay.start(ip, size: cut.$1, delay: cut.$2, random: _random);
      final plain = await Socket.connect(InternetAddress.loopbackIPv4, relay.port);
      tls = await SecureSocket.secure(plain, host: host).timeout(_handshake, onTimeout: () {
        plain.destroy();
        throw TimeoutException('handshake');
      });
      tls.destroy();
      return MozillaWay(host, ip, cut, relay.port, relay.close);
    } catch (_) {
      tls?.destroy();
      await relay?.close();
      return null;
    }
  }

  Future<MozillaResponse> _realRequest(MozillaWay way, String method, Uri url, Map<String, String> headers, String? body) {
    final send = mozillaHttpSend(
      connect: (uri, proxyHost, proxyPort) => Socket.startConnect(InternetAddress.loopbackIPv4, way.port),
    );
    return send(method, url, headers, body);
  }
}

bool _publicV4(String ip) {
  final p = ip.split('.').map(int.tryParse).toList();
  if (p.length != 4 || p.any((x) => x == null || x < 0 || x > 255)) return false;
  final a = p[0]!, b = p[1]!;
  if (a == 0 || a == 10 || a == 127 || a >= 224) return false;
  if (a == 169 && b == 254) return false;
  if (a == 172 && b >= 16 && b <= 31) return false;
  if (a == 192 && b == 168) return false;
  if (a == 100 && b >= 64 && b <= 127) return false;
  return true;
}

/// The addresses of [host], up to three: by the system's own resolver, and when that gives none that can be used (a filter
/// answers with an address of a private range, or with nothing), by DNS over HTTPS at an address, which needs no name to reach.
Future<List<String>> mozillaResolve(String host) async {
  try {
    final found = await InternetAddress.lookup(host, type: InternetAddressType.IPv4).timeout(const Duration(seconds: 5));
    final ok = [
      for (final a in found)
        if (_publicV4(a.address)) a.address,
    ];
    if (ok.isNotEmpty) return ok.take(3).toList();
  } catch (_) {
    // fall through to DNS over HTTPS
  }
  for (final server in const ['https://1.1.1.1/dns-query', 'https://8.8.8.8/resolve']) {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 6);
    try {
      final request = await client.getUrl(Uri.parse('$server?name=$host&type=A')).timeout(const Duration(seconds: 8));
      request.headers.set('accept', 'application/dns-json');
      final response = await request.close().timeout(const Duration(seconds: 8));
      final text = await utf8.decodeStream(response).timeout(const Duration(seconds: 8));
      final answers = (jsonDecode(text) as Map)['Answer'];
      if (answers is List) {
        final ok = [
          for (final a in answers)
            if (a is Map && a['type'] == 1 && a['data'] is String && _publicV4(a['data'] as String)) a['data'] as String,
        ];
        if (ok.isNotEmpty) return ok.take(3).toList();
      }
    } catch (_) {
      // the next server
    } finally {
      client.close(force: true);
    }
  }
  return const [];
}
