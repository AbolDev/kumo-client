import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random;

/// What public services see of this connection.
class IpInfo {
  const IpInfo({this.v4, this.v6, this.country, this.countryCode, this.city, this.region, this.isp, this.asn});

  final String? v4;
  final String? v6;
  final String? country;
  final String? countryCode;
  final String? city;
  final String? region;
  final String? isp;

  /// The number of the network the address belongs to, as "AS197207", when a service said it.
  final String? asn;
}

/// What the services see of the connection, in two views. [exit] is the connection itself: with a VPN on, the
/// VPN server's address. [mine] is the user's own network, and is given only with a VPN on, when the Iranian
/// service (which the connection sends straight out) saw an Iranian address that is not the exit's.
class IpView {
  const IpView({this.exit, this.mine});

  final IpInfo? exit;
  final IpInfo? mine;
}

/// One resolver (or the address) the DNS leak test saw.
class DnsLeakEntry {
  const DnsLeakEntry(this.ip, this.country, this.org, [this.asn = '']);

  final String ip;
  final String country;
  final String org;

  /// The network number (AS15169), when known.
  final String asn;
}

class DnsLeakResult {
  const DnsLeakResult(this.address, this.resolvers, this.conclusion);

  /// The public address the test server saw, and the resolvers that asked it.
  final DnsLeakEntry? address;
  final List<DnsLeakEntry> resolvers;
  final String conclusion;
}

HttpClient _client(int? proxyPort) {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  if (proxyPort != null) client.findProxy = (_) => 'PROXY 127.0.0.1:$proxyPort';
  return client;
}

Future<String> _get(Uri uri, int? proxyPort, {Duration timeout = const Duration(seconds: 10)}) async {
  final client = _client(proxyPort);
  try {
    final req = await client.getUrl(uri).timeout(timeout);
    req.headers.set('User-Agent', 'Kumo');
    final res = await req.close().timeout(timeout);
    if (res.statusCode != 200) throw HttpException('HTTP ${res.statusCode}');
    return await res.transform(utf8.decoder).join().timeout(timeout);
  } finally {
    client.close(force: true);
  }
}

bool _isV6(String s) => s.contains(':') && InternetAddress.tryParse(s) != null;

/// The IPv4 and IPv6 addresses (either can be missing) and the place the IPv4 one is in.
/// [proxyPort] sends the requests through the local proxy when the tunnel is not used.
///
/// [askIran] is false while a VPN is connected. The Iranian service below is an Iranian address, and
/// the connection sends Iranian addresses straight out (the bypass rules, or the VPN server itself),
/// so it answers with the user's real address; because it says Iran and the other services say the
/// VPN's country, [chooseIpInfo] would then show the real address as if it were the VPN's.
Future<IpInfo> fetchIpInfo({int? proxyPort, bool askIran = true}) async {
  final results = await Future.wait([_fetchOthers(proxyPort), askIran ? fetchIranInfo(proxyPort) : Future.value(null)]);
  final chosen = chooseIpInfo(results[0] ?? const IpInfo(), results[1]);
  if (chosen.v4 == null && chosen.v6 == null) throw const SocketException('no address');
  return chosen;
}

/// [fetchIpInfo] in two views (see [IpView]). With no VPN it is the user's own network, as before. With a VPN
/// the Iranian service is asked as well: it is sent straight out, so when it sees an Iranian address that is
/// not the exit's, that is the user's own network ([IpView.mine]) and the exit is what the other services saw.
Future<IpView> fetchIpView({int? proxyPort, required bool connected}) async {
  final results = await Future.wait([_fetchOthers(proxyPort), fetchIranInfo(proxyPort)]);
  final view = chooseIpView(results[0], results[1], connected: connected);
  if (view.exit == null && view.mine == null) throw const SocketException('no address');
  return view;
}

/// The decision of [fetchIpView], for [others] (the world's services) and [iran] (the Iranian one).
IpView chooseIpView(IpInfo? others, IpInfo? iran, {required bool connected}) {
  final haveOthers = others != null && (others.v4 != null || others.v6 != null);
  if (!connected) {
    final chosen = chooseIpInfo(others ?? const IpInfo(), iran);
    return chosen.v4 == null && chosen.v6 == null ? const IpView() : IpView(exit: chosen);
  }
  final iranian = iran != null && iran.countryCode == 'IR' && (iran.v4 != null || iran.v6 != null);
  final same = iranian && haveOthers && (iran.v4 == others.v4 || (iran.v6 != null && iran.v6 == others.v6));
  return IpView(exit: haveOthers ? others : null, mine: iranian && !same ? iran : null);
}

