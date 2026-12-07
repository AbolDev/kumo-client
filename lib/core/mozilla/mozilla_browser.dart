import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'mozilla_client.dart';
import 'mozilla_crypto.dart' show sha256Of;

// The sign-in on Mozilla's own page, in a browser engine of the app: the page shows what the account server asks of a browser
// (its check of the client, the CAPTCHA, the code e-mailed), the user answers it, and the page ends in a redirect that carries an
// authorization code. This is the "authorization code with PKCE" flow of RFC 6749 and RFC 7636, which the account server demands of
// a public client (a client with no secret, such as this one: PKCE with S256 is required, and the redirect address must be one of
// the client's registered addresses, compared as a whole). The app takes the code, gives it with the verifier at /oauth/token
// and gets the same tokens that a sign-in with the password gives. Nothing of the page is read except that redirect.

/// The page that starts an authorization.
const mozillaAuthorizeUrl = 'https://accounts.firefox.com/authorization';

/// A redirect address of the kind other clients of the account server use: a page of the account server itself. It is NOT registered
/// for this client (the server answers Incorrect redirect_uri, seen on a phone), so it is only the second way, kept for when the first
/// is refused; the engine of the app stops at it and reads the code.
const mozillaSuccessRedirect = 'https://accounts.firefox.com/oauth/success/$mozillaClientId';

/// The address that the client of Firefox is registered with (the first of its list in the server's own configuration): the page hands
/// the code over by a message of the web channel, as it does to the browser, which the engine of the app listens for.
const mozillaWebChannelRedirect = 'urn:ietf:wg:oauth:2.0:oob:oauth-redirect-webchannel';

/// How the page returns the code.
enum MozillaBrowserMode {
  /// A redirect to [mozillaSuccessRedirect] (not registered for this client as far as seen: the second way).
  redirect,

  /// A message of the web channel (redirect address [mozillaWebChannelRedirect]): the first way.
  webChannel,
}

/// Why a browser sign-in gave no code.
enum MozillaBrowserFailure {
  /// The page ended with an error (the user said no, or the server refused the request, for instance an address that is not
  /// registered for the client).
  refused,

  /// What came back is not the answer to this request (another state), or holds no code.
  unusable,
}

class MozillaBrowserException extends MozillaException {
  const MozillaBrowserException(this.failure, super.message);
  final MozillaBrowserFailure failure;
}

/// One browser sign-in: the secrets it needs (verifier, state) and the address of the page it starts at.
class MozillaBrowserFlow {
  MozillaBrowserFlow._(this.mode, this.verifier, this.state);

  /// A new flow with fresh random values (from the system's secure source unless [random] is given).
  factory MozillaBrowserFlow.start({MozillaBrowserMode mode = MozillaBrowserMode.webChannel, Random? random}) {
    final r = random ?? Random.secure();
    Uint8List bytes(int n) => Uint8List.fromList([for (var i = 0; i < n; i++) r.nextInt(256)]);
    return MozillaBrowserFlow._(mode, _b64url(bytes(32)), _b64url(bytes(16)));
  }

  final MozillaBrowserMode mode;

  /// The secret that proves that the code is asked for by whoever asked for the authorization (43 characters).
  final String verifier;

  /// The value that must come back with the code, so that an answer of another request is not taken.
  final String state;

  /// The verifier's SHA-256 hash, written in base64url without padding (43 characters): what the server is given first.
  String get challenge => challengeOf(verifier);

  static String challengeOf(String verifier) => _b64url(sha256Of(Uint8List.fromList(utf8.encode(verifier))));

  /// The redirect address the request names, or null when it names none: the page's own check of the query takes only an address
  /// of the kind of a web page (it refuses the web channel's `urn:` one, seen on a phone as Invalid Query Parameters), and the
  /// browser itself sends none, so the server falls back to the first address the client is registered with, which is that one.
  String? get redirectUri => mode == MozillaBrowserMode.redirect ? mozillaSuccessRedirect : null;

  /// The page to open.
  Uri get authorizeUri => Uri.parse(mozillaAuthorizeUrl).replace(queryParameters: {
        'client_id': mozillaClientId,
        'scope': mozillaScope,
        'state': state,
        'response_type': 'code',
        'access_type': 'offline',
        'code_challenge': challenge,
        'code_challenge_method': 'S256',
        if (redirectUri != null) 'redirect_uri': redirectUri!,
        // The page treats a flow with no service as the sign-in of Sync (and asks for keys); this one is the VPN's.
        'service': 'vpn',
        if (mode == MozillaBrowserMode.webChannel) 'context': 'oauth_webchannel_v1',
        'action': 'email',
      });

  static final _codeShape = RegExp(r'^[0-9a-fA-F]{16,256}$');

  /// The code in what the page came back with: a redirect address with `code` and `state` in its query, or the data of the
  /// web channel's message (a JSON object with `code` and `state`). Throws [MozillaBrowserException] when it is not the code of this flow.
  String codeOf(String returned) {
    final text = returned.trim();
    String? code, state, error;
    if (text.startsWith('{')) {
      Object? j;
      try {
        j = jsonDecode(text);
      } catch (_) {
        j = null;
      }
      if (j is! Map) throw const MozillaBrowserException(MozillaBrowserFailure.unusable, 'The answer of the page cannot be read');
      code = j['code']?.toString();
      state = j['state']?.toString();
      error = j['error']?.toString();
    } else {
      final uri = Uri.tryParse(text);
      if (uri == null) throw const MozillaBrowserException(MozillaBrowserFailure.unusable, 'The answer of the page cannot be read');
      if (mode == MozillaBrowserMode.redirect &&
          !(uri.scheme == 'https' && uri.host == 'accounts.firefox.com' && uri.path == Uri.parse(mozillaSuccessRedirect).path)) {
        throw const MozillaBrowserException(MozillaBrowserFailure.unusable, 'The page ended somewhere else');
      }
      code = uri.queryParameters['code'];
      state = uri.queryParameters['state'];
      error = uri.queryParameters['error'];
    }
    if (error != null && error.isNotEmpty) throw MozillaBrowserException(MozillaBrowserFailure.refused, 'The page ended with an error: $error');
    if (state != this.state) throw const MozillaBrowserException(MozillaBrowserFailure.unusable, 'The state does not match');
    if (code == null || !_codeShape.hasMatch(code)) {
      throw const MozillaBrowserException(MozillaBrowserFailure.unusable, 'The answer has no code');
    }
    return code;
  }
}

String _b64url(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');
