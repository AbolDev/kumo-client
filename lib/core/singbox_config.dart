import 'dart:convert';

import 'awg.dart';
import 'chain.dart';
import 'net_options.dart';
import 'ovpn/ovpn_runner.dart' show withLogin;
import 'proxy_config.dart';
import 'routing_rules.dart';
import 'rule_services.dart';
import 'provider_routing.dart';
import 'ad_lists.dart';

/// Merges [extra] (a JSON object the user typed) into [target], map by map; lists and values from
/// [extra] replace the ones in [target].
Map<String, dynamic> mergeJson(Map<String, dynamic> target, Map<String, dynamic> extra) {
  final out = {...target};
  extra.forEach((key, value) {
    final current = out[key];
    out[key] = current is Map<String, dynamic> && value is Map<String, dynamic>
        ? mergeJson(current, value)
        : value;
  });
  return out;
}

/// The JSON object in [text], or null when it is empty or not a JSON object.
Map<String, dynamic>? parseExtraJson(String text) {
  final t = text.trim();
  if (t.isEmpty) return null;
  try {
    final v = jsonDecode(t);
    return v is Map<String, dynamic> ? v : null;
  } catch (_) {
    return null;
  }
}

/// The key in an Xray outbound of the app's own making that holds the outbound it is dialled through (the
/// outer tunnel of Warp-in-Warp); [buildXrayConfig] turns it into a second outbound and a `dialerProxy`.
const xrayViaKey = '_via';

/// The user name and password of the local SOCKS port that sing-box reaches Xray through.
typedef XrayAuth = ({String user, String pass});

/// A SOCKS5 port of the core on 127.0.0.1 that a program of its own (kumo-dns, kumo-awg, OpenVPN) is told to dial through, with
/// its login: it leads to the servers before that program in a chain.
typedef HelperUpstream = ({int port, XrayAuth auth});

/// Builds the Xray configuration for one server: a local SOCKS inbound on 127.0.0.1:[port] that
/// forwards everything to it. sing-box connects to that port.
///
/// With a [chain], the servers of its `entry` are what [server] is dialled through (one through the other, the first one
/// dials the network) and the servers of its `exit` are dialled through [server]; the last one of all is the outbound
/// that the traffic goes to. (Each of them is an outbound of Xray with a `dialerProxy` to the one before it.)
String buildXrayConfig(ProxyConfig server, int port,
    {String logLevel = 'error', NetOptions? options, XrayAuth? auth, ChainPlan chain = ChainPlan.none, HelperUpstream? upstream}) {
  assert(server.canXray);
  // A server of AmneziaWG on a computer: the helper is kumo-awg, sing-box with the endpoint, so its configuration is one of
  // sing-box (a SOCKS inbound and the endpoint). With [upstream] (the servers before it in a chain) it dials through that port.
  if (server.isAmnezia) return _awgHelperConfig([server], port, logLevel: logLevel, auth: auth, upstream: upstream);
  // A DNS tunnel (or SSH over a transport of its own): kumo-dns, a SOCKS5 port with the same login.
  if (server.isDnsTunnel) {
    return dnsTunnelHelperConfig(server, port,
        user: auth?.user,
        pass: auth?.pass,
        upstream: upstream == null ? null : (addr: '127.0.0.1:${upstream.port}', user: upstream.auth.user, pass: upstream.auth.pass));
  }
  final o = options ?? NetOptions();
  final outbound =
      jsonDecode(jsonEncode(server.xrayOutbound!)) as Map<String, dynamic>;
  // Two tunnels, one in the other (Warp-in-Warp over MASQUE or noise): the server is dialled through the
  // outbound under `_via`, which is the one that faces the network and so takes the options below.
  final viaRaw = outbound.remove(xrayViaKey);
  final via = viaRaw is Map<String, dynamic> ? viaRaw : null;
  final facing = via ?? outbound;
  final inbounds = <Map<String, dynamic>>[
    {
      'tag': 'socks-in',
      'listen': '127.0.0.1',
      'port': port,
      'protocol': 'socks',
      // With a login, other programs on this computer cannot use Xray's local port.
      'settings': auth == null
          ? {'auth': 'noauth', 'udp': true}
          : {
              'auth': 'password',
              'accounts': [
                {'user': auth.user, 'pass': auth.pass},
              ],
              'udp': true,
            },
    },
  ];
  final outbounds = <Map<String, dynamic>>[];
  final rules = <Map<String, dynamic>>[];
  final settings = facing['settings'] is Map<String, dynamic>
      ? facing['settings'] as Map<String, dynamic>
      : <String, dynamic>{};
  final stream = facing['streamSettings'] is Map<String, dynamic>
      ? facing['streamSettings'] as Map<String, dynamic>
      : null;
  final security = '${stream?['security'] ?? 'none'}';

  // The options of Settings that apply to Xray too.
  if (stream != null) {
    final tls = stream['tlsSettings'];
    // A MASQUE server that has its own fingerprint (picked on the WARP page) keeps it.
    if (tls is Map<String, dynamic> &&
        o.fingerprint.isNotEmpty &&
        !(stream['network'] == 'masque' && tls.containsKey('fingerprint'))) {
      tls['fingerprint'] = o.fingerprint;
    }
    final reality = stream['realitySettings'];
    if (reality is Map<String, dynamic> && o.fingerprint.isNotEmpty) {
      reality['fingerprint'] = o.fingerprint;
    }
    final sockopt = <String, dynamic>{
      if (o.tcpFastOpen) 'tcpFastOpen': true,
      if (o.tcpMultiPath) 'tcpMptcp': true,
    };
    if (sockopt.isNotEmpty) {
      stream['sockopt'] = mergeJson(
          stream['sockopt'] is Map<String, dynamic>
              ? stream['sockopt'] as Map<String, dynamic>
              : <String, dynamic>{},
          sockopt);
    }
    // Splitting the TLS hello is a TCP final mask in Xray.
    // (Not for MASQUE over HTTP/3: that runs on UDP, where a TCP mask has nothing to act on.)
    final tlsAlpn = tls is Map ? tls['alpn'] : null;
    final masqueH3 = stream['network'] == 'masque' && tlsAlpn is List && tlsAlpn.contains('h3');
    if (o.tlsFragment && security == 'tls' && !masqueH3) {
      final fm = stream['finalmask'] is Map<String, dynamic>
          ? stream['finalmask'] as Map<String, dynamic>
          : <String, dynamic>{};
      final tcp = fm['tcp'] is List ? List.of(fm['tcp'] as List) : <dynamic>[];
      tcp.add({
        'type': 'fragment',
        'settings': {
          'packets': 'tlshello',
          'lengths': ['3-5', '6-8', '10-20'],
          'delays': ['10-20'],
          'maxSplit': '3-6',
        },
      });
      fm['tcp'] = tcp;
      stream['finalmask'] = fm;
    }
    final extra = parseExtraJson(o.extraXray);
    if (extra != null) {
      facing['streamSettings'] = mergeJson(stream, extra);
    }
  }
  final protocol = facing['protocol'];
  // Xray 26.12 has multiplexing for VLESS and VMess only (it ignores the "mux" that every outbound used to take).
  if (o.mux && settings['flow'] == null && (protocol == 'vless' || protocol == 'vmess')) {
    settings['multiplex'] = {
      'maxInnerConns': 8,
      'xudpMaxInnerConns': 16,
      'xudpProxyUDP443': 'reject',
    };
  }

  // Xray refuses VLESS without TLS (or encryption) towards a public address. Such servers are
  // reached through a loopback relay inside the same process, which Xray treats as private.
  final encryption = '${settings['encryption'] ?? 'none'}';
  final encrypted = encryption.isNotEmpty && encryption != 'none';
  if (protocol == 'vless' &&
      settings['address'] != null &&
      !encrypted &&
      (security == 'none' || security.isEmpty)) {
    final relayPort = port == 65535 ? port - 1 : port + 1;
    inbounds.add({
      'tag': 'relay-in',
      'listen': '127.0.0.1',
      'port': relayPort,
      'protocol': 'dokodemo-door',
      'settings': {
        'address': settings['address'],
        'port': settings['port'],
        'network': 'tcp',
      },
    });
    outbounds.add({'protocol': 'freedom', 'tag': 'relay-out'});
    rules.add({
      'type': 'field',
      'inboundTag': ['relay-in'],
      'outboundTag': 'relay-out',
    });
    settings['address'] = '127.0.0.1';
    settings['port'] = relayPort;
  }
  // A WireGuard server with noise (WARP): the tunnel's packets go to a loopback port of Xray, which
  // sends the noise and then the packets on to the real address.
  final noise = facing.remove('_noise');
  final peers = settings['peers'];
  if (noise is List && noise.isNotEmpty && protocol == 'wireguard' && peers is List && peers.isNotEmpty) {
    final peer = peers.first as Map<String, dynamic>;
    final endpoint = '${peer['endpoint']}';
    final colon = endpoint.lastIndexOf(':');
    final relayPort = port == 65535 ? port - 1 : port + 1;
    inbounds.add({
      'tag': 'noise-in',
      'listen': '127.0.0.1',
      'port': relayPort,
      'protocol': 'dokodemo-door',
      'settings': {
        'address': endpoint.substring(0, colon).replaceAll(RegExp(r'^\[|\]$'), ''),
        'port': int.parse(endpoint.substring(colon + 1)),
        'network': 'udp',
      },
    });
    outbounds.add({
      'protocol': 'freedom',
      'tag': 'noise-out',
      'settings': {'noises': noise},
    });
    rules.add({
      'type': 'field',
      'inboundTag': ['noise-in'],
      'outboundTag': 'noise-out',
    });
    peer['endpoint'] = '127.0.0.1:$relayPort';
  }
  final config = {
    // Xray names its levels differently; the default stays at warning as before.
    'log': {
      'loglevel': switch (options != null ? o.logLevel : logLevel) {
        'debug' => 'debug',
        'info' => 'info',
        _ => 'warning',
      }
    },
    'inbounds': inbounds,
    'outbounds': [
      if (!chain.isEmpty)
        ..._xrayChain(outbound, chain, via: via)
      else if (via == null)
        {...outbound, 'tag': 'proxy'}
      else ...[
        // The inner tunnel opens its connection through the outer one.
        {
          ...outbound,
          'tag': 'proxy',
          'streamSettings': mergeJson(
              outbound['streamSettings'] is Map<String, dynamic>
                  ? outbound['streamSettings'] as Map<String, dynamic>
                  : <String, dynamic>{},
              {
                'sockopt': {'dialerProxy': 'via'},
              }),
        },
        {...via, 'tag': 'via'},
      ],
      ...outbounds,
    ],
    if (rules.isNotEmpty) 'routing': {'rules': rules},
  };
  // A helper hop of a chain on the phone ([upstream]): what faces the network (the outer tunnel, or the loopback relay's way out)
  // dials through the SOCKS5 port of the core that leads to the servers before it.
  if (upstream != null && chain.isEmpty) {
    final outs = config['outbounds'] as List;
    final facingTag = outs.any((x) => (x as Map)['tag'] == 'relay-out')
        ? 'relay-out'
        : via != null
            ? 'via'
            : 'proxy';
    for (final x in outs.cast<Map<String, dynamic>>()) {
      if (x['tag'] != facingTag) continue;
      x['streamSettings'] = mergeJson(
          x['streamSettings'] is Map<String, dynamic> ? x['streamSettings'] as Map<String, dynamic> : <String, dynamic>{}, {
        'sockopt': {'dialerProxy': 'up'},
      });
    }
    outs.add({
      'protocol': 'socks',
      'tag': 'up',
      'settings': {
        'address': '127.0.0.1',
        'port': upstream.port,
        'user': upstream.auth.user,
        'pass': upstream.auth.pass,
      },
    });
  }
  return const JsonEncoder.withIndent('  ').convert(config);
}

