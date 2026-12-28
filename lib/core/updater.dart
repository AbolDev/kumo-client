import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:pointycastle/export.dart' show SHA256Digest;

import 'vpn_channel.dart';

/// The GitHub repository whose releases are checked for a newer version.
const updateRepo = 'AbolDev/kumo-client';

class UpdateInfo {
  const UpdateInfo(this.version, this.url, this.newer, this.assets,
      {this.notes = '',
      this.sizes = const {},
      this.digests = const {},
      this.history = const [],
      this.tag = ''});

  /// The tag of the release as GitHub has it ("v1.12.2").
  final String tag;

  /// File name -> SHA-256 (lower-case hex) GitHub computed for the file when it was uploaded.
  final Map<String, String> digests;

  /// The notes of every release newer than the installed one, newest first.
  final List<({String version, String notes})> history;

  /// The text of the release (Markdown) and the size in bytes of each attached file.
  final String notes;
  final Map<String, int> sizes;

  /// Latest stable release, without a leading "v".
  final String version;

  /// The release page.
  final String url;
  final bool newer;

  /// File name -> download link of the files attached to the release.
  final Map<String, String> assets;
}

List<int> _parts(String v) => [
      for (final p in v.split('+').first.split('-').first.split('.'))
        int.tryParse(p.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0
    ];

/// True when version [a] is newer than [b] (1.2.10 > 1.2.9).
bool isNewer(String a, String b) {
  final x = _parts(a), y = _parts(b);
  for (var i = 0; i < 3; i++) {
    final p = i < x.length ? x[i] : 0, q = i < y.length ? y[i] : 0;
    if (p != q) return p > q;
  }
  // Same numbers: the release is newer than a test version of it ("1.9.0" over "1.9.0-beta"), and of
  // two test versions the one with the greater suffix is ("beta.10" over "beta.9", "rc.1" over "beta.9").
  final pa = _suffix(a), pb = _suffix(b);
  if (pa == null || pb == null) return pa == null && pb != null;
  for (var i = 0; i < pa.length || i < pb.length; i++) {
    if (i >= pa.length) return false; // fewer parts is the lower one
    if (i >= pb.length) return true;
    final x = int.tryParse(pa[i]), y = int.tryParse(pb[i]);
    if (x != null && y != null) {
      if (x != y) return x > y;
    } else if (x != null || y != null) {
      // a number is lower than a word
      return x == null;
    } else if (pa[i] != pb[i]) {
      return pa[i].compareTo(pb[i]) > 0;
    }
  }
  return false;
}

/// The parts after the "-" of a test version ("1.12.0-beta.10+42" -> [beta, 10]); null for a release.
List<String>? _suffix(String v) {
  final core = v.split('+').first;
  final dash = core.indexOf('-');
  return dash < 0 ? null : core.substring(dash + 1).split('.');
}

/// The commit this build was made from (set by the build: `--dart-define=KUMO_COMMIT=<sha>`).
/// Empty for a build made by hand.
const buildCommit = String.fromEnvironment('KUMO_COMMIT');

/// The commit a release tag points to, or null when it cannot be found.
Future<String?> _tagCommit(HttpClient client, String tag) async {
  Future<Map<String, dynamic>?> get(String path) async {
    final req = await client
        .getUrl(Uri.parse('https://api.github.com/repos/$updateRepo/$path'))
        .timeout(const Duration(seconds: 12));
    req.headers
      ..set('Accept', 'application/vnd.github+json')
      ..set('User-Agent', 'Kumo');
    final res = await req.close().timeout(const Duration(seconds: 12));
    final body = await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 20));
    if (res.statusCode != 200) return null;
    final j = jsonDecode(body);
    return j is Map<String, dynamic> ? j : null;
  }

  var obj = (await get('git/ref/tags/$tag'))?['object'];
  // An annotated tag points to a tag object, which points to the commit.
  if (obj is Map && obj['type'] == 'tag') {
    obj = (await get('git/tags/${obj['sha']}'))?['object'];
  }
  return obj is Map && obj['sha'] is String ? obj['sha'] as String : null;
}

/// Whether test versions are offered too. Only set for a single check the user confirmed.
bool includePrerelease = false;

/// The file that keeps the answer of the last check of stable releases, for the next start of the app.
const _cacheFile = 'update_check.json';

/// How long a kept answer is trusted at a start: a release older than that is surely seen by a fresh check.
const _cacheAge = Duration(days: 3);

