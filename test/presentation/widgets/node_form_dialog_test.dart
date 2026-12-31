import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/domain/models/priority.dart';
import 'package:priority_lists/presentation/widgets/node_form_dialog.dart';
import 'package:priority_lists/presentation/widgets/priority_picker_widget.dart';

const _collapsed = Key('description-collapsed');
const _field = Key('description-field');

/// What the dialog popped. [result] stays null until the dialog closes (and
/// after a cancel).
class DialogHolder {
  NodeFormResult? result;
}

/// Pumps a page with an "open" button, taps it and settles, so the
/// [NodeFormDialog] built from the given arguments is on screen.
Future<DialogHolder> openDialog(
  WidgetTester tester, {
  String? initialTitle,
  String? initialDescription,
  Priority initialPriority = Priority.low,
  Priority? lowestAllowedPriority,
  bool showPriority = true,
  String? parentTitle,
}) async {
  final holder = DialogHolder();
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () async {
              holder.result = await showDialog<NodeFormResult>(
                context: context,
                builder: (_) => NodeFormDialog(
                  initialTitle: initialTitle,
                  initialDescription: initialDescription,
                  initialPriority: initialPriority,
                  lowestAllowedPriority: lowestAllowedPriority,
                  showPriority: showPriority,
                  parentTitle: parentTitle,
                ),
              );
            },
            child: const Text('open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  return holder;
}

/// Opens the edit form for a node with [initialPriority], saves it untouched
/// and returns what the dialog popped.
Future<NodeFormResult?> saveUntouched(
  WidgetTester tester, {
  required Priority initialPriority,
  Priority? lowestAllowedPriority,
}) async {
  final holder = await openDialog(
    tester,
    initialTitle: 'Task',
    initialPriority: initialPriority,
    lowestAllowedPriority: lowestAllowedPriority,
  );
  await tester.tap(find.text('Save'));
  await tester.pumpAndSettle();
  return holder.result;
}

void main() {
  group('NodeFormDialog lowestAllowedPriority', () {
    testWidgets('clamps a priority below the floor up to the floor',
        (tester) async {
      final result = await saveUntouched(
        tester,
        initialPriority: Priority.low,
        lowestAllowedPriority: Priority.high,
      );
      expect(result, isNotNull);
      expect(result!.priority, Priority.high);
    });

    testWidgets('leaves a priority at or above the floor alone',
        (tester) async {
      final result = await saveUntouched(
        tester,
        initialPriority: Priority.critical,
        lowestAllowedPriority: Priority.high,
      );
      expect(result!.priority, Priority.critical);
    });

    testWidgets('without a floor returns the priority unchanged',
        (tester) async {
      final result = await saveUntouched(
        tester,
        initialPriority: Priority.low,
      );
      expect(result!.priority, Priority.low);
    });
  });

  group('NodeFormDialog description', () {
    testWidgets('is collapsed by default on create', (tester) async {
      await openDialog(tester, parentTitle: 'Parent');

      expect(find.byKey(_collapsed), findsOneWidget);
      expect(find.byKey(_field), findsNothing);
      expect(find.text('Add description'), findsOneWidget);
      expect(find.text('Description (optional)'), findsNothing);
    });

    testWidgets('one tap expands it and focuses the field', (tester) async {
      await openDialog(tester, parentTitle: 'Parent');

      await tester.tap(find.byKey(_collapsed));
      await tester.pumpAndSettle();

      expect(find.byKey(_collapsed), findsNothing);
      expect(find.byKey(_field), findsOneWidget);
      final textField = tester.widget<TextField>(
        find.descendant(
          of: find.byKey(_field),
          matching: find.byType(TextField),
        ),
      );
      expect(textField.focusNode, isNotNull);
      expect(textField.focusNode!.hasFocus, isTrue);
    });

    testWidgets(
        'edit keeps an existing description when saved without expanding, '
        'and the row shows its first line only', (tester) async {
      final holder = await openDialog(
        tester,
        initialTitle: 'Task',
        initialDescription: '  First line\nSecond line  ',
      );

      expect(find.byKey(_collapsed), findsOneWidget);
      expect(find.byKey(_field), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(_collapsed),
          matching: find.text('First line'),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('Second line'), findsNothing);
      expect(find.text('Add description'), findsNothing);

      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(holder.result, isNotNull);
      expect(holder.result!.description, 'First line\nSecond line');
    });

    testWidgets('create saved without expanding has an empty description',
        (tester) async {
      final holder = await openDialog(tester, parentTitle: 'Parent');

      await tester.enterText(find.byType(TextFormField).first, 'Child');
      await tester.tap(find.text('Create'));
      await tester.pumpAndSettle();

      expect(holder.result!.title, 'Child');
      expect(holder.result!.description, '');
    });

    testWidgets('text typed after expanding is saved', (tester) async {
      final holder = await openDialog(
        tester,
        initialTitle: 'Task',
        initialDescription: 'Old text',
      );

      await tester.tap(find.byKey(_collapsed));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(_field), 'New text');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(holder.result!.description, 'New text');
    });

    testWidgets('role form (showPriority: false) is collapsed by default',
        (tester) async {
      await openDialog(tester, showPriority: false);

      expect(find.byKey(_collapsed), findsOneWidget);
      expect(find.byKey(_field), findsNothing);
      expect(find.text('Add description'), findsOneWidget);
      expect(find.byType(PriorityPickerWidget), findsNothing);
    });

    testWidgets('collapsed row is no taller than a list row', (tester) async {
      await openDialog(tester, parentTitle: 'Parent');

      expect(
        tester.getSize(find.byKey(_collapsed)).height,
        lessThanOrEqualTo(56),
      );
    });
  });

  group('NodeFormDialog on a narrow screen', () {
    const sizes = [Size(360, 640), Size(390, 844)];
    final forms = <String, Future<DialogHolder> Function(WidgetTester)>{
      'create': (tester) => openDialog(tester, parentTitle: 'Parent'),
      'edit': (tester) => openDialog(
            tester,
            initialTitle: 'Task',
            initialDescription: 'Some description\nwith a second line',
            initialPriority: Priority.medium,
          ),
    };

    for (final size in sizes) {
      for (final form in forms.entries) {
        testWidgets(
            '${form.key} form at ${size.width.toInt()}x${size.height.toInt()} '
            'shows title and priority picker without scrolling',
            (tester) async {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);

          await form.value(tester);

          final viewport = tester.getRect(
            find.descendant(
              of: find.byType(AlertDialog),
              matching: find.byType(SingleChildScrollView),
            ),
          );
          expect(viewport.top, greaterThanOrEqualTo(0));
          expect(viewport.bottom, lessThanOrEqualTo(size.height));

          final picker = tester.getRect(find.byType(PriorityPickerWidget));
          expect(picker.bottom, lessThanOrEqualTo(viewport.bottom));

          final title = tester.getRect(find.byType(TextFormField).first);
          expect(title.top, greaterThanOrEqualTo(0));
          expect(title.top, greaterThanOrEqualTo(viewport.top));
        });
      }
    }
  });
}
