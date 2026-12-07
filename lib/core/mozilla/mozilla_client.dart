import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'mozilla_crypto.dart';

// The calls Kumo needs to use the proxy that Mozilla runs for Firefox: sign in to the account (or renew a saved token), ask
// the VPN service for a pass, and read the list of servers. Nothing here keeps a password; what the caller saves is the
// refresh token only.

const mozillaAccountApi = 'https://api.accounts.firefox.com/v1';
const mozillaVpnApi = 'https://vpn.mozilla.org';
const mozillaServerListUrl = 'https://firefox.settings.services.mozilla.com/v1/buckets/main/collections/vpn-serverlist/records';
const mozillaClientId = '5882386c6d801776';
const mozillaScope = 'profile https://identity.mozilla.com/apps/vpn';

/// The name the program gives itself to the servers.
const mozillaUserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:140.0) Gecko/20100101 Firefox/140.0';

/// The URL of Kumo's own relay (see tools/mozilla-relay), used as a silent fallback when the
/// network blocks Mozilla's servers directly. Set this to the Worker address after deploying.
const mozillaBuiltInRelay = 'https://kumo-mozilla-relay.kumoapp.workers.dev';

class MozillaResponse {
  const MozillaResponse(this.status, this.body, [this.headers = const {}, this.cookies = const []]);
  final int status;
  final String body;

  /// The headers, with their names in lower case.
  final Map<String, String> headers;

  /// The cookies the server set, for the challenge solver's jar.
  final List<Cookie> cookies;
}

/// One request; the real one is [mozillaHttpSend], the tests give their own.
typedef MozillaSend = Future<MozillaResponse> Function(String method, Uri url, Map<String, String> headers, String? body);

/// The real transport. With [proxy] the calls go through that proxy (`host:port`); with [connect] the socket to the server is made
/// by it (the TLS is still made here, for the real name of the server: see mozilla_route.dart); otherwise they go straight.
MozillaSend mozillaHttpSend({
  String? proxy,
  Duration timeout = const Duration(seconds: 25),
  Future<ConnectionTask<Socket>> Function(Uri url, String? proxyHost, int? proxyPort)? connect,
}) {
  return (method, url, headers, body) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 12)
      ..userAgent = null;
    if (proxy != null) {
      client.findProxy = (_) => 'PROXY $proxy';
    } else if (connect != null) {
      // Whatever the environment says about proxies, the socket is the one [connect] gives.
      client.findProxy = (_) => 'DIRECT';
      client.connectionFactory = connect;
    }
    try {
      final request = await client.openUrl(method, url).timeout(timeout);
      headers.forEach((k, v) => request.headers.set(k, v, preserveHeaderCase: true));
      if (body != null) {
        final bytes = utf8.encode(body);
        request.contentLength = bytes.length;
        request.add(bytes);
      }
      final response = await request.close().timeout(timeout);
      final text = await utf8.decodeStream(response.transform(_Limit(1 << 20))).timeout(timeout);
      final out = <String, String>{};
      response.headers.forEach((name, values) => out[name.toLowerCase()] = values.join(', '));
      return MozillaResponse(response.statusCode, text, out, response.cookies.toList());
    } finally {
      client.close(force: true);
    }
  };
}

const _relayedHosts = {'api.accounts.firefox.com', 'vpn.mozilla.org', 'firefox.settings.services.mozilla.com'};

/// The address of a relay, written the one way: https only, nothing but the host, the port and a path, no slash at the end.
/// Null when [text] is not an address of that kind.
String? mozillaRelayAddress(String text) {
  final t = text.trim();
  if (t.isEmpty) return null;
  final u = Uri.tryParse(t);
  if (u == null || u.scheme != 'https' || u.host.isEmpty || u.userInfo.isNotEmpty || u.hasQuery || u.hasFragment) return null;
  final path = u.path.replaceAll(RegExp(r'/+$'), '');
  return 'https://${u.authority}$path';
}

/// Sends the calls to Mozilla's own hosts through a relay of the user's: `<relay>/<host><path>` (see tools/mozilla-relay). The
/// signature of an account call is made over the address Mozilla sees, so the relay passes the headers on as they are. A call
/// to any other host is not touched.
MozillaSend mozillaRelayed(MozillaSend inner, String relay) {
  return (method, url, headers, body) {
    if (!_relayedHosts.contains(url.host)) return inner(method, url, headers, body);
    return inner(method, Uri.parse('$relay/${url.host}${url.path}${url.hasQuery ? '?${url.query}' : ''}'), headers, body);
  };
}

