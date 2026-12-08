import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/l10n/strings.dart';
import 'package:kumo/widgets/prompt_dialog.dart';
import 'package:kumo/widgets/ways_sheet.dart';

Future<void> _app(WidgetTester tester, WidgetBuilder button, {bool rtl = false}) async {
  await tester.pumpWidget(MaterialApp(
    locale: const Locale('en'),
    builder: (context, child) => Directionality(textDirection: rtl ? TextDirection.rtl : TextDirection.ltr, child: child!),
    supportedLocales: S.supportedLocales,
    localizationsDelegates: const [S.delegate, GlobalMaterialLocalizations.delegate, GlobalWidgetsLocalizations.delegate],
    home: Builder(builder: (context) => Scaffold(body: Center(child: button(context)))),
  ));
  await tester.pumpAndSettle();
}

Future<void> _tapOpen(WidgetTester tester) async {
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('a form with several fields gives back every answer in order', (tester) async {
    late Future<List<String>?> result;
    await _app(
      tester,
      (context) => TextButton(
        onPressed: () => result = showForm(context,
            title: 'Account',
            icon: Icons.person_outline,
            message: 'Fill both.',
            fields: const [PromptField(label: 'User'), PromptField(label: 'Password', secret: true)]),
        child: const Text('open'),
      ),
    );
    await _tapOpen(tester);
    expect(find.text('Account'), findsOneWidget);
    expect(find.text('Fill both.'), findsOneWidget);
    expect(find.byType(TextField), findsNWidgets(2));
    await tester.enterText(find.byType(TextField).at(0), 'me');
    await tester.enterText(find.byType(TextField).at(1), 'pw');
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(await result, ['me', 'pw']);
  });

  testWidgets('a problem is shown under the field it names, and typing there takes it away', (tester) async {
    late Future<List<String>?> result;
    await _app(
      tester,
      (context) => TextButton(
        onPressed: () => result = showForm(context,
            title: 'Two',
            fields: const [PromptField(label: 'First'), PromptField(label: 'Second')],
            check: (v) async => v[0].isEmpty ? const PromptProblem('First is empty.', field: 0) : null),
        child: const Text('open'),
      ),
    );
    await _tapOpen(tester);
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(find.text('First is empty.'), findsOneWidget);
    expect(find.byType(AlertDialog), findsOneWidget);
    // the sentence is inside the first field's box, above the second field
    final problem = tester.getTopLeft(find.text('First is empty.')).dy;
    expect(problem, lessThan(tester.getTopLeft(find.byType(TextField).at(1)).dy));
    await tester.enterText(find.byType(TextField).at(0), 'x');
    await tester.pump();
    expect(find.text('First is empty.'), findsNothing);
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(await result, ['x', '']);
  });

  testWidgets('a problem without a field is shown under the last one', (tester) async {
    await _app(
      tester,
      (context) => TextButton(
        onPressed: () => showForm(context,
            title: 'Two',
            fields: const [PromptField(label: 'First'), PromptField(label: 'Second')],
            check: (v) async => const PromptProblem('Wrong.')),
        child: const Text('open'),
      ),
    );
    await _tapOpen(tester);
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(find.text('Wrong.')).dy, greaterThan(tester.getTopLeft(find.byType(TextField).at(1)).dy));
  });

  testWidgets('while the check runs the button is busy and the fields are locked', (tester) async {
    final gate = Future<PromptProblem?>.delayed(const Duration(seconds: 1));
    await _app(
      tester,
      (context) => TextButton(
        onPressed: () => showForm(context, title: 'Wait', fields: const [PromptField(label: 'A')], check: (v) => gate),
        child: const Text('open'),
      ),
    );
    await _tapOpen(tester);
    await tester.tap(find.text('OK'));
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(tester.widget<TextField>(find.byType(TextField)).enabled, isFalse);
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('Enter in the last single-line field confirms', (tester) async {
    late Future<List<String>?> result;
    await _app(
      tester,
      (context) => TextButton(
        onPressed: () => result = showForm(context, title: 'One', fields: const [PromptField(label: 'A')]),
        child: const Text('open'),
      ),
    );
    await _tapOpen(tester);
    await tester.enterText(find.byType(TextField), 'abc');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(await result, ['abc']);
  });

  testWidgets('a multiline field keeps Enter for new lines, and the reset button puts the default back', (tester) async {
    late Future<List<String>?> result;
    await _app(
      tester,
      (context) => TextButton(
        onPressed: () => result = showForm(context, title: 'Url', fields: const [
          PromptField(label: 'Address', initial: 'changed', resetTo: 'default', resetLabel: 'Default'),
          PromptField(label: 'Lines', lines: 3),
        ]),
        child: const Text('open'),
      ),
    );
    await _tapOpen(tester);
    expect(tester.widget<TextField>(find.byType(TextField).at(1)).textInputAction, TextInputAction.newline);
    await tester.tap(find.text('Default'));
    await tester.pump();
    await tester.enterText(find.byType(TextField).at(1), 'a\nb');
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(await result, ['default', 'a\nb']);
  });

  testWidgets('a secret is hidden and can be shown; an address is left to right in a right to left app', (tester) async {
    await _app(
      tester,
      (context) => TextButton(
        onPressed: () => showForm(context, title: 'Login', fields: const [
          PromptField(label: 'Name'),
          PromptField(label: 'Key', secret: true),
          PromptField(label: 'Link', keyboard: TextInputType.url),
        ]),
        child: const Text('open'),
      ),
      rtl: true,
    );
    await _tapOpen(tester);
    TextField at(int i) => tester.widget<TextField>(find.byType(TextField).at(i));
    expect(at(0).textDirection, isNull); // follows the language
    expect(at(1).textDirection, TextDirection.ltr);
    expect(at(2).textDirection, TextDirection.ltr);
    expect(at(1).obscureText, isTrue);
    await tester.tap(find.byIcon(Icons.visibility_outlined));
    await tester.pump();
    expect(at(1).obscureText, isFalse);
  });

  testWidgets('the code field is centred, and the extra slot shows above the fields', (tester) async {
    await _app(
      tester,
      (context) => TextButton(
        onPressed: () => showPrompt(context,
            title: 'Code', label: 'Code', code: true, extra: const SizedBox(key: ValueKey('picture'), height: 60)),
        child: const Text('open'),
      ),
    );
    await _tapOpen(tester);
    expect(tester.widget<TextField>(find.byType(TextField)).textAlign, TextAlign.center);
    expect(tester.getBottomLeft(find.byKey(const ValueKey('picture'))).dy,
        lessThan(tester.getTopLeft(find.byType(TextField)).dy));
  });

  for (final size in const [Size(320, 480), Size(360, 640)]) {
    testWidgets('a small screen ${size.width.toInt()}x${size.height.toInt()} with the keyboard open does not overflow', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      tester.view.viewInsets = FakeViewPadding(bottom: size.height * 0.4);
      addTearDown(tester.view.reset);
      await _app(
        tester,
        (context) => TextButton(
          onPressed: () => showForm(context,
              title: 'A long title for a small screen that goes on',
              icon: Icons.lock_outline,
              message: 'A message that takes a few lines on a narrow screen, to be sure of the room.',
              fields: const [
                PromptField(label: 'One'),
                PromptField(label: 'Two', secret: true),
                PromptField(label: 'Three', lines: 3),
              ]),
          child: const Text('open'),
        ),
      );
      await _tapOpen(tester);
      expect(tester.takeException(), isNull);
      final dialog = tester.getSize(find.byType(Dialog));
      expect(dialog.width, lessThanOrEqualTo(size.width));
    });
  }

  testWidgets('the dialog is at most 440 wide on a big screen', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await _app(
      tester,
      (context) => TextButton(
        onPressed: () => showForm(context, title: 'Wide', fields: const [PromptField(label: 'A')]),
        child: const Text('open'),
      ),
    );
    await _tapOpen(tester);
    expect(tester.getSize(find.byType(Dialog)).width, lessThanOrEqualTo(440 + 48));
  });

  testWidgets('showConfirm answers true on the confirm button and false otherwise', (tester) async {
    late Future<bool> result;
    await _app(
      tester,
      (context) => TextButton(
        onPressed: () => result = showConfirm(context, title: 'Delete?', message: 'Gone.', confirm: 'Delete', destructive: true),
        child: const Text('open'),
      ),
    );
    await _tapOpen(tester);
    expect(find.text('Delete?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(await result, isFalse);
    await _tapOpen(tester);
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(await result, isTrue);
  });

  testWidgets('showWays lists the ways, closes, and runs the chosen one', (tester) async {
    var ran = '';
    await _app(
      tester,
      (context) => TextButton(
        onPressed: () => showWays(context, title: 'Ways', message: 'Pick one.', ways: [
          Way(icon: Icons.key, title: 'By key', description: 'Uses a key.', onTap: () => ran = 'key'),
          Way(icon: Icons.group, title: 'By team', value: 'set', onTap: () => ran = 'team'),
        ]),
        child: const Text('open'),
      ),
    );
    await _tapOpen(tester);
    expect(find.text('Ways'), findsOneWidget);
    expect(find.text('Uses a key.'), findsOneWidget);
    await tester.tap(find.text('By team'));
    await tester.pumpAndSettle();
    expect(ran, 'team');
    expect(find.text('Ways'), findsNothing);
  });
}
