import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/repositories/in_memory_priority_node_repository.dart';
import 'package:priority_lists/domain/models/priority.dart';
import 'package:priority_lists/domain/models/priority_node.dart';
import 'package:priority_lists/presentation/view_models/node_tree_view_model.dart';

/// A node added under a parent without an explicit position goes after every
/// sibling already there, so it ends up last in its priority group — even on a
/// level a drag or a critical eviction has renumbered to 0..n-1.
void main() {
  late InMemoryPriorityNodeRepository repository;
  late NodeTreeViewModel vm;

  setUp(() {
    repository = InMemoryPriorityNodeRepository();
    vm = NodeTreeViewModel(repository);
  });

  /// Writes straight to storage, to set up a level exactly as a renumbering
  /// would have left it.
  PriorityNode raw(
    String id,
    Priority priority, {
    String? parentId,
    int position = 0,
  }) =>
      PriorityNode(
        id: id,
        parentId: parentId,
        title: id,
        priority: priority,
        position: position,
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      );

  List<String> titlesOf(String? parentId) =>
      vm.tree.childrenOf(parentId).map((n) => n.title).toList();

  Future<Map<String, PriorityNode>> storedByTitle() async => {
        for (final node in await repository.getAllNodes()) node.title: node,
      };

  test('new nodes of one colour keep insertion order on a renumbered level',
      () async {
    await repository.saveNodes([
      raw('p', Priority.high),
      raw('h0', Priority.high, parentId: 'p', position: 0),
      raw('h1', Priority.high, parentId: 'p', position: 1),
      raw('m2', Priority.medium, parentId: 'p', position: 2),
      raw('m3', Priority.medium, parentId: 'p', position: 3),
      raw('l4', Priority.low, parentId: 'p', position: 4),
    ]);
    await vm.load();

    for (final title in ['a', 'b', 'c']) {
      final node = await vm.addChild(
        parentId: 'p',
        title: title,
        priority: Priority.medium,
      );
      expect(node, isNotNull);
    }

    expect(titlesOf('p'), ['h0', 'h1', 'm2', 'm3', 'a', 'b', 'c', 'l4']);

    final stored = await storedByTitle();
    // The siblings already there are untouched.
    expect(
      [for (final t in ['h0', 'h1', 'm2', 'm3', 'l4']) stored[t]!.position],
      [0, 1, 2, 3, 4],
    );
    expect(stored['h0']!.priority, Priority.high);
    expect(stored['l4']!.priority, Priority.low);
    // The new ones go after the whole level, in the order they were added.
    expect(
      [for (final t in ['a', 'b', 'c']) stored[t]!.position],
      [5, 6, 7],
    );
  });

  test('an empty level starts at 0 and keeps insertion order', () async {
    await repository.saveNodes([raw('p', Priority.high)]);
    await vm.load();

    for (final title in ['a', 'b', 'c']) {
      await vm.addChild(parentId: 'p', title: title, priority: Priority.low);
    }

    expect(titlesOf('p'), ['a', 'b', 'c']);
    final stored = await storedByTitle();
    expect(
      [for (final t in ['a', 'b', 'c']) stored[t]!.position],
      [0, 1, 2],
    );
  });

  test('an explicit position is used as given', () async {
    await repository.saveNodes([
      raw('p', Priority.high),
      raw('m0', Priority.medium, parentId: 'p', position: 0),
      raw('m1', Priority.medium, parentId: 'p', position: 1),
    ]);
    await vm.load();

    final node = await vm.addChild(
      parentId: 'p',
      title: 'x',
      priority: Priority.medium,
      position: 0,
    );

    expect(node!.position, 0);
    expect((await storedByTitle())['x']!.position, 0);
  });

  test('a new critical child still takes the top of a renumbered level',
      () async {
    await repository.saveNodes([
      raw('p', Priority.high),
      raw('r', Priority.critical, parentId: 'p', position: 0),
      raw('h', Priority.high, parentId: 'p', position: 1),
      raw('m', Priority.medium, parentId: 'p', position: 2),
    ]);
    await vm.load();

    await vm.addChild(parentId: 'p', title: 'n', priority: Priority.critical);

    expect(titlesOf('p'), ['n', 'r', 'h', 'm']);
    expect(vm.tree.nodeById('r')!.priority, Priority.high);
    final stored = await storedByTitle();
    expect(stored['r']!.priority, Priority.high);
    expect(
      [for (final t in ['n', 'r', 'h', 'm']) stored[t]!.position],
      [0, 1, 2, 3],
    );
  });
}