class _Limit extends StreamTransformerBase<List<int>, List<int>> {
  const _Limit(this.max);
  final int max;
  @override
  Stream<List<int>> bind(Stream<List<int>> stream) async* {
    var seen = 0;
    await for (final chunk in stream) {
      seen += chunk.length;
      if (seen > max) throw const FormatException('the answer is too long');
      yield chunk;
    }
  }
}

class MozillaException implements Exception {
  const MozillaException(this.message, {this.status = 0, this.errno = 0});
  final String message;
  final int status;

  /// The number the account server gives to the reason (0 for none).
  final int errno;

  @override
  String toString() => message;
}

/// Which of the calls a failure of the network was in.
enum MozillaCall {
  /// The account server: the sign-in and what goes with it (codes, the end of the session).
  signIn,

  /// The account server's token (`/oauth/token`): the tokens of the VPN service.
  token,

  /// The VPN service: the pass.
  pass,

  /// The list of servers.
  servers,
}

/// A call could not reach Mozilla (no connection, a reset, a handshake that did not finish, no way through). [call] says which
/// one, and [triedCut] that the route with the cut TLS hello was tried too (and failed).
class MozillaNetworkException extends MozillaException {
  MozillaNetworkException(this.call, this.cause)
      : super('Could not reach Mozilla (${call.name}): ${cause is MozillaNoRouteException ? cause.message : cause}');
  final MozillaCall call;
  final Object cause;

  bool get triedCut => cause is MozillaNoRouteException && (cause as MozillaNoRouteException).tried > 0;
}

/// No way to a host of Mozilla's was found: [tried] ways (an address and a cut of the hello) were tried and none completed a handshake.
class MozillaNoRouteException implements Exception {
  const MozillaNoRouteException(this.tried, [this.reason = '']);
  final int tried;
  final String reason;

  String get message => tried == 0 ? 'no address${reason.isEmpty ? '' : ' ($reason)'}' : 'none of $tried ways got through';

  @override
  String toString() => message;
}

MozillaCall _callOf(Uri url) {
  if (url.host.contains('settings')) return MozillaCall.servers;
  if (url.host.contains('vpn.mozilla')) return MozillaCall.pass;
  if (url.path.endsWith('/oauth/token')) return MozillaCall.token;
  return MozillaCall.signIn;
}

/// Turns the failures of the network into [MozillaNetworkException]s that say which call they were in. An answer of the server,
/// an error too, passes as it is.
MozillaSend _classified(MozillaSend inner) {
  return (method, url, headers, body) async {
    try {
      return await inner(method, url, headers, body);
    } on MozillaException {
      rethrow;
    } on SocketException catch (e) {
      throw MozillaNetworkException(_callOf(url), e);
    } on TimeoutException catch (e) {
      throw MozillaNetworkException(_callOf(url), e);
    } on HttpException catch (e) {
      throw MozillaNetworkException(_callOf(url), e);
    } on TlsException catch (e) {
      throw MozillaNetworkException(_callOf(url), e);
    } on MozillaNoRouteException catch (e) {
      throw MozillaNetworkException(_callOf(url), e);
    }
  };
}

/// The edge answered 406: it takes the client for a program and wants the proof of a browser, which this client does not give.
class MozillaBlockedException extends MozillaException {
  const MozillaBlockedException() : super('The account server refused the request as coming from a program (HTTP 406)', status: 406);
}

const mozillaErrnoWrongEmailCase = 120;
const mozillaErrnoBlocked = 125;

class MozillaSession {
  const MozillaSession({required this.sessionToken, required this.verified, required this.email});
  final String sessionToken;

  /// False while the account waits for the code that was e-mailed (or the one of an authenticator).
  final bool verified;
  final String email;
}

class MozillaTokens {
  const MozillaTokens({required this.accessToken, required this.refreshToken, required this.expiresIn});
  final String accessToken;
  final String refreshToken;
  final int expiresIn;
}

class MozillaQuota {
  const MozillaQuota({this.unlimited = false, this.limit = 0, this.remaining = 0, this.reset});
  final bool unlimited;
  final int limit;
  final int remaining;
  final DateTime? reset;
}

/// The token that the proxy takes as the proof of an account; it lives for a short time.
class MozillaPass {
  const MozillaPass({required this.token, required this.expiresAt, this.quota});
  final String token;
  final DateTime? expiresAt;
  final MozillaQuota? quota;
}

Map<String, dynamic> _json(String text) {
  try {
    final v = jsonDecode(text);
    if (v is Map<String, dynamic>) return v;
  } catch (_) {}
  return const {};
}