/// The answer of the last check of stable releases, when it is recent, read for [current]: shown at a start at
/// once instead of after a check over the network. Null when there is none, it is old, or it cannot be read.
Future<UpdateInfo?> cachedUpdate(String current) async {
  try {
    final text = await VpnChannel.readFile(_cacheFile);
    if (text == null) return null;
    final j = jsonDecode(text);
    if (j is! Map || j['at'] is! int || j['body'] is! String) return null;
    final at = DateTime.fromMillisecondsSinceEpoch(j['at'] as int);
    if (DateTime.now().difference(at) > _cacheAge) return null;
    return releaseInfo(j['body'] as String, current, prerelease: false);
  } catch (_) {
    return null;
  }
}

/// Asks GitHub for the latest stable release, or the newest release of any kind when
/// [includePrerelease] is on. Throws when it cannot be reached or there is none.
Future<UpdateInfo> checkForUpdate(String current) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final req = await client
        .getUrl(Uri.parse('https://api.github.com/repos/$updateRepo/releases?per_page=20'))
        .timeout(const Duration(seconds: 12));
    req.headers
      ..set('Accept', 'application/vnd.github+json')
      ..set('User-Agent', 'Kumo');
    final res = await req.close().timeout(const Duration(seconds: 12));
    final body = await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 30));
    if (res.statusCode != 200) throw HttpException('HTTP ${res.statusCode}');
    final prerelease = includePrerelease;
    final info = releaseInfo(body, current, prerelease: prerelease);
    // The answer about stable releases is kept for the next start (a check that counts test versions is not).
    if (!prerelease) {
      try {
        await VpnChannel.writeFile(_cacheFile, jsonEncode({'at': DateTime.now().millisecondsSinceEpoch, 'body': body}));
      } catch (_) {}
    }
    // The same version number, but the release was rebuilt from other code (the tag was moved):
    // this build knows its commit, so it can tell.
    if (!info.newer && !isNewer(current, info.version) && buildCommit.isNotEmpty) {
      try {
        final sha = await _tagCommit(client, info.tag);
        if (sha != null && sha.toLowerCase() != buildCommit.toLowerCase()) {
          return UpdateInfo(info.version, info.url, true, info.assets,
              notes: info.notes, sizes: info.sizes, digests: info.digests, history: info.history, tag: info.tag);
        }
      } catch (_) {}
    }
    return info;
  } finally {
    client.close(force: true);
  }
}

/// The release to offer in GitHub's list of releases ([body]) for the installed version [current]: the highest
/// published one (test versions too with [prerelease]). Throws when there is none.
UpdateInfo releaseInfo(String body, String current, {required bool prerelease}) {
  final decoded = jsonDecode(body);
  Map<String, dynamic>? picked;
  final published = <Map<String, dynamic>>[];
  String nameOf(Map<String, dynamic> r) =>
      '${r['tag_name'] ?? ''}'.replaceFirst(RegExp(r'^[vV]'), '');
  if (decoded is List) {
    // The release with the highest version among the published ones; test versions only
    // when asked for.
    for (final r in decoded) {
      if (r is! Map<String, dynamic> || r['draft'] == true) continue;
      if (r['prerelease'] == true && !prerelease) continue;
      final tag = nameOf(r);
      if (tag.isEmpty) continue;
      published.add(r);
      if (picked == null || isNewer(tag, nameOf(picked))) picked = r;
    }
  }
  if (picked == null) throw const FormatException('no release');
  // Every release between this one and the newest, newest first, to show what was missed.
  final history = <({String version, String notes})>[
    for (final r in published)
      if (isNewer(nameOf(r), current)) (version: nameOf(r), notes: '${r['body'] ?? ''}'),
  ]..sort((a, b) => isNewer(a.version, b.version) ? -1 : 1);
  final j = picked;
  final tag = '${j['tag_name'] ?? ''}'.replaceFirst(RegExp(r'^[vV]'), '');
  if (tag.isEmpty) throw const FormatException('no version');
  final assets = <String, String>{
    for (final a in (j['assets'] as List? ?? const []))
      if (a is Map && a['name'] is String && a['browser_download_url'] is String)
        a['name'] as String: a['browser_download_url'] as String,
  };
  final sizes = <String, int>{
    for (final a in (j['assets'] as List? ?? const []))
      if (a is Map && a['name'] is String && a['size'] is int)
        a['name'] as String: a['size'] as int,
  };
  final digests = <String, String>{
    for (final a in (j['assets'] as List? ?? const []))
      if (a is Map && a['name'] is String && '${a['digest']}'.startsWith('sha256:'))
        a['name'] as String: '${a['digest']}'.substring(7).toLowerCase(),
  };
  return UpdateInfo(
      tag,
      '${j['html_url'] ?? 'https://github.com/$updateRepo/releases'}',
      isNewer(tag, current),
      assets,
      notes: '${j['body'] ?? ''}',
      sizes: sizes,
      digests: digests,
      history: history,
      tag: '${j['tag_name']}');
}

