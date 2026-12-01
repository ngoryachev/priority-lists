import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/repositories/in_memory_priority_node_repository.dart';
import 'package:priority_lists/domain/models/priority.dart';
import 'package:priority_lists/domain/models/priority_node.dart';
import 'package:priority_lists/presentation/view_models/node_tree_view_model.dart';
import 'package:priority_lists/presentation/widgets/role_selector_bar.dart';
import 'package:provider/provider.dart';

/// Dragging role chips into a new order, the gestures that must not be
/// mistaken for a drag, and the "out of focus" flag the chip menu toggles.

PriorityNode node(
  String id, {
  Priority priority = Priority.low,
  int position = 0,
  String? parent,
  String description = '',
}) {
  final created = DateTime(2026, 1, 1).add(Duration(days: position));
  return PriorityNode(
    id: id,
    parentId: parent,
    title: id,
    description: description,
    priority: priority,
    position: position,
    createdAt: created,
    updatedAt: created,
  );
}

Future<(InMemoryPriorityNodeRepository, NodeTreeViewModel)> seeded(
  List<PriorityNode> nodes,
) async {
  final repository = InMemoryPriorityNodeRepository();
  await repository.saveNodes(nodes);
  final vm = NodeTreeViewModel(repository);
  await vm.load();
  return (repository, vm);
}

/// work (active), home, rest — in that order.
List<PriorityNode> threeRoles({String homeDescription = ''}) => [
      node('work', priority: Priority.critical),
      node('home', priority: Priority.high, position: 1,
          description: homeDescription),
      node('rest', position: 2),
    ];

Widget wrap(NodeTreeViewModel vm, {RoleSelectorBar bar = const RoleSelectorBar()}) {
  return MaterialApp(
    home: ChangeNotifierProvider<NodeTreeViewModel>.value(
      value: vm,
      child: Scaffold(body: Column(children: [bar])),
    ),
  );
}

Finder chipOf(String title) => find.widgetWithText(ChoiceChip, title);

List<String> chipOrder(WidgetTester tester) => tester
    .widgetList<ChoiceChip>(find.byType(ChoiceChip))
    .map((chip) => ((chip.label as Text).data)!)
    .toList();

String activeChip(WidgetTester tester) {
  final active = tester
      .widgetList<ChoiceChip>(find.byType(ChoiceChip))
      .where((chip) => chip.selected);
  expect(active, hasLength(1), reason: 'exactly one chip is ever active');
  return ((active.first.label as Text).data)!;
}

Future<Map<String, int>> storedPositions(
  InMemoryPriorityNodeRepository repository,
) async =>
    {for (final n in await repository.getAllNodes()) n.id: n.position};

/// Long-presses [from], waits for the drag to pick the chip up, moves onto
/// [to] and lets go.
Future<void> dragChip(WidgetTester tester, String from, String to) async {
  final target = tester.getCenter(chipOf(to));
  final gesture = await tester.startGesture(tester.getCenter(chipOf(from)));
  await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
  // In steps, the way a finger moves, so every target on the way sees it.
  final start = tester.getCenter(chipOf(from).first);
  for (var step = 1; step <= 5; step++) {
    await gesture.moveTo(Offset.lerp(start, target, step / 5)!);
    await tester.pump();
  }
  await gesture.up();
  await tester.pumpAndSettle();
}

Iterable<double> opacitiesAbove(WidgetTester tester, String title) => tester
    .widgetList<Opacity>(
      find.ancestor(of: chipOf(title), matching: find.byType(Opacity)),
    )
    .map((o) => o.opacity);