/// What the world's services say about this connection (null when none gave an address).
Future<IpInfo?> _fetchOthers(int? proxyPort) async {
  Future<String?> v4() async {
    for (final url in const ['https://api.ipify.org', 'https://ipv4.icanhazip.com']) {
      try {
        final s = (await _get(Uri.parse(url), proxyPort, timeout: const Duration(seconds: 8))).trim();
        if (InternetAddress.tryParse(s)?.type == InternetAddressType.IPv4) return s;
      } catch (_) {}
    }
    return null;
  }

  Future<String?> v6() async {
    for (final url in const ['https://api6.ipify.org', 'https://ipv6.icanhazip.com', 'https://v6.ident.me']) {
      try {
        final s = (await _get(Uri.parse(url), proxyPort, timeout: const Duration(seconds: 6))).trim();
        if (_isV6(s)) return s;
      } catch (_) {}
    }
    return null;
  }

  final results = await Future.wait([v4(), v6()]);
  final ip4 = results[0], ip6 = results[1];
  if (ip4 == null && ip6 == null) return null;
  String? country, code, city, region, isp, asn;
  final lookup = ip4 ?? ip6;
  if (lookup != null) {
    try {
      final j = jsonDecode(await _get(Uri.parse('https://ipwho.is/$lookup'), proxyPort));
      if (j is Map && j['success'] != false) {
        country = j['country'] as String?;
        code = j['country_code'] as String?;
        city = j['city'] as String?;
        region = j['region'] as String?;
        final c = j['connection'];
        if (c is Map) {
          isp = (c['isp'] ?? c['org']) as String?;
          if (c['asn'] != null) asn = 'AS${c['asn']}';
        }
      }
    } catch (_) {}
  }
  return IpInfo(v4: ip4, v6: ip6, country: country, countryCode: code, city: city, region: region, isp: isp, asn: asn);
}

/// The Iranian service's answer about this connection, or null when it fails.
Future<IpInfo?> fetchIranInfo(int? proxyPort) async {
  try {
    final j = jsonDecode(await _get(Uri.parse('https://api.ipmyp.ir/json'), proxyPort,
        timeout: const Duration(seconds: 8)));
    return j is Map ? parseIranInfo(j) : null;
  } catch (_) {
    return null;
  }
}

/// Reads the answer of api.ipmyp.ir (`status`, `query`, `country`, `countryCode`, `regionName`,
/// `city`, `isp`). Null when it says it failed or holds no address.
IpInfo? parseIranInfo(Map j) {
  if (j['status'] != 'success') return null;
  String? text(String key) {
    final v = j[key];
    return v is String && v.trim().isNotEmpty ? v.trim() : null;
  }

  final query = text('query');
  final parsed = query == null ? null : InternetAddress.tryParse(query);
  if (parsed == null) return null;
  return IpInfo(
    v4: parsed.type == InternetAddressType.IPv4 ? query : null,
    v6: parsed.type == InternetAddressType.IPv6 ? query : null,
    country: text('country'),
    countryCode: text('countryCode')?.toUpperCase(),
    city: text('city'),
    region: text('regionName'),
    isp: text('isp') ?? text('org'),
    // "as": "AS197207 Mobile Communication Company of Iran PLC"
    asn: RegExp(r'AS\d+').firstMatch(text('as') ?? '')?.group(0),
  );
}

/// The Iranian service's answer is used only when it says Iran and the other services say another
/// country (they do not see the address of a user in Iran, so their answer is wrong) or gave nothing
/// at all. In every other case the others' answer stands.
IpInfo chooseIpInfo(IpInfo others, IpInfo? iran) {
  if (iran == null || iran.countryCode != 'IR') return others;
  final noAnswer = others.v4 == null && others.v6 == null;
  final code = others.countryCode?.toUpperCase();
  final otherCountry = code != null && code != 'IR';
  if (!noAnswer && !otherCountry) return others;
  return IpInfo(
    // the address the Iranian service saw; the other kind of address (v4 / v6) is kept
    v4: iran.v4 ?? others.v4,
    v6: iran.v6 ?? others.v6,
    country: iran.country,
    countryCode: iran.countryCode,
    city: iran.city,
    region: iran.region,
    isp: iran.isp,
    asn: iran.asn,
  );
}