/// The configuration of the program that carries the servers before OpenVPN on the phone ([hops], nearest you first; see
/// [HelperPlace.last]): a SOCKS5 port on 127.0.0.1:[port] with [auth] that leads through all of them, the last one being the way
/// out. Xray for servers it carries (one through the other), kumo-dns for one server of its own (a DNS tunnel, SSH, the Firefox VPN).
String ovpnUpstreamConfig(List<ProxyConfig> hops, int port, {required XrayAuth auth, NetOptions? options}) {
  assert(hops.isNotEmpty && hops.every((h) => h.canXray));
  return buildXrayConfig(hops.last, port,
      options: options, auth: auth, chain: ChainPlan(entry: hops.sublist(0, hops.length - 1)));
}

/// The configuration of OpenVPN as a helper of the core on the phone ([server]: a hop of a chain, or one with servers after it): a
/// SOCKS5 port of kumo-dns on 127.0.0.1:[port] with [auth] that leads into OpenVPN's tunnel (mode "openvpn"). The part under
/// `kumo_ovpn` is for the app, which runs OpenVPN beside it and takes that part out (see OvpnHelper.kt): OpenVPN's configuration, its
/// login, and with [upstream] the SOCKS5 port of the core that leads to the servers before it.
String ovpnHelperConfig(ProxyConfig server, int port, {required XrayAuth auth, HelperUpstream? upstream}) {
  final s = server.ovpn!;
  return jsonEncode({
    'mode': 'openvpn',
    'listen': '127.0.0.1:$port',
    'user': auth.user,
    'pass': auth.pass,
    'kumo_ovpn': {
      'config': withLogin(s),
      'user': s.username,
      'pass': s.password,
      'key_pass': s.keyPassword,
      if (upstream != null) 'socks': {'port': upstream.port, 'user': upstream.auth.user, 'pass': upstream.auth.pass},
    },
  });
}

