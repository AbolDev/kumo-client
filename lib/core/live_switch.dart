import 'dart:convert';

import 'proxy_config.dart';

// Changing the server of a connection that runs, without ending it: the core is started with some other servers beside the chosen
// one, all behind a `selector` (see `buildSingBoxConfig`), and is told over its control API to use another of them.

/// How many other servers a connection takes along.
const spareLimit = 40;

/// Whether [c] can be one of the servers of such a connection: one the core carries by itself, with nothing that starts with the
/// core (a WireGuard one makes its tunnel at once, and two with the same key disturb each other) and nothing that another program
/// carries or checks. [core] is the default core of the settings.
bool switchesLive(ProxyConfig c, String core) =>
    c.canSingBox &&
    !c.isOpenVpn &&
    !c.isMozilla &&
    !c.isAmnezia &&
    !c.isDnsTunnel &&
    !c.pinned &&
    !c.badRealityKey &&
    !c.useXray(core) &&
    ![c.outbound, ...c.inner].any((o) => o['type'] == 'wireguard');

/// [config] (one with the selector) as it would be had the server [tag] been the chosen one, for whoever starts it again later (the
/// phone's tile and its Reconnect button). [config] itself when it has no such server.
String switchedConfig(String config, String tag) {
  final root = jsonDecode(config);
  final outs = root is Map ? root['outbounds'] : null;
  if (outs is! List) return config;
  final group = outs.whereType<Map>().where((o) => o['tag'] == 'proxy' && o['type'] == 'selector').firstOrNull;
  final own = outs.whereType<Map>().where((o) => o['tag'] == tag).firstOrNull;
  if (group == null || own == null || !(group['outbounds'] as List).contains(tag)) return config;
  group['default'] = tag;
  // (The widgets read the protocol from the first server of the list.)
  outs.remove(own);
  outs.insert(outs.indexOf(group) + 1, own);
  return const JsonEncoder.withIndent('  ').convert(root);
}

/// Whether [error] is the core refusing one of the servers it was given (and not, say, a port or a permission).
bool refusedServer(String error) => RegExp(r'outbounds?\[\d+\]').hasMatch(error);

/// The connections of [connections] (the core's answer to `/connections`) that go over the server [tag]: how much each has carried.
Map<String, int> carriedBy(Object? connections, String tag) {
  final list = connections is Map ? connections['connections'] : null;
  if (list is! List) return const {};
  return {
    for (final c in list.whereType<Map>())
      if (c['chains'] is List && (c['chains'] as List).contains(tag))
        '${c['id']}': ((c['upload'] as num?)?.toInt() ?? 0) + ((c['download'] as num?)?.toInt() ?? 0),
  };
}
