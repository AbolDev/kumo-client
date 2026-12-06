import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../core/mozilla/mozilla_client.dart';
import '../core/mozilla/mozilla_crypto.dart' show HawkEncoding;
import '../core/proxy_config.dart';
import '../core/vpn_channel.dart';
import 'app_state.dart';

/// Where a sign-in stands after a step.
enum MozillaStep {
  /// The account is signed in and its servers are in the list.
  signedIn,

  /// A code was e-mailed to the account: [MozillaController.submitCode] takes it.
  needsCode,

  /// The account's server found the sign-in unusual and e-mailed an unblock code: [MozillaController.submitUnblock] takes it.
  needsUnblock,
}

/// A place the proxy has servers in.
class MozillaLocation {
  const MozillaLocation(this.code, this.name, this.cities);
  final String code;
  final String name;
  final int cities;
}

/// The proxy of Mozilla's that the Firefox browser's VPN uses, as a group of servers in the list (one per place), made from the
/// Firefox account the user signs in with. What is kept on the device is the account's refresh token (never the password) and
/// the last pass, which is short-lived: the controller asks for a new one before it runs out, makes the servers again with it
/// and, when one of them is the connection in use, connects again so that the core has the new pass.
class MozillaController extends ChangeNotifier {
  MozillaController(this._state, {MozillaSend? send}) : _sendOverride = send;

  final AppState _state;
  final MozillaSend? _sendOverride;

  static const _file = 'mozilla_account.json';
  static const _serversEvery = Duration(days: 1);

  /// How long before a pass runs out the next one is asked for.
  static const _margin = Duration(minutes: 5);

  /// A pass is renewed before a connection is made when it has less than this left.
  static const _needAtLeast = Duration(minutes: 2);

  /// The refresh token of the account: what lets the app ask for passes. Empty when no account is signed in.
  String refreshToken = '';

  /// The e-mail the account was signed in with, empty when a token was brought instead.
  String email = '';

  /// Whether the servers are in the list. Off by default.
  bool enabled = false;

  /// The place whose server is the one in use ([mozillaRecommendedCode] for the one Mozilla picks).
  String country = mozillaRecommendedCode;

  /// The pass in the servers' links, and the quota it came with.
  MozillaPass? pass;

  /// The servers Mozilla lists, as of the last time they were fetched.
  List<MozillaServer> servers = const [];
  int _serversAt = 0;

  bool busy = false;
  bool loaded = false;

  /// What went wrong last, as a key of the texts and a detail that is shown after it (empty for none).
  String? errorKey;
  String errorDetail = '';

  Timer? _timer;
  var _failures = 0;
  var _hawk = HawkEncoding.base64;

  String? _access;
  DateTime _accessUntil = DateTime.fromMillisecondsSinceEpoch(0);

  // What a sign-in that is waiting for a code needs. Kept in memory only, until it is done.
  MozillaSession? _pending;
  String _pendingEmail = '';
  String _pendingPassword = '';

  /// Which place each server of the group stands for.
  final _codes = Expando<String>();

  /// The server of the place in use.
  ProxyConfig? _active;

  bool get hasAccount => refreshToken.isNotEmpty;

  /// The way account calls go: through the app's own proxy while it is the connection (where Mozilla's account servers are
  /// filtered that is the way that works), straight otherwise (a whole-device tunnel carries them by itself).
  String? get _proxy => _state.connected && !_state.net.tun ? '127.0.0.1:${_state.net.proxyPort}' : null;

  MozillaClient _client() => MozillaClient(_sendOverride ?? mozillaHttpSend(proxy: _proxy), hawk: _hawk);

  void _noteClient(MozillaClient c) => _hawk = c.hawkEncoding;

  void _fail(String key, [String detail = '']) {
    errorKey = key;
    errorDetail = detail;
  }

  void _clearError() {
    errorKey = null;
    errorDetail = '';
  }

  /// Puts what went wrong in [errorKey] and [errorDetail].
  void _explain(Object e) {
    if (e is MozillaBlockedException) return _fail('mozBlocked');
    if (e is MozillaException) {
      switch (e.errno) {
        case 102:
        case 103:
          return _fail('mozWrongLogin');
        case 114:
          return _fail('mozTooMany');
        case 105:
          return _fail('mozBadCode');
        case 127:
          return _fail('mozBadUnblock');
        case 108:
          return _fail('mozSignInAgain');
      }
      if (e.status == 401 || e.status == 403) return _fail('mozSignInAgain', e.message);
      return _fail('mozFailed', e.message);
    }
    if (e is SocketException || e is TimeoutException || e is HttpException || e is TlsException || e is HandshakeException) {
      return _fail('mozNetwork');
    }
    _fail('mozFailed', '$e');
  }

