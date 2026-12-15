import 'dart:io' show Platform;

import 'ad_lists.dart';

import 'routing_rules.dart';

/// How apps are routed: everything, only the chosen apps, or everything except them.
enum AppMode { all, only, except }

/// DNS servers the user can pick; every one of them is reached through the proxy.
class DnsPreset {
  const DnsPreset(this.id, this.name, this.address);
  final String id;
  final String name;

  /// `https://host/path` = DNS over HTTPS, `h3://host/path` = DoH over HTTP/3, `tls://host` =
  /// DNS over TLS, `quic://host` = DNS over QUIC, `tcp://host` = plain DNS over TCP, otherwise
  /// plain UDP.
  final String address;
}

const dnsPresets = [
  DnsPreset('cloudflare', 'Cloudflare', 'https://1.1.1.1/dns-query'),
  DnsPreset('google', 'Google', 'https://8.8.8.8/dns-query'),
  DnsPreset('quad9', 'Quad9', 'https://9.9.9.9/dns-query'),
  DnsPreset('adguard', 'AdGuard', 'https://dns.adguard-dns.com/dns-query'),
  DnsPreset('cloudflare-dot', 'Cloudflare (DoT)', 'tls://1.1.1.1'),
  DnsPreset('google-dot', 'Google (DoT)', 'tls://8.8.8.8'),
  DnsPreset('cloudflare-h3', 'Cloudflare (DoH3)', 'h3://1.1.1.1/dns-query'),
  DnsPreset('adguard-quic', 'AdGuard (DoQ)', 'quic://dns.adguard-dns.com'),
  DnsPreset('cloudflare-tcp', 'Cloudflare (TCP)', 'tcp://1.1.1.1'),
];

/// Whether [address] can be used as the DNS server: a host or IP (with an optional port) for plain
/// UDP, or `https://`, `h3://`, `tls://`, `quic://`, `tcp://`, `udp://` followed by a host, an
/// optional port and, for the HTTPS kinds, a path.
bool isValidDnsAddress(String address) {
  final a = address.trim();
  if (a.isEmpty || a.contains(RegExp(r'\s'))) return false;
  bool validPort(int? p) => p == null || (p >= 1 && p <= 65535);
  final scheme = RegExp(r'^(https|h3|tls|quic|tcp|udp)://').firstMatch(a)?[1];
  if (scheme != null) {
    final uri = Uri.tryParse(a);
    if (uri == null || uri.host.isEmpty) return false;
    return validPort(uri.hasPort ? uri.port : null);
  }
  if (a.contains('://')) return false;
  // [::1] or ::1 (an IPv6 address), a name or an IPv4 address, each with an optional :port
  if (a.startsWith('[')) return RegExp(r'^\[[0-9a-fA-F:.]+\](:\d{1,5})?$').hasMatch(a);
  if (a.contains(':') && a.indexOf(':') != a.lastIndexOf(':')) {
    return RegExp(r'^[0-9a-fA-F:.]+$').hasMatch(a);
  }
  final m = RegExp(r'^([A-Za-z0-9._-]+)(?::(\d{1,5}))?$').firstMatch(a);
  return m != null && validPort(m[2] == null ? null : int.parse(m[2]!));
}

/// Multiplexing protocols sing-box offers on the TCP-based outbounds.
const muxProtocols = ['h2mux', 'smux', 'yamux'];

/// Where the CA certificates for checking servers come from.
const certStores = ['system', 'mozilla', 'chrome'];

/// Android: how the phone picks between Wi-Fi and mobile data for the connection.
const networkStrategies = ['default', 'hybrid', 'fallback'];

/// The network stack of the tunnel (sing-box stack): mixed carries TCP through the system and UDP through gVisor (fast), gvisor
/// does it all in the program (slower, but it asks less of the system: for a computer where the tunnel does not work), system all
/// through the system.
const tunStacks = ['mixed', 'gvisor', 'system'];

/// How names are turned into addresses (sing-box strategy): what the core prefers when a name has both kinds.
const domainStrategies = ['default', 'prefer_ipv4', 'ipv4_only', 'prefer_ipv6'];

