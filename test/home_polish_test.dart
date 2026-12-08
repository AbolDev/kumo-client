import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/core/desktop_vpn.dart';
import 'package:kumo/core/proxy_config.dart';
import 'package:kumo/core/vpn_channel.dart';
import 'package:kumo/l10n/strings.dart';
import 'package:kumo/screens/home_page.dart';
import 'package:kumo/state/app_state.dart';

Widget _app(Widget home) => MaterialApp(
      supportedLocales: S.supportedLocales,
      localizationsDelegates: const [
        S.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
      ],
      home: home,
    );

AppState _state() {
  final s = AppState()..serversLoaded = true;
  s.collector.configs.addAll(parseLinks([
    'vless://11111111-1111-1111-1111-111111111111@v.example.com:443?security=tls&sni=v.example.com&type=ws&path=%2F#Germany%20CDN',
    'trojan://secret@t.example.com:443?sni=t.example.com#Japan',
  ]));
  return s;
}

Future<void> _show(WidgetTester tester, AppState s) async {
  tester.view.physicalSize = const Size(1080, 2200);
  tester.view.devicePixelRatio = 2;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(_app(HomePage(state: s)));
  await tester.pump(const Duration(milliseconds: 500));
}

void main() {
  group('home page polish', () {
    testWidgets('no speed lines while disconnected', (tester) async {
      final s = _state();
      s.downHistory.addAll([10, 2000, 4000]);
      await _show(tester, s);
      expect(find.byWidgetPredicate((w) => w.key is ValueKey && '${(w.key as ValueKey).value}'.startsWith('spark-')),
          findsNothing);
    });

    testWidgets('speed lines in both boxes while connected and there is a history', (tester) async {
      final s = _state()
        ..vpn = const VpnState(VpnStatus.started)
        ..selected = null;
      s.downHistory.addAll([10, 2000, 4000, 100]);
      s.upHistory.addAll([5, 5, 900, 20]);
      await _show(tester, s);
      expect(find.byType(CustomPaint), findsWidgets);
      expect(find.byWidgetPredicate((w) => w.key is ValueKey && '${(w.key as ValueKey).value}'.startsWith('spark-')),
          findsNWidgets(2));
    });

    testWidgets('the numbers and the speed lines are shown while only the always-on proxy is up', (tester) async {
      final s = _state()..vpn = const VpnState(VpnStatus.stopped, null, true);
      // (On the computer the state of the proxy is the one of the program that runs the core.)
      DesktopVpn.instance.standby.value = true;
      addTearDown(() => DesktopVpn.instance.standby.value = false);
      // (Not through the counting of the usage, which starts a timer of its own.)
      s.traffic.value = const Traffic(100, 2048, 5000, 9000);
      s.downHistory.addAll([10, 2000, 4000, 100]);
      s.upHistory.addAll([5, 5, 900, 20]);
      await _show(tester, s);
      expect(find.text('2.0 KB/s'), findsOneWidget);
      expect(find.byWidgetPredicate((w) => w.key is ValueKey && '${(w.key as ValueKey).value}'.startsWith('spark-')),
          findsNWidgets(2));
    });

    testWidgets('no speed lines when the graph is turned off in the settings', (tester) async {
      final s = _state()
        ..vpn = const VpnState(VpnStatus.started)
        ..showSpeedGraph = false;
      s.downHistory.addAll([10, 2000, 4000, 100]);
      s.upHistory.addAll([5, 5, 900, 20]);
      await _show(tester, s);
      expect(find.byWidgetPredicate((w) => w.key is ValueKey && '${(w.key as ValueKey).value}'.startsWith('spark-')),
          findsNothing);
    });

    testWidgets('a tick on the group that holds the server in use', (tester) async {
      final s = _state();
      await _show(tester, s);
      expect(find.byKey(const ValueKey('group-has-selected')), findsNothing);

      final s2 = _state();
      s2.selected = s2.collector.configs.first;
      await _show(tester, s2);
      expect(find.byKey(const ValueKey('group-has-selected')), findsOneWidget);
    });

    testWidgets('pull to update only when there are subscriptions', (tester) async {
      final s = _state();
      await _show(tester, s);
      expect(find.byKey(const ValueKey('pull-to-update')), findsNothing);

      final s2 = _state();
      s2.subscriptions.add(ServerGroup('sub-1', GroupKind.subscription, name: 'Provider', url: 'https://example.com/sub'));
      await _show(tester, s2);
      expect(find.byKey(const ValueKey('pull-to-update')), findsOneWidget);
    });

    testWidgets('the server card has no locate icon', (tester) async {
      final s = _state();
      s.selected = s.collector.configs.first;
      await _show(tester, s);
      expect(find.byIcon(Icons.my_location), findsNothing);
    });
  });
}
