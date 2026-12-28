import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../core/mozilla/mozilla_browser.dart';
import '../core/mozilla/mozilla_challenge.dart';
import '../core/mozilla/mozilla_client.dart';
import '../core/mozilla/mozilla_crypto.dart' show HawkEncoding;
import '../core/mozilla/mozilla_route.dart';
import '../core/mozilla/mozilla_tunnel.dart';
import '../core/mozilla/mozilla_webview.dart';
import '../core/proxy_config.dart';
import '../core/vpn_channel.dart';
import 'app_state.dart';

/// Whether the Firefox VPN (the Mozilla proxy) is offered to people. Off, there is no card in *Free connections* and
/// nothing is started or restored at the app's start; the code stays.
bool mozillaAvailable = true;

/// Where a sign-in stands after a step.
enum MozillaStep {
  /// The account is signed in and its servers are in the list.
  signedIn,

  /// A code was e-mailed to the account: [MozillaController.submitCode] takes it.
  needsCode,

  /// The account's server found the sign-in unusual and e-mailed an unblock code: [MozillaController.submitUnblock] takes it.
  needsUnblock,
}

/// Shows Mozilla's sign-in page in a browser engine and gives back what it ended with (see VpnChannel.mozillaSignIn).
typedef MozillaBrowserRun = Future<Map<String, dynamic>?> Function({
  required String url,
  required String redirect,
  required String mode,
  required String state,
  required int proxyPort,
  required String title,
  required String close,
  String exchangeUrl,
  String exchangeBody,
});

/// A place the proxy has servers in.
class MozillaLocation {
  const MozillaLocation(this.code, this.name, this.cities);
  final String code;
  final String name;
  final int cities;
}

/// A Firefox account that is signed in: what is kept of it is its refresh token (never the password) and the last pass.
class MozillaAccount {
  MozillaAccount({required this.id, required this.refreshToken, this.email = '', this.pass});

  final String id;
  String refreshToken;

  /// The e-mail the account was signed in with, empty when a token was brought instead.
  String email;

  /// The last pass of the account and the quota it came with.
  MozillaPass? pass;

  /// What went wrong the last time this account was asked for a pass (a key of the texts), null for nothing.
  String? errorKey;

  String? access;
  DateTime accessUntil = DateTime.fromMillisecondsSinceEpoch(0);
}

/// The proxy of Mozilla's that the Firefox browser's VPN uses, as a group of servers in the list (one per place), made from the
/// Firefox accounts the user signs in with. What is kept on the device is each account's refresh token (never a password) and
/// its last pass, which is short-lived: the controller asks for a new one before it runs out, makes the servers again with it
/// and, when one of them is the connection in use, connects again so that the core has the new pass. With more than one account
/// the one in use can change by itself when its quota is used up.
class MozillaController extends ChangeNotifier {
  MozillaController(this._state, {MozillaSend? send, MozillaBrowserRun? browser, MozillaWebHost? webHost})
      : _sendOverride = send,
        _browser = browser,
        _webHost = webHost ?? (send == null && Platform.isAndroid ? AndroidMozillaWebHost() : null);

  final AppState _state;
  final MozillaSend? _sendOverride;
  final MozillaBrowserRun? _browser;

  /// A browser engine that makes the calls to the account server when the edge takes the app's own client for a program (Android).
  final MozillaWebHost? _webHost;
  bool _webOpen = false;
  Future<bool>? _webOpening;
  Timer? _webIdle;
  MozillaTunnelProxy? _webTunnel;

  /// How long the page stays open after the last call made from it.
  static const _webKeep = Duration(minutes: 3);

  static const _file = 'mozilla_account.json';
  static const _serversEvery = Duration(days: 1);

  /// How long before a pass runs out the next one is asked for.
  static const _margin = Duration(minutes: 5);

  /// A pass is renewed before a connection is made when it has less than this left.
  static const _needAtLeast = Duration(minutes: 2);

  /// An account with less than this left of its quota is taken for used up.
  static const _emptyBelow = 50 * 1024 * 1024;

  /// The accounts that are signed in. Empty when none.
  final accounts = <MozillaAccount>[];
  String _activeId = '';

  /// Whether the account in use changes by itself to another one when its quota is used up.
  bool autoSwitch = true;

  /// The address of a relay of the user's (see tools/mozilla-relay) that carries the calls to the account and the VPN service,
  /// for a network that blocks them. Empty: the calls go straight to Mozilla.
  String relay = '';