/// The networks of [values] that are written as an IP address or network (e.g. 10.0.0.0/8), one each, as address/prefix.
List<String> cleanTunExclude(Iterable<String> values) {
  final out = <String>[];
  for (final v in values) {
    final r = parseRouteRule(v);
    if (r != null && r.kind == RuleKind.ip && !out.contains(r.value)) out.add(r.value);
  }
  return out;
}

/// The core a server is run with when both can carry it.
const cores = ['singbox', 'xray'];

/// The ways to download the rule lists ([NetOptions.listsRoute]).
const listsRoutes = ['auto', 'tunnel', 'direct'];

/// Countries whose sites can go direct (code, English name).
const bypassCountries = {
  'ir': 'Iran',
  'cn': 'China',
  'ru': 'Russia',
  'tr': 'Turkey',
  'ae': 'United Arab Emirates',
  'sa': 'Saudi Arabia',
  'iq': 'Iraq',
  'af': 'Afghanistan',
  'pk': 'Pakistan',
  'in': 'India',
  'bd': 'Bangladesh',
  'eg': 'Egypt',
  'by': 'Belarus',
  'kz': 'Kazakhstan',
  'uz': 'Uzbekistan',
  'az': 'Azerbaijan',
  'ua': 'Ukraine',
  'vn': 'Vietnam',
  'th': 'Thailand',
  'id': 'Indonesia',
  'my': 'Malaysia',
  'kr': 'South Korea',
  'jp': 'Japan',
  'de': 'Germany',
  'fr': 'France',
  'gb': 'United Kingdom',
  'us': 'United States',
  'ca': 'Canada',
  'br': 'Brazil',
  'mx': 'Mexico',
};

/// uTLS fingerprints sing-box knows; '' keeps each config's own choice.
const fingerprints = [
  '',
  'chrome',
  'firefox',
  'safari',
  'edge',
  'ios',
  'android',
  'random',
  'randomized',
];

/// How much the core logs, quietest first; the first is the default.
const logLevels = ['error', 'warn', 'info', 'debug'];

/// Warnings show what goes wrong (a server that refuses, a rule that fails) without the noise
/// and the extra work of the chattier levels.
const defaultLogLevel = 'warn';

/// The tunnel's packet size when the user has not chosen one.
const defaultMtu = 1500;

/// Everything in Settings that changes how traffic is carried.
class NetOptions {
  /// Puts the options of one section of Settings > Network ([id]: network, routing, dns, ads, advanced)
  /// back to what a new install has.
  void resetSection(String id) {
    final d = NetOptions();
    switch (id) {
      case 'network':
        tun = d.tun;
        proxyPort = d.proxyPort;
        keepProxy = d.keepProxy;
        proxyUser = d.proxyUser;
        proxyPassword = d.proxyPassword;
        killSwitch = d.killSwitch;
        failover = d.failover;
        shareLan = d.shareLan;
        lanPort = d.lanPort;
        lanUser = d.lanUser;
        lanPassword = d.lanPassword;
      case 'routing':
        appMode = d.appMode;
        apps = [];
        bypass = [];
        listsRoute = d.listsRoute;
        directRules = [];
        proxyRules = [];
        blockRules = [];
      case 'dns':
        dns = d.dns;
        customDns = d.customDns;
        fakeIp = d.fakeIp;
        encryptedLookup = d.encryptedLookup;
        domainStrategy = d.domainStrategy;
        strictDns = d.strictDns;
        blockStun = d.blockStun;
      case 'ads':
        blockAds = d.blockAds;
        adsLevel = d.adsLevel;
        adAllow = [];
        blockCookieBanners = d.blockCookieBanners;
        blockAffiliate = d.blockAffiliate;
        blockPublicDoh = d.blockPublicDoh;
      case 'advanced':
        tlsFragment = d.tlsFragment;
        tlsRecordFragment = d.tlsRecordFragment;
        mux = d.mux;
        muxProtocol = d.muxProtocol;
        tcpFastOpen = d.tcpFastOpen;
        tcpMultiPath = d.tcpMultiPath;
        connectTimeout = d.connectTimeout;
        networkStrategy = d.networkStrategy;
        mtu = d.mtu;
        tunStack = d.tunStack;
        tunIpv6 = d.tunIpv6;
        tunExclude = [];
        tunNat = d.tunNat;
        udpTimeout = d.udpTimeout;
        fingerprint = d.fingerprint;
        chain = d.chain;
    }
  }

  NetOptions();

