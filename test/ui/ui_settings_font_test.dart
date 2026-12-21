import 'package:flutter/material.dart' hide Element;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/forms/form_session.dart';
import 'package:gravity_sdk/src/ui/elements/gravity_button.dart';
import 'package:gravity_sdk/src/ui/elements/gravity_text.dart';
import 'package:gravity_sdk/src/ui/elements/gravity_text_input.dart';

void main() {
  final sdk = GravitySDK.instance;
  tearDown(() => sdk.uiSettings = null);

  Future<Map<String, String?>> families(WidgetTester tester, {String? typed}) async {
    final session = FormSession(
      pageContext: const PageContext(type: ContextType.other, data: [], location: 'font'),
      hasFormElements: true,
    );
    addTearDown(session.dispose);
    if (typed != null) session.setValue('a', typed);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(fontFamily: 'AppTheme'),
      home: Scaffold(
        body: Column(children: [
          GravityText(element: Element(type: ElementType.text, style: null, text: 'text')),
          GravityButton(element: Element(type: ElementType.button, style: null, text: 'button'), onClickCallback: (_) {}),
          GravityTextInput(
            element: Element(type: ElementType.textInput, style: null, attributeName: 'a', placeholder: 'hint', minLength: 2, maxLength: 9),
            session: session,
          ),
          const Text('host'),
        ]),
      ),
    ));
    await tester.pumpAndSettle();
    String? drawn(String text) => tester
        .widget<RichText>(find.descendant(of: find.text(text), matching: find.byType(RichText)).first)
        .text
        .style
        ?.fontFamily;
    return {
      for (final text in ['text', 'button', 'hint', 'Минимум 2 символа', '${typed?.length ?? 0}/9', 'host'])
        text: drawn(text),
      'field': tester.widget<EditableText>(find.byType(EditableText)).style.fontFamily,
    };
  }

  testWidgets('the configured font is drawn in every SDK text and nowhere else', (tester) async {
    sdk.uiSettings = const UISettings(fontFamily: 'Brand');
    final drawn = await families(tester, typed: 'abc');
    expect(drawn.remove('host'), 'AppTheme');
    expect(drawn.values.toSet(), {'Brand'}, reason: '$drawn');
  });

  testWidgets('without a font the app theme stays in charge', (tester) async {
    for (final settings in [null, const UISettings()]) {
      sdk.uiSettings = settings;
      final drawn = await families(tester);
      expect(drawn.values.toSet(), {'AppTheme'}, reason: '$drawn');
    }
  });
}