  // ---- storage

  Future<void> load() async {
    if (loaded) return;
    try {
      final text = await VpnChannel.readFile(_file);
      final j = text == null ? null : jsonDecode(text);
      if (j is Map) {
        final r = j['refresh'];
        refreshToken = r is String && RegExp(r'^[A-Za-z0-9._~+/=-]{16,512}$').hasMatch(r) ? r : '';
        email = refreshToken.isNotEmpty && j['email'] is String ? j['email'] as String : '';
        enabled = refreshToken.isNotEmpty && j['enabled'] == true;
        final c = j['country'];
        country = c is String && RegExp(r'^[A-Z]{2,3}$').hasMatch(c) ? c : mozillaRecommendedCode;
        final p = j['pass'];
        if (p is Map && p['token'] is String && (p['token'] as String).isNotEmpty) {
          final exp = p['exp'];
          pass = MozillaPass(
            token: p['token'] as String,
            expiresAt: exp is int && exp > 0 ? DateTime.fromMillisecondsSinceEpoch(exp, isUtc: true) : null,
            quota: _quotaFromJson(p['quota']),
          );
        }
        final list = j['servers'];
        if (list is List) {
          servers = [
            for (final s in list)
              if (s is Map && s['host'] is String && s['port'] is int && s['code'] is String && (s['host'] as String).isNotEmpty)
                MozillaServer(
                  country: '${s['country'] ?? s['code']}',
                  countryCode: s['code'] as String,
                  city: '${s['city'] ?? ''}',
                  host: s['host'] as String,
                  port: s['port'] as int,
                ),
          ];
        }
        _serversAt = j['serversAt'] is int ? j['serversAt'] as int : 0;
      }
    } catch (_) {
      // nothing saved yet, or damaged: signed out
    }
    loaded = true;
    notifyListeners();
  }

  MozillaQuota? _quotaFromJson(Object? q) {
    if (q is! Map) return null;
    if (q['unlimited'] == true) return const MozillaQuota(unlimited: true);
    final limit = q['limit'], left = q['left'], reset = q['reset'];
    if (limit is! int || left is! int) return null;
    return MozillaQuota(
      limit: limit,
      remaining: left,
      reset: reset is int ? DateTime.fromMillisecondsSinceEpoch(reset, isUtc: true) : null,
    );
  }

  /// Writes what is kept. A failed write is not a failed sign-in: the account works until the app ends and is asked again then.
  Future<void> _save() async {
    final p = pass;
    final q = p?.quota;
    try {
      await VpnChannel.writeFile(
        _file,
        jsonEncode({
        'refresh': refreshToken,
        'email': email,
        'enabled': enabled,
        'country': country,
        if (p != null)
          'pass': {
            'token': p.token,
            if (p.expiresAt != null) 'exp': p.expiresAt!.millisecondsSinceEpoch,
            if (q != null)
              'quota': q.unlimited
                  ? {'unlimited': true}
                  : {'limit': q.limit, 'left': q.remaining, if (q.reset != null) 'reset': q.reset!.millisecondsSinceEpoch},
          },
        'servers': [
          for (final s in servers) {'code': s.countryCode, 'country': s.country, 'city': s.city, 'host': s.host, 'port': s.port},
        ],
        'serversAt': _serversAt,
      }),
      );
    } catch (_) {
      // see above
    }
  }

  // ---- the places