  /// Tunnel the whole device: on by default on Android, off on the desktop (where it needs
  /// administrator rights). Off: a local proxy only, also set as the system proxy on the desktop.
  bool tun = Platform.isAndroid;
  int proxyPort = 2080;

  AppMode appMode = AppMode.all;

  /// Package names on Android, process names (like chrome.exe) on Windows.
  List<String> apps = [];

  /// Two-letter country codes (lower case) whose addresses and sites skip the VPN.
  List<String> bypass = [];

  String dns = 'cloudflare';
  String customDns = '';

  bool tlsFragment = false;
  bool mux = false;
  /// 1500 fits an ordinary network without splitting the packets that UDP-based protocols (Hysteria,
  /// TUIC, WireGuard, QUIC) send through the tunnel; 9000, the old default, was dropped or split by
  /// many networks.
  int mtu = defaultMtu;
  String tunStack = tunStacks.first;

  /// Whether the tunnel has an IPv6 address (off: only IPv4 goes through it, and names are answered with no IPv6 address).
  bool tunIpv6 = true;

  /// Networks that stay outside the tunnel (e.g. 192.168.0.0/16): they are reached directly.
  List<String> tunExclude = [];

  /// Endpoint-independent NAT of the tunnel's UDP (some games and calls need it).
  bool tunNat = false;

  /// Seconds an idle UDP flow of the tunnel is kept (0: the core's own).
  int udpTimeout = 0;

  String domainStrategy = domainStrategies.first;
  String fingerprint = '';

  /// Log level of the core (sing-box, and Xray when it runs).
  String logLevel = defaultLogLevel;

  /// The core for a server both can carry: sing-box (default) or Xray. A server only one of
  /// them can carry always uses that one. Xray runs one chosen server at a time; the automatic
  /// group is always sing-box.
  String core = cores.first;

  /// Multiplexing protocol when MUX is on, and a TLS record split besides the handshake split.
  String muxProtocol = muxProtocols.first;
  bool tlsRecordFragment = false;

  /// Socket options for the connections to the server.
  bool tcpFastOpen = false;
  bool tcpMultiPath = false;

  /// Seconds to wait for a server to connect; 0 keeps the core's own default.
  int connectTimeout = 0;

  /// The CA list used to check servers (system / mozilla / chrome).
  String certStore = certStores.first;

  /// Look up names with fake addresses (TUN only): the real lookup happens at the server.
  bool fakeIp = false;

  /// Refuse the addresses of advertising and tracking sites (a ready-made list that is
  /// downloaded). Works with the local proxy too, not only the tunnel.
  bool blockAds = false;

  /// How much "Block ads and trackers" blocks: 'standard' or 'strong' (see ad_lists.dart).
  String adsLevel = defaultAdLevel;

  /// Names that ad blocking never blocks (a site or app that broke with a list).
  List<String> adAllow = [];

  /// With ad blocking: also hide cookie-consent banners, and block affiliate links (both off).
  bool blockCookieBanners = false;
  bool blockAffiliate = false;

  /// At the strong and max levels: refuse public encrypted-DNS servers (by name and by address), so
  /// that apps cannot hide the ad names they ask for. Off for a phone whose Private DNS names one.
  bool blockPublicDoh = true;

  /// Where the rule lists (ads, countries) are downloaded: 'auto' (through the connection when it is
  /// up, else directly), 'tunnel' (only through the connection) or 'direct' (the user's own network).
  String listsRoute = 'auto';

  /// Keep every name lookup inside the VPN: the server names and the DNS server itself are
  /// looked up over encrypted DNS instead of the network's own resolver, and DNS over TLS that
  /// would skip the tunnel's resolver is refused.
  bool strictDns = false;

  /// Before a connection the names of the chosen servers are looked up over encrypted DNS (1.1.1.1,
  /// then 8.8.8.8), and by the system's resolver when those do not answer, so that the network's
  /// resolver is asked as little as possible and cannot hand out a wrong address. On by default;
  /// not used with [strictDns], which never falls back to the network.
  bool encryptedLookup = true;

  /// Refuse STUN, which browsers use for WebRTC and which can show the address of the network
  /// instead of the VPN's.
  bool blockStun = false;

  /// Let the core set its own clock from a time server (protocols with time checks need it).
  bool ntp = false;

