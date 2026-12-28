import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/core/net_options.dart';
import 'package:kumo/core/proxy_config.dart';
import 'package:kumo/core/singbox_config.dart';
import 'package:kumo/core/warp/p256.dart';
import 'package:kumo/core/warp/warp_link.dart';
import 'package:kumo/core/warp/warp_profile.dart';
import 'package:kumo/core/warp/warp_register.dart';

/// The Xray of this build, fetched next to sing-box (see tools/fetch_unix_core.sh). Without it these tests are skipped. A new
/// version of Xray removes settings and then refuses to start with them: here it is asked itself, for every kind of server.
String? _xray() {
  for (final c in ['linux/core/kumo-xray', 'windows/core/kumo-xray.exe', 'macos/core/kumo-xray']) {
    if (!File(c).existsSync()) continue;
    try {
      if (Process.runSync(File(c).absolute.path, ['version']).exitCode == 0) return File(c).absolute.path;
    } catch (_) {
      // not a program this system can run
    }
  }
  return null;
}

const _id = '11111111-1111-1111-1111-111111111111';
const _wgKey = 'yAnz5TF%2BlXXJte14tji3zlMNq%2Bhd2rYUIgJBgB3fBmk%3D';
const _wgPeer = 'xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg%3D';

final _links = <String, String>{
  'vless reality vision': 'vless://$_id@v.example.com:443?security=reality&sni=www.example.com&fp=chrome'
      '&pbk=Z7wpmFS5jHjbR3WuDHe0_KC6KJqXzSTrX3ZtVGV0Vm0&sid=ab12&type=tcp&flow=xtls-rprx-vision#a',
  'vless ws': 'vless://$_id@w.example.com:443?security=tls&sni=w.example.com&type=ws&path=%2Fws&host=w.example.com#a',
  'vless xhttp': 'vless://$_id@x.example.com:443?security=tls&sni=x.example.com&type=xhttp&path=%2Fx&mode=packet-up#a',
  'vless httpupgrade': 'vless://$_id@u.example.com:443?security=tls&sni=u.example.com&type=httpupgrade&path=%2Fu#a',
  'vless kcp': 'vless://$_id@k.example.com:443?security=tls&type=kcp&headerType=srtp&seed=s#a',
  'vless without TLS': 'vless://$_id@p.example.com:80?type=tcp&headerType=http&host=a.com&path=%2F#a',
  'vmess ws': 'vmess://${base64.encode(utf8.encode(jsonEncode({
        'v': '2', 'ps': 'a', 'add': 'm.example.com', 'port': '443', 'id': _id, 'aid': '0', 'scy': 'auto', //
        'net': 'ws', 'path': '/m', 'host': 'm.example.com', 'tls': 'tls', 'sni': 'm.example.com',
      })))}',
  'trojan grpc': 'trojan://secret@t.example.com:443?sni=t.example.com&type=grpc&serviceName=svc#a',
  'shadowsocks': 'ss://YWVzLTI1Ni1nY206cGFzc3dvcmQ@s.example.com:8388#a',
  'socks': 'socks5://user:pass@1.2.3.4:1080#a',
  'http': 'http://user:pass@1.2.3.4:8080#a',
  'hysteria2': 'hysteria2://pass@h.example.com:443?sni=h.example.com&obfs=salamander&obfs-password=x&mport=20000-30000#a',
  'wireguard': 'wireguard://$_wgKey@1.2.3.4:51820?publickey=$_wgPeer&address=10.0.0.2%2F32&mtu=1280#a',
  'masque': 'masque://alice:s3cret@vpn.example.com:8443#a',
};

void main() {
  final xray = _xray();
  final skip = xray == null ? 'no Xray program to check with' : null;
  late Directory dir;
  setUpAll(() => dir = Directory.systemTemp.createTempSync('kumo-xray-check'));
  tearDownAll(() => dir.deleteSync(recursive: true));

  void accepted(String json) {
    final f = File('${dir.path}/config.json')..writeAsStringSync(json);
    final r = Process.runSync(xray!, ['run', '-test', '-c', f.path]);
    expect(r.exitCode, 0, reason: '${r.stdout}\n${r.stderr}\n$json');
    // A setting Xray only warns about and leaves out does nothing for the user.
    expect('${r.stdout}${r.stderr}', isNot(contains('is ignored')));
  }

  ProxyConfig server(String link) {
    final c = parseLink(link)!;
    expect(c.canXray, isTrue, reason: link);
    return c;
  }

  for (final e in _links.entries) {
    test('Xray takes a server: ${e.key}', () {
      final c = server(e.value);
      accepted(buildXrayConfig(c, 31000));
      final o = NetOptions()
        ..mux = true
        ..tlsFragment = true
        ..tcpFastOpen = true;
      accepted(buildXrayConfig(c, 31000, auth: (user: 'u', pass: 'p'), options: o));
      // Behind the core of the phone: one more outbound, a SOCKS one.
      accepted(buildXrayConfig(c, 31000, upstream: (port: 32000, auth: (user: 'x', pass: 'y'))));
    }, skip: skip);
  }

  test('Xray takes every MASQUE way of WARP, with each fingerprint', () {
    final account = WarpMasqueAccount(
        privateKey: newP256Keys(Random(13)).privateBase64,
        edgeKey: newP256Keys(Random(12)).publicBase64,
        endpoint: masqueDefaultEndpoint,
        v4: '172.16.0.2',
        v6: '2606:4700:110:8a36::2');
    for (final m in masqueMethods) {
      for (final fp in ['', 'chrome', 'firefox']) {
        accepted(buildXrayConfig(server(masqueLink(account, m, fingerprint: fp)), 31000));
      }
    }
  }, skip: skip);
}
