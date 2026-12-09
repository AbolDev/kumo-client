import 'proxy_config.dart';

// Proxy chains: the traffic of a server goes through other servers on the way in (before it), on the way out (after it), or both.
//
//   you -> [before ...] -> the server -> [after ...] -> the internet
//
// The first hops are what the server is reached through (the old "chain"); the last ones are what the traffic leaves through,
// so the sites see the address of the last hop. A hop is the text of a link, or [chainWarp] (the way of WARP in use).
//
// A rule is set for the whole app, for a group of servers (a subscription) or for one server, and the nearest one wins, for
// each side on its own.

/// The hop that stands for the way of WARP in use, whichever it is when the connection is made.
const chainWarp = 'kumo:warp';

/// A hop of one way of WARP (MASQUE over HTTP/2, WireGuard, ...): this text and the name of its server in the WARP group. The
/// server is looked up by its name when the connection is made, since its link changes with the account.
const chainWarpWay = 'kumo:warp#';

/// The hop of the WARP server named [name].
String warpWayHop(String name) => '$chainWarpWay$name';

/// Whether [hop] is WARP: the way in use, or one way of it.
bool isWarpHop(String hop) => hop == chainWarp || hop.startsWith(chainWarpWay);

/// The name a WARP hop is shown with: 'WARP' for the way in use, else the name of its server.
String warpHopName(String hop) => hop.startsWith(chainWarpWay) ? hop.substring(chainWarpWay.length) : 'WARP';

/// A hop of one place of the Firefox VPN: this text and the name of its server in the Firefox VPN group. Like a way of WARP, the
/// server is looked up by its name when the connection is made: its link holds the pass of the account, which is renewed.
const chainMozillaPlace = 'kumo:mozilla#';

/// The hop of the Firefox VPN server named [name].
String mozillaPlaceHop(String name) => '$chainMozillaPlace$name';

/// Whether [hop] is a place of the Firefox VPN.
bool isMozillaHop(String hop) => hop.startsWith(chainMozillaPlace);

/// The name of the server of a Firefox VPN hop.
String mozillaHopName(String hop) => hop.substring(chainMozillaPlace.length);

/// The most servers one connection goes through, the server itself counted (so two hops besides it).
const chainMaxNodes = 3;

/// What one place (the app, a group, a server) says of the two sides. For each side: null = take it from the next place,
/// empty = no hops, else the hops, nearest to you first.
class ChainRule {
  const ChainRule({this.before, this.after});

  final List<String>? before;
  final List<String>? after;

  /// Says nothing: everything is taken from the next place.
  bool get isEmpty => before == null && after == null;

  ChainRule withBefore(List<String>? hops) => ChainRule(before: hops, after: after);
  ChainRule withAfter(List<String>? hops) => ChainRule(before: before, after: hops);

  Map<String, dynamic> toJson() => {
        if (before != null) 'before': before,
        if (after != null) 'after': after,
      };

  /// Reads what [toJson] wrote; anything else is a rule that says nothing.
  static ChainRule fromJson(Object? j) {
    if (j is! Map) return const ChainRule();
    List<String>? side(Object? v) => v is List ? [for (final e in v) if (e is String && e.isNotEmpty) e] : null;
    return ChainRule(before: side(j['before']), after: side(j['after']));
  }

  @override
  bool operator ==(Object other) =>
      other is ChainRule && _same(before, other.before) && _same(after, other.after);

  @override
  int get hashCode => Object.hash(before?.join('\n'), after?.join('\n'));
}

