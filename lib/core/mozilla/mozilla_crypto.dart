import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

// The key stretching and request signing of a Mozilla (Firefox) account, as its public protocol describes them: the password
// is stretched with PBKDF2 and HKDF into the proof the server checks (authPW), and every call that follows a sign-in is signed
// with Hawk, with a key derived from the session token.

const _picl = 'identity.mozilla.com/picl/v1/';

Uint8List _bytes(String s) => Uint8List.fromList(utf8.encode(s));

String hexOf(List<int> bytes) => [for (final b in bytes) b.toRadixString(16).padLeft(2, '0')].join();

Uint8List bytesOfHex(String hex) {
  if (hex.length.isOdd || !RegExp(r'^[0-9a-fA-F]*$').hasMatch(hex)) throw const FormatException('not hex');
  return Uint8List.fromList([for (var i = 0; i < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)]);
}

Uint8List pbkdf2Sha256(Uint8List password, Uint8List salt, int rounds, int length) {
  final derive = PBKDF2KeyDerivator(HMac(SHA256Digest(), 64))..init(Pbkdf2Parameters(salt, rounds, length));
  return derive.process(password);
}

Uint8List hkdfSha256(Uint8List key, Uint8List? salt, Uint8List info, int length) {
  final derive = HKDFKeyDerivator(SHA256Digest())..init(HkdfParameters(key, length, salt, info));
  final out = Uint8List(length);
  derive.deriveKey(null, 0, out, 0);
  return out;
}

Uint8List hmacSha256(Uint8List key, Uint8List data) {
  final mac = HMac(SHA256Digest(), 64)..init(KeyParameter(key));
  return mac.process(data);
}

Uint8List sha256Of(Uint8List data) => SHA256Digest().process(data);

/// The proof of the password that is sent instead of the password (32 bytes).
Uint8List mozillaAuthPw(String email, String password) {
  final stretched = pbkdf2Sha256(_bytes(password), _bytes('${_picl}quickStretch:$email'), 1000, 32);
  return hkdfSha256(stretched, Uint8List.fromList([0]), _bytes('${_picl}authPW'), 32);
}

/// The Hawk id and key of a token (hex), for what the token is used for (`sessionToken`).
({String id, Uint8List key}) mozillaHawkCredentials(String tokenHex, String purpose) {
  final out = hkdfSha256(bytesOfHex(tokenHex), null, _bytes('$_picl$purpose'), 96);
  return (id: hexOf(out.sublist(0, 32)), key: Uint8List.fromList(out.sublist(32, 64)));
}

enum HawkEncoding { base64, hex }

/// The `Authorization` header of one request. [payload] is the body as it is sent, empty for none.
String mozillaHawkHeader(
  String method,
  Uri url,
  String id,
  Uint8List key,
  String payload, {
  DateTime? now,
  String? nonce,
  HawkEncoding encoding = HawkEncoding.base64,
}) {
  String enc(List<int> b) => encoding == HawkEncoding.hex ? hexOf(b) : base64.encode(b);
  final ts = ((now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000).toString();
  final n = nonce ?? hexOf(List<int>.generate(6, (_) => Random.secure().nextInt(256)));
  final port = url.hasPort ? url.port : (url.scheme == 'https' ? 443 : 80);
  final resource = url.hasQuery ? '${url.path}?${url.query}' : (url.path.isEmpty ? '/' : url.path);
  var hash = '';
  if (payload.isNotEmpty) {
    hash = enc(sha256Of(_bytes('hawk.1.payload\napplication/json\n$payload\n')));
  }
  final normalized = 'hawk.1.header\n$ts\n$n\n${method.toUpperCase()}\n$resource\n${url.host}\n$port\n$hash\n\n';
  final mac = enc(hmacSha256(key, _bytes(normalized)));
  return 'Hawk id="$id", ts="$ts", nonce="$n", mac="$mac"${hash.isEmpty ? '' : ', hash="$hash"'}';
}
