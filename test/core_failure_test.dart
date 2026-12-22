import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/core/core_failure.dart';
import 'package:kumo/core/desktop_vpn.dart' show dropTunIpv6, helperStartMessage, isTunAdapterFailure, keepLastWords, runsFromAppImage, tunIpv6Failure;
import 'package:kumo/core/proxy_config.dart';
import 'package:kumo/core/singbox_config.dart' show sanitizeOutbound;
import 'package:kumo/core/usage/crash_hub.dart' show isExpectedCoreFailure;

Map<String, dynamic> _box(String link) => parseLink(link)!.outbound;

void main() {
  group('why a core did not start, in words', () {
    test('a closed password prompt is told and is no crash report', () {
      for (final raw in [
        'Error executing command as another user: Request dismissed',
        'Error executing command as another user: Not authorized\nThis incident has been reported.',
        'the password was not given: 0:2234: execution error: User cancelled. (-128)',
      ]) {
        expect(explainCoreFailure(raw), contains('password prompt'));
        expect(isUserSideCoreFailure(raw), isTrue, reason: raw);
        expect(isExpectedCoreFailure(raw), isTrue, reason: raw);
      }
    });

    test('the explanation keeps the last line the core wrote', () {
      final text = explainCoreFailure('Xray 26 started\ndyld: Symbol not found: _SecTrustCopyCertificateChain');
      expect(text, contains('macOS 13'));
      expect(text, contains('_SecTrustCopyCertificateChain'));
    });

    test('Windows words: antivirus, wrong program type, a port held or reserved, a tunnel adapter', () {
      expect(explainCoreFailure('ProcessException: Operation did not complete successfully because the file contains a virus or potentially unwanted software.'),
          contains('security software'));
      expect(explainCoreFailure(r'ProcessException: %1 is not a valid Win32 application. Command: C:\Program Files\Kumo\kumo-core.exe'),
          contains('x64 or ARM64'));
      expect(isUserSideCoreFailure('listen tcp 127.0.0.1:10808: bind: Only one usage of each socket address'), isTrue);
      expect(isUserSideCoreFailure('listen tcp 127.0.0.1:10808: bind: An attempt was made to access a socket in a way forbidden by its access permissions.'), isTrue);
      expect(isUserSideCoreFailure('WARN inbound/tun[tun-in]: open interface take too much time to finish!'), isTrue);
    });

    test('a core started from inside an archive is told apart from a missing one', () {
      const zipped = r'ProcessException: The system cannot find the file specified. Command: C:\Users\u\AppData\Local\Temp\Rar$EXa1\kumo-core.exe';
      expect(explainCoreFailure(zipped), contains('archive'));
      const missing = r'ProcessException: The system cannot find the file specified. Command: C:\Kumo\kumo-core.exe';
      expect(explainCoreFailure(missing), contains('missing'));
    });

    test('Linux: a /tmp that will not run programs, and a core that is not there', () {
      expect(explainCoreFailure('kumo: line 7: /tmp/.mount_kumoAB/kumo-core: Permission denied'), contains('/tmp'));
      expect(isUserSideCoreFailure('kumo: 7: /opt/kumo/kumo-core: not found'), isTrue);
    });

    test('Android: a revoked VPN permission, and a lost stack of the helper program is a bug to report', () {
      expect(isUserSideCoreFailure('start inbound/tun[tun-in]: configure tun interface: android: the application is not prepared or is revoked'), isTrue);
      expect(isUserSideCoreFailure('fatal error: unknown caller pc'), isFalse);
      expect(explainCoreFailure('fatal error: traceback did not unwind completely'), contains('crashed'));
    });

    test('a Reality server with no key or a wrong one is told in words and is no crash report', () {
      for (final raw in [
        'initialize outbound[0]: invalid public_key',
        'create service: initialize outbound[3]: invalid public_key',
        'Failed to start: main: failed to load config files: [x] > infra/conf: Failed to build REALITY config. > infra/conf: empty "password"',
      ]) {
        expect(explainCoreFailure(raw), startsWith('The link of this server has no valid Reality key'), reason: raw);
        expect(isUserSideCoreFailure(raw), isTrue, reason: raw);
        expect(isExpectedCoreFailure(raw), isTrue, reason: raw);
      }
    });

    test('a Reality key that is no base64, and what stands in the way of a tunnel', () {
      const key = 'FATAL create service: initialize outbound[0]: decode public_key: illegal base64 data at input byte 0';
      expect(explainCoreFailure(key), startsWith('The link of this server has no valid Reality key'));
      const stack = 'FATAL start service: post-start inbound/tun[tun-in]: starting tun stack: listen tcp4 172.19.0.1:0: listen: '
          'An attempt was made to access a socket in a way forbidden by its access permissions.';
      expect(explainCoreFailure(stack), contains('gVisor'));
      const routes = 'WARN inbound: close inbound/tun[tun-in] take too much time to finish!\n'
          'FATAL start service: post-start inbound/tun[tun-in]: starting TUN interface: set routes: add route 0: file exists';
      expect(explainCoreFailure(routes), startsWith('The routes of another tunnel'));
      const address = 'FATAL start service: start inbound/tun[tun-in]: configure tun interface: set ipv4 address: The object already exists.';
      expect(explainCoreFailure(address), startsWith('The tunnel could not take its address'));
      expect(isTunAdapterFailure(address), isTrue);
      for (final raw in [key, stack, routes, address]) {
        expect(isUserSideCoreFailure(raw), isTrue, reason: raw);
      }
    });

    test('of a long output the last words are kept', () {
      final out = StringBuffer();
      for (var i = 0; i < 400; i++) {
        keepLastWords(out, 'INFO line $i of the core, written while it starts\n');
      }
      keepLastWords(out, 'FATAL the reason');
      expect(out.toString(), endsWith('FATAL the reason'));
      expect(out.length, lessThan(9000));
      expect(out.toString(), isNot(contains('INFO line 0 of')));
    });

    test('a server the core refuses is explained but still reported', () {
      for (final raw in [
        'initialize outbound[3]: invalid ECH configs pem',
        'initialize outbound[0]: tcp_fast_open is not supported with anytls outbound',
        'decode config: outbounds[0].schema: json: unknown field "schema"',
      ]) {
        expect(explainCoreFailure(raw), startsWith('The core did not accept'), reason: raw);
        expect(isUserSideCoreFailure(raw), isFalse, reason: raw);
      }
    });

    test('words that no rule knows come back as they were', () {
      const raw = 'FATAL start service: something else entirely';
      expect(explainCoreFailure(raw), raw);
      expect(isUserSideCoreFailure(raw), isFalse);
    });

    test('the last words of a core that only lost connections are noise; a FATAL never is', () {
      expect(isCoreLogNoise('ERROR [606535037 617ms] dns: exchange failed for a.example. IN A: v2ray-http-upgrade: unexpected EOF'), isTrue);
      expect(isCoreLogNoise('ERROR connection: open connection to cp.cloudflare.com:80 using outbound/vless[proxy]: timeout'), isTrue);
      // Xray that was running and answering when it ended: its last lines are connections it took, not a reason.
      expect(
          isCoreLogNoise('2026/12/03 09:28:26.849903 [Warning] core: Xray 26.10.21 started\n'
              '2026/12/03 09:28:27.371656 from tcp:127.0.0.1:50000 accepted tcp:mcs.example.com:443 [socks-in >> proxy]'),
          isTrue);
      expect(isCoreLogNoise('Failed to start: app/proxyman/inbound: failed to listen TCP on 58148', starting: true), isFalse);
      expect(isCoreLogNoise('FATAL start service: boom'), isFalse);
      expect(isCoreLogNoise('panic: runtime error'), isFalse);
      // At the start, a plain ERROR line may be what stopped the core: only the lines about one connection are noise.
      expect(isCoreLogNoise('ERROR endpoint/wireguard[proxy]: unable to update bind: listen udp6 [::]:5000', starting: true), isFalse);
      expect(isCoreLogNoise('ERROR dns: exchange failed for a. IN A: timeout', starting: true), isTrue);
    });

    test('a Windows exit code says what it means', () {
      expect(windowsExitHint(-1073741515), contains('library')); // 0xC0000135
      expect(windowsExitHint(0xC000007B), contains('x64'));
      expect(windowsExitHint(1), isEmpty);
    });

    test('Windows older than 10 is told from 10', () {
      expect(windowsOlderThan10('"Windows 8.1" 6.3 (Build 9600)'), isTrue);
      expect(windowsOlderThan10('"Windows 7 Professional" 6.1 (Build 7601: Service Pack 1)'), isTrue);
      expect(windowsOlderThan10('"Windows 10 Pro" 10.0 (Build 19045)'), isFalse);
      expect(windowsOlderThan10('"Windows 11 Pro" 10.0 (Build 26300)'), isFalse);
      expect(windowsOlderThan10('Linux 6.1'), isFalse);
    });
  });

  group('the helper program that did not start', () {
    const wait = Duration(seconds: 8);
    test('what it wrote comes first, then what was seen', () {
      expect(helperStartMessage('boom', exited: true, exitCode: 1, port: 1080, waited: wait), 'xray failed to start: boom');
      final stopped = helperStartMessage('', exited: true, exitCode: 0xC0000135, port: 1080, waited: wait);
      expect(stopped, startsWith('xray failed to start:'));
      expect(stopped, contains('library'));
      final silent = helperStartMessage(' ', exited: false, port: 1080, waited: wait);
      expect(silent, contains('1080'));
      expect(silent, contains('8 s'));
    });
  });

  group('the tunnel on a Windows without IPv6', () {
    test('the failure is told by the core\'s words', () {
      expect(tunIpv6Failure('FATAL start service: start inbound/tun[tun-in]: configure tun interface: set ipv6 address: Element not found.'), isTrue);
      expect(tunIpv6Failure('listen tcp: bind: address already in use'), isFalse);
    });

    test('only the IPv6 addresses of the tunnel go; the rest stays', () {
      final cfg = <String, dynamic>{
        'inbounds': [
          {
            'type': 'tun',
            'address': ['172.19.0.1/30', 'fdfe:dcba:9876::1/126'],
            'route_address': ['0.0.0.0/1', '::/1'],
          },
          {'type': 'mixed', 'listen': '::1', 'address': 'keep'},
        ],
      };
      dropTunIpv6(cfg);
      final tun = (cfg['inbounds'] as List)[0] as Map;
      expect(tun['address'], ['172.19.0.1/30']);
      expect(tun['route_address'], ['0.0.0.0/1']);
      expect(((cfg['inbounds'] as List)[1] as Map)['address'], 'keep');
    });
  });

  group('the AppImage', () {
    test('is known by its variable or by the place its files are mounted', () {
      expect(runsFromAppImage('/opt/kumo/kumo-core', {}), isFalse);
      expect(runsFromAppImage('/opt/kumo/kumo-core', {'APPIMAGE': '/home/u/kumo.AppImage'}), isTrue);
      expect(runsFromAppImage('/tmp/.mount_kumoXYZ/usr/bin/kumo-core', {}), isTrue);
    });
  });

  group('what the core would refuse is put right before it gets there', () {
    test('a key of Reality written with padding or the plain base64 characters is made the URL kind', () {
      const good = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNO_-'; // 43 characters
      expect(good.length, 43);
      expect(realityKey(good), good);
      expect(realityKey(' $good= '), good);
      expect(realityKey('${good.replaceAll('_', '/').replaceAll('-', '+')}='), good);
      expect(realityKey('short'), 'short'); // not a key: left as it is, and badRealityKey says so
      expect(realityKey(null), '');
    });

    test('a link with a plain-base64 Reality key gives a key the core takes', () {
      const good = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNO_-';
      final plain = good.replaceAll('_', '/').replaceAll('-', '+');
      final server = parseLink('vless://id@h.example.com:443?security=reality&sni=a.com&pbk=${Uri.encodeComponent('$plain=')}&sid=ab&fp=chrome#r')!;
      expect(server.badRealityKey, isFalse);
      expect(((server.outbound['tls'] as Map)['reality'] as Map)['public_key'], good);
    });

    test('an ECH that is no base64 is left out; a good one and a name stay', () {
      final bad = _box('vless://id@h.example.com:443?security=tls&sni=a.com&ech=%21%21not-base64%21%21');
      expect((bad['tls'] as Map).containsKey('ech'), isFalse);
      final good = _box('vless://id@h.example.com:443?security=tls&sni=a.com&ech=AEX%2BDQA');
      expect((good['tls'] as Map)['ech'], isNotNull);
      final named = _box('vless://id@h.example.com:443?security=tls&sni=a.com&ech=cloudflare-ech.com%2Bhttps%3A%2F%2F1.1.1.1%2Fdns-query');
      expect((named['tls'] as Map)['ech'], {'enabled': true, 'query_server_name': 'cloudflare-ech.com'});
    });

    test('an outbound loses the keys the core knows nothing of and gets units on its times', () {
      final out = sanitizeOutbound({
        'type': 'anytls',
        'tag': 'a',
        r'$schema': 'x',
        'schema': 'y',
        'tcp_fast_open': true,
        'tcp_keep_alive': 300,
        'tcp_keep_alive_interval': '75',
        'connect_timeout': '5m',
      });
      expect(out.containsKey(r'$schema'), isFalse);
      expect(out.containsKey('schema'), isFalse);
      expect(out.containsKey('tcp_fast_open'), isFalse);
      expect(out['tcp_keep_alive'], '300s');
      expect(out['tcp_keep_alive_interval'], '75s');
      expect(out['connect_timeout'], '5m');
      // Another type keeps its fast open.
      expect(sanitizeOutbound({'type': 'vless', 'tcp_fast_open': true})['tcp_fast_open'], isTrue);
    });
  });
}