  /// Android: how Wi-Fi and mobile data are used together.
  String networkStrategy = networkStrategies.first;

  /// Your own JSON, merged into every sing-box proxy outbound and into the stream settings of
  /// the Xray outbound (for options the app has no switch for: fragmenting, final masks ...).
  String extraSingbox = '';
  String extraXray = '';

  /// Domains and addresses the user sends straight out, or always through the VPN, whatever the
  /// country and app settings say (stored as `example.com` or `10.0.0.0/8`).
  List<String> directRules = [];
  List<String> proxyRules = [];

  /// Domains, addresses and ports that are always refused (an ad and tracker block list).
  List<String> blockRules = [];

  /// Share the connection with other devices on the same network: a second proxy that listens on
  /// all addresses, always with a user name and password.
  bool shareLan = false;
  int lanPort = 2081;
  String lanUser = 'kumo';
  String lanPassword = '';

  /// Block the internet when the connection drops instead of leaking the real address.
  bool killSwitch = false;

  /// Move to the next best server when the current one stops answering.
  bool failover = true;

  /// Link of a server every connection goes through first (a proxy chain). Empty = none.
  String chain = '';

  /// Windows: hide to the tray when the window is closed, and start with Windows.
  bool minimizeToTray = true;
  bool startWithWindows = false;

  /// Desktop: the local proxy keeps running after the VPN is turned off (without the tunnel and
  /// without being set as the system proxy).
  bool keepProxy = false;

  /// A login for the local proxy while the tunnel is used or the proxy is kept running. Empty: none.
  String proxyUser = '';
  String proxyPassword = '';

  String get dnsAddress {
    if (dns == 'custom' && customDns.trim().isNotEmpty) return customDns.trim();
    return dnsPresets
        .firstWhere((p) => p.id == dns, orElse: () => dnsPresets.first)
        .address;
  }

  Map<String, dynamic> toJson() => {
        'tun': tun,
        'proxyPort': proxyPort,
        'appMode': appMode.name,
        'apps': apps,
        'bypass': bypass,
        'dns': dns,
        'customDns': customDns,
        'tlsFragment': tlsFragment,
        'mux': mux,
        'mtu': mtu,
        'tunStack': tunStack,
        'tunIpv6': tunIpv6,
        'tunExclude': tunExclude,
        'tunNat': tunNat,
        'udpTimeout': udpTimeout,
        'domainStrategy': domainStrategy,
        'fingerprint': fingerprint,
        'logLevel': logLevel,
        'core': core,
        'muxProtocol': muxProtocol,
        'tlsRecordFragment': tlsRecordFragment,
        'tcpFastOpen': tcpFastOpen,
        'tcpMultiPath': tcpMultiPath,
        'connectTimeout': connectTimeout,
        'certStore': certStore,
        'fakeIp': fakeIp,
        'blockAds': blockAds,
        'adsLevel': adsLevel,
        'adAllow': adAllow,
        'blockCookieBanners': blockCookieBanners,
        'blockAffiliate': blockAffiliate,
        'blockPublicDoh': blockPublicDoh,
        'listsRoute': listsRoute,
        'strictDns': strictDns,
        'encryptedLookup': encryptedLookup,
        'blockStun': blockStun,
        'ntp': ntp,
        'networkStrategy': networkStrategy,
        'extraSingbox': extraSingbox,
        'extraXray': extraXray,
        'directRules': directRules,
        'proxyRules': proxyRules,
        'blockRules': blockRules,
        'shareLan': shareLan,
        'lanPort': lanPort,
        'lanUser': lanUser,
        'lanPassword': lanPassword,
        'killSwitch': killSwitch,
        'failover': failover,
        'chain': chain,
        'minimizeToTray': minimizeToTray,
        'startWithWindows': startWithWindows,
        'keepProxy': keepProxy,
        'proxyUser': proxyUser,
        'proxyPassword': proxyPassword,
      };

