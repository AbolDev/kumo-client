import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'proxy_config.dart';
import 'sub_formats.dart';

/// Where the config list is downloaded from, in order of preference.
///
/// raw.githubusercontent.com is often slow or blocked in Iran, so the list is
/// published somewhere reachable first and GitHub is only the last resort.
/// Put your own published list (e.g. a domain/IP reachable inside Iran) in
/// [kOwnSources]; it is tried before everything else.
const kOwnSources = <String>[];

const kMirrorSources = <String>[
  'https://cdn.jsdelivr.net/gh/barry-far/V2ray-Config@main/All_Configs_Sub.txt',
  'https://gcore.jsdelivr.net/gh/barry-far/V2ray-Config@main/All_Configs_Sub.txt',
  'https://fastly.jsdelivr.net/gh/barry-far/V2ray-Config@main/All_Configs_Sub.txt',
  'https://raw.githubusercontent.com/barry-far/V2ray-config/main/All_Configs_Sub.txt',
];

class FetchResult {
  FetchResult(this.links, this.source);
  final List<String> links;
  final String source;
}

class AllSourcesFailed implements Exception {
  AllSourcesFailed(this.errors);
  final List<String> errors;
  @override
  String toString() => 'هیچ‌کدام از منابع در دسترس نبود';
}

/// A downloaded subscription: its body and the name its provider gave it, if any.
class Fetched {
  Fetched(this.body, this.title, [this.info, this.meta = const ProviderMeta()]);
  final String body;
  final String? title;
  final SubInfo? info;

  /// The other things the provider says in the headers (update interval, routing rules, links).
  final ProviderMeta meta;

  /// Builds the result from the raw response headers (also used for downloads the
  /// background job made).
  factory Fetched.fromHeaders(String body, String? profileTitle,
          String? disposition, String? userinfo,
          {ProviderMeta meta = const ProviderMeta()}) =>
      Fetched(body, subscriptionTitle(profileTitle, disposition, body),
          SubInfo.parse(userinfo), meta);
}

/// What a provider adds to a subscription in the response headers besides the servers.
class ProviderMeta {
  const ProviderMeta(
      {this.intervalHours,
      this.routing,
      this.routingEnabled = true,
      this.supportUrl,
      this.webPage,
      this.announce});

  /// profile-update-interval: how many hours between two downloads.
  final int? intervalHours;

  /// The routing rules the provider sends (outing), as the text of the header.
  final String? routing;

  /// outing-enable: false when the provider says its rules should not be applied.
  final bool routingEnabled;
  final String? supportUrl;
  final String? webPage;
  final String? announce;

  /// Reads the headers (a function that gives the value of one header, or null).
  factory ProviderMeta.fromHeaders(String? Function(String name) header) {
    final interval = double.tryParse((header('profile-update-interval') ?? '').trim());
    String? text(String name) {
      final v = header(name)?.trim();
      return v == null || v.isEmpty ? null : v;
    }

    String? decoded(String name) {
      final v = text(name);
      if (v == null) return null;
      if (v.toLowerCase().startsWith('base64:')) {
        try {
          return utf8.decode(base64.decode(base64.normalize(v.substring(7))));
        } catch (_) {}
      }
      return v;
    }

    return ProviderMeta(
      intervalHours: interval != null && interval >= 1 ? interval.round() : null,
      routing: text('routing') ?? text('happ-routing'),
      routingEnabled: (header('routing-enable') ?? 'true').trim().toLowerCase() != 'false',
      supportUrl: text('support-url'),
      webPage: text('profile-web-page-url'),
      announce: decoded('announce'),
    );
  }
}

/// The end of a subscription in seconds, as a provider gave it: some send milliseconds, and some a number past the end of the
/// calendar (for "never"), which no date can be made of.
int expirySeconds(int v) => (v > 100000000000 ? v ~/ 1000 : v).clamp(0, 253402300799);

/// Data volume and expiry that a provider reports in the `subscription-userinfo` header.
/// A missing or zero [total] / [expire] means unlimited.
class SubInfo {
  const SubInfo(
      {this.used = 0, this.total = 0, this.expire = 0, this.upload = 0, this.download = 0});

  /// Upload and download as the provider counts them; [used] is their sum.
  final int upload;
  final int download;
  final int used;
  final int total;

  /// Unix time in seconds, 0 = never.
  final int expire;

  bool get unlimitedData => total <= 0;
  bool get unlimitedTime => expire <= 0;