/// The outbounds of a chain for Xray: [server] (already adjusted) between the servers before it and after it. The one the
/// traffic leaves by is first, as `proxy` (Xray sends what no rule names to the first outbound), the others are `hop0`, `hop1`
/// ... in the order of the chain; each one but the first opens its connection through the one before it.
///
/// A server with a tunnel of its own under it (Warp-in-Warp, see [xrayViaKey]) is two outbounds, the outer tunnel first; [via]
/// is that of [server] (already taken out of it), the ones of the hops are taken out here.
List<Map<String, dynamic>> _xrayChain(Map<String, dynamic> server, ChainPlan chain, {Map<String, dynamic>? via}) {
  Map<String, dynamic> copy(Map<String, dynamic> o) => jsonDecode(jsonEncode(o)) as Map<String, dynamic>;
  List<Map<String, dynamic>> layers(ProxyConfig c) {
    final o = copy(c.xrayOutbound!);
    final outer = o.remove(xrayViaKey);
    return [if (outer is Map) Map<String, dynamic>.from(outer), o];
  }

  final nodes = [
    for (final c in chain.entry) ...layers(c),
    if (via != null) via,
    server,
    for (final c in chain.exit) ...layers(c),
  ];
  final tags = [for (var i = 0; i < nodes.length; i++) i == nodes.length - 1 ? 'proxy' : 'hop$i'];
  final out = <Map<String, dynamic>>[];
  for (var i = 0; i < nodes.length; i++) {
    final stream = nodes[i]['streamSettings'] is Map<String, dynamic>
        ? nodes[i]['streamSettings'] as Map<String, dynamic>
        : <String, dynamic>{};
    out.add({
      ...nodes[i],
      'tag': tags[i],
      if (i > 0)
        'streamSettings': mergeJson(stream, {
          'sockopt': {'dialerProxy': tags[i - 1]},
        }),
    });
  }
  return [out.last, ...out.take(out.length - 1)];
}

/// Protocols that run over TLS on TCP, where uTLS and fragmenting apply.
const _tlsTcp ={'vless', 'vmess', 'trojan'};

/// [layers] (a server and the outbounds it is dialled through, the server first) with the advanced
/// options applied the way a connection applies them; for tests that try other options.
List<Map<String, dynamic>> tweakLayers(List<Map<String, dynamic>> layers, NetOptions o) => [
      for (var i = 0; i < layers.length; i++)
        _tweak(layers[i], o, dials: i == layers.length - 1, first: i == 0),
    ];

/// Applies the advanced options to one outbound. [dials] is true for the outbound that opens the
/// connection to the network (the last one of a chain), which gets the socket options.
Map<String, dynamic> _tweak(Map<String, dynamic> source, NetOptions o,
    {String? detour, bool dials = true, bool first = true}) {
  final out = {...source};
  final type = out['type'];
  final tls = out['tls'];
  if (first && tls is Map && tls['enabled'] == true && _tlsTcp.contains(type)) {
    final t = Map<String, dynamic>.from(tls);
    if (o.fingerprint.isNotEmpty) {
      t['utls'] = {'enabled': true, 'fingerprint': o.fingerprint};
    }
    if (t['reality'] == null) {
      if (o.tlsFragment) t['fragment'] = true;
      if (o.tlsRecordFragment) t['record_fragment'] = true;
    }
    out['tls'] = t;
  }
  if (first &&
      o.mux &&
      (_tlsTcp.contains(type) || type == 'shadowsocks') &&
      out['flow'] == null &&
      out['multiplex'] == null) {
    out['multiplex'] = {'enabled': true, 'protocol': o.muxProtocol, 'padding': true};
  }
  if (dials) {
    if (o.tcpFastOpen) out['tcp_fast_open'] = true;
    if (o.tcpMultiPath) out['tcp_multi_path'] = true;
    if (o.connectTimeout > 0) out['connect_timeout'] = '${o.connectTimeout}s';
  }
  if (detour != null) out['detour'] = detour;
  if (first) {
    final extra = parseExtraJson(o.extraSingbox);
    if (extra != null) {
      final protectedKeys = {'tag', 'type'};
      return sanitizeOutbound(mergeJson(out, {
        for (final e in extra.entries)
          if (!protectedKeys.contains(e.key)) e.key: e.value,
      }));
    }
  }
  return sanitizeOutbound(out);
}

/// [outbound] without what the core refuses to start with, which a link or the extra options of the user can bring: a
/// `schema` / `$schema` key (the core knows no such field), `tcp_fast_open` on a type that has none (anytls), and a time
/// given as a bare number (the core wants "300s", not 300).
Map<String, dynamic> sanitizeOutbound(Map<String, dynamic> outbound) {
  final out = {...outbound};
  out.remove(r'$schema');
  out.remove('schema');
  if (out['type'] == 'anytls') out.remove('tcp_fast_open');
  for (final key in const ['tcp_keep_alive', 'tcp_keep_alive_interval', 'connect_timeout']) {
    final v = out[key];
    if (v is num) {
      out[key] = '${v.toInt()}s';
    } else if (v is String && RegExp(r'^\d+(\.\d+)?$').hasMatch(v.trim())) {
      out[key] = '${v.trim()}s';
    }
  }
  return out;
}

/// The DNS server for the chosen address: plain UDP, `tcp://`, `tls://` (DoT), `quic://` (DoQ),
/// `https://` (DoH) or `h3://` (DoH over HTTP/3). It is always reached through the proxy.
Map<String, dynamic> _dnsServer(String address, {String resolver = 'dns-local'}) {
  // An address that cannot be read falls back to the first preset rather than stopping the core.
  if (!isValidDnsAddress(address)) address = dnsPresets.first.address;
  final scheme = RegExp(r'^(https|h3|tls|quic|tcp|udp)://').firstMatch(address)?[1];
  if (scheme == null) {
    // "host" or "host:port" is a plain UDP server.
    final withPort = RegExp(r'^(\[[0-9A-Fa-f:.]+\]|[^:\[\]\s]+):(\d{1,5})$').firstMatch(address);
    return {
      'type': 'udp',
      'tag': 'dns-remote',
      'server': (withPort?[1] ?? address).replaceAll(RegExp(r'^\[|\]$'), ''),
      if (withPort != null) 'server_port': int.parse(withPort[2]!),
      'domain_resolver': resolver,
      'detour': 'proxy',
    };
  }
  final uri = Uri.parse(address);
  return {
    'type': scheme,
    'tag': 'dns-remote',
    'server': uri.host,
    if (uri.hasPort) 'server_port': uri.port,
    if ((scheme == 'https' || scheme == 'h3') &&
        uri.path.isNotEmpty &&
        uri.path != '/dns-query')
      'path': uri.path,
    'domain_resolver': resolver,
    'detour': 'proxy',
  };
}

/// A WireGuard endpoint with no IPv6 address of its own (`Address = 10.0.0.2/32` and nothing else) has no way to
/// carry IPv6. The phone's tunnel has an IPv6 address, so apps ask for IPv6 addresses and try them first, and each
/// try into such a server is lost: pages hang before they fall back to IPv4, and some apps never do. Other
/// programs do not meet this: with no IPv6 address, their tunnel has no IPv6 route at all. So the IPv6 networks
/// are taken out of the peers' allowed addresses (the dial fails at once instead of being sent where it cannot
/// go), and the caller leaves the IPv6 addresses of names out of the DNS answers. Returns [endpoint] itself when
/// it has an IPv6 address (nothing to change), or another map.
Map<String, dynamic> _ipv4Only(Map<String, dynamic> endpoint) {
  final address = endpoint['address'];
  if (address is! List || address.any((a) => '$a'.contains(':'))) return endpoint;
  final peers = endpoint['peers'];
  if (peers is! List) return endpoint;
  return {
    ...endpoint,
    'peers': [
      for (final p in peers)
        if (p is Map)
          {
            ...p,
            if (p['allowed_ips'] is List)
              'allowed_ips': () {
                final kept = [for (final a in p['allowed_ips'] as List) if (!'$a'.contains(':')) a];
                // Nothing of IPv4 in the list: it is left as it is.
                return kept.isEmpty ? p['allowed_ips'] : kept;
              }(),
          }
        else
          p,
    ],
  };
}

