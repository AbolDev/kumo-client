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
}

class ChainIssue {
  const ChainIssue(this.problem, [this.hop = '']);
  final ChainProblem problem;

  /// The hop it is about (a link text or [chainWarp]); empty when it is about the chain as a whole.
  final String hop;
}

/// A chain ready to be built: the servers before and after, already read.
class ChainPlan {
  const ChainPlan({this.entry = const [], this.exit = const [], this.issues = const []});

  static const none = ChainPlan();

  final List<ProxyConfig> entry;
  final List<ProxyConfig> exit;
  final List<ChainIssue> issues;

  bool get isEmpty => entry.isEmpty && exit.isEmpty;

  /// The connection must not be made with this server: part of what was asked for cannot be done, and going out without it
  /// would show the real address.
  bool get blocked => issues.isNotEmpty;

  /// Tells this plan from another in a key of a running core.
  String get signature => '${[for (final c in entry) c.link]}|${[for (final c in exit) c.link]}|${[for (final i in issues) i.problem.name]}';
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

bool _needsUdp(ProxyConfig c) => [c.outbound, ...c.inner].any((o) => _udpTypes.contains(o['type']));

/// A server that a program of its own carries (OpenVPN, AmneziaWG on a computer, a DNS tunnel, Mozilla's proxy). The core does
/// not dial it: it sends the traffic to that program, so nothing can be put before it, but the servers it leaves through are
/// dialled over it, by the core.
bool carriedAlone(ProxyConfig c) => c.isOpenVpn || c.viaAwgHelper || c.isDnsTunnel || c.isMozilla;

/// Whether [c] can be a hop of a chain: not one that a program of its own carries.
bool chainable(ProxyConfig c) => !carriedAlone(c);

/// Reads [path] for [server] and checks it. [xray] is true when [server] is carried by Xray (one server on its own, on that
/// core), where every hop must be carried by it too; otherwise the core is sing-box.
///
/// A server that a program of its own carries (see [carriedAlone]) has only the hops after it, dialled by sing-box (what the app or
/// a group says for the hops before it does not reach such a server; only a chain set for the server itself is an error).
ChainPlan planChain(ProxyConfig server, ChainPath path, {required HopLookup lookup, required bool xray}) {
  if (path.isEmpty) return ChainPlan.none;
  final issues = <ChainIssue>[];
  final alone = carriedAlone(server);
  final before = alone ? const <String>[] : path.before;
  if (alone && path.before.isNotEmpty && path.beforeFrom == ChainSource.config) {
    issues.add(const ChainIssue(ChainProblem.aloneEntry));
  }
  // What the hops are carried by: Xray for a server on Xray, else sing-box (always so behind a program of its own).
  final byXray = xray && !alone;
  // A tunnel of DNS (or Mozilla's proxy) carries TCP only.
  final tcpOnly = server.isDnsTunnel || server.isMozilla;
  if (before.length + path.after.length > chainMaxNodes - 1) issues.add(const ChainIssue(ChainProblem.tooLong));
  final seen = <String>{server.link};
  ProxyConfig? read(String hop) {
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
      issues.add(ChainIssue(ChainProblem.cannotChain, hop));
      return null;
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
      issues.add(ChainIssue(ChainProblem.otherCore, hop));
      return null;
    }
    if (tcpOnly && _needsUdp(c)) {
      issues.add(ChainIssue(ChainProblem.udpHop, hop));
      return null;
    }
    return c;
  }

  final entry = before.map(read).whereType<ProxyConfig>().toList();
  final exit = path.after.map(read).whereType<ProxyConfig>().toList();
  // A server with noise sends it to its address by itself, so it must be the first in the path.
  final own = server.xrayOutbound;
  if (byXray && entry.isNotEmpty && own != null && _hasNoise(own)) {
    issues.add(const ChainIssue(ChainProblem.noiseEntry));
  }
  return ChainPlan(entry: entry, exit: exit, issues: issues);
}