  // When a direct attempt failed with a network error the built-in relay is used as a fallback, for a while only: the network may
  // be back, and the relay is the slower way (and one that the edge turns calls away from).
  var _relayUntil = DateTime.fromMillisecondsSinceEpoch(0);
  static const _relayFor = Duration(minutes: 10);
  bool get _useBuiltInRelay => DateTime.now().isBefore(_relayUntil);
  set _useBuiltInRelay(bool value) => _relayUntil = value ? DateTime.now().add(_relayFor) : DateTime.fromMillisecondsSinceEpoch(0);

  /// Whether the servers are in the list. Off by default.
  bool enabled = false;

  /// The place whose server is the one in use ([mozillaRecommendedCode] for the one Mozilla picks, when it picks one).
  String country = mozillaRecommendedCode;

  /// The servers Mozilla lists, as of the last time they were fetched.
  List<MozillaServer> servers = const [];
  int _serversAt = 0;

  bool busy = false;
  bool loaded = false;

  /// What went wrong last, as a key of the texts and a detail that is shown after it (empty for none).
  String? errorKey;
  String errorDetail = '';

  /// Whether the error is a failure of the network on which the route with the cut hello was tried too.
  bool errorTriedCut = false;

  Timer? _timer;
  var _failures = 0;
  var _hawk = HawkEncoding.base64;

  // What a sign-in that is waiting for a code needs. Kept in memory only, until it is done.
  MozillaSession? _pending;
  String _pendingEmail = '';
  String _pendingPassword = '';

  /// Which place each server of the group stands for.
  final _codes = Expando<String>();

  /// The server of the place in use.
  ProxyConfig? _active;

  bool get hasAccount => accounts.isNotEmpty;

  /// The account in use.
  MozillaAccount? get active {
    for (final a in accounts) {
      if (a.id == _activeId) return a;
    }
    return accounts.firstOrNull;
  }

  /// The refresh token of the account in use. Empty when no account is signed in.
  String get refreshToken => active?.refreshToken ?? '';

  /// The e-mail of the account in use, empty when it was signed in with a token.
  String get email => active?.email ?? '';

  /// The pass in the servers' links, and the quota it came with: those of the account in use.
  MozillaPass? get pass => active?.pass;
  set pass(MozillaPass? value) => active?.pass = value;

  /// The way account calls go: through the app's own proxy while it is the connection (where Mozilla's account servers are
  /// filtered that is the way that works), straight otherwise (a whole-device tunnel carries them by itself).
  String? get _proxy => _state.connected && !_state.net.tun ? '127.0.0.1:${_state.net.proxyPort}' : null;

  /// Finds and keeps the way to Mozilla's hosts when the app's own proxy is not carrying the calls (see mozilla_route.dart).
  final _router = MozillaRouter();

  MozillaClient _client() {
    final proxy = _proxy;
    final base = _sendOverride ?? (proxy != null ? mozillaHttpSend(proxy: proxy) : _router.send);
    final effectiveRelay = relay.isNotEmpty ? relay
        : (_useBuiltInRelay && mozillaBuiltInRelay.isNotEmpty) ? mozillaBuiltInRelay
        : null;
    final through = effectiveRelay != null ? mozillaRelayAddress(effectiveRelay) : null;
    final send = through == null ? base : mozillaRelayed(base, through);
    // Challenge solving goes the same way as the calls (the client hands its own transport over), so the cookie it earns is
    // accepted on the same exit.
    // When the edge's check is a CAPTCHA its picture is shown to the user, who types what it says (the page of the app that is
    // open sets [captchaPrompt]); with nobody to ask, the check is left to the browser's transport.
    final MozillaChallengeFn? onChallenge = _sendOverride == null
        ? (s) => solveFastlyChallenge(s, captchaSolver: captchaPrompt == null ? null : _askCaptcha)
        : null;
    return MozillaClient(send,
        hawk: _hawk, onChallenge: onChallenge, onBlocked: _webHost == null ? null : () => _browserSend(send));
  }

  /// Shows a CAPTCHA picture (a data URL) to the user and gives back what they typed, null when they give up. Set by the page
  /// of the app that is open (null while there is none).
  Future<String?> Function(String imageDataUrl)? captchaPrompt;