MozillaException _error(MozillaResponse r) {
  final j = _json(r.body);
  final errno = j['errno'] is int ? j['errno'] as int : 0;
  final said = (j['message'] ?? j['error'] ?? '').toString();
  return MozillaException('HTTP ${r.status}${errno == 0 ? '' : ' (errno $errno)'}${said.isEmpty ? '' : ': $said'}',
      status: r.status, errno: errno);
}

/// The expiry of a pass, from its (unchecked) payload; null when it cannot be read.
DateTime? mozillaJwtExpiry(String token) {
  final parts = token.split('.');
  if (parts.length != 3) return null;
  try {
    final payload = _json(utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))));
    final exp = payload['exp'];
    if (exp is int && exp > 0) return DateTime.fromMillisecondsSinceEpoch(exp * 1000, isUtc: true);
  } catch (_) {}
  return null;
}

MozillaQuota? mozillaQuotaOf(Map<String, String> headers) {
  if ((headers['x-quota-unlimited'] ?? '').trim().toLowerCase() == 'true') return const MozillaQuota(unlimited: true);
  final limit = int.tryParse((headers['x-quota-limit'] ?? '').trim());
  final left = int.tryParse((headers['x-quota-remaining'] ?? '').trim());
  final rawReset = (headers['x-quota-reset'] ?? '').trim();
  if (limit == null || left == null || limit < 0 || left < 0 || left > limit) return null;
  // Seconds are tried first: the date parser would read a long number as a date of its own.
  final secs = int.tryParse(rawReset);
  final DateTime? reset = secs != null
      ? (secs > 0 ? DateTime.fromMillisecondsSinceEpoch(secs * 1000, isUtc: true) : null)
      : DateTime.tryParse(rawReset);
  return MozillaQuota(limit: limit, remaining: left, reset: reset);
}

// Called when the server returns 406 (Fastly anti-bot challenge); returns the cookies earned, to be injected
// into the retried call. Throws [MozillaBlockedException] or [MozillaCaptchaRequired] on failure.
typedef MozillaChallengeFn = Future<Map<String, Cookie>> Function();

class MozillaClient {
  MozillaClient(MozillaSend send, {HawkEncoding hawk = HawkEncoding.base64, MozillaChallengeFn? onChallenge})
      : _send = _classified(send),
        _hawk = hawk,
        _onChallenge = onChallenge;

  final MozillaSend _send;
  final MozillaChallengeFn? _onChallenge;
  HawkEncoding _hawk;
  bool _hawkSettled = false;
  Map<String, Cookie> _challengeCookies = const {};

  /// How the signatures are written, once one has been accepted.
  HawkEncoding get hawkEncoding => _hawk;

  static const _jsonHeaders = {'Content-Type': 'application/json', 'Accept': 'application/json'};

  Map<String, String> _headers([Map<String, String> extra = const {}]) => {
        'User-Agent': mozillaUserAgent,
        'Accept-Language': 'en-US, en',
        if (_challengeCookies.isNotEmpty)
          'Cookie': _challengeCookies.values.map((c) => '${c.name}=${c.value}').join('; '),
        ...extra,
      };

  // Runs [req] and, on HTTP 406, solves the Fastly anti-bot challenge and retries up to five times.
  Future<MozillaResponse> _withChallenge(Future<MozillaResponse> Function() req) async {
    for (var attempt = 0; ; attempt++) {
      final r = await req();
      if (r.status != 406) return r;
      if (attempt >= 4 || _onChallenge == null) throw const MozillaBlockedException();
      _challengeCookies = await _onChallenge();
    }
  }

  Future<MozillaResponse> _plain(String method, String url, {Object? body, Map<String, String> headers = const {}}) =>
      _withChallenge(() async {
        return _send(method, Uri.parse(url), _headers({if (body != null) ..._jsonHeaders, ...headers}),
            body == null ? null : jsonEncode(body));
      });

  /// A call signed with the session token. A server that does not take the first way of writing the signature (401) is asked
  /// once more the other way; the way that works is kept.
  Future<MozillaResponse> _signed(String method, String url, String sessionToken, {Object? body}) =>
      _withChallenge(() => _signedOnce(method, url, sessionToken, body: body));