  void load(Map<String, dynamic> j) {
    bool flag(String k, bool d) => j[k] is bool ? j[k] as bool : d;
    tun = flag('tun', Platform.isAndroid);
    final port = j['proxyPort'];
    if (port is int && port > 0 && port < 65536) proxyPort = port;
    appMode = AppMode.values.firstWhere((m) => m.name == j['appMode'],
        orElse: () => AppMode.all);
    final list = j['apps'];
    if (list is List) apps = list.whereType<String>().toList();
    final countries = j['bypass'];
    if (countries is List) {
      bypass = countries.whereType<String>().map((c) => c.toLowerCase()).toList();
    } else if (flag('bypassIran', false)) {
      bypass = ['ir'];
    }
    dns = j['dns'] is String ? j['dns'] as String : 'cloudflare';
    customDns = j['customDns'] is String ? j['customDns'] as String : '';
    tlsFragment = flag('tlsFragment', false);
    mux = flag('mux', false);
    final m = j['mtu'];
    // 9000 was the default of the earlier versions, not a choice: it moves to the new default.
    if (m is int && m >= 1280 && m <= 9000) mtu = m == 9000 ? defaultMtu : m;
    final fp = j['fingerprint'];
    fingerprint = fp is String && fingerprints.contains(fp) ? fp : '';
    final level = j['logLevel'];
    logLevel = level is String && logLevels.contains(level) ? level : defaultLogLevel;
    List<String> rules(Object? v) =>
        v is List ? v.whereType<String>().map(normalizeRouteRule).whereType<String>().toList() : [];
    directRules = rules(j['directRules']);
    proxyRules = rules(j['proxyRules']);
    blockRules = rules(j['blockRules']);
    String pick(String key, List<String> allowed) =>
        j[key] is String && allowed.contains(j[key]) ? j[key] as String : allowed.first;
    core = pick('core', cores);
    muxProtocol = pick('muxProtocol', muxProtocols);
    certStore = pick('certStore', certStores);
    networkStrategy = pick('networkStrategy', networkStrategies);
    tunStack = pick('tunStack', tunStacks);
    domainStrategy = pick('domainStrategy', domainStrategies);
    tunIpv6 = flag('tunIpv6', true);
    tunNat = flag('tunNat', false);
    tunExclude = j['tunExclude'] is List ? cleanTunExclude((j['tunExclude'] as List).whereType<String>()) : [];
    final ut = j['udpTimeout'];
    udpTimeout = ut is int && ut >= 10 && ut <= 3600 ? ut : 0;
    tlsRecordFragment = flag('tlsRecordFragment', false);
    tcpFastOpen = flag('tcpFastOpen', false);
    tcpMultiPath = flag('tcpMultiPath', false);
    fakeIp = flag('fakeIp', false);
    blockAds = flag('blockAds', false);
    adsLevel = adLevels.contains(j['adsLevel']) ? j['adsLevel'] as String : defaultAdLevel;
    blockCookieBanners = flag('blockCookieBanners', false);
    blockAffiliate = flag('blockAffiliate', false);
    blockPublicDoh = flag('blockPublicDoh', true);
    listsRoute = listsRoutes.contains(j['listsRoute']) ? j['listsRoute'] as String : 'auto';
    adAllow = j['adAllow'] is List ? cleanAllowList((j['adAllow'] as List).whereType<String>()) : [];
    strictDns = flag('strictDns', false);
    encryptedLookup = flag('encryptedLookup', true);
    blockStun = flag('blockStun', false);
    ntp = flag('ntp', false);
    final timeout = j['connectTimeout'];
    connectTimeout = timeout is int && timeout >= 0 && timeout <= 120 ? timeout : 0;
    extraSingbox = j['extraSingbox'] is String ? j['extraSingbox'] as String : '';
    extraXray = j['extraXray'] is String ? j['extraXray'] as String : '';
    shareLan = flag('shareLan', false);
    final lp = j['lanPort'];
    if (lp is int && lp > 1023 && lp < 65536) lanPort = lp;
    lanUser = j['lanUser'] is String && (j['lanUser'] as String).isNotEmpty
        ? j['lanUser'] as String
        : 'kumo';
    lanPassword = j['lanPassword'] is String ? j['lanPassword'] as String : '';
    killSwitch = flag('killSwitch', false);
    failover = flag('failover', true);
    chain = j['chain'] is String ? j['chain'] as String : '';
    minimizeToTray = flag('minimizeToTray', true);
    startWithWindows = flag('startWithWindows', false);
    keepProxy = flag('keepProxy', false);
    proxyUser = j['proxyUser'] is String ? j['proxyUser'] as String : '';
    proxyPassword = j['proxyPassword'] is String ? j['proxyPassword'] as String : '';
  }
}
