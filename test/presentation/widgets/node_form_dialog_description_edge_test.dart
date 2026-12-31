import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'node_form_dialog_test.dart' show openDialog;

const _collapsed = Key('description-collapsed');
const _field = Key('description-field');

Finder _rowText(String text) => find.descendant(
      of: find.byKey(_collapsed),
      matching: find.text(text),
    );

void main() {
  group('NodeFormDialog collapsed description label', () {
    testWidgets('whitespace-only description shows "Add description" and '
        'saves as empty', (tester) async {
      final holder = await openDialog(
        tester,
        initialTitle: 'Task',
        initialDescription: '   \n  \t ',
      );

      expect(_rowText('Add description'), findsOneWidget);

      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(holder.result!.description, '');
    });

    testWidgets('leading blank lines are skipped for the first line',
        (tester) async {
      await openDialog(
        tester,
        initialTitle: 'Task',
        initialDescription: '\n\n  Hello  \nWorld',
      );

      expect(_rowText('Hello'), findsOneWidget);
      expect(find.textContaining('World'), findsNothing);
    });

    testWidgets('CRLF line endings do not leak a carriage return',
        (tester) async {
      await openDialog(
        tester,
        initialTitle: 'Task',
        initialDescription: 'Line one\r\nLine two',
      );

      expect(_rowText('Line one'), findsOneWidget);
      expect(find.textContaining('Line two'), findsNothing);
    });

    testWidgets('a very long first line is ellipsised on a 360 px screen '
        'without overflow', (tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final long = 'word ' * 80;
      await openDialog(
        tester,
        initialTitle: 'Task',
        initialDescription: long,
      );

      final text = tester.widget<Text>(
        find.descendant(of: find.byKey(_collapsed), matching: find.byType(Text)),
      );
      expect(text.maxLines, 1);
      expect(text.overflow, TextOverflow.ellipsis);
      expect(tester.takeException(), isNull);

      final row = tester.getRect(find.byKey(_collapsed));
      final dialog = tester.getRect(find.byType(AlertDialog));
      expect(row.right, lessThanOrEqualTo(dialog.right));
      expect(row.height, lessThanOrEqualTo(56));
    });
  });

  group('NodeFormDialog description expand', () {
    testWidgets('expanded field is seeded with the full original description',
        (tester) async {
      final holder = await openDialog(
        tester,
        initialTitle: 'Task',
        initialDescription: 'First\nSecond',
      );

      await tester.tap(find.byKey(_collapsed));
      await tester.pumpAndSettle();

      final field = tester.widget<TextField>(
        find.descendant(of: find.byKey(_field), matching: find.byType(TextField)),
      );
      expect(field.controller!.text, 'First\nSecond');
      expect(field.maxLines, 3);
      expect(find.text('Description (optional)'), findsOneWidget);

      // Expanded but untouched: the original description is kept.
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(holder.result!.description, 'First\nSecond');
    });

    testWidgets('clearing an existing description after expanding saves empty',
        (tester) async {
      final holder = await openDialog(
        tester,
        initialTitle: 'Task',
        initialDescription: 'Old',
      );

      await tester.tap(find.byKey(_collapsed));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(_field), '   ');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(holder.result!.description, '');
    });

    testWidgets('expanding moves focus away from the autofocused title',
        (tester) async {
      await openDialog(tester, parentTitle: 'Parent');

      final title = tester.widget<TextField>(
        find.descendant(
          of: find.byType(TextFormField).first,
          matching: find.byType(TextField),
        ),
      );
      final titleEditable =
          tester.state<EditableTextState>(find.byType(EditableText).first);
      expect(titleEditable.widget.focusNode.hasFocus, isTrue,
          reason: 'title is autofocused');
      expect(title.autofocus, isTrue);

      await tester.tap(find.byKey(_collapsed));
      await tester.pumpAndSettle();

      expect(titleEditable.widget.focusNode.hasFocus, isFalse);
      final desc = tester.state<EditableTextState>(
        find.descendant(of: find.byKey(_field), matching: find.byType(EditableText)),
      );
      expect(desc.widget.focusNode.hasFocus, isTrue);
      expect(FocusManager.instance.primaryFocus, desc.widget.focusNode);
    });

    testWidgets('typing goes straight into the description after one tap',
        (tester) async {
      final holder = await openDialog(tester, parentTitle: 'Parent');

      await tester.enterText(find.byType(TextFormField).first, 'Child');
      await tester.tap(find.byKey(_collapsed));
      await tester.pumpAndSettle();

      // showKeyboard on the focused field, then type via the test input.
      tester.testTextInput.enterText('Typed note');
      await tester.pump();

      await tester.tap(find.text('Create'));
      await tester.pumpAndSettle();
      expect(holder.result!.title, 'Child');
      expect(holder.result!.description, 'Typed note');
    });

    testWidgets('failed validation keeps the row collapsed and still '
        'expandable', (tester) async {
      final holder = await openDialog(tester, parentTitle: 'Parent');

      await tester.tap(find.text('Create'));
      await tester.pumpAndSettle();
      expect(find.text('Title is required'), findsOneWidget);
      expect(holder.result, isNull);
      expect(find.byKey(_collapsed), findsOneWidget);

      await tester.tap(find.byKey(_collapsed));
      await tester.pumpAndSettle();
      expect(find.byKey(_field), findsOneWidget);
    });

    testWidgets('closing the dialog right after expanding does not throw',
        (tester) async {
      final holder = await openDialog(tester, parentTitle: 'Parent');

      await tester.tap(find.byKey(_collapsed));
      // Cancel before the post-frame focus request has a chance to settle.
      await tester.tap(find.text('Cancel'), warnIfMissed: false);
      await tester.pumpAndSettle();

      expect(find.byType(AlertDialog), findsNothing);
      expect(holder.result, isNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets('the expanded field stays expanded across rebuilds',
        (tester) async {
      await openDialog(
        tester,
        initialTitle: 'Task',
        initialDescription: 'x',
      );
      await tester.tap(find.byKey(_collapsed));
      await tester.pumpAndSettle();

      // A priority change calls setState on the dialog.
      await tester.tap(find.text('High'));
      await tester.pumpAndSettle();

      expect(find.byKey(_field), findsOneWidget);
      expect(find.byKey(_collapsed), findsNothing);
    });
  });
}
