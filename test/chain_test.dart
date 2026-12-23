import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/core/chain.dart';
import 'package:kumo/core/latency_tester.dart' show delayConfigForTest;
import 'package:kumo/core/proxy_config.dart';
import 'package:kumo/core/singbox_config.dart';
import 'package:kumo/core/sub_formats.dart' show extractSubscriptionLinks;

ProxyConfig _vless(String host, [String name = 'n']) =>
    parseLink('vless://11111111-2222-3333-4444-555555555555@$host:443?security=tls&sni=$host&type=ws&path=%2F#$name')!;

ProxyConfig? _lookup(String hop) => hop == chainWarp ? null : parseLink(hop);

void main() {
  test('a hop of one way of WARP carries the name of its server', () {
    final hop = warpWayHop('WARP · MASQUE h2');
    expect(isWarpHop(hop), isTrue);
    expect(isWarpHop(chainWarp), isTrue);
    expect(isWarpHop('vless://x@h:443'), isFalse);
    expect(warpHopName(hop), 'WARP · MASQUE h2');
    expect(warpHopName(chainWarp), 'WARP');
  });

  test('a hop of one place of the Firefox VPN carries the name of its server, not its pass', () {
    final hop = mozillaPlaceHop('Germany · Frankfurt');
    expect(isMozillaHop(hop), isTrue);
    expect(isWarpHop(hop), isFalse);
    expect(isMozillaHop(chainWarp), isFalse);
    expect(isMozillaHop('mozilla://h:443?pass=x#Germany'), isFalse);
    expect(mozillaHopName(hop), 'Germany · Frankfurt');
  });

  group('resolving', () {
    test('the nearest place that says something wins, for each side on its own', () {
      final book = ChainBook()
        ..global = const ChainRule(before: ['g'], after: ['ga'])
        ..setGroup('sub', const ChainRule(before: ['s']))
        ..setConfig('link', const ChainRule(after: []));
      final p = book.resolve(group: 'sub', config: 'link');
      expect(p.before, ['s']);
      expect(p.beforeFrom, ChainSource.group);
      expect(p.after, isEmpty);
      expect(p.afterFrom, ChainSource.config);
      final other = book.resolve(group: 'other', config: 'x');
      expect(other.before, ['g']);
      expect(other.beforeFrom, ChainSource.global);
      expect(other.after, ['ga']);
    });

    test('an empty list says "no hops" and stops the inheriting', () {
      final book = ChainBook()
        ..global = const ChainRule(before: ['g'])
        ..setGroup('sub', const ChainRule(before: []));
      expect(book.resolve(group: 'sub').before, isEmpty);
      expect(book.resolve(group: 'sub').beforeFrom, ChainSource.group);
      expect(book.resolve().before, ['g']);
    });

    test('a rule that says nothing is not kept', () {
      final book = ChainBook()
        ..setGroup('a', const ChainRule(before: ['x']))
        ..setGroup('a', const ChainRule());
      expect(book.isEmpty, isTrue);
    });

    test('nothing set resolves to no chain', () {
      expect(ChainBook().resolve(group: 'a', config: 'b').isEmpty, isTrue);
    });
  });

  group('saving', () {
    test('what is written is read back', () {
      final book = ChainBook()
        ..global = const ChainRule(before: ['a'])
        ..setGroup('sub', const ChainRule(after: [chainWarp]))
        ..setConfig('vless://x', const ChainRule(before: [], after: ['b', 'c']));
      final again = ChainBook()..load(jsonDecode(jsonEncode(book.toJson())));
      expect(again.global, book.global);
      expect(again.groups['sub'], book.groups['sub']);
      expect(again.configs['vless://x'], book.configs['vless://x']);
      expect(again.configs['vless://x']!.before, isEmpty);
    });

    test('junk is read as no chain', () {
      final book = ChainBook()..load('nonsense');
      expect(book.isEmpty, isTrue);
      book.load({
        'global': 5,
        'groups': {'a': 'x', 'b': {'before': 'x', 'after': [1, '', 'ok']}},
      });
      expect(book.global.isEmpty, isTrue);
      expect(book.groups.keys, ['b']);
      expect(book.groups['b']!.after, ['ok']);
      expect(book.groups['b']!.before, isNull);
    });

    test('the rule of a server goes with it when its link is edited', () {
      final book = ChainBook()..setConfig('old', const ChainRule(before: ['a']));
      book.moveConfig('old', 'new');
      expect(book.configs.keys, ['new']);
      expect(book.configs['new']!.before, ['a']);
    });
  });

  group('checking', () {
    final server = _vless('server.example.com');
    final a = _vless('a.example.com', 'A');
    final b = _vless('b.example.com', 'B');

    ChainPlan plan(List<String> before, List<String> after, {bool xray = false, ChainSource from = ChainSource.config}) =>
        planChain(server, ChainPath(before, after, from, from), lookup: _lookup, xray: xray);

    test('a good chain is read into its servers', () {
      final p = plan([a.link], [b.link]);
      expect(p.blocked, isFalse);
      expect(p.entry.single.link, a.link);
      expect(p.exit.single.link, b.link);
    });

    test('no chain is no plan', () {
      expect(plan([], []).isEmpty, isTrue);
    });

    test('too many servers are refused', () {
      final p = plan([a.link, b.link], [_vless('c.example.com').link]);
      expect(p.issues.map((i) => i.problem), contains(ChainProblem.tooLong));
      expect(p.blocked, isTrue);
    });

    test('a hop that is the server, or is there twice, is a loop', () {
      expect(plan([server.link], []).issues.single.problem, ChainProblem.loop);
      expect(plan([a.link], [a.link]).issues.single.problem, ChainProblem.loop);
    });

    test('a hop that cannot be read is refused (and is not left out)', () {
      final p = plan(['not a link'], []);
      expect(p.issues.single.problem, ChainProblem.unreadable);
      expect(p.blocked, isTrue);
      expect(plan([chainWarp], []).issues.single.problem, ChainProblem.unreadable);
    });

    test('the same chain with the WARP hop read by the lookup', () {
      final warp = _vless('warp.example.com', 'WARP');
      final p = planChain(server, ChainPath([], [chainWarp], ChainSource.group, ChainSource.group),
          lookup: (h) => h == chainWarp ? warp : null, xray: false);
      expect(p.blocked, isFalse);
      expect(p.exit.single.link, warp.link);
    });

    test('a DNS tunnel: no hops before it, only a chain set for it is an error', () {
      final alone = ProxyConfig(
          link: 'dnstt://h:1', protocol: 'dnstt', name: 'd', host: 'h', port: 1, outbound: const {}, xrayOutbound: const {
        '_kumoDns': {'mode': 'dnstt'},
      });
      final inherited = planChain(alone, ChainPath([a.link], const [], ChainSource.global, ChainSource.none),
          lookup: _lookup, xray: false);
      expect(inherited.blocked, isFalse);
      expect(inherited.isEmpty, isTrue);
      expect(inherited.helperAt, 0);
      final own = planChain(alone, ChainPath([a.link], const [], ChainSource.config, ChainSource.none),
          lookup: _lookup, xray: false);
      expect(own.issues.single.problem, ChainProblem.aloneEntry);
    });

    test("Mozilla's proxy goes out through the hops before it, and the ones after it go over it", () {
      final moz = ProxyConfig(
          link: 'mozilla://h:1', protocol: 'mozilla', name: 'm', host: 'h', port: 1, outbound: const {}, xrayOutbound: const {});
      final p = planChain(moz, ChainPath([a.link], [b.link], ChainSource.global, ChainSource.config),
          lookup: _lookup, xray: true);
      expect(p.blocked, isFalse);
      expect(p.entry.single.link, a.link);
      expect(p.exit.single.link, b.link);
      expect(p.helperAt, 1);
      expect(p.helperUpstream, isTrue);
      expect(p.helperHop, isFalse);
      // In a group the program is given no way out: the hops before it are left to the others, as before.
      final g = planChain(moz, ChainPath([a.link], const [], ChainSource.global, ChainSource.none),
          lookup: _lookup, xray: false, group: true);
      expect(g.entry, isEmpty);
    });

    test('a server carried by a program of its own can leave through hops that sing-box carries', () {
      final alone = ProxyConfig(
          link: 'tunnel://h:1', protocol: 'dns', name: 'd', host: 'h', port: 1, outbound: const {}, xrayOutbound: const {'_kumoDns': {}});
      final p = planChain(alone, ChainPath([a.link], [b.link], ChainSource.global, ChainSource.config),
          lookup: _lookup, xray: true);
      expect(p.blocked, isFalse);
      expect(p.entry, isEmpty);
      expect(p.exit.single.link, b.link);
    });

    group('a hop that a program of its own carries', () {
      final moz = ProxyConfig(
          link: 'mozilla://h:1', protocol: 'mozilla', name: 'm', host: 'h', port: 1, outbound: const {}, xrayOutbound: const {});
      final dns = ProxyConfig(
          link: 'dnstt://h:2', protocol: 'dnstt', name: 'd', host: 'h', port: 2, outbound: const {}, xrayOutbound: const {
        '_kumoDns': {'mode': 'dnstt'},
      });
      final ssh = ProxyConfig(
          link: 'ssh://h:22', protocol: 'ssh', name: 's', host: 'h', port: 22, outbound: const {}, xrayOutbound: const {
        '_kumoDns': {'mode': 'ssh'},
      });
      ProxyConfig? look(String h) => {moz.link: moz, dns.link: dns, ssh.link: ssh}[h] ?? _lookup(h);

      test('can be the way out, after the server', () {
        final p = planChain(server, ChainPath([a.link], [moz.link], ChainSource.config, ChainSource.config),
            lookup: look, xray: false);
        expect(p.blocked, isFalse);
        expect(p.helperAt, 2);
        expect(p.helperHop, isTrue);
        expect(p.path(server).map((c) => c.link), [a.link, server.link, moz.link]);
      });

      test('moves a server that sing-box can carry off Xray', () {
        final p = planChain(server, ChainPath(const [], [ssh.link], ChainSource.config, ChainSource.config),
            lookup: look, xray: true);
        expect(p.blocked, isFalse);
        expect(p.helperAt, 1);
      });

      test('a DNS tunnel only as the first of the path', () {
        final first = planChain(server, ChainPath([dns.link], const [], ChainSource.config, ChainSource.config),
            lookup: look, xray: false);
        expect(first.blocked, isFalse);
        expect(first.helperAt, 0);
        expect(first.helperUpstream, isFalse);
        final later = planChain(server, ChainPath([a.link, dns.link], const [], ChainSource.config, ChainSource.config),
            lookup: look, xray: false);
        expect(later.issues.single.problem, ChainProblem.leadOnly);
        final out = planChain(server, ChainPath(const [], [dns.link], ChainSource.config, ChainSource.config),
            lookup: look, xray: false);
        expect(out.issues.single.problem, ChainProblem.leadOnly);
      });

      test('only one of them in a path, and none in a group', () {
        final two = planChain(server, ChainPath([dns.link], [moz.link], ChainSource.config, ChainSource.config),
            lookup: look, xray: false);
        expect(two.issues.single.problem, ChainProblem.twoPrograms);
        final g = planChain(server, ChainPath(const [], [moz.link], ChainSource.config, ChainSource.config),
            lookup: look, xray: false, group: true);
        expect(g.issues.single.problem, ChainProblem.cannotChain);
      });
    });

    group('OpenVPN on the phone', () {
      ProxyConfig ovpn(String proto) => parseLink(extractSubscriptionLinks('client\ndev tun\nproto $proto\n'
              'remote vpn.example.com 443\nauth-user-pass\ncipher AES-256-GCM\n'
              '<ca>\n-----BEGIN CERTIFICATE-----\nMIIBfake\n-----END CERTIFICATE-----\n</ca>\n')
          .single)!;
      final tcp = ovpn('tcp');
      final udp = ovpn('udp');
      final moz = ProxyConfig(
          link: 'mozilla://h:1', protocol: 'mozilla', name: 'm', host: 'h', port: 1, outbound: const {}, xrayOutbound: const {
        '_kumoDns': {'mode': 'mozilla'},
      });
      ProxyConfig? look(String h) => h == moz.link ? moz : _lookup(h);
      ChainPlan phone(ProxyConfig s, List<String> before, [List<String> after = const []]) =>
          planChain(s, ChainPath(before, after, ChainSource.config, ChainSource.config),
              lookup: look, xray: false, ovpnBeside: true);
      Map<String, dynamic> out(Map<String, dynamic> json, String tag) =>
          (json['outbounds'] as List).cast<Map<String, dynamic>>().firstWhere((o) => o['tag'] == tag);

      test('the servers before it, when Xray carries them, run beside its own service', () {
        expect(chainable(tcp), isTrue);
        final p = phone(udp, [a.link, b.link]);
        expect(p.blocked, isFalse);
        expect(p.entry.map((c) => c.link), [a.link, b.link]);
        expect(p.helperUpstream, isTrue);
        expect(ovpnServiceCarries(p.entry), isTrue);
        final json = jsonDecode(ovpnUpstreamConfig(p.entry, 31000, auth: (user: 'u', pass: 'p'))) as Map<String, dynamic>;
        expect(json['inbounds'][0]['port'], 31000);
        expect(out(json, 'proxy')['streamSettings']['sockopt']['dialerProxy'], 'hop0');
      });

      test('a server only Xray carries (WARP over MASQUE) can be before it, when nothing is after it', () {
        final masque = ProxyConfig(link: 'masque://m', protocol: 'masque', name: 'mq', host: 'm', port: 443, outbound: const {},
            xrayOutbound: const {'protocol': 'masque'});
        ProxyConfig? look2(String h) => h == masque.link ? masque : look(h);
        ChainPlan plan(List<String> before, [List<String> after = const []]) =>
            planChain(udp, ChainPath(before, after, ChainSource.group, ChainSource.config),
                lookup: look2, xray: false, ovpnBeside: true);
        expect(plan([masque.link]).blocked, isFalse);
        expect(plan([masque.link], [b.link]).issues.single.problem, ChainProblem.otherCore);
        // In the proxy mode (no tunnel of the phone, so not OpenVPN's own service): an Xray of its own before OpenVPN the helper.
        final proxy = planChain(udp, ChainPath([masque.link], const [], ChainSource.group, ChainSource.config),
            lookup: look2, xray: false, manyHelpers: true, ovpnHelpers: true);
        expect(proxy.blocked, isFalse);
        expect(proxy.leadAt, 0);
        expect(proxy.helperAt, 1);
        expect(proxy.leadUpstream, isFalse);
      });
      test('two programs on the phone: a server only Xray carries, or one of kumo-dns, before it with servers after it', () {
        final masque = ProxyConfig(link: 'masque://m', protocol: 'masque', name: 'mq', host: 'm', port: 443, outbound: const {},
            xrayOutbound: const {'protocol': 'masque'});
        ProxyConfig? look2(String h) => h == masque.link ? masque : look(h);
        ChainPlan plan(ProxyConfig s, List<String> before, [List<String> after = const []]) =>
            planChain(s, ChainPath(before, after, ChainSource.config, ChainSource.config),
                lookup: look2, xray: false, ovpnBeside: true, manyHelpers: true, ovpnHelpers: true);
        final p = plan(udp, [masque.link], [b.link]);
        expect(p.blocked, isFalse);
        expect(p.leadAt, 0);
        expect(p.helperAt, 1);
        // (Three servers at most in a path: two besides the server.)
        final q = plan(tcp, [a.link, moz.link]);
        expect(q.blocked, isFalse);
        expect(q.leadAt, 1);
        expect(q.leadUpstream, isTrue);
        final three = plan(tcp, [moz.link, masque.link]);
        expect(three.blocked, isFalse);
        expect(three.leads, [0, 1]);
        expect(three.helperAt, 2);
        // Two OpenVPN: one for each helper.
        final other = ovpn('tcp');
        ProxyConfig? look3(String h) => h == 'ovpn-other' ? other : look2(h);
        final two = planChain(udp, ChainPath(const ['ovpn-other'], [b.link], ChainSource.config, ChainSource.config),
            lookup: look3, xray: false, ovpnBeside: true, manyHelpers: true, ovpnHelpers: true);
        expect(two.blocked, isFalse);
        expect(two.leadAt, 0);
        final json = jsonDecode(buildSingBoxConfig([udp],
            xrayPort: 31000,
            xrayAuth: (user: 'u', pass: 'p'),
            chains: [q],
            upstream: (port: 32000, auth: (user: 'x', pass: 'y')),
            leadPorts: [33000],
            leadAuths: [(user: 'l', pass: 'k')],
            leadUpstreams: [(port: 34000, auth: (user: 'm', pass: 'n'))])) as Map<String, dynamic>;
        expect(out(json, 'helper-up')['server_port'], 33000);
        expect(out(json, 'lead0-up')['server'], a.host);
        expect((json['inbounds'] as List).map((i) => i['tag']), containsAll(['lead0-up-in', 'helper-up-in']));
        final x = jsonDecode(buildXrayConfig(masque, 33000, auth: (user: 'l', pass: 'k'), upstream: (port: 34000, auth: (user: 'm', pass: 'n'))))
            as Map<String, dynamic>;
        expect(out(x, 'proxy')['streamSettings']['sockopt']['dialerProxy'], 'up');
        expect(out(x, 'up')['settings'], {'address': '127.0.0.1', 'port': 34000, 'user': 'm', 'pass': 'n'});
      });
      test('one server of kumo-dns before it, alone, and only over TCP', () {
        final p = phone(tcp, [moz.link]);
        expect(p.blocked, isFalse);
        expect(ovpnServiceCarries(p.entry), isTrue);
        expect(jsonDecode(ovpnUpstreamConfig(p.entry, 31000, auth: (user: 'u', pass: 'p')))['listen'], '127.0.0.1:31000');
        expect(phone(udp, [moz.link]).issues.single.problem, ChainProblem.udpHop);
        expect(phone(tcp, [moz.link, a.link]).issues.single.problem, ChainProblem.twoPrograms);
      });

      test('with servers after it, the core carries them over the port of its tunnel', () {
        final p = phone(tcp, const [], [b.link]);
        expect(p.blocked, isFalse);
        expect(p.helperAt, 0);
        final helper = jsonDecode(ovpnHelperConfig(tcp, 31000, auth: (user: 'u', pass: 'p'))) as Map<String, dynamic>;
        expect(helper['mode'], 'openvpn');
        expect(helper['listen'], '127.0.0.1:31000');
        expect(helper['kumo_ovpn']['config'], contains('remote vpn.example.com 443'));
        expect(helper['kumo_ovpn'], isNot(contains('socks')));
        final json = jsonDecode(buildSingBoxConfig([tcp], xrayPort: 31000, xrayAuth: (user: 'u', pass: 'p'), chains: [p]))
            as Map<String, dynamic>;
        expect(out(json, 'proxy-h')['type'], 'socks');
        expect(out(json, 'proxy-h')['server_port'], 31000);
        expect(out(json, 'proxy')['detour'], 'proxy-h');
      });

      test('as a hop, or with servers before it that Xray cannot carry, it goes through the core', () {
        final mid = phone(a, const [], [tcp.link]);
        expect(mid.blocked, isFalse);
        expect(mid.helperHop, isTrue);
        final p = phone(tcp, [a.link], [b.link]);
        expect(p.blocked, isFalse);
        final helper = jsonDecode(ovpnHelperConfig(tcp, 31000,
            auth: (user: 'u', pass: 'p'), upstream: (port: 32000, auth: (user: 'x', pass: 'y')))) as Map<String, dynamic>;
        expect(helper['kumo_ovpn']['socks'], {'port': 32000, 'user': 'x', 'pass': 'y'});
        expect(ovpnServiceCarries([moz, a]), isFalse);
      });
    });
    test('a group shares one program in the servers before its servers, and dials each over it', () {
      final moz = ProxyConfig(
          link: 'mozilla://h:1', protocol: 'mozilla', name: 'm', host: 'h', port: 1, outbound: const {}, xrayOutbound: const {
        '_kumoDns': {'mode': 'mozilla'},
      });
      final s1 = _vless('s1.example.com', 'S1');
      final s2 = _vless('s2.example.com', 'S2');
      ProxyConfig? look(String h) => h == moz.link ? moz : _lookup(h);
      ChainPlan plan(ProxyConfig s, ChainSource from) =>
          planChain(s, ChainPath([moz.link], const [], from, ChainSource.none), lookup: look, xray: false, group: true);
      expect(plan(s1, ChainSource.config).issues.single.problem, ChainProblem.cannotChain);
      final p1 = plan(s1, ChainSource.group);
      final p2 = plan(s2, ChainSource.group);
      expect(p1.blocked, isFalse);
      expect(p1.helperAt, 0);
      final json = jsonDecode(buildSingBoxConfig([s1, s2], xrayPort: 31000, xrayAuth: (user: 'u', pass: 'p'), chains: [p1, p2]))
          as Map<String, dynamic>;
      final outs = (json['outbounds'] as List).cast<Map<String, dynamic>>();
      expect(outs.firstWhere((o) => o['tag'] == 'group-h')['server_port'], 31000);
      expect(outs.firstWhere((o) => o['tag'] == 'server-0')['detour'], 'group-h');
      expect(outs.firstWhere((o) => o['tag'] == 'server-1')['detour'], 'group-h');
    });
    final noisy = ProxyConfig(
        link: 'wg://noisy',
        protocol: 'wireguard',
        name: 'noisy',
        host: 'h',
        port: 1,
        outbound: const {},
        xrayOutbound: const {
          'protocol': 'wireguard',
          '_noise': [
            {'type': 'rand'}
          ],
        });

    test('a server with noise is first in the path: hops after it are fine, hops before it are not', () {
      final after = planChain(noisy, ChainPath(const [], [a.link], ChainSource.group, ChainSource.group),
          lookup: _lookup, xray: true);
      expect(after.blocked, isFalse);
      expect(after.exit.single.link, a.link);
      final before = planChain(noisy, ChainPath([a.link], const [], ChainSource.group, ChainSource.group),
          lookup: _lookup, xray: true);
      expect(before.issues.single.problem, ChainProblem.noiseEntry);
    });

    test('a hop that sends noise cannot be a hop', () {
      final p = planChain(server, ChainPath(const [], [noisy.link], ChainSource.group, ChainSource.group),
          lookup: (h) => h == noisy.link ? noisy : null, xray: true);
      expect(p.issues.single.problem, ChainProblem.noiseHop);
    });
  });

  group('sing-box', () {
    Map<String, dynamic> byTag(Map<String, dynamic> config, String tag) =>
        (config['outbounds'] as List).cast<Map<String, dynamic>>().firstWhere((o) => o['tag'] == tag);

    test('a chain is dialled one through the next, and the last one is the proxy', () {
      final s = _vless('server.example.com');
      final a = _vless('a.example.com', 'A');
      final b = _vless('b.example.com', 'B');
      final json = jsonDecode(buildSingBoxConfig([s], chains: [ChainPlan(entry: [a], exit: [b])])) as Map<String, dynamic>;
      final first = byTag(json, 'proxy-c0');
      final middle = byTag(json, 'proxy-c1');
      final last = byTag(json, 'proxy');
      expect(first['server'], 'a.example.com');
      expect(first.containsKey('detour'), isFalse);
      expect(middle['server'], 'server.example.com');
      expect(middle['detour'], 'proxy-c0');
      expect(last['server'], 'b.example.com');
      expect(last['detour'], 'proxy-c1');
    });

    test('the servers after one that a program of its own carries are dialled over its port', () {
      final s = _vless('server.example.com');
      final b = _vless('b.example.com', 'B');
      final json = jsonDecode(buildSingBoxConfig([s], ovpnInterface: 'tun9', chains: [ChainPlan(exit: [b])]))
          as Map<String, dynamic>;
      final base = byTag(json, 'proxy-c0');
      expect(base['type'], 'direct');
      expect(base['bind_interface'], 'tun9');
      final last = byTag(json, 'proxy');
      expect(last['server'], 'b.example.com');
      expect(last['detour'], 'proxy-c0');
    });

    test('a program of its own as the way out goes through the servers before it, over an inbound of the core', () {
      final s = _vless('server.example.com');
      final a = _vless('a.example.com', 'A');
      final moz = ProxyConfig(
          link: 'mozilla://h:1', protocol: 'mozilla', name: 'm', host: 'h', port: 1, outbound: const {}, xrayOutbound: const {});
      final json = jsonDecode(buildSingBoxConfig([s],
          xrayPort: 40001,
          chains: [ChainPlan(entry: [a], exit: [moz], helperAt: 2)],
          upstream: (port: 40002, auth: (user: 'u', pass: 'p')))) as Map<String, dynamic>;
      expect(byTag(json, 'helper-up-c0')['server'], 'a.example.com');
      expect(byTag(json, 'helper-up-c0').containsKey('detour'), isFalse);
      expect(byTag(json, 'helper-up')['server'], 'server.example.com');
      expect(byTag(json, 'helper-up')['detour'], 'helper-up-c0');
      final proxy = byTag(json, 'proxy');
      expect(proxy['type'], 'socks');
      expect(proxy['server_port'], 40001);
      final inbound = (json['inbounds'] as List).cast<Map<String, dynamic>>().firstWhere((i) => i['tag'] == 'helper-up-in');
      expect(inbound['listen_port'], 40002);
      expect(inbound['users'], [
        {'username': 'u', 'password': 'p'},
      ]);
      final first = ((json['route'] as Map)['rules'] as List).first as Map;
      expect(first['inbound'], ['helper-up-in']);
      expect(first['outbound'], 'helper-up');
    });

    test('a DNS tunnel first: the server and the rest are dialled over its port', () {
      final s = _vless('server.example.com');
      final b = _vless('b.example.com', 'B');
      final dns = ProxyConfig(link: 'dnstt://h:2', protocol: 'dnstt', name: 'd', host: 'h', port: 2, outbound: const {}, xrayOutbound: const {
        '_kumoDns': {'mode': 'dnstt'},
      });
      final json = jsonDecode(buildSingBoxConfig([s], xrayPort: 40001, chains: [ChainPlan(entry: [dns], exit: [b], helperAt: 0)]))
          as Map<String, dynamic>;
      expect(byTag(json, 'proxy-h')['type'], 'socks');
      expect(byTag(json, 'proxy-c1')['server'], 'server.example.com');
      expect(byTag(json, 'proxy-c1')['detour'], 'proxy-h');
      expect(byTag(json, 'proxy')['server'], 'b.example.com');
      expect(byTag(json, 'proxy')['detour'], 'proxy-c1');
      expect((json['inbounds'] as List).any((i) => (i as Map)['tag'] == 'helper-up-in'), isFalse);
    });

    test('the throw-away core of a delay test dials the layers one through the next, the chain after the server', () {
      final s = _vless('server.example.com');
      final a = _vless('a.example.com', 'A');
      final b = _vless('b.example.com', 'B');
      // The order of dialling reversed: what the traffic leaves by first (b), the server, then what it enters by (a).
      final json = jsonDecode(delayConfigForTest([b.outbound, s.outbound, a.outbound])) as Map<String, dynamic>;
      final proxy = byTag(json, 'proxy');
      expect(proxy['server'], 'b.example.com');
      expect(proxy['detour'], 'proxy-l1');
      expect(byTag(json, 'proxy-l1')['server'], 'server.example.com');
      expect(byTag(json, 'proxy-l1')['detour'], 'proxy-l2');
      expect(byTag(json, 'proxy-l2')['server'], 'a.example.com');
      expect(byTag(json, 'proxy-l2').containsKey('detour'), isFalse);
    });

    test('no chain leaves the server as it was', () {
      final s = _vless('server.example.com');
      final json = jsonDecode(buildSingBoxConfig([s])) as Map<String, dynamic>;
      expect(byTag(json, 'proxy')['server'], 'server.example.com');
      expect(byTag(json, 'proxy').containsKey('detour'), isFalse);
    });

    test('in a group each server has its own chain, and one whose chain cannot be made stays out', () {
      final s0 = _vless('s0.example.com');
      final s1 = _vless('s1.example.com');
      final s2 = _vless('s2.example.com');
      final a = _vless('a.example.com', 'A');
      final json = jsonDecode(buildSingBoxConfig([
        s0,
        s1,
        s2
      ], chains: [
        ChainPlan(entry: [a]),
        ChainPlan.none,
        const ChainPlan(issues: [ChainIssue(ChainProblem.loop)]),
      ])) as Map<String, dynamic>;
      final group = byTag(json, 'proxy');
      expect(group['type'], 'urltest');
      expect(group['outbounds'], ['server-0', 'server-1']);
      expect(byTag(json, 'server-0')['detour'], 'server-0-c0');
      expect(byTag(json, 'server-0-c0')['server'], 'a.example.com');
      expect(byTag(json, 'server-1').containsKey('detour'), isFalse);
    });
  });

  group('Xray', () {
    Map<String, dynamic> byTag(Map<String, dynamic> config, String tag) =>
        (config['outbounds'] as List).cast<Map<String, dynamic>>().firstWhere((o) => o['tag'] == tag);
    String? dialer(Map<String, dynamic> o) =>
        ((o['streamSettings'] as Map?)?['sockopt'] as Map?)?['dialerProxy'] as String?;

    test('each server dials through the one before it, and the last is the first outbound as proxy', () {
      final s = _vless('server.example.com');
      final a = _vless('a.example.com', 'A');
      final b = _vless('b.example.com', 'B');
      final json = jsonDecode(buildXrayConfig(s, 34567, chain: ChainPlan(entry: [a], exit: [b]))) as Map<String, dynamic>;
      final outbounds = (json['outbounds'] as List).cast<Map<String, dynamic>>();
      expect(outbounds.first['tag'], 'proxy');
      expect(dialer(byTag(json, 'hop0')), isNull);
      expect(dialer(byTag(json, 'hop1')), 'hop0');
      expect(dialer(byTag(json, 'proxy')), 'hop1');
      final proxyHost = (byTag(json, 'proxy')['settings'] as Map)['address'];
      expect(proxyHost, 'b.example.com');
    });

    test('a server with a tunnel under it (Warp-in-Warp) puts the outer tunnel in the chain too', () {
      final s = ProxyConfig(
          link: 'wg://double',
          protocol: 'wireguard',
          name: 'double',
          host: 'h',
          port: 1,
          outbound: const {},
          xrayOutbound: const {
            'protocol': 'wireguard',
            'settings': {'peers': []},
            '_via': {'protocol': 'masque', 'settings': {}},
          });
      final b = _vless('b.example.com', 'B');
      final json = jsonDecode(buildXrayConfig(s, 34567, chain: ChainPlan(exit: [b]))) as Map<String, dynamic>;
      expect(byTag(json, 'hop0')['protocol'], 'masque');
      expect(dialer(byTag(json, 'hop0')), isNull);
      expect(byTag(json, 'hop1')['protocol'], 'wireguard');
      expect(dialer(byTag(json, 'hop1')), 'hop0');
      expect(dialer(byTag(json, 'proxy')), 'hop1');
      expect(jsonEncode(json).contains('_via'), isFalse);
    });

    test('no chain is the same outbound as before', () {
      final s = _vless('server.example.com');
      final json = jsonDecode(buildXrayConfig(s, 34567)) as Map<String, dynamic>;
      expect((json['outbounds'] as List).first['tag'], 'proxy');
      expect(dialer(byTag(json, 'proxy')), isNull);
    });
  });
}
