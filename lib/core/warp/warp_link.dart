import 'warp_profile.dart';
import 'warp_register.dart';

/// The `warp-masque://` link of a MASQUE account for the MASQUE [method] (`masque-h2`, `masque-h3` or one of them over IPv6).
///
/// [fingerprint] is the uTLS fingerprint of the TLS hello (`chrome`, `firefox`, ...); empty keeps Xray's own.
/// Xray applies it over HTTP/2 only. [sni] is the name of the server in the hello; empty is [masqueSniDefault].
/// A way over IPv6 reaches [masqueDefaultEndpointV6] (an IPv6 address goes between brackets in the link).
String masqueLink(WarpMasqueAccount account, WarpMethod method,
    {String? endpoint, String name = 'WARP', String fingerprint = '', String sni = ''}) {
  final h3 = method.kind == 'masque-h3';
  final host = endpoint ?? (isMasqueV6(method) ? masqueDefaultEndpointV6 : account.endpoint);
  final query = {
    'priv': account.privateKey,
    'pub': account.edgeKey,
    'address': '${account.v4}/32,${account.v6}/128',
    'alpn': h3 ? 'h3' : 'h2',
    'sni': sni.trim().isEmpty ? masqueSniDefault : sni.trim(),
    if (fingerprint.isNotEmpty) 'fp': fingerprint,
  };
  final text = query.entries.map((e) => '${e.key}=${Uri.encodeQueryComponent(e.value)}').join('&');
  final shown = host.contains(':') && !host.startsWith('[') ? '[$host]' : host;
  return 'warp-masque://$shown:443?$text#${Uri.encodeComponent('$name ${method.id}')}';
}

/// The settings of AmneziaWG a WARP link gets when the user turns "AmneziaWG" on: four junk packets of 40 to 70 bytes.
const warpAmneziaSettings = {'jc': '4', 'jmin': '40', 'jmax': '70'};

/// The `wireguard://` link of a WARP account for one [method] of the profile, towards [endpoint]'s
/// [portIndex]-th port. A method with noise adds `noise=`: the server is then reached through Xray,
/// which sends the noise before the first packet of the tunnel (see buildXrayConfig).
String warpLink(WarpAccount account, WarpMethod method, WarpEndpoint endpoint, int portIndex,
    {String name = 'WARP', bool amnezia = false}) {
  final port = endpoint.ports[portIndex % endpoint.ports.length];
  final query = <String, String>{
    'publickey': account.peerPublicKey,
    'address': '${account.v4}/32,${account.v6}/128',
    'mtu': '1280',
    'reserved': account.reserved.join(','),
    // AmneziaWG: junk packets before the handshake. Cloudflare ignores them and passes the handshake that follows; only these
    // three settings may be used (WARP does not know the other padding and header settings). Not with noise: Xray carries that.
    if (amnezia && method.kind == 'wg-plain') ...warpAmneziaSettings,
    if (method.kind == 'wg-noise' && method.noise.isNotEmpty) 'noise': method.noise.map((n) => n.spec).join(','),
  };
  final text = query.entries
      .map((e) => '${e.key}=${Uri.encodeQueryComponent(e.value)}')
      .join('&');
  return 'wireguard://${Uri.encodeComponent(account.privateKey)}@${endpoint.ip}:$port'
      '?$text#${Uri.encodeComponent(name)}';
}
