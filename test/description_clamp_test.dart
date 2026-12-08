import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/widgets/option_tile.dart';

// A description of more than two lines is cut to two, with an information button that opens the whole text; a
// short one is left whole. In both directions of writing.
void main() {
  final long = List.filled(60, 'This setting explains itself at great length.').join(' ');
  final persian = List.filled(60, 'این گزینه خودش را با جزئیات بسیار طولانی توضیح می‌دهد.').join(' ');

  Widget app(Widget child, {TextDirection direction = TextDirection.ltr}) => MaterialApp(
        home: Directionality(
          textDirection: direction,
          child: Scaffold(body: SingleChildScrollView(child: SettingsCard(children: [child]))),
        ),
      );

  for (final (name, text, direction) in [
    ('left to right', long, TextDirection.ltr),
    ('right to left', persian, TextDirection.rtl),
  ]) {
    testWidgets('a long description of a switch is cut and opens whole ($name)', (tester) async {
      await tester.pumpWidget(app(
        SwitchOption(value: false, onChanged: (_) {}, title: const Text('Option'), subtitle: Text(text)),
        direction: direction,
      ));
      final shown = tester.widget<Text>(find.text(text));
      expect(shown.maxLines, 2);
      expect(find.byIcon(Icons.info_outline), findsOneWidget);

      await tester.tap(find.byIcon(Icons.info_outline));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.descendant(of: find.byType(AlertDialog), matching: find.text(text)), findsOneWidget);
    });

    testWidgets('a long description of a row that opens a page is cut ($name)', (tester) async {
      await tester.pumpWidget(app(
        ValueOption(icon: const Icon(Icons.lan), title: const Text('Option'), subtitle: Text(text), onTap: () {}),
        direction: direction,
      ));
      expect(tester.widget<Text>(find.text(text)).maxLines, 2);
      expect(find.byIcon(Icons.info_outline), findsOneWidget);
    });

    testWidgets('a long description of a plain list tile in a card is cut ($name)', (tester) async {
      await tester.pumpWidget(app(
        ListTile(leading: const Icon(Icons.lan), title: const Text('Option'), subtitle: Text(text), onTap: () {}),
        direction: direction,
      ));
      expect(tester.widget<Text>(find.text(text)).maxLines, 2);
      expect(find.byIcon(Icons.info_outline), findsOneWidget);
    });
  }

  testWidgets('a short description is left whole, without a button', (tester) async {
    await tester.pumpWidget(app(
      SwitchOption(value: false, onChanged: (_) {}, title: const Text('Option'), subtitle: const Text('Short.')),
    ));
    expect(tester.widget<Text>(find.text('Short.')).maxLines, isNull);
    expect(find.byIcon(Icons.info_outline), findsNothing);
  });

  testWidgets('a larger text size makes a middle-sized description fold', (tester) async {
    const middle = 'A description that takes two lines at the usual size of the text but not at a much larger one, as '
        'people who read big letters see it on their phones.';
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final row = app(SwitchOption(value: false, onChanged: (_) {}, title: const Text('Option'), subtitle: const Text(middle)));
    await tester.pumpWidget(row);
    expect(find.byIcon(Icons.info_outline), findsNothing);
    tester.platformDispatcher.textScaleFactorTestValue = 2.5;
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.info_outline), findsOneWidget);
  });
}
