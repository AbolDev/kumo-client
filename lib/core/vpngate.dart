import 'proxy_config.dart';
import 'sources.dart';

/// The OpenVPN servers of VPN Gate (run by volunteers, University of Tsukuba), all of them. vpngate.net itself
/// cannot be opened from Iran, so a repository (github.com/AbolDev/vpngate-mirror) copies the list every few
/// hours and it is taken from GitHub and its mirrors.
const kVpnGateSources = <String>[
  'https://cdn.jsdelivr.net/gh/AbolDev/vpngate-mirror@main/servers.txt',
  'https://gcore.jsdelivr.net/gh/AbolDev/vpngate-mirror@main/servers.txt',
  'https://fastly.jsdelivr.net/gh/AbolDev/vpngate-mirror@main/servers.txt',
  'https://raw.githubusercontent.com/AbolDev/vpngate-mirror/main/servers.txt',
];

/// What the servers of this list are called (the name starts with the flag; the text marks them so a
/// refresh can replace the earlier ones).
const vpnGateMark = 'VPN Gate';

Future<List<String>> fetchVpnGate() async =>
    [for (final l in (await fetchFromSources(sources: kVpnGateSources)).links) withoutVpnGateSpeed(l)];

/// The link of a VPN Gate server without the speed at the end of its name ("VPN Gate JP 291 Mbps" becomes "VPN Gate JP"):
/// it is what VPN Gate once measured, not what the user gets.
String withoutVpnGateSpeed(String link) {
  final hash = link.lastIndexOf('#');
  if (hash < 0) return link;
  final name = link.substring(hash + 1).replaceFirst(RegExp(r'(%20|\+| )+\d+(\.\d+)?(%20|\+| )*Mbps$', caseSensitive: false), '');
  return '${link.substring(0, hash + 1)}$name';
}

/// A server of the VPN Gate list with the login VPN Gate publishes for all of them (vpn / vpn), so that none is asked for. Only the
/// servers of the list get it, not one the user added that has the same name; its link stays as it is.
///
/// Their files leave `auth-user-pass` out (it is there but commented), yet many of them answer AUTH_FAILED to a client that sends no
/// login: every one is given it, and withLogin (ovpn_runner.dart) then adds the line. It is always this one: a login saved on such a
/// server earlier (by the dialog that once asked for it, often left empty) is refused by them.
ProxyConfig withVpnGateLogin(ProxyConfig c) {
  final s = c.ovpn;
  if (s == null || (s.username == 'vpn' && s.password == 'vpn')) return c;
  return c.withOvpn(OvpnServer(s.profile, username: 'vpn', password: 'vpn', keyPassword: s.keyPassword));
}
