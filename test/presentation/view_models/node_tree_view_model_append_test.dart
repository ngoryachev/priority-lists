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

  test('the maximum is taken over the whole level, not the new node\'s group',
      () async {
    // A level whose positions do not follow priority: the highest position
    // sits in another colour group.
    await repository.saveNodes([
      raw('p', Priority.high),
      raw('h7', Priority.high, parentId: 'p', position: 7),
      raw('m0', Priority.medium, parentId: 'p', position: 0),
      raw('l3', Priority.low, parentId: 'p', position: 3),
    ]);
    await vm.load();

    final a = await vm.addChild(
      parentId: 'p',
      title: 'a',
      priority: Priority.medium,
    );
    final b = await vm.addChild(
      parentId: 'p',
      title: 'b',
      priority: Priority.low,
    );

    expect(a!.position, 8);
    expect(b!.position, 9);
    expect(titlesOf('p'), ['h7', 'm0', 'a', 'l3', 'b']);
  });

  test('a never-renumbered level (all position 0) still appends', () async {
    await repository.saveNodes([
      raw('p', Priority.high),
      raw('m', Priority.medium, parentId: 'p'),
      raw('l', Priority.low, parentId: 'p'),
    ]);
    await vm.load();

    for (final title in ['a', 'b']) {
      await vm.addChild(parentId: 'p', title: title, priority: Priority.medium);
    }

    expect(titlesOf('p'), ['m', 'a', 'b', 'l']);
    final stored = await storedByTitle();
    expect(stored['a']!.position, 1);
    expect(stored['b']!.position, 2);
    expect(stored['m']!.position, 0);
    expect(stored['l']!.position, 0);
  });

  test('only the parent\'s own children count, not other levels', () async {
    await repository.saveNodes([
      raw('p', Priority.high),
      raw('q', Priority.high),
      raw('q9', Priority.medium, parentId: 'q', position: 9),
      raw('p0', Priority.medium, parentId: 'p', position: 0),
    ]);
    await vm.load();

    final a = await vm.addChild(
      parentId: 'p',
      title: 'a',
      priority: Priority.medium,
    );

    expect(a!.position, 1);
    expect(titlesOf('p'), ['p0', 'a']);
  });

  test('a node added after a drag lands after the dragged order', () async {
    await repository.saveNodes([raw('p', Priority.high)]);
    await vm.load();
    for (final title in ['a', 'b', 'c']) {
      await vm.addChild(parentId: 'p', title: title, priority: Priority.medium);
    }
    // Drag c to the top: the level is renumbered 0..n-1.
    final ok = await vm.reorderChildren(
      parentId: 'p',
      visible: vm.tree.childrenOf('p'),
      oldIndex: 2,
      newIndex: 0,
    );
    expect(ok, isTrue);
    expect(titlesOf('p'), ['c', 'a', 'b']);

    for (final title in ['d', 'e']) {
      await vm.addChild(parentId: 'p', title: title, priority: Priority.medium);
    }

    expect(titlesOf('p'), ['c', 'a', 'b', 'd', 'e']);
  });

  test('a node added after a critical eviction lands last in its group',
      () async {
    await repository.saveNodes([
      raw('p', Priority.high),
      raw('r', Priority.critical, parentId: 'p', position: 0),
      raw('h', Priority.high, parentId: 'p', position: 0),
    ]);
    await vm.load();

    await vm.addChild(parentId: 'p', title: 'n', priority: Priority.critical);
    // r is demoted to high and the level renumbered: n, r, h.
    expect(titlesOf('p'), ['n', 'r', 'h']);

    await vm.addChild(parentId: 'p', title: 'x', priority: Priority.high);
    await vm.addChild(parentId: 'p', title: 'y', priority: Priority.high);

    expect(titlesOf('p'), ['n', 'r', 'h', 'x', 'y']);
  });

  test('roles (no parent) still default to position 0', () async {
    await repository.saveNodes([
      raw('r0', Priority.high, position: 0),
      raw('r1', Priority.low, position: 1),
      raw('r2', Priority.low, position: 2),
    ]);
    await vm.load();

    final role = await vm.addChild(title: 'new', priority: Priority.low);

    expect(role!.position, 0);
    expect((await storedByTitle())['new']!.position, 0);
  });
}