  /// The places the proxy has servers in, the one Mozilla picks first and the rest by name.
  List<MozillaLocation> get locations {
    final byCode = <String, List<MozillaServer>>{};
    for (final s in servers) {
      byCode.putIfAbsent(s.countryCode, () => []).add(s);
    }
    final out = [
      for (final e in byCode.entries)
        MozillaLocation(e.key, e.value.first.country, e.value.map((s) => s.city).toSet().length),
    ]..sort((a, b) {
        if (a.code == mozillaRecommendedCode) return -1;
        if (b.code == mozillaRecommendedCode) return 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
    return out;
  }

  /// The servers for the group: one for each place, with the pass in the link.
  List<ProxyConfig> _build() {
    final p = pass;
    if (p == null) return const [];
    final seen = <String>{};
    final out = <ProxyConfig>[];
    for (final s in servers) {
      if (!seen.add(s.countryCode)) continue;
      final name = s.countryCode == mozillaRecommendedCode ? 'Firefox VPN' : 'Firefox VPN · ${s.country}';
      final link = 'mozilla://${s.host}:${s.port}?pass=${Uri.encodeQueryComponent(p.token)}&cc=${s.countryCode}#${Uri.encodeComponent(name)}';
      final config = parseLink(link);
      if (config == null) continue;
      _codes[config] = s.countryCode;
      out.add(config);
    }
    return out;
  }

  /// Puts the servers in the list, in place of the ones made before. [choose] makes the one of the place in use the chosen one.
  Future<void> _apply({bool choose = false}) async {
    final list = _build();
    if (list.isEmpty) throw StateError('no server can be made yet');
    final active = list.where((c) => _codes[c] == country).firstOrNull ?? list.first;
    _active = active;
    _state.setMozillaServers(list, active: active, choose: choose);
    await _save();
  }

  /// The server of the place in use, when it is in the list.
  ProxyConfig? get config {
    final a = _active;
    final list = _state.mozillaGroup.configs;
    return a != null && list.any((c) => identical(c, a)) ? a : list.firstOrNull;
  }

  /// Whether one of the servers is the chosen server.
  bool get isChosen => _state.mozillaGroup.configs.any((c) => identical(c, _state.selected));

  /// The user picked [config], one of the servers of the group: its place is the one in use from now on.
  void follow(ProxyConfig config) {
    final code = _codes[config];
    if (code == null) return;
    country = code;
    _active = config;
    unawaited(_save());
    notifyListeners();
  }

  /// Takes [code] as the place in use and makes its server the chosen one (the connection is made again when it is up).
  Future<void> setCountry(String code) async {
    if (busy || !servers.any((s) => s.countryCode == code)) return;
    country = code;
    _clearError();
    try {
      if (enabled && pass != null) {
        await _apply(choose: true);
        await _state.reconnectIfConnected();
      } else {
        await _save();
      }
    } catch (e) {
      _explain(e);
    }
    notifyListeners();
  }

  // ---- the account

  /// Signs in with the password. The password is used for this call (and, while a code is awaited, kept in memory) and never saved.
  Future<MozillaStep?> signIn(String mail, String password, {String unblockCode = ''}) async {
    final address = mail.trim();
    if (busy || address.isEmpty || password.isEmpty) return null;
    busy = true;
    _clearError();
    notifyListeners();
    final c = _client();
    try {
      MozillaSession session;
      try {
        session = await c.signIn(address, password, unblockCode: unblockCode);
      } on MozillaException catch (e) {
        if (e.errno == mozillaErrnoBlocked && unblockCode.isEmpty) {
          await c.sendUnblockCode(address);
          _pendingEmail = address;
          _pendingPassword = password;
          return MozillaStep.needsUnblock;
        }
        rethrow;
      }
      if (!session.verified) {
        _pending = session;
        return MozillaStep.needsCode;
      }
      await _finishSignIn(c, session);
      return MozillaStep.signedIn;
    } catch (e) {
      _explain(e);
      return null;
    } finally {
      _noteClient(c);
      busy = false;
      notifyListeners();
    }
  }

  /// The code that was e-mailed when the sign-in was not confirmed yet.
  Future<MozillaStep?> submitCode(String code) async {
    final session = _pending;
    if (busy || session == null || code.trim().isEmpty) return null;
    busy = true;
    _clearError();
    notifyListeners();
    final c = _client();
    try {
      await c.verifyCode(session.sessionToken, code);
      await _finishSignIn(c, session);
      return MozillaStep.signedIn;
    } catch (e) {
      _explain(e);
      return null;
    } finally {
      _noteClient(c);
      busy = false;
      notifyListeners();
    }
  }

  /// The unblock code that was e-mailed when the sign-in was found unusual: the sign-in is made again with it.
  Future<MozillaStep?> submitUnblock(String code) async {
    final mail = _pendingEmail, password = _pendingPassword;
    if (busy || mail.isEmpty || password.isEmpty || code.trim().isEmpty) return null;
    final step = await signIn(mail, password, unblockCode: code.trim());
    if (step == MozillaStep.signedIn || step == MozillaStep.needsCode) {
      _pendingEmail = '';
      _pendingPassword = '';
    }
    return step;
  }

  /// Forgets a sign-in that was waiting for a code.
  void cancelSignIn() {
    _pending = null;
    _pendingEmail = '';
    _pendingPassword = '';
  }

  Future<void> _finishSignIn(MozillaClient c, MozillaSession session) async {
    final tokens = await c.tokensOfSession(session.sessionToken);
    try {
      await c.endSession(session.sessionToken);
    } catch (_) {
      // it only stays in the account's list of devices
    }
    _pending = null;
    _pendingEmail = '';
    _pendingPassword = '';
    await _start(c, tokens, session.email);
  }

  /// Signs in with a refresh token of a Firefox account (kept on this device instead of the password).
  Future<bool> useToken(String token) async {
    final t = token.trim();
    if (busy || !RegExp(r'^[A-Za-z0-9._~+/=-]{16,512}$').hasMatch(t)) {
      _fail('mozTokenBad');
      notifyListeners();
      return false;
    }
    busy = true;
    _clearError();
    notifyListeners();
    final c = _client();
    try {
      final tokens = await c.refresh(t);
      await _start(c, tokens, '');
      return true;
    } catch (e) {
      _explain(e);
      return false;
    } finally {
      _noteClient(c);
      busy = false;
      notifyListeners();
    }
  }

  /// Takes the tokens of a new sign-in, asks for the pass and the servers and puts the servers in the list, chosen.
  Future<void> _start(MozillaClient c, MozillaTokens tokens, String mail) async {
    final before = (refreshToken, email, enabled, pass, servers, _serversAt);
    refreshToken = tokens.refreshToken;
    email = mail;
    _takeAccess(tokens);
    try {
      pass = await c.proxyPass(tokens.accessToken);
      servers = await c.servers();
      _serversAt = DateTime.now().millisecondsSinceEpoch;
      if (servers.isEmpty) throw const MozillaException('The list of servers is empty');
      enabled = true;
      await _apply(choose: true);
      _failures = 0;
      _schedule();
      await _state.reconnectIfConnected();
    } catch (_) {
      refreshToken = before.$1;
      email = before.$2;
      enabled = before.$3;
      pass = before.$4;
      servers = before.$5;
      _serversAt = before.$6;
      _access = null;
      rethrow;
    }
  }

  void _takeAccess(MozillaTokens tokens) {
    _access = tokens.accessToken;
    final life = tokens.expiresIn > 0 ? tokens.expiresIn : 300;
    _accessUntil = DateTime.now().add(Duration(seconds: life > 120 ? life - 60 : life ~/ 2));
  }

  /// The access token of the account, renewed with the refresh token when it ran out.
  Future<String> _accessToken(MozillaClient c) async {
    final a = _access;
    if (a != null && DateTime.now().isBefore(_accessUntil)) return a;
    final tokens = await c.refresh(refreshToken);
    if (tokens.refreshToken != refreshToken) refreshToken = tokens.refreshToken;
    _takeAccess(tokens);
    return tokens.accessToken;
  }

  /// Asks for a new pass (and takes its quota).
  Future<void> _newPass(MozillaClient c) async {
    try {
      pass = await c.proxyPass(await _accessToken(c));
    } on MozillaException catch (e) {
      // The access token may have been refused although it should still be good: one more try with a new one.
      if (e.status != 401 && e.status != 403) rethrow;
      _access = null;
      pass = await c.proxyPass(await _accessToken(c));
    }
  }

  // ---- renewal

  Duration? get _left {
    final e = pass?.expiresAt;
    return e?.difference(DateTime.now());
  }

  void _schedule() {
    _timer?.cancel();
    _timer = null;
    if (!enabled || !hasAccount) return;
    final left = _left;
    Duration wait;
    if (_failures > 0) {
      final shift = (_failures - 1).clamp(0, 5).toInt();
      wait = Duration(seconds: (30 * (1 << shift)).clamp(30, 900).toInt());
    } else if (left == null) {
      wait = const Duration(minutes: 30);
    } else {
      wait = left - _margin;
      if (wait < const Duration(seconds: 30)) wait = const Duration(seconds: 30);
    }
    _timer = Timer(wait, () => unawaited(_renewScheduled()));
  }

  Future<void> _renewScheduled() async {
    if (!enabled || !hasAccount) return;
    if (busy) {
      _schedule();
      return;
    }
    final c = _client();
    try {
      await _newPass(c);
      _failures = 0;
      final inUse = isChosen;
      await _apply();
      if (inUse) await _state.reconnectIfConnected();
    } catch (e) {
      _failures++;
      _explain(e);
    } finally {
      _noteClient(c);
    }
    _schedule();
    notifyListeners();
  }

  /// Before a connection to one of the servers: a pass that is about to run out is renewed now (it would be refused otherwise).
  /// Whatever goes wrong is left to the connection, which then fails the way it would have.
  Future<void> ensureFresh({Duration wait = const Duration(seconds: 15)}) async {
    if (!enabled || !hasAccount || busy) return;
    final left = _left;
    if (pass != null && left != null && left > _needAtLeast) return;
    final c = _client();
    try {
      await _newPass(c).timeout(wait);
      _failures = 0;
      await _apply();
      _schedule();
    } catch (e) {
      _explain(e);
    } finally {
      _noteClient(c);
    }
    notifyListeners();
  }

  /// Asks for the pass and the servers now (to see the quota again), without touching the connection.
  Future<void> refreshNow() async {
    if (busy || !hasAccount) return;
    busy = true;
    _clearError();
    notifyListeners();
    final c = _client();
    try {
      await _newPass(c);
      try {
        servers = await c.servers();
        _serversAt = DateTime.now().millisecondsSinceEpoch;
      } catch (_) {
        // the list there is stays
      }
      _failures = 0;
      if (enabled) await _apply();
      await _save();
      _schedule();
    } catch (e) {
      _explain(e);
    } finally {
      _noteClient(c);
      busy = false;
      notifyListeners();
    }
  }

  // ---- on and off

  /// Turns the servers on (the pass is renewed first when it is old).
  Future<void> enable() async {
    if (!hasAccount || busy) return;
    enabled = true;
    _clearError();
    try {
      await load();
      final left = _left;
      if (pass == null || left == null || left < _needAtLeast || servers.isEmpty) {
        final c = _client();
        try {
          await _newPass(c);
          if (servers.isEmpty) servers = await c.servers();
        } finally {
          _noteClient(c);
        }
      }
      await _apply();
      _failures = 0;
      _schedule();
    } catch (e) {
      _explain(e);
      // Nothing to show without a pass: stays off until it can be had.
      if (pass == null || servers.isEmpty) enabled = false;
    }
    await _save();
    notifyListeners();
  }

  /// Turns the servers off: they leave the list; the account stays.
  Future<void> disable() async {
    enabled = false;
    _timer?.cancel();
    _timer = null;
    _state.setMozillaServers(const []);
    _active = null;
    _clearError();
    await _save();
    notifyListeners();
  }

  /// Signs out: the servers leave the list and everything kept about the account is deleted.
  Future<void> remove() async {
    _timer?.cancel();
    _timer = null;
    refreshToken = '';
    email = '';
    enabled = false;
    pass = null;
    servers = const [];
    _serversAt = 0;
    _access = null;
    country = mozillaRecommendedCode;
    _active = null;
    _failures = 0;
    cancelSignIn();
    _state.setMozillaServers(const []);
    _clearError();
    try {
      await VpnChannel.deleteFile(_file);
    } catch (_) {}
    notifyListeners();
  }

  // ---- start of the app

  /// At the start of the app, before the choice of server is read: puts the servers made from what was kept in their group
  /// (when they are on), so that one of them can be the chosen one. Nothing is asked of the network here.
  Future<void> restoreServer() async {
    await load();
    if (!enabled || !hasAccount || pass == null || servers.isEmpty) return;
    final list = _build();
    if (list.isEmpty) return;
    _active = list.where((c) => _codes[c] == country).firstOrNull ?? list.first;
    _state.restoreMozillaServers(list);
  }

  /// After the group is restored: the list of servers is fetched again once a day and the pass renewed when it is old, in
  /// the background (the next connection renews it itself when this could not).
  Future<void> startup() async {
    await restoreServer();
    if (!enabled || !hasAccount) return;
    _schedule();
    final left = _left;
    final stale = DateTime.now().millisecondsSinceEpoch - _serversAt > _serversEvery.inMilliseconds;
    if (!stale && left != null && left > _margin) return;
    final c = _client();
    try {
      if (left == null || left <= _margin) await _newPass(c);
      if (stale) {
        final fresh = await c.servers();
        if (fresh.isNotEmpty) {
          servers = fresh;
          _serversAt = DateTime.now().millisecondsSinceEpoch;
        }
      }
      await _apply();
      _failures = 0;
      _schedule();
    } catch (_) {
      // offline, or the account must be signed in again: the next connection or the timer tries again
    } finally {
      _noteClient(c);
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }
}
