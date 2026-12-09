import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/core/ovpn/ovpn_runner.dart' show withLogin;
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
      // Also to the many whose file has no auth-user-pass line: it is added, since they answer AUTH_FAILED without a login.
      final run = withLogin(withVpnGateLogin(c).ovpn!);
      expect(RegExp(r'^auth-user-pass\s*$', multiLine: true).hasMatch(run), isTrue);
      expect(withVpnGateLogin(c).ovpn!.username, 'vpn');
      // A login saved on it earlier (an empty one, from the dialog that once asked) gives way to theirs.
      final saved = c.withOvpn(OvpnServer(c.ovpn!.profile, username: '', password: ''));
      expect(withVpnGateLogin(saved).ovpn!.username, 'vpn');
      expect(withVpnGateLogin(saved).ovpn!.password, 'vpn');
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