/// Splits stored rule texts into the sing-box rule fields they belong to.
class _RuleFields {
  final suffix = <String>[];
  final full = <String>[];
  final keyword = <String>[];
  final regex = <String>[];
  final cidr = <String>[];
  final ports = <int>[];
  final ranges = <String>[];

  /// The apps (Android packages, or programs on a computer) whose traffic the rule is about.
  final apps = <String>[];

  /// The protocols the core finds in what is sent, and the transports (tcp, udp) a rule names.
  final protocols = <String>[];
  final networks = <String>[];

  _RuleFields(List<String> texts) {
    for (final t in texts) {
      final r = parseRouteRule(t);
      if (r == null) continue;
      switch (r.kind) {
        case RuleKind.domain:
          suffix.add(r.value);
        case RuleKind.full:
          full.add(r.value);
        case RuleKind.keyword:
          keyword.add(r.value);
        case RuleKind.regex:
          regex.add(r.value);
        case RuleKind.ip:
          cidr.add(r.value);
        case RuleKind.port:
          if (r.value.contains('-')) {
            ranges.add(r.value.replaceFirst('-', ':'));
          } else {
            ports.add(int.parse(r.value));
          }
        case RuleKind.app:
          if (!apps.contains(r.value)) apps.add(r.value);
        case RuleKind.protocol:
          if (!protocols.contains(r.value)) protocols.add(r.value);
        case RuleKind.network:
          if (!networks.contains(r.value)) networks.add(r.value);
        case RuleKind.service:
          // A service is all its names (each also covers its sub-domains).
          for (final d in ruleServices[r.value]?.domains ?? const <String>[]) {
            if (!suffix.contains(d)) suffix.add(d);
          }
      }
    }
  }

  bool get hasDomains =>
      suffix.isNotEmpty || full.isNotEmpty || keyword.isNotEmpty || regex.isNotEmpty;

  /// Rules sending what matches to [target] (an `outbound` or an `action`).
  List<Map<String, dynamic>> rules(Map<String, dynamic> target, {bool domainsOnly = false, bool desktop = false}) => [
        // An app is told by its package on the phone and by its program name on a computer.
        if (!domainsOnly && apps.isNotEmpty) {(desktop ? 'process_name' : 'package_name'): apps, ...target},
        if (suffix.isNotEmpty) {'domain_suffix': suffix, ...target},
        if (full.isNotEmpty) {'domain': full, ...target},
        if (keyword.isNotEmpty) {'domain_keyword': keyword, ...target},
        if (regex.isNotEmpty) {'domain_regex': regex, ...target},
        if (!domainsOnly && cidr.isNotEmpty) {'ip_cidr': cidr, ...target},
        if (!domainsOnly && ports.isNotEmpty) {'port': ports, ...target},
        if (!domainsOnly && ranges.isNotEmpty) {'port_range': ranges, ...target},
        if (!domainsOnly && protocols.isNotEmpty) {'protocol': protocols, ...target},
        if (!domainsOnly && networks.isNotEmpty) {'network': networks, ...target},
      ];
}

