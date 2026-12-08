import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

import 'mozilla_client.dart';

export 'mozilla_client.dart' show MozillaCaptchaRequired, MozillaCaptchaCancelled;

// The Fastly anti-bot challenge that guards api.accounts.firefox.com.
// When the account server answers HTTP 406, the client must fetch the challenge page, solve one or more
// challenge tasks (proof-of-work, PAT, client metrics, or CAPTCHA), post the answers back, and receive the
// cookie that lets it through. The solved cookie is bound to the exit IP of the solver, so the same transport
// is used for both solving and the subsequent API calls.

const _maxPostBackRounds = 8;

// A base64-encoded CAPTCHA image the caller must show to the user and return their typed answer for.
// imageDataUrl starts with 'data:image/'.
typedef FastlyCaptchaSolver = Future<String> Function(String imageDataUrl);

// MozillaCaptchaRequired (the CAPTCHA challenge type was given but no solver was provided; the caller may fall back to the browser)
// lives in mozilla_client.dart, whose client moves to the browser's transport on it.

// Solve the Fastly anti-bot challenge using [send] as the transport (must be the same transport used for the
// API calls that follow, so the solved cookie is accepted on the same exit IP). Returns the cookies to inject
// into those calls. Throws [MozillaBlockedException] if neither host serves a challenge page. Throws
// [MozillaCaptchaRequired] if a CAPTCHA is required but [captchaSolver] is null.
Future<Map<String, Cookie>> solveFastlyChallenge(
  MozillaSend send, {
  FastlyCaptchaSolver? captchaSolver,
}) async {
  // The host that refused the call is tried first, then the site's: the API host usually serves no challenge page at all, and
  // the cookie it needs is issued for the whole firefox.com.
  for (final base in const ['https://api.accounts.firefox.com', 'https://accounts.firefox.com']) {
    try {
      return await _solveOnHost(send, base, captchaSolver: captchaSolver);
    } on _NoChallengePage {
      continue;
    } on MozillaNetworkException {
      rethrow;
    } on MozillaCaptchaRequired {
      rethrow;
    } on MozillaCaptchaCancelled {
      rethrow;
    } on MozillaException {
      // A step the edge refused (the script or the post-back of a challenge: that is what it does to a request that reaches it
      // from a relay's address, as the cookie is tied to the address it was issued to) is a block, not a bad request of the app.
      continue;
    }
  }
  throw const MozillaBlockedException();
}

class _NoChallengePage implements Exception {
  const _NoChallengePage();
}

// Wraps a send function to track cookies: adds a Cookie header on outgoing calls and stores Set-Cookie from
// responses. The jar holds the current set of cookies for this challenge-solving session.
MozillaSend _withCookies(MozillaSend inner, Map<String, Cookie> jar) {
  return (method, url, headers, body) async {
    final cookieStr = jar.values.map((c) => '${c.name}=${c.value}').join('; ');
    final h = cookieStr.isEmpty ? headers : {...headers, 'Cookie': cookieStr};
    final r = await inner(method, url, h, body);
    for (final c in r.cookies) {
      jar[c.name] = c;
    }
    return r;
  };
}

Future<Map<String, Cookie>> _solveOnHost(
  MozillaSend rawSend,
  String base, {
  FastlyCaptchaSolver? captchaSolver,
}) async {
  final jar = <String, Cookie>{};
  final send = _withCookies(rawSend, jar);

  final pageText = await _fetchText(send, '$base/');
  if (!pageText.contains('/_fs-ch-') || !pageText.contains('Client Challenge')) {
    throw const _NoChallengePage();
  }

  final prefixMatch = RegExp(r'/_fs-ch-[A-Za-z0-9]+').firstMatch(pageText);
  if (prefixMatch == null) throw const MozillaException('Challenge page has no asset prefix');
  final prefix = prefixMatch.group(0)!;

  final script = await _fetchText(send, '$base$prefix/script.js?reload=true');

  final (challenges, token) = _parseChallengeInit(script, prefix);
  if (challenges.isEmpty || token.isEmpty) throw const MozillaException('Challenge init call not found in script');

  var currentChallenges = challenges;
  var currentToken = token;
  final origin = base;

  for (var round = 0; round < _maxPostBackRounds; round++) {
    final answers = <Object>[];
    for (final ch in currentChallenges) {
      answers.add(await _answerChallenge(send, '$base$prefix', currentToken, ch, origin, captchaSolver: captchaSolver));
    }

    final pbBody = jsonEncode({'token': currentToken, 'data': answers});
    final pbResponse = await send(
      'POST',
      Uri.parse('$base$prefix/fst-post-back'),
      _headers(accept: 'application/json', origin: origin, json: true),
      pbBody,
    );

    if (pbResponse.status != 200) {
      throw MozillaException('Challenge post-back returned HTTP ${pbResponse.status}', status: pbResponse.status);
    }

    final pbJson = _parseJson(pbResponse.body);
    if (pbJson['status'] == 'success') {
      // Verify the challenge page cleared: a successful solve should serve a real page now.
      final verify = await _fetchText(send, '$base/');
      if (verify.contains('Client Challenge') && verify.contains('/_fs-ch-')) {
        throw const MozillaException('Challenge cookie not accepted on this connection');
      }
      return jar;
    }

    final nextChs = pbJson['ch'];
    final nextTok = pbJson['tok'];
    if (nextChs is! List || nextTok is! String || nextTok.isEmpty) {
      throw const MozillaException('Challenge post-back is missing the next round');
    }
    currentChallenges = nextChs.whereType<Map<String, dynamic>>().toList();
    currentToken = nextTok;
  }

  throw MozillaException('Fastly challenge did not complete within $_maxPostBackRounds rounds');
}

