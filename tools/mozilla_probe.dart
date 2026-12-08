// A trial of the Mozilla proxy (the one Firefox's VPN uses): signs in, takes a pass, reads the servers and writes a sing-box
// configuration with one of them, to be tried by hand. EXPERIMENTAL.
//
//   dart run tools/mozilla_probe.dart [--country DE] [--proxy 127.0.0.1:10808] [--out file.json] [--list]
//
// What it signs in with is read from the environment, never from the command line (so that it stays out of the history):
//   MOZ_REFRESH_TOKEN                      a saved refresh token (nothing else is needed), or
//   MOZ_EMAIL and MOZ_PASSWORD             the account; add MOZ_CODE with the code that was e-mailed when it asks for one
//   MOZ_UNBLOCK_CODE                       the code of a blocked sign-in (the program says when)
//
// The file it writes holds a pass that is good for a short time: delete it after the trial.
import 'dart:convert';
import 'dart:io';

import 'package:kumo/core/mozilla/mozilla_client.dart';

Never _stop(String text) {
  stderr.writeln(text);
  exit(1);
}

String? _arg(List<String> args, String name) {
  final i = args.indexOf(name);
  return i >= 0 && i + 1 < args.length ? args[i + 1] : null;
}

Future<void> main(List<String> args) async {
  final proxy = _arg(args, '--proxy');
  final country = _arg(args, '--country')?.toUpperCase();
  final out = _arg(args, '--out') ?? '${Directory.systemTemp.path}${Platform.pathSeparator}mozilla_probe_singbox.json';
  final env = Platform.environment;
  final client = MozillaClient(mozillaHttpSend(proxy: proxy));

  MozillaTokens tokens;
  try {
    final saved = env['MOZ_REFRESH_TOKEN'];
    if (saved != null && saved.isNotEmpty) {
      stdout.writeln('1. renewing the saved token');
      tokens = await client.refresh(saved);
    } else {
      final email = env['MOZ_EMAIL'], password = env['MOZ_PASSWORD'];
      if (email == null || password == null) {
        _stop('Set MOZ_REFRESH_TOKEN, or MOZ_EMAIL and MOZ_PASSWORD.');
      }
      stdout.writeln('1. signing in');
      MozillaSession session;
      try {
        session = await client.signIn(email, password, unblockCode: env['MOZ_UNBLOCK_CODE']);
      } on MozillaException catch (e) {
        if (e.errno == mozillaErrnoBlocked) {
          await client.sendUnblockCode(email);
          _stop('The account asks for an unblock code: it was e-mailed. Run again with MOZ_UNBLOCK_CODE set.');
        }
        rethrow;
      }
      if (!session.verified) {
        final code = env['MOZ_CODE'];
        if (code == null || code.isEmpty) _stop('A code was e-mailed to the account. Run again with MOZ_CODE set to it.');
        await client.verifyCode(session.sessionToken, code);
      }
      tokens = await client.tokensOfSession(session.sessionToken);
      try {
        await client.endSession(session.sessionToken);
      } catch (_) {}
      stdout.writeln('   hawk signatures accepted as: ${client.hawkEncoding.name}');
    }
  } on MozillaBlockedException catch (e) {
    _stop('$e\nThe account server will not take this client. Use MOZ_REFRESH_TOKEN of a session that was opened in a browser.');
  } on MozillaException catch (e) {
    _stop('Account step failed: $e');
  }
  stdout.writeln('   access token: ${tokens.accessToken.length} chars, valid ${tokens.expiresIn}s');
  stdout.writeln('   (the new refresh token is NOT printed; set MOZ_REFRESH_TOKEN again only if the old one stops working)');

  stdout.writeln('2. asking for a pass');
  final MozillaPass pass;
  try {
    pass = await client.proxyPass(tokens.accessToken);
  } on MozillaException catch (e) {
    _stop('Pass step failed: $e');
  }
  final quota = pass.quota;
  stdout.writeln('   pass: ${pass.token.length} chars, expires ${pass.expiresAt?.toIso8601String() ?? 'unknown'}');
  if (quota != null) {
    stdout.writeln(quota.unlimited
        ? '   quota: unlimited'
        : '   quota: ${(quota.remaining / 1e9).toStringAsFixed(1)} of ${(quota.limit / 1e9).toStringAsFixed(1)} GB left, resets ${quota.reset?.toIso8601String()}');
  }

  stdout.writeln('3. reading the servers');
  final List<MozillaServer> servers;
  try {
    servers = await client.servers();
  } on MozillaException catch (e) {
    _stop('Server list failed: $e');
  }
  stdout.writeln('   ${servers.length} servers in ${servers.map((s) => s.countryCode).toSet().length} locations');
  if (args.contains('--list')) {
    for (final s in servers) {
      stdout.writeln('   $s');
    }
  }
  final pick = servers.where((s) => country == null ? s.countryCode == mozillaRecommendedCode : s.countryCode == country);
  if (pick.isEmpty) _stop('No server for ${country ?? mozillaRecommendedCode}. Use --list to see them.');
  final server = pick.first;
  stdout.writeln('   chosen: $server');

  final config = {
    'log': {'level': 'info'},
    'inbounds': [
      {'type': 'mixed', 'tag': 'in', 'listen': '127.0.0.1', 'listen_port': 10899},
    ],
    'outbounds': [mozillaSingBoxOutbound(server, pass.token)],
    'route': {'final': 'mozilla'},
  };
  File(out).writeAsStringSync(const JsonEncoder.withIndent('  ').convert(config));
  stdout.writeln('4. wrote $out');
  stdout.writeln('   Try it:  sing-box run -c "$out"   then   curl -x socks5h://127.0.0.1:10899 https://www.cloudflare.com/cdn-cgi/trace');
  stdout.writeln('   Then delete the file (it holds a pass).');
}