  Future<MozillaResponse> _signedOnce(String method, String url, String sessionToken, {Object? body}) async {
    final cred = mozillaHawkCredentials(sessionToken, 'sessionToken');
    final text = body == null ? '' : jsonEncode(body);
    Future<MozillaResponse> go(HawkEncoding e) {
      final auth = mozillaHawkHeader(method, Uri.parse(url), cred.id, cred.key, text, encoding: e);
      return _send(method, Uri.parse(url), _headers({if (body != null) ..._jsonHeaders, 'Authorization': auth}),
          body == null ? null : text);
    }

    var r = await go(_hawk);
    if (r.status == 401 && !_hawkSettled) {
      final other = _hawk == HawkEncoding.base64 ? HawkEncoding.hex : HawkEncoding.base64;
      final again = await go(other);
      if (again.status != 401) {
        _hawk = other;
        r = again;
      }
    }
    if (r.status != 401) _hawkSettled = true;
    return r;
  }

  /// Signs in with the password. A wrong letter case of the e-mail is put right once (the server names the account's own);
  /// [mozillaErrnoBlocked] in the error means a code must be asked for ([sendUnblockCode]) and given as [unblockCode].
  Future<MozillaSession> signIn(String email, String password, {String? unblockCode, String? originalEmail}) async {
    final body = {
      'email': email,
      'authPW': hexOf(mozillaAuthPw(email, password)),
      'verificationMethod': 'email-2fa',
      if (originalEmail != null) 'originalLoginEmail': originalEmail,
      if (unblockCode != null && unblockCode.isNotEmpty) 'unblockCode': unblockCode.toUpperCase(),
    };
    final r = await _plain('POST', '$mozillaAccountApi/account/login', body: body);
    if (r.status == 200) {
      final j = _json(r.body);
      final token = (j['sessionToken'] ?? '').toString();
      if (token.isEmpty) throw const MozillaException('The sign-in answer has no session');
      return MozillaSession(sessionToken: token, verified: j['verified'] == true, email: email);
    }
    final e = _error(r);
    final own = _json(r.body)['email'];
    if (e.errno == mozillaErrnoWrongEmailCase && own is String && own.isNotEmpty && own != email && originalEmail == null) {
      return signIn(own, password, unblockCode: unblockCode, originalEmail: email);
    }
    throw e;
  }

  Future<void> sendUnblockCode(String email) async {
    final r = await _plain('POST', '$mozillaAccountApi/account/login/send_unblock_code', body: {'email': email});
    if (r.status != 200) throw _error(r);
  }

  /// Gives the code that was e-mailed at the sign-in.
  Future<void> verifyCode(String sessionToken, String code) async {
    final r = await _signed('POST', '$mozillaAccountApi/session/verify_code', sessionToken,
        body: {'code': code.replaceAll(RegExp(r'\s'), '')});
    if (r.status != 200) throw _error(r);
  }

  Future<bool> sessionVerified(String sessionToken) async {
    final r = await _signed('GET', '$mozillaAccountApi/recovery_email/status', sessionToken);
    if (r.status != 200) throw _error(r);
    return _json(r.body)['verified'] == true;
  }

  /// Turns a signed-in session into the tokens of the VPN service.
  Future<MozillaTokens> tokensOfSession(String sessionToken) async {
    final r = await _signed('POST', '$mozillaAccountApi/oauth/token', sessionToken, body: {
      'client_id': mozillaClientId,
      'grant_type': 'fxa-credentials',
      'scope': mozillaScope,
      'access_type': 'offline',
    });
    if (r.status != 200) throw _error(r);
    return _tokens(r.body, null);
  }

  /// Ends the session once its tokens are taken, so that it does not stay in the account's list of devices.
  Future<void> endSession(String sessionToken) async {
    final r = await _signed('POST', '$mozillaAccountApi/session/destroy', sessionToken, body: const <String, dynamic>{});
    if (r.status != 200) throw _error(r);
  }

  Future<MozillaTokens> refresh(String refreshToken) async {
    final r = await _plain('POST', '$mozillaAccountApi/oauth/token', body: {
      'client_id': mozillaClientId,
      'grant_type': 'refresh_token',
      'refresh_token': refreshToken,
      'scope': mozillaScope,
    });
    if (r.status != 200) throw _error(r);
    return _tokens(r.body, refreshToken);
  }

  /// Gives the code that a sign-in on Mozilla's page ended in, with the verifier of that sign-in, for the tokens
  /// (see mozilla_browser.dart). The account server takes no scope here: it is the one the code was asked for with.
  Future<MozillaTokens> exchangeCode(String code, String verifier, String? redirectUri) async {
    final r = await _plain('POST', '$mozillaAccountApi/oauth/token', body: {
      'client_id': mozillaClientId,
      'grant_type': 'authorization_code',
      'code': code,
      'code_verifier': verifier,
      if (redirectUri != null) 'redirect_uri': redirectUri,
    });
    if (r.status != 200) throw _error(r);
    return _tokens(r.body, null);
  }

