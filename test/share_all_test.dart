import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/core/proxy_config.dart';
import 'package:kumo/l10n/strings.dart';
import 'package:kumo/screens/home_page.dart';
import 'package:kumo/screens/share_sheet.dart';
import 'package:kumo/state/app_state.dart';

const _links = [
  'vless://11111111-1111-1111-1111-111111111111@v.example.com:443?security=tls&sni=v.example.com&type=ws&path=%2F#Germany%20CDN',
  'trojan://secret@t.example.com:443?sni=t.example.com#Japan',
];

void main() {
  test('the file of a list is named after it, without what a file system refuses', () {
    expect(shareFileName('My servers'), 'My servers.txt');
    expect(shareFileName('a/b\\c:d*e?"f<g>h|i\nj'), 'a b c d e f g h i j.txt');
    expect(shareFileName(' ../ '), 'kumo-servers.txt');
    expect(shareFileName(''), 'kumo-servers.txt');
    // A long name is cut by characters: a flag (two code units each half) stays whole.
    final long = shareFileName('🇩🇪' * 60);
    expect(long, '${'🇩🇪' * 30}.txt');
  });

  test('what is shared is read back as the same servers', () {
    final servers = parseLinks(_links);
    final text = [for (final c in servers) c.link].join('\n');
    expect(parseLinks(extractLinks(text)).map((c) => c.key), servers.map((c) => c.key));
  });

  testWidgets('the menu of a group copies all its servers', (tester) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    tester.view.physicalSize = const Size(1080, 2200);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    final s = AppState()..serversLoaded = true;
    s.collector.configs.addAll(parseLinks(_links));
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

    // The header of the group is the row that carries its count.
    final header = find.ancestor(of: find.textContaining('(2)'), matching: find.byType(ListTile));
    await tester.tap(find.descendant(of: header.first, matching: find.byIcon(Icons.more_vert)));
    // The menu grows into place: a frame to start it, then the time for it to end.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.text('Share all'));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.text('Copy all'));
    await tester.pump(const Duration(milliseconds: 500));

    expect(copied!.split('\n').toSet(), _links.toSet());
    await tester.pump(const Duration(seconds: 5));
  });
}