/// Builds the full sing-box configuration: a local mixed (HTTP + SOCKS) proxy on
/// [NetOptions.proxyPort], a TUN inbound when the whole device is tunneled, and the selected
/// outbound(s).
///
/// One config => a plain outbound named `proxy`. Several => a `urltest` group
/// named `proxy` that always picks the fastest reachable member.
///
/// With [viaXray] (or a single server that only Xray can carry) the server is reached through the
/// local SOCKS inbound of Xray ([xrayPort]). [ruleSets] maps rule-set tags to downloaded files;
/// [apiPort] opens the local control API.
///
/// With [spares] (and one server) `proxy` is a `selector` over that server (`server-0`) and them (`server-1` ...), so that the
/// connection can be moved to another of them while it runs (see live_switch.dart). [sparePlans] are their chains. [spareMark]
/// is put in those tags (`server-<mark>0`): with fake addresses the core keeps a file, in which it remembers the server a selector
/// was moved to, by its tag, and it would begin the next connection there. A tag of another connection is not found, and passed over.
String buildSingBoxConfig(
  List<ProxyConfig> servers, {
  int? xrayPort,
  NetOptions? options,
  Map<String, String> ruleSets = const {},
  int? apiPort,
  String? apiSecret,
  bool windows = false,
  List<ChainPlan> chains = const [],
  bool viaXray = false,
  ProviderRouting? routing,
  bool localLogin = false,
  XrayAuth? xrayAuth,
  String? ovpnInterface,
  int? awgPort,
  HelperUpstream? upstream,
  List<int> leadPorts = const [],
  List<XrayAuth?> leadAuths = const [],
  List<HelperUpstream?> leadUpstreams = const [],
  List<ProxyConfig> spares = const [],
  List<ChainPlan> sparePlans = const [],
  String spareMark = '',
}) {
  assert(servers.isNotEmpty);
  // The AmneziaWG servers of a group on a computer are carried by kumo-awg, one SOCKS port each from [awgPort] on, in the
  // order they have here (the order buildAwgGroupConfig is given them in).
  final awgServers = [for (final s in servers) if (s.viaAwgHelper) s];
  final o = options ?? NetOptions();
  final outbounds = <Map<String, dynamic>>[];
  final endpoints = <Map<String, dynamic>>[];
  // The only server is a WireGuard one with no IPv6 address of its own (see [_ipv4Only]).
  var noIpv6 = false;

  /// Adds one server of a chain (and the layers it is dialled through) under [tag]; the traffic reaches it through [detour]
  /// (the tag of the server before it), or directly when that is null. [main] is the server the user chose, the one that
  /// takes the options of Settings (the hops of a chain take only the socket ones).
  void addNode(ProxyConfig s, String tag, String? detour, {required bool main}) {
    final layers = [s.outbound, ...s.inner];
    if (layers.first['type'] == 'wireguard') {
      // WireGuard is an endpoint in sing-box, usable like an outbound by its tag. A second WireGuard
      // under it (Warp-in-Warp) is another endpoint that this one is dialled through.
      final two = layers.length > 1 && layers[1]['type'] == 'wireguard';
      // Only when it is the only server: in a group another server may carry the IPv6 this one cannot.
      final first = main && servers.length == 1 ? _ipv4Only(layers.first) : layers.first;
      if (!identical(first, layers.first)) noIpv6 = true;
      endpoints.add(_tweak({...first, 'tag': tag}, o, detour: two ? '$tag-l1' : detour, dials: !two && detour == null, first: false));
      if (two) {
        endpoints.add(_tweak({...layers[1], 'tag': '$tag-l1'}, o, detour: detour, dials: detour == null, first: false));
      }
      return;
    }
    for (var i = 0; i < layers.length; i++) {
      final last = i == layers.length - 1;
      final layerTag = i == 0 ? tag : '$tag-l$i';
      outbounds.add(_tweak(
        {...layers[i], 'tag': layerTag},
        o,
        detour: last ? detour : '$tag-l${i + 1}',
        dials: last && detour == null,
        first: main && i == 0,
      ));
    }
  }

  /// Adds the outbound [base] of a server that a program of its own carries (kumo-awg, kumo-dns, OpenVPN's adapter) under [tag].
  /// The servers of [plan.exit] are dialled over it, each through the one before, and the last one carries [tag] (nothing can
  /// be before such a server: the program is what reaches the network).
  void addCarried(Map<String, dynamic> base, String tag, ChainPlan plan) {
    if (plan.exit.isEmpty) {
      outbounds.add({...base, 'tag': tag});
      return;
    }
    var before = '$tag-c0';
    outbounds.add({...base, 'tag': before});
    for (var i = 0; i < plan.exit.length; i++) {
      final nodeTag = i == plan.exit.length - 1 ? tag : '$tag-c${i + 1}';
      addNode(plan.exit[i], nodeTag, before, main: false);
      before = nodeTag;
    }
  }

  /// Adds one server under [tag], with the servers of its chain: [plan.entry] before it, each reached through the one
  /// before, and [plan.exit] after it, each one dialled through the one before it, so that the last of them is what the
  /// traffic leaves by (and carries [tag], the name the rest of the configuration knows the server by).
  void addServer(ProxyConfig s, String tag, [ChainPlan plan = ChainPlan.none, String? via]) {
    if (s.viaAwgHelper) {
      addCarried({
        'type': 'socks',
        'server': '127.0.0.1',
        'server_port': awgPort! + awgServers.indexWhere((x) => identical(x, s)),
        'version': '5',
        if (xrayAuth != null) ...{'username': xrayAuth.user, 'password': xrayAuth.pass},
      }, tag, plan);
      return;
    }
    final nodes = [...plan.entry, s, ...plan.exit];
    String? before = via;
    for (var i = 0; i < nodes.length; i++) {
      final nodeTag = i == nodes.length - 1 ? tag : '$tag-c$i';
      addNode(nodes[i], nodeTag, before, main: i == plan.entry.length);
      before = nodeTag;
    }
  }

  ChainPlan planOf(int i) => i < chains.length ? chains[i] : ChainPlan.none;

  final useXray =
      viaXray || (servers.length == 1 && servers.first.needsXray);
  // One server whose path has a program of its own in it (the server itself or a hop of its chain), when that program runs: the
  // servers before the program are its way out (it is told to dial through [upstream], an inbound of this core that leads to
  // them), and the ones after it are dialled over it. (Without the program, see the branches below.)
  final helperPlan = servers.length == 1 ? planOf(0) : ChainPlan.none;
  final helperRuns = helperPlan.helperAt >= 0 && !helperPlan.blocked && (ovpnInterface != null || xrayPort != null);
  // A group whose servers share a program in the servers before them (see planChain): it runs once, and each server is dialled
  // over its port ("group-h"), with the servers of its own chain after the program.
  ChainPlan? groupPlan;
  if (servers.length > 1 && xrayPort != null) {
    for (var i = 0; i < servers.length; i++) {
      final p = planOf(i);
      if (p.helperAt >= 0 && p.helperAt < p.entry.length && !p.blocked) {
        groupPlan = p;
        break;
      }
    }
  }
  final helperUp = (helperRuns && helperPlan.helperUpstream) || (groupPlan?.helperUpstream ?? false);
  if (helperUp && upstream == null) throw ArgumentError('a chain before a program of its own needs the upstream port');
  // The other programs, nearer you (see ChainPlan.leads): a SOCKS5 port each ([leadPorts]), each told to go through the one of
  // [leadUpstreams] when servers are before it.
  final leads = helperRuns ? helperPlan.leads : const <int>[];
  if (leadPorts.length < leads.length) throw ArgumentError('each program of a chain needs its port');
  for (var j = 0; j < leads.length; j++) {
    if (leads[j] > 0 && (j >= leadUpstreams.length || leadUpstreams[j] == null)) {
      throw ArgumentError('a chain before a program of its own needs the upstream port');
    }
  }
  String upTag(int j) => j == leads.length ? 'helper-up' : 'lead$j-up';
  if (helperRuns) {
    final nodes = helperPlan.path(servers.first);
    final h = helperPlan.helperAt;
    final mainAt = helperPlan.entry.length;
    // The servers before each program, each through the one before it; the last one is what the inbound of the program leads to.
    // The first of them, after another program, is that program's SOCKS5 port.
    final progs = [...leads, h];
    for (var j = 0; j < progs.length; j++) {
      final start = j == 0 ? 0 : progs[j - 1];
      String? prev;
      for (var i = start; i < progs[j]; i++) {
        final t = i == progs[j] - 1 ? upTag(j) : '${upTag(j)}-c$i';
        if (j > 0 && i == start) {
          final auth = leadAuths.length > j - 1 ? leadAuths[j - 1] : null;
          outbounds.add({
            'type': 'socks',
            'tag': t,
            'server': '127.0.0.1',
            'server_port': leadPorts[j - 1],
            'version': '5',
            if (auth != null) ...{'username': auth.user, 'password': auth.pass},
          });
        } else {
          addNode(nodes[i], t, prev, main: i == mainAt);
        }
        prev = t;
      }
    }    final base = ovpnInterface != null
        ? <String, dynamic>{'type': 'direct', 'bind_interface': ovpnInterface}
        : <String, dynamic>{
            'type': 'socks',
            'server': '127.0.0.1',
            'server_port': xrayPort,
            'version': '5',
            if (xrayAuth != null) ...{'username': xrayAuth.user, 'password': xrayAuth.pass},
          };
    // The program, then the servers after it, each dialled over the one before; the last one is the way out ("proxy").
    if (h == nodes.length - 1) {
      outbounds.add({...base, 'tag': 'proxy'});
    } else {
      outbounds.add({...base, 'tag': 'proxy-h'});
      var before = 'proxy-h';
      for (var i = h + 1; i < nodes.length; i++) {
        final t = i == nodes.length - 1 ? 'proxy' : 'proxy-c$i';
        addNode(nodes[i], t, before, main: i == mainAt);
        before = t;
      }
    }
  } else if (ovpnInterface != null) {
    // OpenVPN carries the traffic: what leaves sing-box as proxy is sent out through its adapter.
    addCarried({'type': 'direct', 'bind_interface': ovpnInterface}, 'proxy', planOf(0));
  } else if (useXray) {
    // (The chain of a server on Xray is made by Xray itself; of one that a program of its own carries, the servers after it
    // are dialled here, over the port of that program.)
    addCarried({
      'type': 'socks',
      'server': '127.0.0.1',
      'server_port': xrayPort,
      'version': '5',
      if (xrayAuth != null) ...{'username': xrayAuth.user, 'password': xrayAuth.pass},
    }, 'proxy', carriedAlone(servers.first) ? planOf(0) : ChainPlan.none);
  } else if (servers.length == 1 && spares.isEmpty) {
    addServer(servers.first, 'proxy', planOf(0));
  } else if (servers.length == 1) {
    outbounds.add({
      'type': 'selector',
      'tag': 'proxy',
      'outbounds': [for (var i = 0; i <= spares.length; i++) 'server-$spareMark$i'],
      'default': 'server-${spareMark}0',
      // What is being transferred goes on over the server it began on.
      'interrupt_exist_connections': false,
    });
    addServer(servers.first, 'server-${spareMark}0', planOf(0));
    for (var i = 0; i < spares.length; i++) {
      addServer(spares[i], 'server-$spareMark${i + 1}', i < sparePlans.length ? sparePlans[i] : ChainPlan.none);
    }
  } else {
    final gp = groupPlan;
    if (gp != null) {
      String? up;
      for (var i = 0; i < gp.helperAt; i++) {
        final t = i == gp.helperAt - 1 ? 'helper-up' : 'helper-up-c$i';
        addNode(gp.entry[i], t, up, main: false);
        up = t;
      }
      outbounds.add({
        'type': 'socks',
        'tag': 'group-h',
        'server': '127.0.0.1',
        'server_port': xrayPort,
        'version': '5',
        if (xrayAuth != null) ...{'username': xrayAuth.user, 'password': xrayAuth.pass},
      });
    }
    final tags = <String>[];
    var n = 0;
    for (var i = 0; i < servers.length; i++) {
      final s = servers[i];
      if (!s.canSingBox && !(s.viaAwgHelper && awgPort != null)) continue;
      // A server whose chain cannot be made stays out (it would go out without it).
      if (planOf(i).blocked) continue;
      final p = planOf(i);
      // (A server whose chain has the program: only with it running, and dialled over it.)
      if (p.helperAt >= 0 && (gp == null || s.viaAwgHelper)) continue;
      final tag = 'server-${n++}';
      tags.add(tag);
      if (p.helperAt >= 0) {
        addServer(s, tag, ChainPlan(entry: p.entry.sublist(p.helperAt + 1), exit: p.exit), 'group-h');
      } else {
        addServer(s, tag, p);
      }
    }
    outbounds.insert(0, {
      'type': 'urltest',
      'tag': 'proxy',
      'outbounds': tags,
      'url': 'https://www.gstatic.com/generate_204',
      // Probing less often keeps the radio asleep; it also pauses after 30 idle minutes.
      'interval': '10m',
      'idle_timeout': '30m',
      'tolerance': 80,
    });
  }
  outbounds.add({'type': 'direct', 'tag': 'direct'});

  // On the phone the core of the last connection closes in the background after a disconnect, and can
  // hold the proxy ports for a while yet. With "reuse_addr" (SO_REUSEPORT) the next core listens on
  // them at once instead of failing with "address already in use". On the desktop the core is a
  // program that is killed, so its ports are free the moment it is gone.
  final inbounds = <Map<String, dynamic>>[
    {
      'type': 'mixed',
      'tag': 'mixed-in',
      'listen': '127.0.0.1',
      'listen_port': o.proxyPort,
      if (!windows) 'reuse_addr': true,
      // The login applies when the proxy is not the app's own way in: with the tunnel, and when it
      // is kept running alone. (The system proxy and the app's own tests have no login.)
      if ((o.tun || localLogin) && o.proxyUser.isNotEmpty && o.proxyPassword.isNotEmpty)
        'users': [
          {'username': o.proxyUser, 'password': o.proxyPassword},
        ],
    },
  ];
  // The way out of the program of the path (see helperRuns above), with a login of its own so that no other program uses it. It takes
  // UDP too (OpenVPN over UDP, AmneziaWG).
  for (var j = 0; j < leads.length; j++) {
    final u = leads[j] > 0 ? leadUpstreams[j]! : null;
    if (u == null) continue;
    inbounds.add({
      'type': 'socks',
      'tag': 'lead$j-up-in',
      'listen': '127.0.0.1',
      'listen_port': u.port,
      if (!windows) 'reuse_addr': true,
      'users': [
        {'username': u.auth.user, 'password': u.auth.pass},
      ],
    });
  }
  if (helperUp) {
    inbounds.add({
      'type': 'socks',
      'tag': 'helper-up-in',
      'listen': '127.0.0.1',
      'listen_port': upstream!.port,
      if (!windows) 'reuse_addr': true,
      'users': [
        {'username': upstream.auth.user, 'password': upstream.auth.pass},
      ],
    });
  }
  // A second proxy for other devices on the network. It always needs the user name and password,
  // and the local one above stays open for this device (the Windows system proxy has no login).
  if (o.shareLan && o.lanPassword.isNotEmpty && o.lanPort != o.proxyPort) {
    inbounds.add({
      'type': 'mixed',
      'tag': 'lan-in',
      'listen': '0.0.0.0',
      'listen_port': o.lanPort,
      if (!windows) 'reuse_addr': true,
      'users': [
        {'username': o.lanUser, 'password': o.lanPassword},
      ],
    });
  }
  final apps = o.apps;
  if (o.tun) {
    inbounds.add({
      'type': 'tun',
      'tag': 'tun-in',
      'address': ['172.19.0.1/30', if (o.tunIpv6) 'fdfe:dcba:9876::1/126'],
      'mtu': o.mtu,
      'auto_route': true,
      'strict_route': true,
      'stack': o.tunStack,
      if (o.tunExclude.isNotEmpty) 'route_exclude_address': o.tunExclude,
      // Only the stacks that carry UDP in the program have it.
      if (o.tunNat && o.tunStack != 'system') 'endpoint_independent_nat': true,
      if (o.udpTimeout > 0) 'udp_timeout': '${o.udpTimeout}s',
      if (!windows && o.appMode == AppMode.only && apps.isNotEmpty)
        'include_package': apps,
      if (!windows && o.appMode == AppMode.except && apps.isNotEmpty)
        'exclude_package': apps,
    });
  }

  // The lists of the countries that go direct; the lists of a subscription's routing and the ad
  // list are kept apart from them.
  final countryTags = {
    for (final c in o.bypass) ...['geoip-$c', 'geosite-$c'],
    'geosite-ir-extra',
  };
  final sets = ruleSets.keys.where(countryTags.contains).toList();
  // What the subscription's provider asks for (only when the user left those rules on).
  final provider = routing == null ? null : providerRules(routing, ruleSets.keys.toSet());
  // The ad lists that were downloaded, and what is blocked even without them.
  final adSets = o.blockAds
      ? [
          for (final k in ruleSets.keys)
            if (k.startsWith(adTagPrefix)) k,
        ]
      : <String>[];
  final adsStrong = o.blockAds && (o.adsLevel == 'strong' || o.adsLevel == 'max');
  // Names the user never wants blocked: every ad rule leaves them out.
  final allow = o.blockAds ? cleanAllowList(o.adAllow) : const <String>[];
  Map<String, dynamic> adRule(Map<String, dynamic> match, Map<String, dynamic> action) => allow.isEmpty
      ? {...match, ...action}
      : {
          'type': 'logical',
          'mode': 'and',
          'rules': [
            match,
            {'domain_suffix': allow, 'invert': true},
          ],
          ...action,
        };
  final builtIn = o.blockAds
      ? [...builtInAdDomains, if (o.blockCookieBanners) ...cookieBannerDomains, if (o.blockAffiliate) ...affiliateDomains]
      : const <String>[];
  final strict = o.strictDns;
  final iran = o.bypass.isNotEmpty;
  final suffixes = [for (final c in o.bypass) '.$c'];
  final block = _RuleFields(o.blockRules);
  final proxy = _RuleFields(o.proxyRules);
  final direct = _RuleFields(o.directRules);
  // (The "stay off on these Wi-Fi networks" rule is gone: reading a network's name needs the
  // location permission, which the app no longer asks for.)
  // A tunnel of DNS is slow (a few kilobytes a second, and a second or more for every question), so with one the names are never looked
  // up here: they get made-up addresses, and the server looks them up (the setting of the user is not changed).
  // The proxy of Mozilla is an HTTP proxy that looks the names up itself (and carries TCP only), so the names are not looked up
  // here either: a lookup through it (DNS over HTTPS to an address) is one more thing that can fail, and when it does nothing
  // that is reached by name opens, while what is reached by address (Telegram) does.
  // (With a program of its own as a hop, it is the server the traffic leaves by that counts, and a DNS tunnel anywhere in the path.)
  final leaving = helperRuns ? helperPlan.path(servers.first).last : null;
  final tcpOnly = leaving != null
      ? leaving.protocol == 'mozilla'
      : servers.isNotEmpty && servers.every((s) => s.protocol == 'mozilla');
  final slowPath = helperRuns
      ? helperPlan.path(servers.first).any((c) => c.isDnsTunnel)
      : servers.length == 1 && servers.first.isDnsTunnel;
  final fakeIp = (o.fakeIp || tcpOnly || slowPath) && o.tun;
  // The user's own rules come before everything else: what is blocked first, then "through the
  // VPN" (which wins over "direct" if a domain is in both lists), then "direct".
  final rules = <Map<String, dynamic>>[
    // What the program of the path dials goes to the servers before it, whatever the rules below say of its address.
    if (helperUp) {'inbound': ['helper-up-in'], 'action': 'route', 'outbound': 'helper-up'},
    for (var j = 0; j < leads.length; j++)
      if (leads[j] > 0) {'inbound': ['lead$j-up-in'], 'action': 'route', 'outbound': upTag(j)},
    {'action': 'sniff'},
    {'protocol': 'dns', 'action': 'hijack-dns'},
    ...block.rules({'action': 'reject'}, desktop: windows),
    // Ads and trackers: the built-in names first (they need no download), then the lists.
    if (builtIn.isNotEmpty) ...[
      adRule({'domain_suffix': builtIn}, {'action': 'reject'}),
      adRule({'domain_keyword': adKeywords}, {'action': 'reject'}),
    ],
    if (adSets.isNotEmpty) adRule({'rule_set': adSets}, {'action': 'reject'}),
    // Public encrypted-DNS servers: an app that uses one hides the ad names it asks for. By name,
    // and by address on their encrypted ports for apps that ask them by address.
    if (adsStrong && o.blockPublicDoh) ...[
      adRule({'domain_suffix': encryptedDnsDomains}, {'action': 'reject'}),
      {'ip_cidr': encryptedDnsIps, 'port': [443, 853], 'action': 'reject'},
    ],
    // WebRTC would show the network's own address; DNS over TLS would skip the resolver above.
    if (o.blockStun) {'protocol': 'stun', 'action': 'reject'},
    if (strict) {'port': 853, 'network': 'tcp', 'action': 'reject'},
    ...proxy.rules({'outbound': 'proxy'}, desktop: windows),
    ...direct.rules({'outbound': 'direct'}, desktop: windows),
    if (provider != null) ...provider.route,
    {'ip_is_private': true, 'outbound': 'direct'},
  ];
  final processRules = windows && o.tun && apps.isNotEmpty;
  if (processRules && o.appMode == AppMode.except) {
    rules.add({'process_name': apps, 'outbound': 'direct'});
  }
  if (processRules && o.appMode == AppMode.only) {
    rules.add({'process_name': apps, 'outbound': 'proxy'});
  }
  if (iran) {
    rules.add({'domain_suffix': suffixes, 'outbound': 'direct'});
    if (sets.isNotEmpty) {
      rules.add({'rule_set': sets, 'outbound': 'direct'});
    }
  }
  // A server that carries TCP only cannot take the UDP that is left (QUIC of YouTube and Instagram, calls): it is refused at once,
  // so that the app falls back to TCP in the moment instead of waiting for a timeout (and some never do).
  // (With the helper, kumo-dns carries the UDP of the ports Mozilla's proxy takes, so only the other ports are refused.)
  if (tcpOnly && o.tun) {
    rules.add((useXray || helperRuns) && mozillaH2
        ? {'network': 'udp', 'port_range': mozillaUdpRefused, 'action': 'reject'}
        : {'network': 'udp', 'action': 'reject'});
  }
  // Through OpenVPN the names are not looked up at a server: they are looked up here, last of all
  // (after the rules that go by name), through the tunnel, so that the network's own resolver is not
  // asked, and with no IPv6 (the adapter has no IPv6 route).
  if (ovpnInterface != null) {
    rules.add({'action': 'resolve', 'server': 'dns-remote', 'strategy': 'ipv4_only'});
  }

  final dnsRules = <Map<String, dynamic>>[
    // blocked names fail at once
    ...block.rules({'action': 'reject'}, domainsOnly: true),
    // A server that cannot carry IPv6: no names have an IPv6 address, so that apps do not try one (an empty answer).
    // (The proxy of Mozilla is asked for names, not addresses, and an app that is given an IPv6 one tries it first.)
    if (noIpv6 || tcpOnly || (o.tun && !o.tunIpv6)) {'query_type': ['AAAA'], 'action': 'predefined', 'rcode': 'NOERROR'},
    // The name of an ad server does not exist: the app gives up at once instead of trying again.
    if (builtIn.isNotEmpty) ...[
      adRule({'domain_suffix': builtIn}, {'action': 'predefined', 'rcode': 'NXDOMAIN'}),
      adRule({'domain_keyword': adKeywords}, {'action': 'predefined', 'rcode': 'NXDOMAIN'}),
    ],
    if (adSets.isNotEmpty) adRule({'rule_set': adSets}, {'action': 'predefined', 'rcode': 'NXDOMAIN'}),
    // names the user sends direct are also looked up locally, not through the VPN
    ...direct.rules({'server': 'dns-local'}, domainsOnly: true),
    if (provider != null) ...provider.dns,
    if (iran) ...[
      {'domain_suffix': suffixes, 'server': 'dns-local'},
      if (sets.isNotEmpty) {'rule_set': sets, 'server': 'dns-local'},
    ],
    // Fake addresses for everything else (TUN only): the real lookup happens at the server.
    if (fakeIp) {'query_type': ['A', 'AAAA'], 'server': 'dns-fakeip'},
  ];

  // The DNS server of the only server's WireGuard configuration (see where it is used).
  final String? tunnelDns = () {
    if (servers.length != 1 || useXray || helperRuns || ovpnInterface != null || o.dns == 'custom') return null;
    if (servers.first.outbound['type'] != 'wireguard') return null;
    return wireguardLinkDns(servers.first.link).firstOrNull;
  }();

  final config = {
    'log': {'level': logLevels.contains(o.logLevel) ? o.logLevel : defaultLogLevel},
    if (o.certStore != 'system') 'certificate': {'store': o.certStore},
    if (o.ntp)
      'ntp': {
        'enabled': true,
        'server': 'time.cloudflare.com',
        'server_port': 123,
        'interval': '30m',
        'detour': 'direct',
      },
    'dns': {
      'servers': [
        // A WireGuard configuration names the DNS servers that are to be asked through its tunnel (`DNS = `).
        // Whoever runs the server chose them because they answer from there; the encrypted DNS the app asks
        // otherwise is often out of reach from such a server (one inside Iran), and then the connection is up
        // and no name is found. So they are used, unless the user typed a DNS server of their own.
        _dnsServer(tunnelDns ?? o.dnsAddress, resolver: strict ? 'dns-boot' : 'dns-local'),
        {'type': 'local', 'tag': 'dns-local'},
        // Looks up server names over encrypted DNS, straight out, so the network's resolver
        // never sees them.
        if (strict)
          {'type': 'https', 'tag': 'dns-boot', 'server': '1.1.1.1'},
        if (fakeIp)
          {
            'type': 'fakeip',
            'tag': 'dns-fakeip',
            'inet4_range': '198.18.0.0/15',
            'inet6_range': 'fc00::/18',
          },
      ],
      if (dnsRules.isNotEmpty) 'rules': dnsRules,
      'final': 'dns-remote',
      if (o.domainStrategy != 'default') 'strategy': o.domainStrategy,
    },
    'inbounds': inbounds,
    'outbounds': outbounds,
    // A WireGuard endpoint with the settings of AmneziaWG is an endpoint of the type of that name.
    if (endpoints.isNotEmpty) 'endpoints': [for (final e in endpoints) amneziaEndpoint(e)],
    'route': {
      'rules': rules,
      if ((sets.isNotEmpty && iran) || adSets.isNotEmpty || (provider?.tags.isNotEmpty ?? false))
        'rule_set': [
          for (final e in ruleSets.entries)
            if (adSets.contains(e.key) || (iran && sets.contains(e.key)) || (provider?.tags.contains(e.key) ?? false))
            {
              'type': 'local',
              'tag': e.key,
              // the big domain lists are kept as sing-box source files, the others as binary ones
              'format': e.value.endsWith('.json') ? 'source' : 'binary',
              'path': e.value,
            },
        ],
      // What no rule matches goes through the VPN, unless the provider's rules say otherwise.
      'final': (processRules && o.appMode == AppMode.only) || routing?.globalProxy == false
          ? 'direct'
          : 'proxy',
      'auto_detect_interface': true,
      'default_domain_resolver': strict ? 'dns-boot' : 'dns-local',
      // A computer finds the program of a connection only when asked; the phone does it by itself.
      if (processRules || (windows && (block.apps.isNotEmpty || proxy.apps.isNotEmpty || direct.apps.isNotEmpty)))
        'find_process': true,
      if (!windows && o.networkStrategy != 'default') ...{
        'default_network_strategy': o.networkStrategy,
        if (o.networkStrategy == 'fallback') 'default_fallback_delay': '300ms',
      },
    },
    if (apiPort != null || fakeIp)
      'experimental': {
        if (apiPort != null)
          'clash_api': {
            'external_controller': '127.0.0.1:$apiPort',
            if (apiSecret != null) 'secret': apiSecret,
          },
        // fake addresses must survive a restart of the core
        if (fakeIp) 'cache_file': {'enabled': true, 'store_fakeip': true},
      },
  };
  return const JsonEncoder.withIndent('  ').convert(config);
}

