import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/domain/models/priority.dart';

import 'role_selector_bar_reorder_test.dart'
    show node, seeded, threeRoles, wrap, chipOf, chipOrder, activeChip,
        storedPositions, dragChip;

/// Edge cases of chip dragging that the main reorder suite does not pin down.
void main() {
  testWidgets(
      'a long-press that drags out past the slop and comes back is a '
      'cancelled drag, not a press: no menu opens', (tester) async {
    final (repository, vm) = await seeded(threeRoles());
    await tester.pumpWidget(wrap(vm));
    await tester.pumpAndSettle();
    final before = await storedPositions(repository);

    final gesture =
        await tester.startGesture(tester.getCenter(chipOf('home')));
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    final start = tester.getCenter(chipOf('home').first);
    for (var dx = 10.0; dx <= 120; dx += 10) {
      await gesture.moveTo(start + Offset(dx, 0));
      await tester.pump();
    }
    for (var dx = 110.0; dx >= 0; dx -= 10) {
      await gesture.moveTo(start + Offset(dx, 0));
      await tester.pump();
    }
    await gesture.up();
    await tester.pumpAndSettle();

    expect(chipOrder(tester), ['work', 'home', 'rest']);
    expect(await storedPositions(repository), before);
    // The finger travelled 240 px: that was a drag the user abandoned.
    expect(find.text('Rename / change colour'), findsNothing);
  });

  testWidgets('dropping on the "+" chip reorders nothing and opens no menu', (
    tester,
  ) async {
    final (repository, vm) = await seeded(threeRoles());
    await tester.pumpWidget(wrap(vm));
    await tester.pumpAndSettle();
    final before = await storedPositions(repository);

    final plus = find.text('+');
    expect(plus, findsOneWidget);
    final gesture =
        await tester.startGesture(tester.getCenter(chipOf('work')));
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    final start = tester.getCenter(chipOf('work').first);
    final target = tester.getCenter(plus);
    for (var step = 1; step <= 8; step++) {
      await gesture.moveTo(Offset.lerp(start, target, step / 8)!);
      await tester.pump();
    }
    await gesture.up();
    await tester.pumpAndSettle();

    expect(chipOrder(tester), ['work', 'home', 'rest']);
    expect(await storedPositions(repository), before);
    expect(find.text('Rename / change colour'), findsNothing);
    expect(find.byType(Dialog), findsNothing);
  });

  testWidgets('a drag renumbers a level with holes to 0..n-1', (tester) async {
    final (repository, vm) = await seeded([
      node('a', priority: Priority.critical, position: 0),
      node('b', position: 4),
      node('c', position: 9),
      node('d', position: 12),
    ]);
    await tester.pumpWidget(wrap(vm));
    await tester.pumpAndSettle();

    await dragChip(tester, 'd', 'b');

    expect(chipOrder(tester), ['a', 'd', 'b', 'c']);
    expect(await storedPositions(repository), {
      'a': 0,
      'd': 1,
      'b': 2,
      'c': 3,
    });
    expect(activeChip(tester), 'a');
  });

  testWidgets('dragging the first chip onto the last one makes it last', (
    tester,
  ) async {
    final (repository, vm) = await seeded([
      node('a', priority: Priority.critical, position: 0),
      node('b', position: 1),
      node('c', position: 2),
      node('d', position: 3),
    ]);
    await tester.pumpWidget(wrap(vm));
    await tester.pumpAndSettle();

    await dragChip(tester, 'a', 'd');

    expect(chipOrder(tester), ['b', 'c', 'd', 'a']);
    expect(await storedPositions(repository),
        {'b': 0, 'c': 1, 'd': 2, 'a': 3});
  });

  testWidgets('a long-press on the active chip opens the menu exactly once', (
    tester,
  ) async {
    final (_, vm) = await seeded(threeRoles());
    await tester.pumpWidget(wrap(vm));
    await tester.pumpAndSettle();

    await tester.longPress(chipOf('work'));
    await tester.pumpAndSettle();

    expect(find.text('Rename / change colour'), findsOneWidget);
    // Dismiss: no second menu is waiting under it.
    await tester.tapAt(const Offset(5, 500));
    await tester.pumpAndSettle();
    expect(find.text('Rename / change colour'), findsNothing);
  });

  testWidgets('toggling focus on the active role keeps it active and in place',
      (tester) async {
    final (repository, vm) = await seeded(threeRoles());
    await tester.pumpWidget(wrap(vm));
    await tester.pumpAndSettle();

    await tester.tap(chipOf('work')); // active chip: menu
    await tester.pumpAndSettle();
    await tester.tap(find.text('Out of focus'));
    await tester.pumpAndSettle();

    expect(activeChip(tester), 'work');
    expect(chipOrder(tester), ['work', 'home', 'rest']);
    final stored = {for (final n in await repository.getAllNodes()) n.id: n};
    expect(stored['work']!.unfocused, isTrue);
    expect(stored['work']!.priority, Priority.critical);
    expect(stored['home']!.unfocused, isFalse);
  });

  testWidgets(
      'a finger that wanders off the bar vertically and comes back is an '
      'abandoned drag too: no menu', (tester) async {
    final (repository, vm) = await seeded(threeRoles());
    await tester.pumpWidget(wrap(vm));
    await tester.pumpAndSettle();
    final before = await storedPositions(repository);

    final start = tester.getCenter(chipOf('home').first);
    final gesture = await tester.startGesture(start);
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    for (var dy = 10.0; dy <= 80; dy += 10) {
      await gesture.moveTo(start + Offset(0, dy));
      await tester.pump();
    }
    for (var dy = 70.0; dy >= 0; dy -= 10) {
      await gesture.moveTo(start + Offset(0, dy));
      await tester.pump();
    }
    await gesture.up();
    await tester.pumpAndSettle();

    expect(chipOrder(tester), ['work', 'home', 'rest']);
    expect(await storedPositions(repository), before);
    expect(find.text('Rename / change colour'), findsNothing);
  });

  testWidgets(
      'after an abandoned drag, the next long-press in place opens the menu',
      (tester) async {
    final (_, vm) = await seeded(threeRoles());
    await tester.pumpWidget(wrap(vm));
    await tester.pumpAndSettle();

    final start = tester.getCenter(chipOf('home').first);
    final gesture = await tester.startGesture(start);
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    for (var dx = 10.0; dx <= 100; dx += 10) {
      await gesture.moveTo(start + Offset(dx, 0));
      await tester.pump();
    }
    await gesture.moveTo(start);
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.text('Rename / change colour'), findsNothing);

    await tester.longPress(chipOf('home'));
    await tester.pumpAndSettle();
    expect(find.text('Rename / change colour'), findsOneWidget);
  });

  testWidgets(
      'a finger that drifts inside the slop before the long-press fires, then '
      'holds still, still opens the menu', (tester) async {
    final (repository, vm) = await seeded(threeRoles());
    await tester.pumpWidget(wrap(vm));
    await tester.pumpAndSettle();
    final before = await storedPositions(repository);

    final start = tester.getCenter(chipOf('home').first);
    final gesture = await tester.startGesture(start);
    await tester.pump(const Duration(milliseconds: 200));
    await gesture.moveTo(start + const Offset(kTouchSlop - 4, 0));
    await tester.pump(kLongPressTimeout);
    // Small wobble back past the origin, still within the slop of the point
    // where the drag actually started.
    await gesture.moveTo(start + const Offset(kTouchSlop / 2, 0));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();

    expect(chipOrder(tester), ['work', 'home', 'rest']);
    expect(await storedPositions(repository), before);
    expect(find.text('Rename / change colour'), findsOneWidget);
  });
}