/// The DNS leak test: asks the system resolver for names of a test domain that only the test
/// server answers, then asks that server which resolvers came to it. The lookups use the
/// device's own resolver on purpose, as an app would. Two waves of lookups are made, and the
/// answer is read again until it stops changing, so a slow or rotating resolver is still seen.
/// Without the proxy, `whoami.akamai.net` (which answers with the address of the resolver that
/// asked) is a second, independent view; its resolver is added when the first test missed it.
///
/// [onResult] gets what the test knows as it learns it (the resolvers seen so far, more with each read, and
/// the last one with the second view added), so a page can show the servers as they are found.
/// [onStep] says which part the test is in.
Future<DnsLeakResult> runDnsLeakTest(
    {int? proxyPort, void Function(DnsLeakResult partial)? onResult, void Function(DnsLeakStep step)? onStep}) async {
  onStep?.call(DnsLeakStep.preparing);
  final id = (await _get(Uri.parse('https://bash.ws/id'), proxyPort)).trim();
  if (id.isEmpty || id.length > 64) throw const FormatException('bad id');
  onStep?.call(DnsLeakStep.asking);
  final random = Random();
  // With the local proxy (VPN without the tunnel) the names are given to the proxy, which looks
  // them up through the VPN: that is the lookup an app using the connection causes. With the
  // tunnel, or with no VPN, the device's own resolver is asked, as an app would.
  Future<List<InternetAddress>> lookup(String name) async {
    if (proxyPort == null) {
      try {
        return await InternetAddress.lookup(name).timeout(const Duration(seconds: 6));
      } catch (_) {
        return const [];
      }
    }
    final client = _client(proxyPort);
    try {
      final req = await client.getUrl(Uri.parse('http://$name/')).timeout(const Duration(seconds: 6));
      await (await req.close().timeout(const Duration(seconds: 6))).drain<void>().timeout(const Duration(seconds: 6));
    } catch (_) {
      // only the lookup matters, not the answer
    } finally {
      client.close(force: true);
    }
    return const [];
  }

  Future<void> wave() => Future.wait([
        for (var i = 1; i <= 10; i++) lookup('${i + random.nextInt(100000) * 10}.$id.bash.ws'),
      ]);

  final akamai = proxyPort == null ? lookup('whoami.akamai.net') : Future.value(const <InternetAddress>[]);
  // The lookups go on in the background while the answer is read, so the servers are shown as they are found
  // and not when the last lookup is over.
  var wavesDone = false;
  unawaited((() async {
    await wave();
    await Future<void>.delayed(const Duration(milliseconds: 600));
    await wave();
  })()
      .whenComplete(() => wavesDone = true));

  // Read the answer every moment; once the lookups are over, until two reads in a row agree (at most twenty).
  DnsLeakResult? last;
  var same = 0;
  for (var reads = 1; reads <= 20; reads++) {
    await Future<void>.delayed(const Duration(milliseconds: 700));
    DnsLeakResult now;
    try {
      now = parseDnsLeak(await _get(Uri.parse('https://bash.ws/dnsleak/test/$id?json'), proxyPort));
    } catch (_) {
      if (wavesDone && last != null && reads >= 6) break;
      continue;
    }
    final grew = last == null ||
        now.resolvers.map((e) => e.ip).toSet().length != last.resolvers.map((e) => e.ip).toSet().length;
    if (grew && now.resolvers.isNotEmpty) onResult?.call(now);
    if (wavesDone) onStep?.call(DnsLeakStep.settling);
    same = !grew && now.resolvers.isNotEmpty ? same + 1 : 0;
    last = now;
    if (wavesDone && same >= 1) break;
  }
  if (last == null) throw const FormatException('no answer');

  // The second view: the resolver Akamai saw.
  final resolvers = List<DnsLeakEntry>.of(last.resolvers);
  try {
    for (final a in await akamai) {
      final ip = a.address;
      if (a.type != InternetAddressType.IPv4 || resolvers.any((e) => e.ip == ip)) continue;
      final j = jsonDecode(await _get(Uri.parse('https://ipwho.is/$ip'), proxyPort));
      if (j is Map && j['success'] != false) {
        final c = j['connection'];
        resolvers.add(DnsLeakEntry(
            ip,
            '${j['country'] ?? ''}',
            c is Map ? '${c['org'] ?? c['isp'] ?? ''}' : '',
            c is Map && c['asn'] != null ? 'AS${c['asn']}' : ''));
      }
    }
  } catch (_) {}
  final done = DnsLeakResult(last.address, resolvers, last.conclusion);
  onResult?.call(done);
  return done;
}