bool _same(List<String>? a, List<String>? b) {
  if (a == null || b == null) return a == b;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Where a side of the chain was set.
enum ChainSource { none, config, group, global }

/// What the three places add up to for one server.
class ChainPath {
  const ChainPath(this.before, this.after, this.beforeFrom, this.afterFrom);

  static const none = ChainPath([], [], ChainSource.none, ChainSource.none);

  final List<String> before;
  final List<String> after;
  final ChainSource beforeFrom;
  final ChainSource afterFrom;

  bool get isEmpty => before.isEmpty && after.isEmpty;
  int get hops => before.length + after.length;
}

/// The rules of the app, of the groups and of the servers.
class ChainBook {
  ChainRule global = const ChainRule();

  /// By the id of the group.
  final Map<String, ChainRule> groups = {};

  /// By the link of the server.
  final Map<String, ChainRule> configs = {};

  bool get isEmpty => global.isEmpty && groups.isEmpty && configs.isEmpty;

  /// Everything that is set, as one number (for the places that must notice a change).
  int get count => (global.isEmpty ? 0 : 1) + groups.length + configs.length;

  void clear() {
    global = const ChainRule();
    groups.clear();
    configs.clear();
  }

  void setGroup(String id, ChainRule rule) {
    if (rule.isEmpty) {
      groups.remove(id);
    } else {
      groups[id] = rule;
    }
  }

  void setConfig(String key, ChainRule rule) {
    if (rule.isEmpty) {
      configs.remove(key);
    } else {
      configs[key] = rule;
    }
  }

  /// The server that was under [from] is now under [to] (its link was edited): its rule goes along.
  void moveConfig(String from, String to) {
    if (from == to) return;
    final rule = configs.remove(from);
    if (rule != null) configs[to] = rule;
  }

  /// The rules of the servers that are no longer in any list are dropped; [keys] are those that are.
  void keepConfigs(Set<String> keys) => configs.removeWhere((k, _) => !keys.contains(k));

  ChainPath resolve({String? group, String? config}) {
    final g = group == null ? null : groups[group];
    final c = config == null ? null : configs[config];
    (List<String>, ChainSource) side(List<String>? Function(ChainRule r) of) {
      final fromConfig = c == null ? null : of(c);
      if (fromConfig != null) return (fromConfig, ChainSource.config);
      final fromGroup = g == null ? null : of(g);
      if (fromGroup != null) return (fromGroup, ChainSource.group);
      final fromGlobal = of(global);
      if (fromGlobal != null) return (fromGlobal, ChainSource.global);
      return (const <String>[], ChainSource.none);
    }

    final (before, beforeFrom) = side((r) => r.before);
    final (after, afterFrom) = side((r) => r.after);
    return ChainPath(before, after, beforeFrom, afterFrom);
  }

  Map<String, dynamic> toJson() => {
        if (!global.isEmpty) 'global': global.toJson(),
        if (groups.isNotEmpty) 'groups': {for (final e in groups.entries) e.key: e.value.toJson()},
        if (configs.isNotEmpty) 'configs': {for (final e in configs.entries) e.key: e.value.toJson()},
      };

  void load(Object? j) {
    clear();
    if (j is! Map) return;
    global = ChainRule.fromJson(j['global']);
    void into(Object? v, Map<String, ChainRule> to) {
      if (v is! Map) return;
      for (final e in v.entries) {
        final rule = ChainRule.fromJson(e.value);
        if (e.key is String && !rule.isEmpty) to[e.key as String] = rule;
      }
    }

    into(j['groups'], groups);
    into(j['configs'], configs);
  }
}

/// Why a chain cannot be made.
enum ChainProblem {
  /// More servers than [chainMaxNodes].
  tooLong,

  /// A hop is the server itself, or one hop is there twice.
  loop,

  /// A hop is not a valid link (or WARP is not set up).
  unreadable,

  /// A hop is carried by a program of its own (OpenVPN, AmneziaWG on a computer, DNS tunnels, Mozilla's proxy): it cannot be
  /// a hop (such a server can have a chain of its own, but only the hops after it).
  cannotChain,

  /// The server is carried by a program of its own and has hops set before it for this very server.
  aloneEntry,

  /// The server sends noise straight to its address (WireGuard with noise), so nothing can be before it: it is first in the path.
  noiseEntry,

  /// A hop sends noise straight to its address: it can only be the first of a path, not a hop.
  noiseHop,

  /// A hop needs UDP and the server is carried over a tunnel that only carries TCP.
  udpHop,

  /// The server runs on one core and the hop can only be carried by the other.
  otherCore,

  /// A hop is a DNS tunnel, whose program asks its resolvers by itself: it can only be the first server of the path.
  leadOnly,

  /// Two servers of the path are carried by programs of their own: only one such program runs at a time.
  twoPrograms,

  /// The server is carried by a program that cannot be told to go through a proxy here (OpenVPN where Kumo does not run it): no chain.
  aloneOnly,
}

/// Where in a path a server that a program of its own carries can stand (see [carriedAlone]).
enum HelperPlace {
  /// Nowhere but alone: no chain at all.
  alone,

  /// Only first, nearest you: its program reaches the network by itself (the DNS tunnels, which ask their resolvers directly).
  first,

  /// Anywhere: its program is told to dial through the servers before it (a SOCKS5 port of the core that leads to them).
  anywhere,
}

/// Where [c], which a program of its own carries, can stand in a path. [openVpnChains] is false where Kumo does not run OpenVPN.
HelperPlace helperPlace(ProxyConfig c, {bool openVpnChains = true}) {
  if (c.isOpenVpn) return openVpnChains ? HelperPlace.anywhere : HelperPlace.alone;
  if (c.isDnsTunnel) {
    final spec = c.xrayOutbound![dnsTunnelKey];
    final mode = spec is Map ? spec['mode'] : null;
    // SSH and Mozilla's proxy dial TCP, which kumo-dns sends through the port it is given; the DNS tunnels do not.
    return mode == 'ssh' || mode == 'mozilla' ? HelperPlace.anywhere : HelperPlace.first;
  }
  return HelperPlace.anywhere; // AmneziaWG on a computer (kumo-awg, dialled through a SOCKS5 outbound)
}

/// Whether [c] can only be first in its path, so that no hop can be put before it.
bool leadsAlone(ProxyConfig c, {bool openVpnChains = true}) {
  if (!carriedAlone(c)) return false;
  final p = helperPlace(c, openVpnChains: openVpnChains);
  return p == HelperPlace.first || p == HelperPlace.alone;
}

class ChainIssue {
  const ChainIssue(this.problem, [this.hop = '']);
  final ChainProblem problem;

  /// The hop it is about (a link text or [chainWarp]); empty when it is about the chain as a whole.
  final String hop;
}

/// A chain ready to be built: the servers before and after, already read.
class ChainPlan {
  const ChainPlan({this.entry = const [], this.exit = const [], this.issues = const [], this.helperAt = -1, this.leads = const []});

  static const none = ChainPlan();

  final List<ProxyConfig> entry;
  final List<ProxyConfig> exit;
  final List<ChainIssue> issues;

  /// Which server of the whole path ([entry], the server, [exit], nearest you first) a program of its own carries; -1 when none
  /// does. The servers before it are what that program is told to dial through (a SOCKS5 port of the core), the ones after it
  /// are dialled over it.
  final int helperAt;

  /// The other programs of their own (on the phone), nearer you than [helperAt], nearest first. Each is told to dial through the
  /// servers before it, the way the last one is: up to the program before it, which those servers are dialled over.
  final List<int> leads;

  /// The first of [leads]; -1 when there is none.
  int get leadAt => leads.isEmpty ? -1 : leads.first;

  /// The first of [leads] is told to go through servers before it.
  bool get leadUpstream => leadAt > 0;

  bool get isEmpty => entry.isEmpty && exit.isEmpty;

  /// The servers of the whole path, nearest you first.
  List<ProxyConfig> path(ProxyConfig server) => [...entry, server, ...exit];

  /// A hop (not the server itself) is carried by a program of its own, which must then be started for the connection.
  bool get helperHop => helperAt >= 0 && helperAt != entry.length;

  /// The program of the path is told to go through servers before it.
  bool get helperUpstream => helperAt > 0;

  /// The connection must not be made with this server: part of what was asked for cannot be done, and going out without it
  /// would show the real address.
  bool get blocked => issues.isNotEmpty;

  /// Tells this plan from another in a key of a running core.
  String get signature =>
      '${[for (final c in entry) c.link]}|${[for (final c in exit) c.link]}|${[for (final i in issues) i.problem.name]}|$helperAt|$leads';
}

/// Reads a hop into a server ([chainWarp] into the way of WARP in use); null when it cannot be.
typedef HopLookup = ProxyConfig? Function(String hop);

/// Whether an Xray outbound of the app's own making (see singbox_config.dart) sends noise straight to its address, on its own
/// or on the outer tunnel under `_via` (WireGuard with noise, WARP): its packets then do not go through a hop before it.
bool _hasNoise(Map<String, dynamic> o) {
  if (o.containsKey('_noise')) return true;
  final via = o['_via'];
  return via is Map && via.containsKey('_noise');
}

/// The protocols that run over UDP, which a tunnel that only carries TCP does not pass.
const _udpTypes = {'hysteria2', 'hysteria', 'tuic', 'wireguard', 'amneziawg'};

bool _needsUdp(ProxyConfig c) {
  if (c.viaAwgHelper) return true;
  if (c.isOpenVpn) return c.ovpn?.profile.remotes.any((r) => !r.tcp) ?? true;
  return [c.outbound, ...c.inner].any((o) => _udpTypes.contains(o['type']));
}

/// A tunnel that only carries TCP: what is dialled over it cannot use UDP.
bool _tcpOnly(ProxyConfig c) => c.isDnsTunnel || c.isMozilla;

/// A server that a program of its own carries (OpenVPN, AmneziaWG on a computer, a DNS tunnel, Mozilla's proxy). The core does
/// not dial it: it sends the traffic to that program, and the servers after it are dialled over it, by the core. Where it can stand
/// in a path is [helperPlace]: the program is told to go through the servers before it when it can.
bool carriedAlone(ProxyConfig c) => c.isOpenVpn || c.viaAwgHelper || c.isDnsTunnel || c.isMozilla;

/// Whether the servers before OpenVPN on the phone ([entry], when none is after it) can be carried beside OpenVPN's own service, by one
/// program of their own whose SOCKS5 port OpenVPN goes through: Xray for servers it carries, or kumo-dns for one server of its own
/// alone. That keeps the phone's tunnel OpenVPN's; otherwise the core takes the tunnel and OpenVPN is its helper (see OvpnHelper.kt).
bool ovpnServiceCarries(List<ProxyConfig> entry) {
  if (entry.isEmpty) return true;
  if (entry.length == 1 && (entry.single.isDnsTunnel || entry.single.isMozilla)) return entry.single.canXray;
  return entry.every((h) => h.canXray && !carriedAlone(h) && !_hasNoise(h.xrayOutbound!));
}

/// Whether [c] can be a hop of a chain somewhere (a server of a program of its own only where it can stand, see [helperPlace]).
bool chainable(ProxyConfig c, {bool openVpnChains = true}) {
  if (!carriedAlone(c)) return true;
  final p = helperPlace(c, openVpnChains: openVpnChains);
  return p != HelperPlace.alone;
}

/// Reads [path] for [server] and checks it. [xray] is true when [server] is carried by Xray (one server on its own, on that
/// core), where every hop must be carried by it too; otherwise the core is sing-box.
///
/// A server that a program of its own carries (see [carriedAlone]) stands where [helperPlace] lets it: one that can only be first
/// has only the hops after it (what the app or a group says for the hops before it does not reach such a server; only a chain set
/// for the server itself is an error), one that can stand anywhere has the hops before it as its program's way out. Only one such
/// program runs for a connection, and only for a server connected alone: in a [group] such a hop cannot be. [openVpnChains] is false
/// where OpenVPN is a connection of its own (the phone).
ChainPlan planChain(ProxyConfig server, ChainPath path,
    {required HopLookup lookup, required bool xray, bool group = false, bool openVpnChains = true, bool ovpnBeside = false, bool manyHelpers = false, bool ovpnHelpers = false}) {
  if (path.isEmpty) return ChainPlan.none;
  final issues = <ChainIssue>[];
  final alone = carriedAlone(server);
  final place = alone ? helperPlace(server, openVpnChains: openVpnChains) : null;
  // The program of a server that can only be first reaches the network itself; in a group no program is given a way out.
  final firstOnly = alone && (group || place == HelperPlace.first || place == HelperPlace.alone);
  final before = firstOnly ? const <String>[] : path.before;
  if (firstOnly && path.before.isNotEmpty && path.beforeFrom == ChainSource.config) {
    issues.add(const ChainIssue(ChainProblem.aloneEntry));
  }
  if (place == HelperPlace.alone && path.after.isNotEmpty) issues.add(const ChainIssue(ChainProblem.aloneOnly));
  // A hop that a program of its own carries puts the server on sing-box when it can be (only one program runs: Xray, when the
  // server is on it, is that program).
  final helperHops = !alone &&
      [...before, ...path.after].any((h) {
        final c = lookup(h);
        return c != null && carriedAlone(c);
      });
  // What the hops are carried by: Xray for a server on Xray, else sing-box (always so beside a program of its own).
  final byXray = xray && !alone && !(helperHops && server.canSingBox);
  if (before.length + path.after.length > chainMaxNodes - 1) issues.add(const ChainIssue(ChainProblem.tooLong));
  final seen = <String>{server.link};
  var helperAt = alone ? before.length : -1;
  // Everything after a tunnel that only carries TCP goes over it.
  var tcpOnly = false;
  // Before OpenVPN on the phone with nothing after it, the servers before it may be carried by one program beside OpenVPN's own
  // service (see ovpnServiceCarries): a server only Xray carries (WARP over MASQUE), or one server of kumo-dns, can be there.
  final xrayBeside = ovpnBeside &&
      alone &&
      server.isOpenVpn &&
      path.after.isEmpty &&
      ovpnServiceCarries(before.map(lookup).whereType<ProxyConfig>().toList());
  // The other programs, nearer you than [helperAt] ([manyHelpers]: the phone and Windows run any number of them).
  final leads = <int>[];
  // In a group one program runs for all its servers: in the servers before them that they all share (of the group, or of the whole
  // app), and only one. (OpenVPN only where it is a helper like the others, the phone.)
  bool sharedProgram(ProxyConfig c, int index) =>
      index < before.length && path.beforeFrom != ChainSource.config && (ovpnHelpers || !c.isOpenVpn);
  // Takes the hop at [index] as a program of its own; the problem when it cannot be one more.
  // (OpenVPN is one of several programs only where it is a helper like the others, the phone: [ovpnHelpers].)
  var programOvpn = alone && server.isOpenVpn;
  ChainProblem? takeProgram(ProxyConfig c, int index) {
    if (helperAt < 0) {
      helperAt = index;
      programOvpn = c.isOpenVpn;
      return null;
    }
    if (!manyHelpers || group) return ChainProblem.twoPrograms;
    if (!ovpnHelpers && (programOvpn || c.isOpenVpn)) return ChainProblem.twoPrograms;
    programOvpn = programOvpn || c.isOpenVpn;
    if (index < helperAt) {
      leads.add(index);
    } else {
      leads.add(helperAt);
      helperAt = index;
    }
    leads.sort();
    return null;
  }
  ProxyConfig? read(String hop, int index) {
    final c = lookup(hop);
    if (c == null) {
      issues.add(ChainIssue(ChainProblem.unreadable, hop));
      return null;
    }
    if (!seen.add(c.link)) {
      issues.add(ChainIssue(ChainProblem.loop, hop));
      return null;
    }
    if (carriedAlone(c)) {
      final p = helperPlace(c, openVpnChains: openVpnChains);
      final problem = switch (p) {
        _ when p == HelperPlace.alone || (group && !sharedProgram(c, index)) => ChainProblem.cannotChain,
        HelperPlace.first when index != 0 => ChainProblem.leadOnly,
        _ when byXray => ChainProblem.otherCore,
        _ when tcpOnly && _needsUdp(c) => ChainProblem.udpHop,
        // (On the phone one server of kumo-dns, alone before OpenVPN with nothing after it, runs beside OpenVPN's own service.)
        _ when xrayBeside && index < before.length => null,
        _ => takeProgram(c, index),
      };
      if (problem != null) {
        issues.add(ChainIssue(problem, hop));
        return null;
      }
      if (_tcpOnly(c)) tcpOnly = true;
      return c;
    }
    if (byXray) {
      final o = c.xrayOutbound;
      if (o == null) {
        issues.add(ChainIssue(ChainProblem.otherCore, hop));
        return null;
      }
      if (_hasNoise(o)) {
        issues.add(ChainIssue(ChainProblem.noiseHop, hop));
        return null;
      }
    } else if (!c.canSingBox) {
      // A server only Xray carries, where the core carries the hops: beside OpenVPN's own service (see above), or on the phone an
      // Xray of its own, a program like kumo-dns (told to go through the servers before it, so noise only first).
      final problem = !c.canXray
          ? ChainProblem.otherCore
          : xrayBeside && index < before.length
              ? null
              : !manyHelpers || (group && !sharedProgram(c, index))
                  ? ChainProblem.otherCore
                  : index != 0 && _hasNoise(c.xrayOutbound!)
                      ? ChainProblem.noiseHop
                      : tcpOnly && _needsUdp(c)
                          ? ChainProblem.udpHop
                          : takeProgram(c, index);
      if (problem != null) {
        issues.add(ChainIssue(problem, hop));
        return null;
      }
      return c;
    }
    if (tcpOnly && _needsUdp(c)) {
      issues.add(ChainIssue(ChainProblem.udpHop, hop));
      return null;
    }
    return c;
  }

  final entry = [
    for (var i = 0; i < before.length; i++) read(before[i], i),
  ].whereType<ProxyConfig>().toList();
  // The server itself goes over a tunnel before it that only carries TCP; or it is such a tunnel, and the hops after it go over it.
  if (tcpOnly && _needsUdp(server)) issues.add(ChainIssue(ChainProblem.udpHop, server.link));
  if (alone && _tcpOnly(server)) tcpOnly = true;
  if (alone) {
    leads.removeWhere((l) => l >= entry.length); // (a hop that was left out: the plan is blocked anyway)
    helperAt = entry.length;
  }
  final exit = [
    for (var i = 0; i < path.after.length; i++) read(path.after[i], before.length + 1 + i),
  ].whereType<ProxyConfig>().toList();
  // A server with noise sends it to its address by itself, so it must be the first in the path.
  final own = server.xrayOutbound;
  if (byXray && entry.isNotEmpty && own != null && _hasNoise(own)) {
    issues.add(const ChainIssue(ChainProblem.noiseEntry));
  }
  return ChainPlan(entry: entry, exit: exit, issues: issues, helperAt: helperAt, leads: List.unmodifiable(leads));
}