/// The configuration of kumo-awg for [server] (an AmneziaWG one that the core of the computer cannot carry): a local SOCKS inbound
/// on [port] (with a login when [auth] is given, so no other program can use it) and the endpoint, which every connection
/// goes to. Names are looked up through the tunnel, at the DNS server the link names (else Cloudflare's).
String _awgHelperConfig(List<ProxyConfig> servers, int port,
    {required String logLevel, XrayAuth? auth, HelperUpstream? upstream}) {
  // Several servers (the automatic group): one SOCKS inbound each, on [port] and the ones after it, and each inbound goes to its
  // own endpoint (and asks its own DNS server through it). One server keeps the names a single one always had.
  final many = servers.length > 1;
  String endpointTag(int i) => many ? 'awg-$i' : 'proxy';
  String inboundTag(int i) => many ? 'socks-in-$i' : 'socks-in';
  final endpoints = <Map<String, dynamic>>[
    for (var i = 0; i < servers.length; i++)
      {
        ...amneziaEndpoint({...servers[i].xrayOutbound!, 'tag': endpointTag(i)}),
        // The servers before this one in a chain: the packets of the tunnel go to them, over the SOCKS5 port of the core.
        if (upstream != null) 'detour': 'up',
      },
  ];
  // A tunnel with no IPv6 address of its own cannot dial an IPv6 address: only IPv4 ones are asked for.
  bool hasV6(int i) => ((endpoints[i]['address'] as List?) ?? const []).any((a) => '$a'.contains(':'));
  String dnsOf(int i) => wireguardLinkDns(servers[i].link).firstOrNull ?? '1.1.1.1';
  return jsonEncode({
    'log': {'level': logLevel == 'error' ? 'error' : logLevel},
    'dns': {
      'servers': [
        // The names of the sites are asked through the tunnel; the name of the server itself cannot be (the tunnel is not up
        // yet, and it is what is being dialled), so it is asked the system's resolver.
        for (var i = 0; i < servers.length; i++)
          {'type': 'udp', 'tag': many ? 'dns-$i' : 'dns', 'server': dnsOf(i), 'detour': endpointTag(i)},
        {'type': 'local', 'tag': 'dns-local'},
      ],
      'final': many ? 'dns-0' : 'dns',
      if (many)
        'rules': [
          for (var i = 0; i < servers.length; i++)
            {
              'inbound': [inboundTag(i)],
              'action': 'route',
              'server': 'dns-$i',
              if (!hasV6(i)) 'strategy': 'ipv4_only',
            },
        ],
      if (!many && !hasV6(0)) 'strategy': 'ipv4_only',
    },
    'inbounds': [
      for (var i = 0; i < servers.length; i++)
        {
          'type': 'socks',
          'tag': inboundTag(i),
          'listen': '127.0.0.1',
          'listen_port': port + i,
          if (auth != null)
            'users': [
              {'username': auth.user, 'password': auth.pass},
            ],
        },
    ],
    'endpoints': endpoints,
    if (upstream != null)
      'outbounds': [
        {
          'type': 'socks',
          'tag': 'up',
          'server': '127.0.0.1',
          'server_port': upstream.port,
          'version': '5',
          'username': upstream.auth.user,
          'password': upstream.auth.pass,
        },
      ],
    'route': {
      'default_domain_resolver': 'dns-local',
      if (many)
        'rules': [
          for (var i = 0; i < servers.length; i++)
            {'inbound': [inboundTag(i)], 'action': 'route', 'outbound': endpointTag(i)},
        ],
      // The endpoints are the only way out (with no outbound of its own the core makes a direct one, which is not wanted here).
      'final': endpointTag(0),
    },
  });
}

/// The configuration of kumo-awg for the AmneziaWG servers [servers] in the automatic group of a computer: a SOCKS inbound for each,
/// on [port] for the first and the ports after it for the others (the core's group has a SOCKS outbound to each of them, see the
/// `awgPort` of [buildSingBoxConfig]).
String buildAwgGroupConfig(List<ProxyConfig> servers, int port, {String logLevel = 'error', XrayAuth? auth}) {
  assert(servers.isNotEmpty && servers.every((s) => s.viaAwgHelper));
  return _awgHelperConfig(servers, port, logLevel: logLevel, auth: auth);
}