/// The file of [info] made for this device: its own CPU type first, then the universal one.
/// Null when the release has nothing that fits (the release page is opened instead).
Future<({String name, String url})?> pickAsset(UpdateInfo info) async {
  Iterable<String> wanted;
  if (Platform.isWindows) {
    final env = Platform.environment;
    final arm = '${env['PROCESSOR_ARCHITEW6432']}${env['PROCESSOR_ARCHITECTURE']}'
        .toUpperCase()
        .contains('ARM64');
    wanted = [if (arm) 'kumo-windows-arm64-setup.exe', 'kumo-windows-x64-setup.exe'];
  } else if (Platform.isLinux || Platform.isMacOS) {
    // The Linux and macOS builds are not installed by the app: the release page is opened.
    return null;
  } else {
    final abis = await VpnChannel.abis();
    wanted = [
      for (final abi in abis) 'kumo-android-$abi.apk',
      'kumo-android-universal.apk',
    ];
  }
  for (final name in wanted) {
    final url = info.assets[name];
    if (url != null) return (name: name, url: url);
  }
  return null;
}

/// The SHA-256 of a file as lower-case hex, worked out in another isolate (an installer is tens
/// of megabytes).
Future<String> fileSha256(String path) => Isolate.run(() async {
      final digest = SHA256Digest();
      await for (final chunk in File(path).openRead()) {
        digest.update(Uint8List.fromList(chunk), 0, chunk.length);
      }
      final out = Uint8List(digest.digestSize);
      digest.doFinal(out, 0);
      return [for (final b in out) b.toRadixString(16).padLeft(2, '0')].join();
    });

/// Lets the user stop a running download.
class DownloadCancel {
  bool cancelled = false;
  HttpClient? _client;

  void cancel() {
    cancelled = true;
    _client?.close(force: true);
  }
}

/// Downloads [url] into the app's folder, reporting the bytes received and the total (-1 when
/// unknown). Returns the path. When [cancel] is used the partial file is removed and a
/// [HttpException] is thrown. With [size] and [sha256] (what the release says the file is) a file
/// that does not match is removed and an [HttpException] is thrown: it is run next.
Future<String> downloadUpdate(String url, String name,
    void Function(int received, int total) progress,
    {DownloadCancel? cancel, int? size, String? sha256}) async {
  final dir = Directory('${await VpnChannel.dataDir()}${Platform.pathSeparator}updates');
  if (await dir.exists()) await dir.delete(recursive: true);
  await dir.create(recursive: true);
  final file = File('${dir.path}${Platform.pathSeparator}$name');
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  cancel?._client = client;
  try {
    if (cancel?.cancelled ?? false) throw const HttpException('cancelled');
    final req = await client.getUrl(Uri.parse(url)).timeout(const Duration(seconds: 30));
    req.headers.set('User-Agent', 'Kumo');
    final res = await req.close().timeout(const Duration(seconds: 30));
    if (res.statusCode != 200) throw HttpException('HTTP ${res.statusCode}');
    final total = res.contentLength;
    var got = 0;
    final sink = file.openWrite();
    try {
      // (A download that stands still is given up, instead of staying on the screen for ever.)
      await for (final chunk in res.timeout(const Duration(seconds: 60))) {
        sink.add(chunk);
        got += chunk.length;
        progress(got, total);
      }
    } finally {
      await sink.close();
    }
    if (cancel?.cancelled ?? false) throw const HttpException('cancelled');
    if (size != null && await file.length() != size) {
      throw const HttpException('the file is not the size the release says');
    }
    if (sha256 != null && await fileSha256(file.path) != sha256.toLowerCase()) {
      throw const HttpException('the file does not match its checksum');
    }
    return file.path;
  } catch (_) {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
    rethrow;
  } finally {
    client.close(force: true);
  }
}