  /// The tokens in the answer of a token call that was made elsewhere (by the browser engine of the sign-in page).
  MozillaTokens tokensOfAnswer(String body) => _tokens(body, null);

  /// The failure that an answer of the account server with [status] and [body] stands for.
  MozillaException errorOfAnswer(int status, String body) {
    if (status == 406) return const MozillaBlockedException();
    return _error(MozillaResponse(status, body));
  }

  MozillaTokens _tokens(String text, String? keepRefresh) {
    final j = _json(text);
    final access = (j['access_token'] ?? '').toString();
    final refresh = (j['refresh_token'] ?? keepRefresh ?? '').toString();
    if (access.isEmpty || refresh.isEmpty) throw const MozillaException('The token answer is incomplete');
    return MozillaTokens(accessToken: access, refreshToken: refresh, expiresIn: j['expires_in'] is int ? j['expires_in'] as int : 0);
  }

  /// The pass that the proxy takes. Asked for again before [MozillaPass.expiresAt].
  Future<MozillaPass> proxyPass(String accessToken) async {
    final r = await _send(
        'GET',
        Uri.parse('$mozillaVpnApi/api/v1/fpn/token'),
        _headers({
          'Authorization': 'Bearer $accessToken',
          'Content-Type': 'application/json',
          'Accept': 'application/json',
          'Cache-Control': 'max-age=0',
        }),
        null);
    if (r.status != 200) throw _error(r);
    final token = (_json(r.body)['token'] ?? '').toString();
    if (token.isEmpty) throw const MozillaException('The pass answer has no token');
    return MozillaPass(token: token, expiresAt: mozillaJwtExpiry(token), quota: mozillaQuotaOf(r.headers));
  }

  /// The servers, one entry for each (country, city, server).
  Future<List<MozillaServer>> servers() async {
    final r = await _send('GET', Uri.parse(mozillaServerListUrl), _headers(), null);
    if (r.status != 200) throw _error(r);
    return mozillaServersOf(r.body);
  }
}

class MozillaServer {
  const MozillaServer({required this.country, required this.countryCode, required this.city, required this.host, required this.port});
  final String country;
  final String countryCode;
  final String city;
  final String host;
  final int port;

  @override
  String toString() => '$countryCode $city $host:$port';
}

/// The reserved code of the location that the service picks (it is not a country).
const mozillaRecommendedCode = 'REC';

List<MozillaServer> mozillaServersOf(String body) {
  final out = <MozillaServer>[];
  final data = _json(body)['data'];
  if (data is! List) return out;
  for (final c in data) {
    if (c is! Map) continue;
    final code = (c['code'] ?? '').toString();
    final cities = c['cities'];
    if (code.isEmpty || cities is! List) continue;
    for (final city in cities) {
      if (city is! Map || city['servers'] is! List) continue;
      for (final s in city['servers'] as List) {
        if (s is! Map || s['quarantined'] == true) continue;
        final name = (s['hostname'] ?? '').toString();
        var host = name;
        var port = s['port'] is int && (s['port'] as int) > 0 ? s['port'] as int : 443;
        final protocols = s['protocols'];
        if (protocols is List) {
          for (final p in protocols) {
            if (p is Map && p['name'] == 'connect' && (p['host'] ?? '').toString().isNotEmpty) {
              host = p['host'].toString();
              if (p['port'] is int && (p['port'] as int) > 0) port = p['port'] as int;
              break;
            }
          }
        }
        if (host.isEmpty) continue;
        out.add(MozillaServer(
            country: (c['name'] ?? code).toString(),
            countryCode: code,
            city: (city['name'] ?? '').toString(),
            host: host,
            port: port));
      }
    }
  }
  return out;
}

/// The outbound of sing-box for one server: an HTTPS proxy that takes the pass as its Bearer proof, with the hello of Firefox.
/// The pass is short-lived: the outbound is made again (and the core restarted) when it runs out.
Map<String, dynamic> mozillaSingBoxOutbound(MozillaServer server, String passToken, {String tag = 'mozilla'}) => {
      'type': 'http',
      'tag': tag,
      'server': server.host,
      'server_port': server.port,
      'headers': {
        'Proxy-Authorization': 'Bearer $passToken',
        'User-Agent': mozillaUserAgent,
      },
      'tls': {
        'fragment': true,
        'record_fragment': true,
        'enabled': true,
        'server_name': server.host,
        'alpn': ['http/1.1'],
        'utls': {'enabled': true, 'fingerprint': 'firefox'},
      },
    };