  static SubInfo? parse(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final values = <String, int>{};
    for (final part in raw.split(';')) {
      final kv = part.split('=');
      if (kv.length != 2) continue;
      final n = num.tryParse(kv[1].trim());
      if (n != null && n.isFinite) values[kv[0].trim().toLowerCase()] = n.toInt();
    }
    if (values.isEmpty) return null;
    return SubInfo(
      used: (values['upload'] ?? 0) + (values['download'] ?? 0),
      total: values['total'] ?? 0,
      expire: expirySeconds(values['expire'] ?? 0),
      upload: values['upload'] ?? 0,
      download: values['download'] ?? 0,
    );
  }

  Map<String, int> toJson() => {
        'used': used,
        'total': total,
        'expire': expire,
        'upload': upload,
        'download': download,
      };

  static SubInfo? fromJson(Object? j) => j is Map
      ? SubInfo(
          used: (j['used'] as num?)?.toInt() ?? 0,
          total: (j['total'] as num?)?.toInt() ?? 0,
          expire: expirySeconds((j['expire'] as num?)?.toInt() ?? 0),
          upload: (j['upload'] as num?)?.toInt() ?? 0,
          download: (j['download'] as num?)?.toInt() ?? 0)
      : null;
}

String? _decodeTitle(String raw) {
  var v = raw.trim();
  if (v.isEmpty) return null;
  try {
    if (v.startsWith('base64:')) {
      v = utf8.decode(base64.decode(base64.normalize(v.substring(7))));
    } else if (v.contains('%')) {
      v = Uri.decodeComponent(v);
    }
  } catch (_) {
    return null;
  }
  v = v.trim();
  return v.isEmpty ? null : v;
}

/// The subscription's own name: the profile-title header, the file name of the download,
/// or a `#profile-title:` line in the body.
String? subscriptionTitle(
    String? profileTitle, String? disposition, String body) {
  final title = profileTitle;
  if (title != null) {
    final t = _decodeTitle(title);
    if (t != null) return t;
  }
  if (disposition != null) {
    final m =
        RegExp("filename\\*?=(?:UTF-8'')?\"?([^\";]+)\"?", caseSensitive: false)
            .firstMatch(disposition);
    if (m != null) {
      var name = m.group(1)!;
      try {
        name = Uri.decodeComponent(name);
      } catch (_) {}
      name =
          name.replaceFirst(RegExp(r'\.(txt|yaml|yml|json|conf)$'), '').trim();
      if (name.isNotEmpty) return name;
    }
  }
  final line = RegExp(r'^#\s*profile-title:\s*(.+)$', multiLine: true)
      .firstMatch(body.length > 2000 ? body.substring(0, 2000) : body);
  return line == null ? null : _decodeTitle(line.group(1)!);
}

/// Downloads a subscription body. Throws on timeout / bad status.
Future<String> fetchText(String url,
        {Duration timeout = const Duration(seconds: 15)}) async =>
    (await fetchSubscription(url, timeout: timeout)).body;

/// Clients a provider may tailor its answer to; the next one is tried when a response
/// holds no servers.
const _clients = ['Mozilla/5.0', 'v2rayN/7.0', 'clash.meta', 'sing-box'];

/// Request headers that the user may not set: the connection and the length are the client's own,
/// and the others would change what the request is.
const _blockedHeaders = {
  'host', 'content-length', 'connection', 'transfer-encoding', 'upgrade', 'te', 'trailer',
  'expect', 'keep-alive', 'proxy-authorization', 'proxy-connection', 'accept-encoding',
};
final _headerName = RegExp(r"^[A-Za-z0-9!#$%&'*+.^_`|~-]{1,40}$");
const maxSubHeaders = 10;

/// A User-Agent the user typed, cleaned: one line, at most 200 characters; null when empty.
String? cleanUserAgent(String? raw) {
  final s = (raw ?? '').replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ').trim();
  if (s.isEmpty) return null;
  return s.length > 200 ? s.substring(0, 200) : s;
}

/// The headers of one subscription as typed, one "Name: value" per line. Lines that are empty are
/// skipped. Throws a [FormatException] naming the first line that cannot be a header (a bad name, a
/// name the client sets itself, a value with control characters or over 500 characters, or more than
/// [maxSubHeaders] headers).
Map<String, String> parseHeaderLines(String text) {
  final out = <String, String>{};
  for (final raw in text.split(RegExp(r'\r?\n'))) {
    final line = raw.trim();
    if (line.isEmpty) continue;
    final i = line.indexOf(':');
    if (i <= 0) throw FormatException('Not "Name: value"', line);
    final name = line.substring(0, i).trim();
    final value = line.substring(i + 1).trim();
    if (!_headerName.hasMatch(name) || _blockedHeaders.contains(name.toLowerCase()) || name.toLowerCase().startsWith('proxy-')) {
      throw FormatException('This header cannot be set', name);
    }
    if (value.isEmpty || value.length > 500 || RegExp(r'[\x00-\x1f\x7f]').hasMatch(value)) {
      throw FormatException('Bad value', name);
    }
    out[name] = value;
    if (out.length > maxSubHeaders) throw const FormatException('Too many headers');
  }
  return out;
}

