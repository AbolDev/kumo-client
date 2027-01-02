import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/core/core_failure.dart';
import 'package:kumo/core/desktop_vpn.dart';
import 'package:kumo/core/proxy_config.dart';

void main() {
  test('a failure already told in words is still the user side one', () {
    const raw = 'WARN inbound/tun[tun-in]: open interface take too much time to finish!\n'
        'FATAL start service: start inbound/tun[tun-in]: configure tun interface: The system cannot find the file specified.';
    final told = explainCoreFailure(raw);
    expect(told, startsWith('The tunnel adapter of Windows did not come up.'));
    expect(isUserSideCoreFailure(told), isTrue);
  });

  test('what the reports of users said is told to them, not reported', () {
    for (final raw in [
      "Error creating textual authentication agent: Error opening current controlling terminal for the process (`/dev/tty')",
      'start inbound/tun[tun-in]: configure tun interface: android: missing vpn permission',
      'initialize outbound[0]: decode key: illegal base64 data at input byte 37',
      'OpenVPN did not connect in time: TCP: connect failed: Connection timed out',
    ]) {
      expect(isUserSideCoreFailure(raw), isTrue, reason: raw);
      expect(isUserSideCoreFailure(explainCoreFailure(raw)), isTrue, reason: raw);
    }
  });

  test('a tunnel that cannot take its IPv6 address is known on Linux too', () {
    expect(tunIpv6Failure('configure tun interface: add address fdfe:dcba:9876::1/126: permission denied'), isTrue);
    expect(tunIpv6Failure('configure tun interface: set ipv6 address: Element not found.'), isTrue);
    expect(tunIpv6Failure('configure tun interface: add address 172.19.0.1/30: permission denied'), isFalse);
  });

  test('IPv6 turned off on Linux is read from the system', () {
    final root = Directory.systemTemp.createTempSync('kumo_proc');
    addTearDown(() => root.deleteSync(recursive: true));
    // No IPv6 at all: the file is not there.
    expect(linuxIpv6Off(root: root.path), isTrue);
    final flag = File('${root.path}/proc/sys/net/ipv6/conf/default/disable_ipv6')..createSync(recursive: true);
    flag.writeAsStringSync('1\n');
    expect(linuxIpv6Off(root: root.path), isTrue);
    flag.writeAsStringSync('0\n');
    expect(linuxIpv6Off(root: root.path), isFalse);
  });

  test('a percent sign that begins no escape does not break the path of a server', () {
    final c = parseLink('vless://11111111-1111-1111-1111-111111111111@v.example.com:443'
        '?security=tls&type=ws&path=%2Fa%25--b%252F#x')!;
    final transport = c.outbound['transport'] as Map;
    // "%--" was left by the link's own decoding; a real escape ("%2F") stays one.
    expect(transport['path'], '/a%25--b%2F');
  });
}
