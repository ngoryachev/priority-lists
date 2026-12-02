import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/repositories/in_memory_priority_node_repository.dart';
import 'package:priority_lists/domain/models/priority.dart';
import 'package:priority_lists/domain/models/priority_node.dart';
import 'package:priority_lists/domain/repositories/priority_node_repository.dart';
import 'package:priority_lists/presentation/screens/node_screen.dart';
import 'package:priority_lists/presentation/view_models/filter_view_model.dart';
import 'package:priority_lists/presentation/view_models/node_tree_view_model.dart';
import 'package:priority_lists/presentation/widgets/priority_picker_widget.dart';
import 'package:provider/provider.dart';

/// A node created while the priority filter is active starts at the filter's
/// threshold and cannot go below it, so it never vanishes the moment it is
/// created. Editing and the no-filter case are left as they were.

PriorityNode node(
  String id, {
  String? parent,
  Priority priority = Priority.medium,
}) {
  final created = DateTime(2026, 1, 1);
  return PriorityNode(
    id: id,
    parentId: parent,
    title: id,
    priority: priority,
    createdAt: created,
    updatedAt: created,
  );
}

const roleId = 'Role';

Future<PriorityNodeRepository> seeded(List<PriorityNode> nodes) async {
  final repository = InMemoryPriorityNodeRepository();
  await repository.saveNodes([
    node(roleId, priority: Priority.critical),
    for (final n in nodes) n.parentId == null ? n.withParent(roleId) : n,
  ]);
  return repository;
}

Widget wrap(PriorityNodeRepository repository, FilterViewModel filter) {
  return MultiProvider(
    providers: [
      Provider<PriorityNodeRepository>.value(value: repository),
      ChangeNotifierProvider(create: (_) => NodeTreeViewModel(repository)),
      ChangeNotifierProvider.value(value: filter),
    ],
    child: const MaterialApp(home: NodeScreen()),
  );
}

void usePhoneSize(WidgetTester tester) {
  tester.view.physicalSize = const Size(400, 900);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

PriorityPickerWidget picker(WidgetTester tester) =>
    tester.widget<PriorityPickerWidget>(find.byType(PriorityPickerWidget));

/// Whether each priority's segment can be picked, read off the picker's
/// [SegmentedButton].
Map<Priority, bool> segmentsEnabled(WidgetTester tester) {
  final button = tester.widget<SegmentedButton<Priority>>(
    find.byType(SegmentedButton<Priority>),
  );
  return {for (final s in button.segments) s.value: s.enabled};
}

Finder inDialog(Finder finder) =>
    find.descendant(of: find.byType(AlertDialog), matching: finder);

void main() {
  group('NodeScreen with an active priority filter', () {
    for (final level in [1, 2, 3]) {
      final threshold = Priority.fromValue(level);

      testWidgets('filter $level: a new node defaults to ${threshold.label} '
          'and stays visible once created', (tester) async {
        usePhoneSize(tester);
        final repository = await seeded([]);
        final filter = FilterViewModel()..setLevel(level);
        await tester.pumpWidget(wrap(repository, filter));
        await tester.pumpAndSettle();

        await tester.tap(find.byIcon(Icons.add));
        await tester.pumpAndSettle();
        expect(picker(tester).selected, threshold);

        await tester.enterText(
          inDialog(find.byType(TextFormField)).first,
          'Fresh node',
        );
        await tester.tap(inDialog(find.text('Create')));
        await tester.pumpAndSettle();

        final created = (await repository.getAllNodes()).singleWhere(
          (n) => n.title == 'Fresh node',
        );
        expect(created.parentId, roleId);
        expect(created.priority, threshold);
        expect(find.text('Fresh node'), findsOneWidget);
      });
    }

    testWidgets('filter 2: Medium and Low are disabled and cannot be picked',
        (tester) async {
      usePhoneSize(tester);
      final repository = await seeded([]);
      final filter = FilterViewModel()..setLevel(2);
      await tester.pumpWidget(wrap(repository, filter));
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.add));
      await tester.pumpAndSettle();

      expect(segmentsEnabled(tester), {
        Priority.critical: true,
        Priority.high: true,
        Priority.medium: false,
        Priority.low: false,
      });

      await tester.tap(inDialog(find.text('Low')));
      await tester.pumpAndSettle();
      expect(picker(tester).selected, Priority.high);

      await tester.tap(inDialog(find.text('Medium')));
      await tester.pumpAndSettle();
      expect(picker(tester).selected, Priority.high);

      // A higher priority is still allowed.
      await tester.tap(inDialog(find.text('Critical')));
      await tester.pumpAndSettle();
      expect(picker(tester).selected, Priority.critical);
    });

    testWidgets('no filter: a new node defaults to Low with every priority '
        'enabled', (tester) async {
      usePhoneSize(tester);
      final repository = await seeded([]);
      final filter = FilterViewModel();
      expect(filter.level, FilterViewModel.maxLevel);
      await tester.pumpWidget(wrap(repository, filter));
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.add));
      await tester.pumpAndSettle();

      expect(picker(tester).selected, Priority.low);
      expect(segmentsEnabled(tester).values, everyElement(isTrue));
    });

    testWidgets('editing a node under a filter keeps its own priority and '
        'every segment enabled', (tester) async {
      usePhoneSize(tester);
      final repository = await seeded([node('Chore', priority: Priority.low)]);
      final filter = FilterViewModel();
      await tester.pumpWidget(wrap(repository, filter));
      await tester.pumpAndSettle();

      // Drill in while the node is still visible, then turn the filter on.
      await tester.tap(find.text('Chore'));
      await tester.pumpAndSettle();
      filter.setLevel(2);
      await tester.pumpAndSettle();

      await tester.tap(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.byIcon(Icons.edit_outlined),
        ),
      );
      await tester.pumpAndSettle();

      expect(picker(tester).selected, Priority.low);
      expect(segmentsEnabled(tester).values, everyElement(isTrue));
    });
  });
}