  Future<String> _askCaptcha(String image) async {
    final ask = captchaPrompt;
    final answer = ask == null ? null : await ask(image);
    if (answer == null || answer.trim().isEmpty) throw const MozillaCaptchaCancelled();
    return answer.trim();
  }

  /// The transport of the browser engine: the page of the account site is opened in it (it solves the edge's check by itself, as a
  /// browser's page does, and the engine's own hello is a browser's) and the calls to the account's hosts are made from the page.
  /// Null when there is no engine or the page did not get through. The page stays open a while for the calls that follow.
  Future<MozillaSend?> _browserSend(MozillaSend rest) async {
    final host = _webHost;
    if (host == null) return null;
    if (!_webOpen) {
      final opening = _webOpening ??= _openWeb(host).whenComplete(() => _webOpening = null);
      if (!await opening) return null;
    }
    final through = mozillaWebSend(host, rest);
    return (method, url, headers, body) {
      _webIdle?.cancel();
      _webIdle = Timer(_webKeep, () => unawaited(_closeWeb()));
      return through(method, url, headers, body);
    };
  }

  Future<bool> _openWeb(MozillaWebHost host) async {
    // The engine reaches Mozilla the way the sign-in page does: through the app's own proxy while it is the connection, by itself
    // when a tunnel of the whole device carries it, and otherwise through a local proxy that cuts the hello.
    var port = 0;
    if (_proxy != null) {
      port = _state.net.proxyPort;
    } else if (!_state.connected) {
      final tunnel = MozillaTunnelProxy(_router);
      await tunnel.start();
      _webTunnel = tunnel;
      port = tunnel.port;
    }
    final ok = await host.open(proxyPort: port);
    if (!ok) {
      await _closeWeb();
      return false;
    }
    _webOpen = true;
    return true;
  }

  Future<void> _closeWeb() async {
    _webIdle?.cancel();
    _webIdle = null;
    final was = _webOpen || _webTunnel != null;
    _webOpen = false;
    if (was) await _webHost?.close();
    final tunnel = _webTunnel;
    _webTunnel = null;
    await tunnel?.close();
  }

  void _noteClient(MozillaClient c) => _hawk = c.hawkEncoding;

  void _fail(String key, [String detail = '']) {
    errorKey = key;
    errorDetail = detail;
    errorTriedCut = false;
  }

  void _clearError() {
    errorKey = null;
    errorDetail = '';
    errorTriedCut = false;
  }

  /// The key of the texts that tells what [e] means (and the detail to show after it, when there is one).
  (String, String) _reason(Object e) {
    if (e is MozillaNetworkException) {
      final cause = e.cause;
      final key = switch (e.call) {
        MozillaCall.signIn => 'mozNetSignIn',
        MozillaCall.token => 'mozNetToken',
        MozillaCall.pass => 'mozNetPass',
        MozillaCall.servers => 'mozNetServers',
      };
      return (key, cause is MozillaNoRouteException ? '' : cause.runtimeType.toString());
    }
    if (e is MozillaCaptchaCancelled) return ('mozCaptchaCancelled', '');
    if (e is MozillaBlockedException || e is MozillaCaptchaRequired) return ('mozBlocked', '');
    if (e is MozillaBrowserException) {
      return (e.failure == MozillaBrowserFailure.refused ? 'mozBrowserRefused' : 'mozBrowserFailed', '');
    }
    if (e is MozillaException) {
      switch (e.errno) {
        case 102:
        case 103:
          return ('mozWrongLogin', '');
        case 114:
          return ('mozTooMany', '');
        case 105:
          return ('mozBadCode', '');
        case 127:
          return ('mozBadUnblock', '');
        case 108:
          return ('mozSignInAgain', '');
      }
      if (e.status == 401 || e.status == 403) return ('mozSignInAgain', e.message);
      return ('mozFailed', e.message);
    }
    if (e is SocketException || e is TimeoutException || e is HttpException || e is TlsException || e is HandshakeException) {
      return ('mozNetwork', '');
    }
    return ('mozFailed', '$e');
  }

  /// Puts what went wrong in [errorKey] and [errorDetail].
  void _explain(Object e) {
    final (key, detail) = _reason(e);
    _fail(key, detail);
    errorTriedCut = e is MozillaNetworkException && e.triedCut;
  }

  // ---- storage

  static String _newId() => DateTime.now().microsecondsSinceEpoch.toRadixString(36);

  static final _tokenShape = RegExp(r'^[A-Za-z0-9._~+/=-]{16,512}$');

