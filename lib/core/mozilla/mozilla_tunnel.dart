import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'mozilla_route.dart';

// A proxy on the loopback that a browser engine of the app is told to use while the user signs in on Mozilla's own page, so that
// the page (and what it loads) gets through a network that filters by the name in the TLS hello. It speaks the one thing a browser
// asks of a proxy for https, CONNECT: a connection to a name on port 443 is made through the way that [MozillaRouter] finds to
// that name (a local relay that cuts the hello), and the browser's own TLS then runs inside it, unchanged. Other ports go straight.

/// Opens a plain connection to [host]:[port] (the ones that are not port 443).
typedef MozillaDirect = Future<Socket> Function(String host, int port);

class MozillaTunnelProxy {
  MozillaTunnelProxy(this._router, {MozillaDirect? direct}) : _direct = direct ?? ((h, p) => Socket.connect(h, p));

  final MozillaRouter _router;
  final MozillaDirect _direct;
  ServerSocket? _server;
  final _open = <Socket>{};

  /// The port the proxy listens on (on 127.0.0.1), once started.
  int get port => _server?.port ?? 0;

  Future<void> start() async {
    _server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _server!.listen((client) {
      _open.add(client);
      _serve(client).whenComplete(() => _open.remove(client));
    }, onError: (_) {});
  }

  Future<void> close() async {
    final s = _server;
    _server = null;
    await s?.close();
    for (final c in _open.toList()) {
      c.destroy();
    }
    _open.clear();
  }

  static int _headerEnd(List<int> bytes) {
    for (var i = 0; i + 3 < bytes.length; i++) {
      if (bytes[i] == 13 && bytes[i + 1] == 10 && bytes[i + 2] == 13 && bytes[i + 3] == 10) return i + 4;
    }
    return -1;
  }

  /// `host` and `port` of a CONNECT request line (null when it is another request or does not read).
  static (String, int)? targetOf(String head) {
    final line = head.split('\r\n').first.split(' ');
    if (line.length < 2 || line[0].toUpperCase() != 'CONNECT') return null;
    final target = line[1];
    final colon = target.lastIndexOf(':');
    if (colon <= 0) return null;
    final port = int.tryParse(target.substring(colon + 1));
    final host = target.substring(0, colon);
    if (port == null || port <= 0 || port > 65535 || host.isEmpty || host.contains(RegExp(r'[\s/]'))) return null;
    return (host, port);
  }

  Future<void> _serve(Socket client) async {
    final head = BytesBuilder(copy: false);
    final ready = Completer<List<int>>();
    late StreamSubscription<Uint8List> sub;
    sub = client.listen((data) {
      if (ready.isCompleted) return;
      head.add(data);
      final bytes = head.toBytes();
      final end = _headerEnd(bytes);
      if (end < 0) {
        if (bytes.length > 16384) ready.complete(const []);
        return;
      }
      sub.pause();
      ready.complete(bytes);
    }, onError: (_) {
      if (!ready.isCompleted) ready.complete(const []);
    }, onDone: () {
      if (!ready.isCompleted) ready.complete(const []);
    }, cancelOnError: true);
    final bytes = await ready.future.timeout(const Duration(seconds: 20), onTimeout: () => const []);
    if (bytes.isEmpty) {
      client.destroy();
      return;
    }
    final end = _headerEnd(bytes);
    final target = targetOf(latin1.decode(bytes.sublist(0, end)));
    if (target == null) {
      _answer(client, '405 Method Not Allowed');
      return;
    }
    final (host, portNumber) = target;
    MozillaWay? way;
    final Socket up;
    try {
      if (portNumber == 443) {
        way = await _router.wayFor(host);
        up = await Socket.connect(InternetAddress.loopbackIPv4, way.port);
      } else {
        up = await _direct(host, portNumber);
      }
    } catch (_) {
      if (way != null) _router.drop(way);
      _answer(client, '502 Bad Gateway');
      return;
    }
    client.add(ascii.encode('HTTP/1.1 200 Connection Established\r\n\r\n'));
    if (end < bytes.length) up.add(bytes.sublist(end));
    _open.add(up);
    void shut() {
      client.destroy();
      up.destroy();
      _open.remove(up);
    }

    sub.onData(up.add);
    sub.onError((_) => shut());
    sub.onDone(shut);
    up.listen(client.add, onError: (_) => shut(), onDone: shut, cancelOnError: true);
    sub.resume();
  }

  void _answer(Socket client, String status) {
    try {
      client.add(ascii.encode('HTTP/1.1 $status\r\nContent-Length: 0\r\nConnection: close\r\n\r\n'));
    } catch (_) {}
    client.close().whenComplete(client.destroy);
  }
}
