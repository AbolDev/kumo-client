import '../vpn_channel.dart';
import 'mozilla_client.dart';

// The calls to the account server made by a browser engine of the app (Android's system WebView), for a network where the edge in
// front of Mozilla's servers takes the app's own client for a program. Its check of the client is a page that a browser solves by
// itself (a CAPTCHA that a program cannot answer is not asked of a browser here): the page of the account site is opened in the
// engine, and when it is through, the calls are made with `fetch` from that page, from its own origin, with the cookie it earned.
// What is signed or hashed (the password's proof, the session's signature) is still made by the app: the page only carries the
// calls, and the password itself never reaches it.

/// The page of the account site in a browser engine, and the calls made from it.
abstract class MozillaWebHost {
  /// Opens the page and waits until the edge's check is passed. Whether it was ([proxyPort]: the local proxy the engine goes
  /// through, 0 for none).
  Future<bool> open({required int proxyPort});

  /// One call made from the page: the status (0 when the call did not finish) and the body of the answer; null where there is no engine.
  Future<({int status, String body})?> fetch(String method, String url, Map<String, String> headers, String? body);

  /// Closes the page and forgets its cookies.
  Future<void> close();
}

/// The hosts whose calls the page makes (the others, the VPN service and the list of servers, are not behind the check).
const _fetchedHosts = {'api.accounts.firefox.com', 'oauth.accounts.firefox.com'};

// The headers a page may set itself and the account server's own page sends; the others (the program's name, the encoding) are the engine's.
const _pageHeaders = {'content-type', 'authorization', 'accept'};

/// Calls to the account's hosts are made by the page of [host]; the others by [rest].
MozillaSend mozillaWebSend(MozillaWebHost host, MozillaSend rest) {
  return (method, url, headers, body) async {
    if (!_fetchedHosts.contains(url.host)) return rest(method, url, headers, body);
    final kept = {
      for (final e in headers.entries)
        if (_pageHeaders.contains(e.key.toLowerCase())) e.key: e.value,
    };
    final r = await host.fetch(method, url.toString(), kept, body);
    // A call that did not finish in the page: the edge refused it (its answer of 406 carries no permission for a page to read it).
    if (r == null || r.status == 0) throw const MozillaBlockedException();
    return MozillaResponse(r.status, r.body);
  };
}

/// The engine of Android (see MozillaFetchHost.kt).
class AndroidMozillaWebHost implements MozillaWebHost {
  @override
  Future<bool> open({required int proxyPort}) => VpnChannel.mozillaWebOpen(proxyPort);

  @override
  Future<({int status, String body})?> fetch(String method, String url, Map<String, String> headers, String? body) =>
      VpnChannel.mozillaWebFetch(method, url, headers, body);

  @override
  Future<void> close() => VpnChannel.mozillaWebClose();
}
