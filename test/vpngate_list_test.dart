import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/core/proxy_config.dart';
import 'package:kumo/core/vpngate.dart';

void main() {
  test('a VPN Gate list is read as OpenVPN servers with names', () {
    final text = File('test/data_vpngate_sample.txt').readAsStringSync();
    final links = extractLinks(text);
    expect(links, isNotEmpty);
    final configs = parseLinks(links);
    expect(configs.length, links.length, reason: 'every line is a server Kumo can read');
    for (final c in configs) {
      expect(c.isOpenVpn, isTrue);
      expect(c.name, contains(vpnGateMark));
    }
    expect(configs.map((c) => c.key).toSet().length, configs.length);
  });

  test('the speed VPN Gate measured is not kept in the names', () {
    final text = File('test/data_vpngate_sample.txt').readAsStringSync();
    for (final c in parseLinks([for (final l in extractLinks(text)) withoutVpnGateSpeed(l)])) {
      expect(c.isOpenVpn, isTrue);
      expect(c.name, contains(vpnGateMark));
      expect(c.name, isNot(contains('Mbps')));
      // (Their published login, vpn / vpn, is filled in: nothing is asked.)
      expect(withVpnGateLogin(c).ovpn!.needsLogin, isFalse);
    }
    expect(withoutVpnGateSpeed('openvpn://x#%F0%9F%87%AF%F0%9F%87%B5%20VPN%20Gate%20JP%20707%20Mbps'),
        'openvpn://x#%F0%9F%87%AF%F0%9F%87%B5%20VPN%20Gate%20JP');
    expect(withoutVpnGateSpeed('openvpn://x#VPN Gate KG 54 Mbps'), 'openvpn://x#VPN Gate KG');
  });

  test('the list is fetched from GitHub and its mirrors, not from vpngate.net', () {
    expect(kVpnGateSources, isNotEmpty);
    expect(kVpnGateSources.any((s) => s.contains('vpngate.net')), isFalse);
    expect(kVpnGateSources.every((s) => s.endsWith('/servers.txt')), isTrue);
  });
}
