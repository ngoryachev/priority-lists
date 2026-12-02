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

/// Edge cases of the filter-aware default priority for new nodes: a child
/// added on a drilled-in page (a pushed route, as in production), and the
/// one-critical-per-level consequence at filter level 1.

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

/// Providers below the Navigator, as [AuthGate] builds them: a drilled-in
/// page is a pushed route outside their scope.
Widget wrapLikeProduction(
  PriorityNodeRepository repository,
  FilterViewModel filter,
) {
  return MaterialApp(
    home: MultiProvider(
      providers: [
        Provider<PriorityNodeRepository>.value(value: repository),
        ChangeNotifierProvider(create: (_) => NodeTreeViewModel(repository)),
        ChangeNotifierProvider.value(value: filter),
      ],
      child: const NodeScreen(),
    ),
  );
}

void usePhoneSize(WidgetTester tester) {
  tester.view.physicalSize = const Size(400, 900);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

Finder inDialog(Finder finder) =>
    find.descendant(of: find.byType(AlertDialog), matching: finder);

Future<void> createFromFab(WidgetTester tester, String title) async {
  await tester.tap(find.byType(FloatingActionButton).last);
  await tester.pumpAndSettle();
  await tester.enterText(inDialog(find.byType(TextFormField)).first, title);
  await tester.tap(inDialog(find.text('Create')));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('filter 2 on a drilled-in page: the child defaults to High and '
      'stays visible', (tester) async {
    usePhoneSize(tester);
    final repository = await seeded([node('Work', priority: Priority.high)]);
    final filter = FilterViewModel()..setLevel(2);
    await tester.pumpWidget(wrapLikeProduction(repository, filter));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Work'));
    await tester.pumpAndSettle();

    await tester.tap(find.byType(FloatingActionButton).last);
    await tester.pumpAndSettle();
    final picker = tester.widget<PriorityPickerWidget>(
      find.byType(PriorityPickerWidget),
    );
    expect(picker.selected, Priority.high);
    expect(picker.lowestAllowed, Priority.high);

    await tester.enterText(
      inDialog(find.byType(TextFormField)).first,
      'Sub task',
    );
    await tester.tap(inDialog(find.text('Create')));
    await tester.pumpAndSettle();

    final created = (await repository.getAllNodes())
        .singleWhere((n) => n.title == 'Sub task');
    expect(created.parentId, 'Work');
    expect(created.priority, Priority.high);
    expect(find.text('Sub task'), findsOneWidget);
  });

  testWidgets('filter 1: the new node is critical and the previous critical '
      'sibling is demoted to High (and hidden)', (tester) async {
    usePhoneSize(tester);
    final repository = await seeded([node('Old', priority: Priority.critical)]);
    final filter = FilterViewModel()..setLevel(1);
    await tester.pumpWidget(wrapLikeProduction(repository, filter));
    await tester.pumpAndSettle();
    expect(find.text('Old'), findsOneWidget);

    await createFromFab(tester, 'New');

    final all = await repository.getAllNodes();
    expect(all.singleWhere((n) => n.title == 'New').priority,
        Priority.critical);
    expect(all.singleWhere((n) => n.id == 'Old').priority, Priority.high);
    expect(find.text('New'), findsOneWidget);
    expect(find.text('Old'), findsNothing);
  });
}