void main() {
  group('dragging a chip', () {
    testWidgets('to the right puts it in the target\'s place and persists', (
      tester,
    ) async {
      final (repository, vm) = await seeded(threeRoles());
      await tester.pumpWidget(wrap(vm));
      await tester.pumpAndSettle();

      await dragChip(tester, 'work', 'rest');

      expect(chipOrder(tester), ['home', 'rest', 'work']);
      expect(await storedPositions(repository), {
        'home': 0,
        'rest': 1,
        'work': 2,
      });
      // Reordering never switches the role, and no menu came up.
      expect(activeChip(tester), 'work');
      expect(find.text('Out of focus'), findsNothing);
    });

    testWidgets('to the left puts it before the target', (tester) async {
      final (repository, vm) = await seeded(threeRoles());
      await tester.pumpWidget(wrap(vm));
      await tester.pumpAndSettle();

      await dragChip(tester, 'rest', 'home');

      expect(chipOrder(tester), ['work', 'rest', 'home']);
      expect(await storedPositions(repository), {
        'work': 0,
        'rest': 1,
        'home': 2,
      });
    });

    testWidgets('the new order survives a restart', (tester) async {
      final (repository, vm) = await seeded(threeRoles());
      await tester.pumpWidget(wrap(vm));
      await tester.pumpAndSettle();
      await dragChip(tester, 'home', 'work');

      final fresh = NodeTreeViewModel(repository);
      await fresh.load();
      await tester.pumpWidget(wrap(fresh));
      await tester.pumpAndSettle();

      expect(chipOrder(tester), ['home', 'work', 'rest']);
    });

    testWidgets('a chip with a description can still be dragged', (
      tester,
    ) async {
      final (_, vm) = await seeded(threeRoles(homeDescription: 'Evenings'));
      await tester.pumpWidget(wrap(vm));
      await tester.pumpAndSettle();

      await dragChip(tester, 'home', 'rest');

      expect(chipOrder(tester), ['work', 'rest', 'home']);
    });

    testWidgets('dropped back on itself changes nothing', (tester) async {
      final (repository, vm) = await seeded(threeRoles());
      await tester.pumpWidget(wrap(vm));
      await tester.pumpAndSettle();
      final before = await storedPositions(repository);

      // Out past the slop and back again: a drag, not a press in place.
      final gesture =
          await tester.startGesture(tester.getCenter(chipOf('home')));
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      final start = tester.getCenter(chipOf('home').first);
      await gesture.moveTo(start + const Offset(40, 0));
      await tester.pump();
      await gesture.moveTo(start);
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();

      expect(chipOrder(tester), ['work', 'home', 'rest']);
      expect(await storedPositions(repository), before);
      // An abandoned drag is not a press in place: no menu either.
      expect(find.text('Rename / change colour'), findsNothing);
    });
  });

  group('a long-press released in place', () {
    testWidgets('opens the menu and leaves the order alone', (tester) async {
      final (repository, vm) = await seeded(threeRoles());
      await tester.pumpWidget(wrap(vm));
      await tester.pumpAndSettle();

      await tester.longPress(chipOf('home'));
      await tester.pumpAndSettle();

      expect(find.text('Rename / change colour'), findsOneWidget);
      expect(find.text('Move left'), findsOneWidget);
      expect(find.text('Move right'), findsOneWidget);
      expect(chipOrder(tester), ['work', 'home', 'rest']);
      expect(await storedPositions(repository), {
        'work': 0,
        'home': 1,
        'rest': 2,
      });
    });

    testWidgets('a wobble inside the touch slop is still a press', (
      tester,
    ) async {
      final (_, vm) = await seeded(threeRoles());
      await tester.pumpWidget(wrap(vm));
      await tester.pumpAndSettle();

      final gesture =
          await tester.startGesture(tester.getCenter(chipOf('rest')));
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      await gesture.moveBy(const Offset(4, 3));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();

      expect(find.text('Rename / change colour'), findsOneWidget);
      expect(chipOrder(tester), ['work', 'home', 'rest']);
    });

    testWidgets('opens the menu on a chip with a description too', (
      tester,
    ) async {
      final (_, vm) = await seeded(threeRoles(homeDescription: 'Evenings'));
      await tester.pumpWidget(wrap(vm));
      await tester.pumpAndSettle();

      await tester.longPress(chipOf('home'));
      await tester.pumpAndSettle();

      expect(find.text('Rename / change colour'), findsOneWidget);
    });

    testWidgets('a drag that ends off any chip opens no menu', (tester) async {
      final (_, vm) = await seeded(threeRoles());
      await tester.pumpWidget(wrap(vm));
      await tester.pumpAndSettle();

      final gesture =
          await tester.startGesture(tester.getCenter(chipOf('home')));
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      await gesture.moveBy(const Offset(0, 200));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();

      expect(find.text('Rename / change colour'), findsNothing);
      expect(chipOrder(tester), ['work', 'home', 'rest']);
    });
  });

  testWidgets('a sideways swipe scrolls the bar and reorders nothing', (
    tester,
  ) async {
    final (repository, vm) = await seeded([
      for (var i = 0; i < 12; i++)
        node(
          'role number $i',
          position: i,
          priority: i == 0 ? Priority.critical : Priority.low,
        ),
    ]);
    await tester.pumpWidget(wrap(vm));
    await tester.pumpAndSettle();
    final before = chipOrder(tester);
    final stored = await storedPositions(repository);
    final scrollable =
        tester.state<ScrollableState>(find.byType(Scrollable).first);
    expect(scrollable.position.pixels, 0);

    await tester.drag(chipOf('role number 2'), const Offset(-300, 0));
    await tester.pumpAndSettle();

    expect(scrollable.position.pixels, greaterThan(0));
    expect(chipOrder(tester), before);
    expect(await storedPositions(repository), stored);
    expect(find.text('Rename / change colour'), findsNothing);
  });

  testWidgets('a tap still activates the role', (tester) async {
    final (repository, vm) = await seeded(threeRoles());
    await tester.pumpWidget(wrap(vm));
    await tester.pumpAndSettle();

    await tester.tap(chipOf('rest'));
    await tester.pumpAndSettle();

    expect(activeChip(tester), 'rest');
    expect(chipOrder(tester), ['work', 'home', 'rest']);
    expect(find.text('Rename / change colour'), findsNothing);
    expect(await storedPositions(repository), {
      'work': 0,
      'home': 1,
      'rest': 2,
    });
  });

  group('while a node is being moved', () {
    testWidgets('the chips cannot be dragged and still take the drop', (
      tester,
    ) async {
      final (repository, vm) = await seeded([
        ...threeRoles(),
        node('task', parent: 'work'),
      ]);
      PriorityNode? droppedInto;
      await tester.pumpWidget(
        wrap(
          vm,
          bar: RoleSelectorBar(
            movingNodeId: 'task',
            onDropInto: (role) => droppedInto = role,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(LongPressDraggable<String>), findsNothing);
      expect(find.byType(DragTarget<String>), findsNothing);
      expect(find.widgetWithText(ActionChip, '+'), findsNothing);

      final gesture =
          await tester.startGesture(tester.getCenter(chipOf('home')));
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      await gesture.moveTo(tester.getCenter(chipOf('rest')));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();

      expect(chipOrder(tester), ['work', 'home', 'rest']);
      expect((await storedPositions(repository))['home'], 1);
      expect(droppedInto, isNull);

      await tester.tap(chipOf('rest'));
      await tester.pumpAndSettle();
      expect(droppedInto?.id, 'rest');
    });
  });

  group('the "+" chip', () {
    testWidgets('is never draggable and stays last after a reorder', (
      tester,
    ) async {
      final (_, vm) = await seeded(threeRoles());
      await tester.pumpWidget(wrap(vm));
      await tester.pumpAndSettle();
      final plus = find.widgetWithText(ActionChip, '+');

      expect(
        find.ancestor(
          of: plus,
          matching: find.byType(LongPressDraggable<String>),
        ),
        findsNothing,
      );
      expect(
        find.ancestor(of: plus, matching: find.byType(DragTarget<String>)),
        findsNothing,
      );

      await dragChip(tester, 'work', 'rest');
      // Dropped on "+" itself: it is no target, so nothing happens.
      final gesture =
          await tester.startGesture(tester.getCenter(chipOf('home')));
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      await gesture.moveTo(tester.getCenter(plus));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();

      expect(chipOrder(tester), ['home', 'rest', 'work']);
      final plusX = tester.getCenter(plus).dx;
      for (final title in chipOrder(tester)) {
        expect(tester.getCenter(chipOf(title)).dx, lessThan(plusX));
      }
    });
  });

  group('out of focus', () {
    testWidgets('the menu toggles the flag; the chip is muted in place', (
      tester,
    ) async {
      final (repository, vm) = await seeded(threeRoles());
      await tester.pumpWidget(wrap(vm));
      await tester.pumpAndSettle();
      expect(opacitiesAbove(tester, 'home'), isNot(contains(0.45)));

      await tester.longPress(chipOf('home'));
      await tester.pumpAndSettle();
      expect(find.text('Back in focus'), findsNothing);
      await tester.tap(find.text('Out of focus'));
      await tester.pumpAndSettle();

      expect(vm.tree.nodeById('home')!.unfocused, isTrue);
      expect(
        (await repository.getAllNodes())
            .firstWhere((n) => n.id == 'home')
            .unfocused,
        isTrue,
      );
      expect(opacitiesAbove(tester, 'home'), contains(0.45));
      expect(opacitiesAbove(tester, 'work'), isNot(contains(0.45)));
      expect(chipOrder(tester), ['work', 'home', 'rest']);
      expect(activeChip(tester), 'work');

      await tester.longPress(chipOf('home'));
      await tester.pumpAndSettle();
      expect(find.text('Out of focus'), findsNothing);
      await tester.tap(find.text('Back in focus'));
      await tester.pumpAndSettle();

      expect(vm.tree.nodeById('home')!.unfocused, isFalse);
      expect(opacitiesAbove(tester, 'home'), isNot(contains(0.45)));
      expect(chipOrder(tester), ['work', 'home', 'rest']);
    });

    testWidgets('a muted chip can still be selected, and shows as active', (
      tester,
    ) async {
      final (_, vm) = await seeded(threeRoles());
      await vm.setRoleUnfocused('rest', true);
      await tester.pumpWidget(wrap(vm));
      await tester.pumpAndSettle();

      await tester.tap(chipOf('rest'));
      await tester.pumpAndSettle();

      expect(activeChip(tester), 'rest');
      final chip = tester.widget<ChoiceChip>(chipOf('rest'));
      expect(chip.selected, isTrue);
      expect(chip.labelStyle?.fontWeight, FontWeight.bold);
      expect(opacitiesAbove(tester, 'rest'), contains(0.45));
      expect(chipOrder(tester), ['work', 'home', 'rest']);
      // The flag is not a priority: switching to the role did not clear it.
      expect(vm.tree.nodeById('rest')!.unfocused, isTrue);

      // Tapping the active muted chip is still its menu.
      await tester.tap(chipOf('rest'));
      await tester.pumpAndSettle();
      expect(find.text('Back in focus'), findsOneWidget);
    });

    testWidgets('a muted chip can still be dragged', (tester) async {
      final (_, vm) = await seeded(threeRoles());
      await vm.setRoleUnfocused('rest', true);
      await tester.pumpWidget(wrap(vm));
      await tester.pumpAndSettle();

      await dragChip(tester, 'rest', 'work');

      expect(chipOrder(tester), ['rest', 'work', 'home']);
      expect(vm.tree.nodeById('rest')!.unfocused, isTrue);
    });

    testWidgets('move mode draws a flagged chip exactly as before', (
      tester,
    ) async {
      final (_, vm) = await seeded([
        ...threeRoles(),
        node('task', parent: 'work'),
      ]);
      await vm.setRoleUnfocused('home', true);
      await tester.pumpWidget(
        wrap(
          vm,
          bar: RoleSelectorBar(movingNodeId: 'task', onDropInto: (_) {}),
        ),
      );
      await tester.pumpAndSettle();

      expect(opacitiesAbove(tester, 'home'), isNot(contains(0.45)));
    });
  });
}
