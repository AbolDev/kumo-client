import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/core/live_switch.dart';
import 'package:kumo/core/net_options.dart';
import 'package:kumo/core/proxy_config.dart';
import 'package:kumo/core/singbox_config.dart';

const _links = [
  'trojan://secret@a.example.com:443?sni=a.example.com#a',
  'ss://YWVzLTI1Ni1nY206cGFzc3dvcmQ@b.example.com:8388#b',
  'trojan://secret@c.example.com:443?sni=c.example.com#c',
];

List<Map> _outs(String config) => [for (final o in jsonDecode(config)['outbounds'] as List) o as Map];

void main() {
  final servers = parseLinks(_links);

  test('one server alone is the plain outbound it always was', () {
    final outs = _outs(buildSingBoxConfig([servers.first]));
    expect(outs.first['tag'], 'proxy');
    expect(outs.first['type'], 'trojan');
  });

  test('servers taken along are behind a selector that starts on the chosen one', () {
    final outs = _outs(buildSingBoxConfig([servers.first], spares: servers.sublist(1)));
    final group = outs.first;
    expect(group['type'], 'selector');
    expect(group['tag'], 'proxy');
    expect(group['outbounds'], ['server-0', 'server-1', 'server-2']);
    expect(group['default'], 'server-0');
    expect(group['interrupt_exist_connections'], false);
    expect(outs.firstWhere((o) => o['tag'] == 'server-0')['server'], 'a.example.com');
    expect(outs.firstWhere((o) => o['tag'] == 'server-2')['server'], 'c.example.com');
  });

  test('the tags of a connection can be marked, with fake addresses and without the tunnel', () {
    final spares = servers.sublist(1);
    final fake = jsonDecode(buildSingBoxConfig([servers.first],
        spares: spares, spareMark: 'k1-', options: NetOptions()..tun = true..fakeIp = true, apiPort: 19090, apiSecret: 'x')) as Map;
    expect(fake['experimental']['cache_file']['enabled'], isTrue);
    final proxyOnly = buildSingBoxConfig([servers.first],
        spares: spares, spareMark: 'k1-', options: NetOptions()..tun = false, apiPort: 19090, apiSecret: 'x', localLogin: true);
    for (final config in [jsonEncode(fake), proxyOnly]) {
      final group = _outs(config).first;
      expect(group['outbounds'], ['server-k1-0', 'server-k1-1', 'server-k1-2']);
      expect(group['default'], 'server-k1-0');
      expect(_outs(switchedConfig(config, 'server-k1-2')).first['default'], 'server-k1-2');
      // A tag another connection used is not one of this one.
      expect(switchedConfig(config, 'server-2'), config);
    }
  });

  test('the saved configuration starts on the server the connection was moved to', () {
    final config = buildSingBoxConfig([servers.first], spares: servers.sublist(1));
    final outs = _outs(switchedConfig(config, 'server-1'));
    expect(outs[0]['default'], 'server-1');
    expect(outs[1]['tag'], 'server-1');
    expect(outs.map((o) => o['tag']).toSet(), _outs(config).map((o) => o['tag']).toSet());
    expect(switchedConfig(config, 'server-9'), config);
    final alone = buildSingBoxConfig([servers.first]);
    expect(switchedConfig(alone, 'server-1'), alone);
  });

  test('a WireGuard server, and one that Xray carries, are not taken along', () {
    expect(servers.every((c) => switchesLive(c, 'singbox')), isTrue);
    final wg = parseLinks([
      'wireguard://yAnz5TF%2BlXXJte14tji3zlMNq%2Bhd2rYUIgJBgB3fBmk%3D@g.example.com:51820?publickey=xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg%3D&address=10.0.0.2%2F32&mtu=1280#wg',
    ]).single;
    expect(switchesLive(wg, 'singbox'), isFalse);
    expect(switchesLive(servers.first, 'xray'), !servers.first.useXray('xray'));
  });

  test('only a refused server is taken for one', () {
    expect(refusedServer('create service: initialize outbound[3]: unknown method'), isTrue);
    expect(refusedServer('decode config: outbounds[2].tls: json: unknown field "x"'), isTrue);
    expect(refusedServer('listen tcp 127.0.0.1:2080: bind: address already in use'), isFalse);
  });

  test('the connections of one server are found with what they carried', () {
    final answer = {
      'connections': [
        {'id': 'x', 'chains': ['server-0', 'proxy'], 'upload': 5, 'download': 7},
        {'id': 'y', 'chains': ['server-1', 'proxy'], 'upload': 1, 'download': 1},
        {'id': 'z', 'chains': ['direct'], 'upload': 1, 'download': 1},
      ],
    };
    expect(carriedBy(answer, 'server-0'), {'x': 12});
    expect(carriedBy(null, 'server-0'), isEmpty);
  });
}