/// [parseHeaderLines] turned back into text.
String headerLines(Map<String, String> headers) =>
    headers.entries.map((e) => '${e.key}: ${e.value}').join('\n');

/// The headers read from saved data, with anything that does not pass dropped.
Map<String, String> cleanSavedHeaders(Object? raw) {
  if (raw is! Map) return const {};
  try {
    return parseHeaderLines(
        raw.entries.where((e) => e.key is String && e.value is String).map((e) => '${e.key}: ${e.value}').join('\n'));
  } on FormatException {
    return const {};
  }
}

/// [userAgent] and [headers] are the subscription's own (set by the user). A User-Agent given
/// replaces the list of clients that is tried one after the other. The headers go only to the
/// subscription's own host, never to another address an answer points to.
Future<Fetched> fetchSubscription(String url,
    {Duration timeout = const Duration(seconds: 15),
    bool allowInsecure = false,
    bool lookupName = false,
    String? userAgent,
    Map<String, String> headers = const {}}) async {
  Fetched? first;
  Object? error;
  // Without a name from the provider's headers, the information page may have one. This is
  // only asked when a subscription is added.
  Future<Fetched> named(Fetched f) async {
    if (f.title != null || !lookupName) return f;
    final title = await _fetchPageTitle(url, allowInsecure);
    return title == null ? f : Fetched(f.body, title, f.info, f.meta);
  }

  final custom = cleanUserAgent(userAgent);
  final agents = custom == null ? _clients : [custom];
  for (final agent in agents) {
    try {
      final f = await _fetchOnce(url, agent, timeout, allowInsecure, headers);
      first ??= f;
      if (extractSubscriptionLinks(f.body).isNotEmpty) return named(f);
      final merged = await _followUrlList(f, timeout, allowInsecure);
      if (merged != null) return named(merged);
    } catch (e) {
      error ??= e;
      if (first == null && agent == agents.first && e is TimeoutException) {
        break;
      }
    }
  }
  if (first != null) return named(first);
  throw error ?? HttpException('No answer', uri: Uri.parse(url));
}

/// Some providers answer with a list of other subscription addresses, one per line. They are
/// downloaded (up to ten) and their bodies joined. Null when [f] is not such a list or nothing
/// came back.
Future<Fetched?> _followUrlList(Fetched f, Duration timeout, bool allowInsecure) async {
  final lines = f.body
      .split(RegExp(r'[\r\n]+'))
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty && !l.startsWith('#'))
      .toList();
  if (lines.isEmpty || lines.length > 10) return null;
  if (!lines.every((l) => (l.startsWith('http://') || l.startsWith('https://')) && isPublicUrl(l))) {
    return null;
  }
  final bodies = <String>[];
  for (final url in lines) {
    try {
      final part = await _fetchOnce(url, _clients.first, timeout, allowInsecure);
      if (extractSubscriptionLinks(part.body).isNotEmpty) bodies.add(part.body);
    } catch (_) {}
  }
  return bodies.isEmpty ? null : Fetched(bodies.join('\n'), f.title, f.info, f.meta);
}

/// The name of the subscription's owner from the information page that 3x-ui panels show to a
/// browser: the subscription title when set, else the user name(s) (the client's email field).
/// Null when the page is not one of those.
String? pageSubscriptionTitle(String html) {
  final m = RegExp(r'__SUB_PAGE_DATA__\s*=\s*(\{.*?\})\s*;?\s*</script>', dotAll: true)
      .firstMatch(html);
  if (m == null) return null;
  try {
    final j = jsonDecode(m.group(1)!);
    if (j is! Map) return null;
    final title = '${j['subTitle'] ?? ''}'.trim();
    if (title.isNotEmpty) return title;
    final names = <String>[];
    final emails = j['emails'];
    if (emails is List) {
      for (final e in emails) {
        final n = '$e'.trim();
        if (n.isNotEmpty && !names.contains(n)) names.add(n);
      }
    }
    return names.isEmpty ? null : names.join(', ');
  } catch (_) {
    return null;
  }
}

