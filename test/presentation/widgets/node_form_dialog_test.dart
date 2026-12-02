import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/domain/models/priority.dart';
import 'package:priority_lists/presentation/widgets/node_form_dialog.dart';

/// Opens the edit form for a node with [initialPriority], saves it untouched
/// and returns what the dialog popped.
Future<NodeFormResult?> saveUntouched(
  WidgetTester tester, {
  required Priority initialPriority,
  Priority? lowestAllowedPriority,
}) async {
  NodeFormResult? result;
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () async {
              result = await showDialog<NodeFormResult>(
                context: context,
                builder: (_) => NodeFormDialog(
                  initialTitle: 'Task',
                  initialPriority: initialPriority,
                  lowestAllowedPriority: lowestAllowedPriority,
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
  await tester.tap(find.text('Save'));
  await tester.pumpAndSettle();
  return result;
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
}
