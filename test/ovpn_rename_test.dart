import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/core/chain.dart';
import 'package:kumo/core/desktop_vpn.dart';
import 'package:kumo/core/ovpn/ovpn_profile.dart';
import 'package:kumo/core/proxy_config.dart';
import 'package:kumo/core/vpn_channel.dart';
import 'package:kumo/l10n/strings.dart';
import 'package:kumo/screens/home_page.dart';
import 'package:kumo/state/app_state.dart';

const _conf = '''
client
dev tun
proto udp
remote vpn.example.com 1194
auth-user-pass
<ca>
-----BEGIN CERTIFICATE-----
MIIBfake
-----END CERTIFICATE-----
</ca>
''';

ProxyConfig _server() => parseLink(ovpnLink(parseOvpn(_conf), username: 'al ice', password: 'p&ss=1', name: 'Old'))!;


void main() {
  late Directory dir;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('kumo-rename');
    DesktopVpn.dataDirOverride = dir.path;
  });
  tearDown(() {
    DesktopVpn.dataDirOverride = null;
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {
      // a save still holds it
    }
  });

  test('a renamed OpenVPN server keeps its login, its chain, its delay and its place as the chosen one', () async {
    final s = AppState();
    final c = _server()..latencyMs = 87;
    s.manual.configs.add(c);
    s.selected = c;
    s.chains.setConfig(c.link, const ChainRule(before: ['trojan://p@h:1#x']));
    await s.renameOvpn(c, '  Office پاریس ');
    final r = s.manual.configs.single;
    expect(r.name, 'Office پاریس');
    expect(r.isOpenVpn, isTrue);
    expect(r.key, c.key);
    expect(r.ovpn!.username, 'al ice');
    expect(r.ovpn!.password, 'p&ss=1');
    expect(r.latencyMs, 87);
    expect(s.selected, same(r));
    expect(s.chains.configs.keys, [r.link]);
    // It is in the link, so it is still there after a restart.
    expect(parseLink(r.link)!.name, 'Office پاریس');
    await s.flushStore();
  });

  test('an empty name changes nothing', () async {
    final s = AppState();
    final c = _server();
    s.manual.configs.add(c);
    await s.renameOvpn(c, '   ');
    expect(s.manual.configs.single, same(c));
  });

  group('the menu of the server', () {
    Future<AppState> show(WidgetTester tester, {bool connected = false}) async {
      final s = AppState()..serversLoaded = true;
      final c = _server();
      s.collector.configs.add(c);
      if (connected) {
        s
          ..selected = c
          ..vpn = const VpnState(VpnStatus.started);
      }
      tester.view.physicalSize = const Size(1080, 2200);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        supportedLocales: S.supportedLocales,
        localizationsDelegates: const [
          S.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
        ],
        home: HomePage(state: s),
      ));
      await tester.pump(const Duration(milliseconds: 500));
      // Opens the group the server is in and scrolls to it (the row is tinted for three seconds).
      s.locate(c);
      await tester.pump();
      await tester.pump(const Duration(seconds: 4));
      await tester.tap(find.descendant(of: find.byKey(ValueKey(c.link)), matching: find.byIcon(Icons.more_vert)).last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      return s;
    }

    testWidgets('it asks for the name, with the one it has filled in, and gives it the new one', (tester) async {
      final s = await show(tester);
      await tester.tap(find.byKey(const ValueKey('menu-ovpn-rename')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      final field = find.descendant(of: find.byType(Dialog), matching: find.byType(TextField));
      expect(tester.widget<TextField>(field).controller!.text, 'Old');
      await tester.enterText(field, 'New name');
      await tester.tap(find.text('Save'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      expect(s.collector.configs.single.name, 'New name');
    });

    testWidgets('not for the server that is in use', (tester) async {
      await show(tester, connected: true);
      final item = tester.widget<PopupMenuItem<dynamic>>(find.byKey(const ValueKey('menu-ovpn-rename')));
      expect(item.enabled, isFalse);
    });
  });
}