/// Asks the subscription address the way a browser does, to read [pageSubscriptionTitle].
Future<String?> _fetchPageTitle(String url, bool allowInsecure) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 6);
  if (allowInsecure) client.badCertificateCallback = (_, __, ___) => true;
  try {
    final req = await client.getUrl(Uri.parse(url)).timeout(const Duration(seconds: 8));
    req.headers
      ..set(HttpHeaders.userAgentHeader, 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) Chrome/120 Safari/537.36')
      ..set(HttpHeaders.acceptHeader, 'text/html,application/xhtml+xml');
    final res = await req.close().timeout(const Duration(seconds: 8));
    if (res.statusCode != 200) return null;
    final type = res.headers.contentType?.mimeType ?? '';
    if (type != 'text/html') return null;
    final html = await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 10));
    return pageSubscriptionTitle(html);
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}

/// The most a subscription answer may hold; a list of thousands of servers is a few megabytes.
const _maxBody = 20 * 1024 * 1024;

/// Reads the body as text, giving up on one that is far bigger than any list.
Future<String> _readCapped(HttpClientResponse res, Duration timeout) async {
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in res.timeout(timeout)) {
    bytes.add(chunk);
    if (bytes.length > _maxBody) throw HttpException('The answer is too large');
  }
  return utf8.decode(bytes.takeBytes(), allowMalformed: true);
}

/// Whether [url] points somewhere on the internet: not at this computer or the local network
/// (a provider's answer must not make the app ask for addresses there).
bool isPublicUrl(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || uri.host.isEmpty) return false;
  final host = uri.host.toLowerCase();
  if (host == 'localhost' || host.endsWith('.local') || host.endsWith('.internal')) return false;
  final ip = InternetAddress.tryParse(host);
  if (ip == null) return true;
  if (ip.isLoopback || ip.isLinkLocal || ip.isMulticast) return false;
  if (ip.type == InternetAddressType.IPv4) {
    final b = ip.rawAddress;
    if (b[0] == 0 || b[0] == 10) return false;
    if (b[0] == 172 && b[1] >= 16 && b[1] <= 31) return false;
    if (b[0] == 192 && b[1] == 168) return false;
    if (b[0] == 100 && b[1] >= 64 && b[1] <= 127) return false;
  } else if ((ip.rawAddress[0] & 0xFE) == 0xFC) {
    return false; // unique local addresses
  }
  return true;
}

Future<Fetched> _fetchOnce(
    String url, String agent, Duration timeout, bool allowInsecure,
    [Map<String, String> headers = const {}]) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  if (allowInsecure) client.badCertificateCallback = (_, __, ___) => true;
  try {
    // Redirects are followed here, not by the client, so that an address that started as https
    // is never sent on to an unencrypted one (the answer could then be changed on the way).
    final first = Uri.parse(url);
    var uri = first;
    late HttpClientResponse res;
    for (var hop = 0;; hop++) {
      final req = await client.getUrl(uri).timeout(timeout);
      req.followRedirects = false;
      req.headers
        ..set(HttpHeaders.userAgentHeader, agent)
        ..set(HttpHeaders.acceptHeader, 'application/json, text/plain, */*');
      // The user's headers (a key, a token) only go to the host the subscription is on.
      if (uri.host == first.host) {
        for (final h in headers.entries) {
          req.headers.set(h.key, h.value);
        }
      }
      res = await req.close().timeout(timeout);
      if (!res.isRedirect) break;
      final location = res.headers.value(HttpHeaders.locationHeader);
      await res.drain<void>().timeout(timeout);
      if (location == null || hop >= 5) throw HttpException('Too many redirects', uri: first);
      final next = uri.resolve(location);
      if (first.scheme == 'https' && next.scheme != 'https') {
        throw HttpException('Redirected from https to an unencrypted address', uri: first);
      }
      uri = next;
    }
    if (res.statusCode != 200) throw HttpException('HTTP ${res.statusCode}', uri: first);
    final body = await _readCapped(res, timeout * 2);
    return Fetched.fromHeaders(
        body,
        res.headers.value('profile-title'),
        res.headers.value('content-disposition'),
        res.headers.value('subscription-userinfo'),
        meta: ProviderMeta.fromHeaders((name) => res.headers.value(name)));
  } finally {
    client.close(force: true);
  }
}

/// Tries each source in turn and returns the first one that has configs.
Future<FetchResult> fetchFromSources({List<String>? sources}) async {
  final errors = <String>[];
  for (final url in sources ?? [...kOwnSources, ...kMirrorSources]) {
    try {
      final links = extractLinks(await fetchText(url));
      if (links.isNotEmpty) return FetchResult(links, url);
      errors.add('$url: empty');
    } catch (e) {
      errors.add('$url: $e');
    }
  }
  throw AllSourcesFailed(errors);
}