Future<String> _fetchText(MozillaSend send, String url) async {
  final r = await send(
    'GET',
    Uri.parse(url),
    _headers(accept: 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8'),
    null,
  );
  if (r.status != 200) throw MozillaException('GET $url returned HTTP ${r.status}', status: r.status);
  return r.body;
}

// The headers the API calls carry (the same program name), with nothing a page's own script would add: the client that earns the
// cookie is the one that presents it.
Map<String, String> _headers({String accept = '*/*', String? origin, bool json = false}) => {
      'User-Agent': mozillaUserAgent,
      'Accept': accept,
      'Accept-Encoding': 'identity',
      if (json) 'Content-Type': 'application/json',
      if (origin != null) 'Origin': origin,
    };

// Parses the first valid init([challenges], "token", "prefix") call found (from the last match, to prefer
// the more specific one) where prefix matches the prefix we got from the page.
(List<Map<String, dynamic>>, String) _parseChallengeInit(String script, String prefix) {
  final startRe = RegExp(r'\binit\s*\(');
  final allMatches = startRe.allMatches(script).toList();
  for (var i = allMatches.length - 1; i >= 0; i--) {
    try {
      var rest = script.substring(allMatches[i].end - 1); // start at '('
      if (!rest.startsWith('(')) continue;
      rest = rest.substring(1).trimLeft();

      final (challenges, rest2) = _parseJsonValueFrom(rest);
      if (challenges is! List) continue;
      rest = rest2.trimLeft();
      if (!rest.startsWith(',')) continue;
      rest = rest.substring(1).trimLeft();

      final (token, rest3) = _parseJsonValueFrom(rest);
      if (token is! String || token.isEmpty) continue;
      rest = rest3.trimLeft();
      if (!rest.startsWith(',')) continue;
      rest = rest.substring(1).trimLeft();

      final (scriptPrefix, _) = _parseJsonValueFrom(rest);
      if (scriptPrefix != prefix) continue;

      final typed = challenges.whereType<Map<String, dynamic>>().toList();
      if (typed.length != challenges.length) continue;
      if (typed.any((c) => c['ty'] == null)) continue;
      return (typed, token);
    } catch (_) {
      continue;
    }
  }
  return (const [], '');
}

// Finds and parses the first JSON value at the start of [src] (skipping leading whitespace). Returns the
// parsed value and the remaining string after the value.
(Object?, String) _parseJsonValueFrom(String src) {
  src = src.trimLeft();
  if (src.isEmpty) return (null, src);

  final c = src[0];

  if (c == '[' || c == '{') {
    var depth = 0;
    var inString = false;
    for (var i = 0; i < src.length; i++) {
      final ch = src[i];
      if (inString) {
        if (ch == '\\') { i++; continue; }
        if (ch == '"') inString = false;
      } else {
        if (ch == '"') { inString = true; }
        else if (ch == '[' || ch == '{') { depth++; }
        else if (ch == ']' || ch == '}') {
          depth--;
          if (depth == 0) return (jsonDecode(src.substring(0, i + 1)), src.substring(i + 1));
        }
      }
    }
    return (null, src);
  }

  if (c == '"') {
    for (var i = 1; i < src.length; i++) {
      final ch = src[i];
      if (ch == '\\') { i++; continue; }
      if (ch == '"') return (jsonDecode(src.substring(0, i + 1)), src.substring(i + 1));
    }
    return (null, src);
  }

  final m = RegExp(r'^(true|false|null|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)').firstMatch(src);
  if (m != null) return (jsonDecode(m.group(0)!), src.substring(m.end));
  return (null, src);
}

Future<Object> _answerChallenge(
  MozillaSend send,
  String prefixUrl,
  String token,
  Map<String, dynamic> ch,
  String origin, {
  FastlyCaptchaSolver? captchaSolver,
}) async {
  final ty = (ch['ty'] as String?) ?? '';
  final data = ch['data'] as Map<String, dynamic>?;

  switch (ty) {
    case 'pow':
      final base = (data?['base'] as String?) ?? '';
      final hash = (data?['hash'] as String?) ?? '';
      final hmac = (data?['hmac'] as String?) ?? '';
      final expires = (data?['expires'] as String?) ?? '';
      final answer = _solvePow(base, hash);
      if (answer == null) throw MozillaException('No proof-of-work solution for base "$base"');
      return {'ty': 'pow', 'base': base, 'answer': answer, 'hmac': hmac, 'expires': expires};

    case 'pat':
      final auth = await _fetchPat(send, prefixUrl, token, origin);
      return {'ty': 'pat', 'auth': auth};

    case 'clientmetrics':
      return {
        'ty': 'clientmetrics',
        'webdriver': false,
        'bot_detection_result': {'bot_detected': false, 'bot_kind': null},
        'browser_metrics': {'client_data': '{}', 'error_trace': null},
        'detector_results': <String, Object>{},
        'v': 2,
      };

    case 'captcha':
      if (captchaSolver == null) throw const MozillaCaptchaRequired();
      final image = (data?['image_b64'] as String?) ?? '';
      if (!image.startsWith('data:image/')) throw const MozillaException('Unrecognized CAPTCHA challenge data');
      final answer = await captchaSolver(image);
      return {'ty': 'captcha', 'answer': answer.trim()};

    default:
      throw MozillaException('Unsupported Fastly challenge type: "$ty"');
  }
}

// Brute-forces the two-character suffix whose SHA-256 appended to [base] equals [targetHex].
// The search space is 62×62 = 3 844 iterations so this completes instantly.
String? _solvePow(String base, String targetHex) {
  if (targetHex.length != 64) return null;
  Uint8List target;
  try {
    target = Uint8List.fromList([
      for (var i = 0; i < 64; i += 2) int.parse(targetHex.substring(i, i + 2), radix: 16),
    ]);
  } catch (_) {
    return null;
  }

  const alphabet = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
  final digest = SHA256Digest();
  final baseBytes = Uint8List.fromList(utf8.encode(base));
  final buf = Uint8List(baseBytes.length + 2)..setRange(0, baseBytes.length, baseBytes);

  for (var i = 0; i < alphabet.length; i++) {
    buf[baseBytes.length] = alphabet.codeUnitAt(i);
    for (var j = 0; j < alphabet.length; j++) {
      buf[baseBytes.length + 1] = alphabet.codeUnitAt(j);
      final sum = digest.process(buf.sublist(0));
      if (_bytesEqual(sum, target)) return '${alphabet[i]}${alphabet[j]}';
    }
  }
  return null;
}

bool _bytesEqual(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

// Requests the Private Access Token. A 401 or 400 means the client cannot mint one (expected for non-browser
// clients); an empty auth makes Fastly fall back to solvable challenges.
Future<String> _fetchPat(MozillaSend send, String prefixUrl, String token, String origin) async {
  final r = await send(
    'POST',
    Uri.parse('$prefixUrl/pat?token=${Uri.encodeQueryComponent(token)}'),
    _headers(accept: 'text/plain', origin: origin, json: true),
    null,
  );
  if (r.status == 401 || r.status == 400) return '';
  if (r.status != 200) throw MozillaException('PAT request returned HTTP ${r.status}', status: r.status);
  final auth = (_parseJson(r.body)['auth'] as String?) ?? '';
  if (auth.isEmpty) throw const MozillaException('The PAT answer has no auth token');
  return auth;
}

Map<String, dynamic> _parseJson(String text) {
  try {
    final v = jsonDecode(text);
    if (v is Map<String, dynamic>) return v;
  } catch (_) {}
  return const {};
}