  MozillaPass? _passFromJson(Object? p) {
    if (p is! Map || p['token'] is! String || (p['token'] as String).isEmpty) return null;
    final exp = p['exp'];
    return MozillaPass(
      token: p['token'] as String,
      expiresAt: exp is int && exp > 0 ? DateTime.fromMillisecondsSinceEpoch(exp, isUtc: true) : null,
      quota: _quotaFromJson(p['quota']),
    );
  }

  Map<String, dynamic>? _passToJson(MozillaPass? p) {
    if (p == null) return null;
    final q = p.quota;
    return {
      'token': p.token,
      if (p.expiresAt != null) 'exp': p.expiresAt!.millisecondsSinceEpoch,
      if (q != null)
        'quota': q.unlimited
            ? {'unlimited': true}
            : {'limit': q.limit, 'left': q.remaining, if (q.reset != null) 'reset': q.reset!.millisecondsSinceEpoch},
    };
  }

  Future<void> load() async {
    if (loaded) return;
    try {
      final text = await VpnChannel.readFile(_file);
      final j = text == null ? null : jsonDecode(text);
      if (j is Map) {
        accounts.clear();
        final list = j['accounts'];
        if (list is List) {
          for (final a in list) {
            if (a is! Map) continue;
            final r = a['refresh'];
            if (r is! String || !_tokenShape.hasMatch(r)) continue;
            final id = a['id'] is String && (a['id'] as String).isNotEmpty ? a['id'] as String : _newId();
            if (accounts.any((x) => x.id == id || x.refreshToken == r)) continue;
            accounts.add(MozillaAccount(
              id: id,
              refreshToken: r,
              email: a['email'] is String ? a['email'] as String : '',
              pass: _passFromJson(a['pass']),
            ));
          }
        } else if (j['refresh'] is String && _tokenShape.hasMatch(j['refresh'] as String)) {
          // What an earlier version kept: one account, at the top.
          accounts.add(MozillaAccount(
            id: _newId(),
            refreshToken: j['refresh'] as String,
            email: j['email'] is String ? j['email'] as String : '',
            pass: _passFromJson(j['pass']),
          ));
        }
        _activeId = j['active'] is String ? j['active'] as String : '';
        if (!accounts.any((a) => a.id == _activeId)) _activeId = accounts.firstOrNull?.id ?? '';
        enabled = accounts.isNotEmpty && j['enabled'] == true;
        autoSwitch = j['auto'] != false;
        relay = j['relay'] is String ? (mozillaRelayAddress(j['relay'] as String) ?? '') : '';
        final c = j['country'];
        country = c is String && RegExp(r'^[A-Z]{2,3}$').hasMatch(c) ? c : mozillaRecommendedCode;
        final sv = j['servers'];
        if (sv is List) {
          servers = [
            for (final s in sv)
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
    await _writePassFile();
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

  /// Writes what is kept. A failed write is not a failed sign-in: the accounts work until the app ends and are asked again then.
  Future<void> _save() async {
    try {
      await VpnChannel.writeFile(
        _file,
        jsonEncode({
          'accounts': [
            for (final a in accounts)
              {
                'id': a.id,
                'refresh': a.refreshToken,
                'email': a.email,
                if (a.pass != null) 'pass': _passToJson(a.pass),
              },
          ],
          'active': _activeId,
          'enabled': enabled,
          'auto': autoSwitch,
          'relay': relay,
          'country': country,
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

  /// The places the proxy has servers in, the one Mozilla picks first (when it picks one) and the rest by name.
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

  /// The servers for the group: one for each place, with the pass in the link, in the order of [locations].
  List<ProxyConfig> _build() {
    final p = pass;
    if (p == null) return const [];
    final byCode = <String, MozillaServer>{};
    for (final s in servers) {
      byCode.putIfAbsent(s.countryCode, () => s);
    }
    final out = <ProxyConfig>[];
    for (final place in locations) {
      final s = byCode[place.code];
      if (s == null) continue;
      final flag = mozillaFlag(s.countryCode);
      final name = s.countryCode == mozillaRecommendedCode
          ? 'Firefox VPN'
          : '${flag.isEmpty ? '' : '$flag '}Firefox VPN · ${s.country}';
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
    // Turned off (or signed out) while a pass was being asked for: the servers do not come back by themselves.
    if (!enabled) return _save();
    final list = _build();
    if (list.isEmpty) throw StateError('no server can be made yet');
    final inUse = list.where((c) => _codes[c] == country).firstOrNull ?? list.first;
    _active = inUse;
    await _writePassFile();
    if (!enabled) return;
    _state.setMozillaServers(list, active: inUse, choose: choose);
    await _save();
  }

  static const _passFileName = 'mozilla_pass.txt';

  /// Writes the pass in use to a file that kumo-dns (which carries the connection where it runs) reads again when it changes, so
  /// that a renewed pass reaches a connection that is up without making it again.
  Future<void> _writePassFile() async {
    final p = pass;
    if (p == null || !mozillaHelper) return;
    try {
      if (mozillaPassFile.isEmpty) {
        final dir = await VpnChannel.dataDir();
        mozillaPassFile = '$dir${Platform.pathSeparator}$_passFileName';
      }
      await VpnChannel.writeFile(_passFileName, p.token);
    } catch (_) {
      // Without the file the helper keeps the pass it started with, and the connection is made again when it is renewed (below).
      mozillaPassFile = '';
    }
  }

  /// Whether the connection that is up is carried by the helper, which takes a renewed pass from the file: such a connection
  /// is not made again when the pass is renewed.
  bool get _helperCarries {
    final s = _state.selected;
    return mozillaPassFile.isNotEmpty && s != null && s.isMozilla && s.canXray && s.useXray(_state.net.core);
  }

  /// After the pass of the place in use was renewed: the connection is made again unless the helper took the new pass from the file.
  Future<void> _afterRenew() async {
    if (_helperCarries) return;
    await _state.reconnectIfConnected();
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

  // ---- the relay

  /// Sets the address of the relay (empty for none). Returns false for an address that is not one.
  Future<bool> setRelay(String address) async {
    final text = address.trim();
    final clean = text.isEmpty ? '' : mozillaRelayAddress(text);
    if (clean == null) return false;
    relay = clean;
    if (relay.isNotEmpty) _useBuiltInRelay = false;
    await _save();
    notifyListeners();
    return true;
  }

  // ---- the accounts

  /// Signs in with the password. The password is used for this call (and, while a code is awaited, kept in memory) and never saved.
  Future<MozillaStep?> signIn(String mail, String password, {String unblockCode = ''}) async {
    final address = mail.trim();
    if (busy || address.isEmpty || password.isEmpty) return null;
    busy = true;
    _clearError();
    notifyListeners();
    try {
      try {
        return await _signInOnce(address, password, unblockCode: unblockCode);
      } on MozillaNetworkException catch (e) {
        if (_useBuiltInRelay || relay.isNotEmpty || mozillaBuiltInRelay.isEmpty) {
          _explain(e);
          return null;
        }
        _useBuiltInRelay = true;
        return await _signInOnce(address, password, unblockCode: unblockCode);
      }
    } catch (e) {
      _explain(e);
      return null;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<MozillaStep?> _signInOnce(String address, String password, {String unblockCode = ''}) async {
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
    } finally {
      _noteClient(c);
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
    if (busy || !_tokenShape.hasMatch(t)) {
      _fail('mozTokenBad');
      notifyListeners();
      return false;
    }
    busy = true;
    _clearError();
    notifyListeners();
    try {
      try {
        return await _useTokenOnce(t);
      } on MozillaNetworkException catch (e) {
        if (_useBuiltInRelay || relay.isNotEmpty || mozillaBuiltInRelay.isEmpty) {
          _explain(e);
          return false;
        }
        _useBuiltInRelay = true;
        return await _useTokenOnce(t);
      }
    } catch (e) {
      _explain(e);
      return false;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<bool> _useTokenOnce(String t) async {
    final c = _client();
    try {
      final tokens = await c.refresh(t);
      await _start(c, tokens, '');
      return true;
    } finally {
      _noteClient(c);
    }
  }

  /// Whether this device can show Mozilla's own sign-in page inside the app (Android, in the system's WebView).
  bool get canSignInInBrowser => _browser != null || Platform.isAndroid;

  /// Signs in on Mozilla's own page in a browser engine of the app: the page shows the check of the client, the CAPTCHA and the
  /// e-mailed code to the user itself, and ends in an authorization code (PKCE, see mozilla_browser.dart), which is given for the
  /// tokens. The password never reaches the app. Returns whether an account was added; a user who closes the page is no error.
  /// [other] picks the second way the page hands the code over (a redirect instead of the web channel's message), for when the first one is refused.
  Future<bool> signInWithBrowser({required String title, required String close, bool other = false}) async {
    if (busy) return false;
    busy = true;
    _clearError();
    notifyListeners();
    final c = _client();
    MozillaTunnelProxy? tunnel;
    // The sign-in page sets the engine's proxy for itself (it is the whole app's): the hidden page is closed first.
    await _closeWeb();
    try {
      final flow = MozillaBrowserFlow.start(mode: other ? MozillaBrowserMode.webChannel : MozillaBrowserMode.redirect);
      // The page reaches Mozilla the way the calls do: through the app's own proxy while it is the connection, by itself when a
      // tunnel of the whole device carries it, and otherwise through a local proxy that cuts the hello (not where the calls are faked).
      var port = 0;
      if (_sendOverride == null) {
        if (_proxy != null) {
          port = _state.net.proxyPort;
        } else if (!_state.connected) {
          tunnel = MozillaTunnelProxy(_router);
          await tunnel.start();
          port = tunnel.port;
        }
      }
      final run = _browser ?? VpnChannel.mozillaSignIn;
      final r = await run(
        url: flow.authorizeUri.toString(),
        redirect: flow.mode == MozillaBrowserMode.redirect ? mozillaSuccessRedirect : '',
        mode: flow.mode.name,
        state: flow.state,
        proxyPort: port,
        title: title,
        close: close,
        exchangeUrl: '$mozillaAccountApi/oauth/token',
        exchangeBody: jsonEncode({
          'client_id': mozillaClientId,
          'grant_type': 'authorization_code',
          'code_verifier': flow.verifier,
          if (flow.redirectUri != null) 'redirect_uri': flow.redirectUri,
        }),
      );
      final status = r?['status'];
      if (r == null) {
        _fail('mozBrowserNone');
        return false;
      }
      // The calls of the page that Mozilla refused, as the page itself only says "something went wrong": shown with the error,
      // and also when the user closed the page after seeing that.
      final trace = (r['trace'] ?? '').toString().trim().replaceAll('\n', '; ');
      if (status == 'cancel') {
        if (trace.isNotEmpty) _fail('mozBrowserFailed', trace);
        return false;
      }
      if (status != 'ok') {
        _fail('mozBrowserFailed', trace);
        return false;
      }
      final code = flow.codeOf((r['url'] ?? '').toString());
      final inPage = r['exchangeStatus'] is int ? r['exchangeStatus'] as int : -1;
      final MozillaTokens tokens;
      if (inPage == 200) {
        tokens = c.tokensOfAnswer((r['exchangeBody'] ?? '').toString());
      } else if (inPage > 0) {
        // The server answered the page's own call: the code is spent, so another call would only fail the same way.
        throw c.errorOfAnswer(inPage, (r['exchangeBody'] ?? '').toString());
      } else {
        tokens = await c.exchangeCode(code, flow.verifier, flow.redirectUri);
      }
      await _start(c, tokens, '');
      return true;
    } catch (e) {
      _explain(e);
      return false;
    } finally {
      await tunnel?.close();
      _noteClient(c);
      busy = false;
      notifyListeners();
    }
  }

  /// Takes the tokens of a new sign-in, asks for the pass and the servers and puts the servers in the list, chosen.
  /// An account that is signed in already (the same e-mail or token) is renewed in place, not added twice.
  Future<void> _start(MozillaClient c, MozillaTokens tokens, String mail) async {
    final known = accounts
        .where((a) =>
            a.refreshToken == tokens.refreshToken || (mail.isNotEmpty && a.email.toLowerCase() == mail.toLowerCase()))
        .firstOrNull;
    final account = known ?? MozillaAccount(id: _newId(), refreshToken: tokens.refreshToken);
    final backup = (account.refreshToken, account.email, account.pass, account.access, account.accessUntil);
    final before = (enabled, servers, _serversAt, _activeId);
    account.refreshToken = tokens.refreshToken;
    if (mail.isNotEmpty) account.email = mail;
    _takeAccess(account, tokens);
    try {
      account.pass = await c.proxyPass(tokens.accessToken);
      try {
        final fresh = await c.servers();
        if (fresh.isNotEmpty) {
          servers = fresh;
          _serversAt = DateTime.now().millisecondsSinceEpoch;
        }
      } catch (_) {
        if (servers.isEmpty) rethrow;
      }
      if (servers.isEmpty) throw const MozillaException('The list of servers is empty');
      if (known == null) accounts.add(account);
      account.errorKey = null;
      _activeId = account.id;
      enabled = true;
      await _apply(choose: true);
      _failures = 0;
      _schedule();
      await _state.reconnectIfConnected();
    } catch (_) {
      account.refreshToken = backup.$1;
      account.email = backup.$2;
      account.pass = backup.$3;
      account.access = backup.$4;
      account.accessUntil = backup.$5;
      enabled = before.$1;
      servers = before.$2;
      _serversAt = before.$3;
      _activeId = before.$4;
      // An account made for this sign-in does not stay when it did not get through.
      if (known == null) accounts.remove(account);
      rethrow;
    }
  }

  void _takeAccess(MozillaAccount a, MozillaTokens tokens) {
    a.access = tokens.accessToken;
    final life = tokens.expiresIn > 0 ? tokens.expiresIn : 300;
    a.accessUntil = DateTime.now().add(Duration(seconds: life > 120 ? life - 60 : life ~/ 2));
  }

  /// The access token of [a], renewed with its refresh token when it ran out.
  Future<String> _accessToken(MozillaClient c, MozillaAccount a) async {
    final token = a.access;
    if (token != null && DateTime.now().isBefore(a.accessUntil)) return token;
    final tokens = await c.refresh(a.refreshToken);
    if (tokens.refreshToken != a.refreshToken) {
      a.refreshToken = tokens.refreshToken;
      unawaited(_save());
    }
    _takeAccess(a, tokens);
    return tokens.accessToken;
  }

  /// Asks for a new pass of [a] (and takes its quota).
  Future<void> _newPass(MozillaClient c, MozillaAccount a) async {
    try {
      a.pass = await c.proxyPass(await _accessToken(c, a));
      a.errorKey = null;
    } on MozillaException catch (e) {
      // The access token may have been refused although it should still be good: one more try with a new one.
      if (e.status != 401 && e.status != 403) {
        a.errorKey = _reason(e).$1;
        rethrow;
      }
      try {
        a.access = null;
        a.pass = await c.proxyPass(await _accessToken(c, a));
        a.errorKey = null;
      } catch (again) {
        a.errorKey = _reason(again).$1;
        rethrow;
      }
    } catch (e) {
      a.errorKey = _reason(e).$1;
      rethrow;
    }
  }

  // ---- which account is in use

  /// What an account has left (a very large number when it is not known or has no limit).
  static int _remaining(MozillaAccount a) {
    final q = a.pass?.quota;
    if (q == null || q.unlimited) return 1 << 60;
    return q.remaining;
  }

  static bool _usedUp(MozillaAccount a) => _remaining(a) < _emptyBelow;

  /// When more than one account is signed in, the one in use is used up and another is not: the other becomes the one in use.
  /// Returns whether it changed.
  Future<bool> _maybeSwitch(MozillaClient c) async {
    final current = active;
    if (!autoSwitch || current == null || accounts.length < 2 || !_usedUp(current)) return false;
    final others = accounts.where((a) => a != current && !_usedUp(a)).toList()
      ..sort((x, y) => _remaining(y).compareTo(_remaining(x)));
    for (final other in others) {
      try {
        await _newPass(c, other);
      } catch (_) {
        continue;
      }
      if (_usedUp(other)) continue;
      _activeId = other.id;
      return true;
    }
    return false;
  }

  /// Makes [id] the account in use. Its servers replace the others in the list (its pass is asked for when it has none that lasts).
  Future<void> setActive(String id) async {
    if (busy || id == _activeId || !accounts.any((a) => a.id == id)) return;
    busy = true;
    _clearError();
    notifyListeners();
    final previous = _activeId;
    final c = _client();
    try {
      _activeId = id;
      final left = _left;
      if (enabled && (pass == null || left == null || left < _needAtLeast)) await _newPass(c, active!);
      if (enabled) {
        final inUse = isChosen;
        await _apply();
        _schedule();
        if (inUse) await _afterRenew();
      } else {
        await _save();
      }
    } catch (e) {
      _activeId = previous;
      _explain(e);
    } finally {
      _noteClient(c);
      busy = false;
      notifyListeners();
    }
  }

  Future<void> setAutoSwitch(bool value) async {
    autoSwitch = value;
    await _save();
    notifyListeners();
  }

  /// Signs one account out: it is forgotten; when it was the one in use another takes its place, and when it was the last the
  /// servers leave the list.
  Future<void> removeAccount(String id) async {
    final gone = accounts.where((a) => a.id == id).firstOrNull;
    if (gone == null) return;
    if (accounts.length == 1) return remove();
    final wasActive = active == gone;
    accounts.remove(gone);
    if (wasActive) {
      _activeId = accounts.first.id;
      _clearError();
      if (enabled) {
        busy = true;
        notifyListeners();
        final c = _client();
        try {
          final left = _left;
          if (pass == null || left == null || left < _needAtLeast) await _newPass(c, active!);
          final inUse = isChosen;
          await _apply();
          _schedule();
          if (inUse) await _afterRenew();
        } catch (e) {
          _explain(e);
        } finally {
          _noteClient(c);
          busy = false;
        }
      }
    }
    await _save();
    notifyListeners();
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
      await _newPass(c, active!);
      await _maybeSwitch(c);
      _failures = 0;
      final inUse = isChosen;
      await _apply();
      if (inUse) await _afterRenew();
    } catch (e) {
      _failures++;
      _explain(e);
    } finally {
      _noteClient(c);
    }
    _schedule();
    notifyListeners();
  }

  /// Before a connection to one of the servers: a pass that is about to run out is renewed now (it would be refused otherwise),
  /// and an account that is used up gives way to another one. Whatever goes wrong is left to the connection, which then fails
  /// the way it would have.
  Future<void> ensureFresh({Duration wait = const Duration(seconds: 15)}) async {
    if (!enabled || !hasAccount || busy) return;
    final left = _left;
    final current = active!;
    final switchNow = autoSwitch && accounts.length > 1 && _usedUp(current);
    if (!switchNow && pass != null && left != null && left > _needAtLeast) return;
    final c = _client();
    try {
      await Future<void>(() async {
        if (pass == null || left == null || left <= _needAtLeast) await _newPass(c, current);
        await _maybeSwitch(c);
        _failures = 0;
        await _apply();
        _schedule();
      }).timeout(wait);
    } on TimeoutException {
      // Not an error of the network: the connection goes on with the pass it has, and the renewal that is still running is kept.
    } catch (e) {
      _explain(e);
    } finally {
      _noteClient(c);
    }
    notifyListeners();
  }

  /// Asks for the passes (to see the quotas again) and the servers now, without touching the connection.
  Future<void> refreshNow() async {
    if (busy || !hasAccount) return;
    busy = true;
    _clearError();
    notifyListeners();
    final c = _client();
    try {
      Object? failed;
      for (final a in accounts.toList()) {
        try {
          await _newPass(c, a);
        } catch (e) {
          // The account in use must work; another one that does not is only marked.
          if (a == active) failed = e;
        }
      }
      if (failed != null) throw failed;
      try {
        // An empty list is not taken in place of the one there is.
        final fresh = await c.servers();
        if (fresh.isNotEmpty) {
          servers = fresh;
          _serversAt = DateTime.now().millisecondsSinceEpoch;
        }
      } catch (_) {
        // the list there is stays
      }
      await _maybeSwitch(c);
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
    await load();
    if (!hasAccount || busy) return;
    enabled = true;
    _clearError();
    try {
      final left = _left;
      if (pass == null || left == null || left < _needAtLeast || servers.isEmpty) {
        final c = _client();
        try {
          await _newPass(c, active!);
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

  /// Turns the servers off: they leave the list; the accounts stay.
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

  /// Signs out of every account: the servers leave the list and everything kept about the accounts is deleted.
  Future<void> remove() async {
    _timer?.cancel();
    _timer = null;
    accounts.clear();
    _activeId = '';
    enabled = false;
    servers = const [];
    _serversAt = 0;
    country = mozillaRecommendedCode;
    _active = null;
    _failures = 0;
    cancelSignIn();
    _state.setMozillaServers(const []);
    _clearError();
    try {
      // What the user set for the relay stays; the rest of the file goes.
      if (relay.isEmpty) {
        await VpnChannel.deleteFile(_file);
      } else {
        await _save();
      }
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
      if (left == null || left <= _margin) {
        await _newPass(c, active!);
        await _maybeSwitch(c);
      }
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
    unawaited(_closeWeb());
    unawaited(_router.close());
    super.dispose();
  }
}