/// The part of the DNS leak test that is running.
enum DnsLeakStep { preparing, asking, settling }

/// Reads the answer of bash.ws.
DnsLeakResult parseDnsLeak(String body) {
  final list = jsonDecode(body);
  if (list is! List) throw const FormatException('bad answer');
  DnsLeakEntry? address;
  final resolvers = <DnsLeakEntry>[];
  var conclusion = '';
  for (final e in list) {
    if (e is! Map) continue;
    // "asn" is "AS13335 CloudFlare Inc": the number is kept apart from the name.
    final asn = RegExp(r'AS\d+').firstMatch('${e['asn'] ?? ''}')?.group(0) ?? '';
    final entry = DnsLeakEntry('${e['ip'] ?? ''}', '${e['country_name'] ?? ''}', '${e['org'] ?? ''}', asn);
    switch (e['type']) {
      case 'ip':
        address = entry;
      case 'dns':
        resolvers.add(entry);
      case 'conclusion':
        conclusion = entry.ip;
    }
  }
  return DnsLeakResult(address, resolvers, conclusion);
}

/// What the test decided.
enum DnsLeakVerdict { ok, possible, leak, unknown }

/// How each resolver is judged: [safe] (the VPN's own network, or the same country as the VPN
/// address), [publicDns] (a big public resolver answering from another country: probably the
/// connection is fine) or [leak] (a resolver of another country that is nobody's public service:
/// most likely the network's own).
enum DnsEntryKind { safe, publicDns, leak }

/// The name of the big public DNS service a resolver belongs to, or null.
String? publicDnsName(DnsLeakEntry e) {
  final s = '${e.org} ${e.asn}'.toLowerCase();
  const names = {
    'google': 'Google',
    'cloudflare': 'Cloudflare',
    'quad9': 'Quad9',
    'opendns': 'OpenDNS',
    'cisco': 'OpenDNS',
    'adguard': 'AdGuard',
    'nextdns': 'NextDNS',
    'cleanbrowsing': 'CleanBrowsing',
    'controld': 'Control D',
    'verisign': 'Verisign',
    'level 3': 'Level 3',
    'akamai': 'Akamai',
    'yandex': 'Yandex',
  };
  for (final n in names.entries) {
    if (s.contains(n.key)) return n.value;
  }
  return null;
}

/// Decides whether the resolvers that answered show a DNS leak. The address the test saw is the
/// VPN's; a resolver on the same network or in the same country as it is fine.
({DnsLeakVerdict verdict, Map<DnsLeakEntry, DnsEntryKind> kinds}) judgeDnsLeak(DnsLeakResult r) {
  final home = r.address;
  final kinds = <DnsLeakEntry, DnsEntryKind>{};
  if (home == null || home.country.isEmpty || r.resolvers.isEmpty) {
    return (verdict: DnsLeakVerdict.unknown, kinds: kinds);
  }
  bool sameNetwork(DnsLeakEntry e) =>
      e.ip == home.ip ||
      (e.asn.isNotEmpty && e.asn == home.asn) ||
      (e.org.isNotEmpty && e.org.toLowerCase() == home.org.toLowerCase());
  for (final e in r.resolvers) {
    if (sameNetwork(e) || e.country.isEmpty || e.country == home.country) {
      kinds[e] = DnsEntryKind.safe;
    } else if (publicDnsName(e) != null) {
      kinds[e] = DnsEntryKind.publicDns;
    } else {
      kinds[e] = DnsEntryKind.leak;
    }
  }
  final verdict = kinds.values.contains(DnsEntryKind.leak)
      ? DnsLeakVerdict.leak
      : kinds.values.contains(DnsEntryKind.publicDns)
          ? DnsLeakVerdict.possible
          : DnsLeakVerdict.ok;
  return (verdict: verdict, kinds: kinds);
}