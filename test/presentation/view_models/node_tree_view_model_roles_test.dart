import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/repositories/in_memory_activity_log_repository.dart';
import 'package:priority_lists/data/repositories/in_memory_priority_node_repository.dart';
import 'package:priority_lists/data/services/activity_logger.dart';
import 'package:priority_lists/domain/models/priority.dart';
import 'package:priority_lists/domain/models/priority_node.dart';
import 'package:priority_lists/domain/repositories/priority_node_repository.dart';
import 'package:priority_lists/presentation/view_models/node_tree_view_model.dart';

/// Storage that can be made to fail, for the all-or-nothing checks.
class _FailingRepository implements PriorityNodeRepository {
  final PriorityNodeRepository inner;
  bool failWrites;
  bool failReads;

  _FailingRepository(this.inner, {this.failWrites = false,
      this.failReads = false});

  @override
  Future<List<PriorityNode>> getAllNodes() {
    if (failReads) throw Exception('offline');
    return inner.getAllNodes();
  }

  @override
  Future<void> saveNode(PriorityNode node) async {
    if (failWrites) throw Exception('nope');
    await inner.saveNode(node);
  }

  @override
  Future<void> saveNodes(List<PriorityNode> nodes) async {
    if (failWrites) throw Exception('nope');
    await inner.saveNodes(nodes);
  }

  @override
  Future<void> deleteNode(String id) async {
    if (failWrites) throw Exception('nope');
    await inner.deleteNode(id);
  }
}

/// Storage that counts the writes it is asked for.
class _CountingRepository implements PriorityNodeRepository {
  final PriorityNodeRepository inner;
  final List<List<String>> batches = [];
  final List<String> singles = [];

  _CountingRepository(this.inner);

  int get writes => batches.length + singles.length;

  @override
  Future<List<PriorityNode>> getAllNodes() => inner.getAllNodes();

  @override
  Future<void> saveNode(PriorityNode node) {
    singles.add(node.id);
    return inner.saveNode(node);
  }

  @override
  Future<void> saveNodes(List<PriorityNode> nodes) {
    batches.add([for (final n in nodes) n.id]);
    return inner.saveNodes(nodes);
  }

  @override
  Future<void> deleteNode(String id) => inner.deleteNode(id);
}

/// The roles are the tree's top-level nodes: exactly one of them is red, that
/// one is the active role, and switching between them is a plain priority
/// write. This suite covers what that costs the level they live on.
void main() {
  late InMemoryPriorityNodeRepository repository;
  late NodeTreeViewModel vm;

  setUp(() {
    repository = InMemoryPriorityNodeRepository();
    vm = NodeTreeViewModel(repository);
  });

  PriorityNode role(
    String id,
    Priority priority, {
    int position = 0,
    String? parentId,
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

  /// Three roles in chip order, the first of them active.
  Future<void> seedRoles() async {
    await repository.saveNodes([
      role('work', Priority.critical),
      role('home', Priority.high, position: 1),
      role('rest', Priority.medium, position: 2),
    ]);
    await vm.load();
  }

  List<String> chipOrder() => vm.rolesInChipOrder.map((n) => n.id).toList();

  Future<void> switchTo(String id) =>
      vm.updateNode(vm.tree.nodeById(id)!.copyWith(priority: Priority.critical));

  group('switching the active role', () {
    test('the new role turns red and the old one drops to high', () async {
      await seedRoles();
      expect(vm.activeRole!.id, 'work');

      await switchTo('rest');

      expect(vm.activeRole!.id, 'rest');
      expect(vm.tree.nodeById('work')!.priority, Priority.high);
      expect(vm.tree.nodeById('rest')!.priority, Priority.critical);
      // In storage, not just in memory.
      final stored = {
        for (final node in await repository.getAllNodes()) node.id: node,
      };
      expect(stored['work']!.priority, Priority.high);
      expect(stored['rest']!.priority, Priority.critical);
    });

    test('the chips keep their order across repeated switches', () async {
      await seedRoles();
      expect(chipOrder(), ['work', 'home', 'rest']);

      await switchTo('rest');
      expect(chipOrder(), ['work', 'home', 'rest']);
      await switchTo('home');
      expect(chipOrder(), ['work', 'home', 'rest']);
      await switchTo('work');
      expect(chipOrder(), ['work', 'home', 'rest']);

      // Which is to say: the roles level is never renumbered.
      final stored = {
        for (final node in await repository.getAllNodes()) node.id: node,
      };
      expect(stored['work']!.position, 0);
      expect(stored['home']!.position, 1);
      expect(stored['rest']!.position, 2);
    });

    test('only the two roles whose priority changed are written', () async {
      await seedRoles();
      final untouched = vm.tree.nodeById('home')!.updatedAt;

      await switchTo('rest');

      expect(vm.tree.nodeById('home')!.updatedAt, untouched);
    });

    test('the switch and the role it displaced are both logged', () async {
      final log = InMemoryActivityLogRepository();
      final logger = ActivityLogger(log);
      vm = NodeTreeViewModel(repository, logger: logger);
      await seedRoles();

      await switchTo('rest');
      await logger.idle;
      final events = (await log.recent()).reversed.toList();

      expect(events.map((e) => e.nodeTitle), ['rest', 'work']);
      expect(events.last.details, contains('displaced by "rest"'));
    });

    test('a level below the roles still renumbers on an eviction', () async {
      await repository.saveNodes([
        role('work', Priority.critical),
        role('red', Priority.critical, parentId: 'work'),
        role('orange', Priority.high, parentId: 'work', position: 1),
        role('target', Priority.low, parentId: 'work', position: 2),
      ]);
      await vm.load();

      await switchTo('target');

      expect(
        vm.tree.childrenOf('work').map((n) => n.id),
        ['target', 'red', 'orange'],
      );
      expect(vm.tree.nodeById('red')!.position, 1);
    });
  });

  group('moveRole', () {
    test('swaps a role with its neighbour and renumbers the level', () async {
      await seedRoles();

      expect(await vm.moveRole(id: 'rest', delta: -1), isTrue);

      expect(chipOrder(), ['work', 'rest', 'home']);
      final stored = {
        for (final node in await repository.getAllNodes()) node.id: node,
      };
      expect(stored['rest']!.position, 1);
      expect(stored['home']!.position, 2);
    });

    test('never touches a priority, so it cannot switch roles', () async {
      await seedRoles();

      await vm.moveRole(id: 'work', delta: 1);

      expect(chipOrder(), ['home', 'work', 'rest']);
      expect(vm.activeRole!.id, 'work');
      expect(vm.tree.nodeById('home')!.priority, Priority.high);
    });

    test('is a no-op at either end of the row', () async {
      await seedRoles();
      final before = vm.tree.nodes.map((n) => n.updatedAt).toList();

      expect(await vm.moveRole(id: 'work', delta: -1), isFalse);
      expect(await vm.moveRole(id: 'rest', delta: 1), isFalse);

      expect(chipOrder(), ['work', 'home', 'rest']);
      expect(vm.tree.nodes.map((n) => n.updatedAt), before);
    });

    test('an unknown role is refused', () async {
      await seedRoles();
      expect(await vm.moveRole(id: 'nope', delta: 1), isFalse);
    });

    test('a rejected write leaves the order alone', () async {
      await seedRoles();
      final guarded = NodeTreeViewModel(
        _FailingRepository(repository, failWrites: true),
      );
      await guarded.load();

      expect(await guarded.moveRole(id: 'rest', delta: -1), isFalse);

      expect(
        guarded.rolesInChipOrder.map((n) => n.id),
        ['work', 'home', 'rest'],
      );
    });
  });

  group('reorderRole', () {
    late _CountingRepository counting;
    late InMemoryActivityLogRepository log;
    late ActivityLogger logger;

    /// Four roles in chip order, through a counting repository and a logger.
    Future<void> seedFour() async {
      await repository.saveNodes([
        role('work', Priority.critical),
        role('home', Priority.high, position: 1),
        role('rest', Priority.medium, position: 2),
        role('play', Priority.low, position: 3),
      ]);
      counting = _CountingRepository(repository);
      log = InMemoryActivityLogRepository();
      logger = ActivityLogger(log);
      vm = NodeTreeViewModel(counting, logger: logger);
      await vm.load();
    }

    test('puts the role at the index and renumbers in one batch', () async {
      await seedFour();

      expect(await vm.reorderRole(id: 'work', newIndex: 2), isTrue);

      expect(chipOrder(), ['home', 'rest', 'work', 'play']);
      expect(counting.batches, hasLength(1));
      expect(counting.singles, isEmpty);
      // Only the roles whose position actually changed went out.
      expect(counting.batches.single.toSet(), {'work', 'home', 'rest'});
      final stored = {
        for (final node in await repository.getAllNodes()) node.id: node,
      };
      expect(
        [for (final id in ['home', 'rest', 'work', 'play']) stored[id]!.position],
        [0, 1, 2, 3],
      );
      // Reordering is not switching.
      expect(vm.activeRole!.id, 'work');
      expect(stored['work']!.priority, Priority.critical);
    });

    test('logs the move with the ranks the user saw', () async {
      await seedFour();

      await vm.reorderRole(id: 'play', newIndex: 0);
      await logger.idle;
      final events = await log.recent();

      expect(events, hasLength(1));
      expect(events.single.nodeTitle, 'play');
      expect(chipOrder(), ['play', 'work', 'home', 'rest']);
    });

    test('a drop at the same index writes and logs nothing', () async {
      await seedFour();
      final before = vm.tree.nodes.map((n) => n.updatedAt).toList();

      expect(await vm.reorderRole(id: 'home', newIndex: 1), isTrue);
      await logger.idle;

      expect(counting.writes, 0);
      expect(await log.recent(), isEmpty);
      expect(vm.tree.nodes.map((n) => n.updatedAt), before);
    });

    test('an unknown role or an index outside the row is refused', () async {
      await seedFour();

      expect(await vm.reorderRole(id: 'nope', newIndex: 0), isFalse);
      expect(await vm.reorderRole(id: 'work', newIndex: -1), isFalse);
      expect(await vm.reorderRole(id: 'work', newIndex: 4), isFalse);

      expect(counting.writes, 0);
      expect(chipOrder(), ['work', 'home', 'rest', 'play']);
    });

    test('a child node is not a role and cannot be reordered here', () async {
      await seedFour();
      await repository.saveNode(role('task', Priority.low, parentId: 'work'));
      await vm.load();

      expect(await vm.reorderRole(id: 'task', newIndex: 0), isFalse);
    });

    test('the new order survives a fresh load', () async {
      await seedFour();
      await vm.reorderRole(id: 'rest', newIndex: 0);

      final fresh = NodeTreeViewModel(repository);
      await fresh.load();

      expect(
        fresh.rolesInChipOrder.map((n) => n.id),
        ['rest', 'work', 'home', 'play'],
      );
    });

    test('moveRole goes through the same single batch and log', () async {
      await seedFour();

      expect(await vm.moveRole(id: 'home', delta: 1), isTrue);
      await logger.idle;

      expect(chipOrder(), ['work', 'rest', 'home', 'play']);
      expect(counting.batches, hasLength(1));
      expect(counting.batches.single.toSet(), {'home', 'rest'});
      expect(await log.recent(), hasLength(1));
    });
  });

  group('setRoleUnfocused', () {
    late _CountingRepository counting;
    late InMemoryActivityLogRepository log;
    late ActivityLogger logger;

    Future<void> seedWithLogger() async {
      await repository.saveNodes([
        role('work', Priority.critical),
        role('home', Priority.high, position: 1),
        role('rest', Priority.medium, position: 2),
        role('task', Priority.low, parentId: 'work'),
      ]);
      counting = _CountingRepository(repository);
      log = InMemoryActivityLogRepository();
      logger = ActivityLogger(log);
      vm = NodeTreeViewModel(counting, logger: logger);
      await vm.load();
    }

    test('sets and clears the flag, in storage too', () async {
      await seedWithLogger();

      expect(await vm.setRoleUnfocused('home', true), isTrue);
      expect(vm.tree.nodeById('home')!.unfocused, isTrue);
      var stored = {
        for (final node in await repository.getAllNodes()) node.id: node,
      };
      expect(stored['home']!.unfocused, isTrue);

      expect(await vm.setRoleUnfocused('home', false), isTrue);
      stored = {
        for (final node in await repository.getAllNodes()) node.id: node,
      };
      expect(stored['home']!.unfocused, isFalse);
    });

    test('writes only the flag and updatedAt, as a single save', () async {
      await seedWithLogger();
      final before = vm.tree.nodeById('work')!;
      final untouched = vm.tree.nodeById('home')!.updatedAt;

      await vm.setRoleUnfocused('work', true);

      expect(counting.singles, ['work']);
      expect(counting.batches, isEmpty);
      final after = vm.tree.nodeById('work')!;
      expect(after.unfocused, isTrue);
      expect(after.title, before.title);
      expect(after.priority, before.priority);
      expect(after.position, before.position);
      expect(after.mark, before.mark);
      expect(after.colorPreset, before.colorPreset);
      expect(after.updatedAt.isBefore(before.updatedAt), isFalse);
      expect(after.updatedAt, isNot(before.updatedAt));
      // Nobody else was written, the active role and the order stand.
      expect(vm.tree.nodeById('home')!.updatedAt, untouched);
      expect(vm.activeRole!.id, 'work');
      expect(chipOrder(), ['work', 'home', 'rest']);
    });

    test('an unchanged value writes nothing', () async {
      await seedWithLogger();

      expect(await vm.setRoleUnfocused('home', false), isTrue);

      expect(counting.writes, 0);
    });

    test('a node that is not a role is refused, and nothing is written',
        () async {
      await seedWithLogger();

      expect(await vm.setRoleUnfocused('task', true), isFalse);
      expect(await vm.setRoleUnfocused('nope', true), isFalse);

      expect(counting.writes, 0);
      expect(vm.tree.nodeById('task')!.unfocused, isFalse);
    });

    test('leaves the activity log empty', () async {
      await seedWithLogger();

      await vm.setRoleUnfocused('home', true);
      await vm.setRoleUnfocused('home', false);
      await vm.setRoleUnfocused('work', true);
      // A later edit of a flagged role logs the edit, never the flag.
      await vm.updateNode(vm.tree.nodeById('work')!);
      await logger.idle;

      expect(await log.recent(), isEmpty);
    });
  });

  group('deleteRole', () {
    test('deleting the active role promotes the next one', () async {
      await seedRoles();

      await vm.deleteRole('work');

      expect(vm.tree.nodeById('work'), isNull);
      expect(vm.activeRole!.id, 'home');
      expect(vm.tree.nodeById('home')!.priority, Priority.critical);
      // Chip order is what it was, minus the role that went.
      expect(chipOrder(), ['home', 'rest']);
    });

    test('deleting an inactive role leaves the red where it is', () async {
      await seedRoles();
      final untouched = vm.tree.nodeById('work')!.updatedAt;

      await vm.deleteRole('rest');

      expect(vm.activeRole!.id, 'work');
      expect(vm.tree.nodeById('work')!.updatedAt, untouched);
      expect(chipOrder(), ['work', 'home']);
    });

    test('the subtree goes with the role', () async {
      await repository.saveNodes([
        role('work', Priority.critical),
        role('task', Priority.high, parentId: 'work'),
        role('home', Priority.high, position: 1),
      ]);
      await vm.load();

      await vm.deleteRole('work');

      expect(vm.tree.nodeById('task'), isNull);
      expect(vm.activeRole!.id, 'home');
    });

    test('a rejected delete promotes nobody', () async {
      await seedRoles();
      final guarded = NodeTreeViewModel(
        _FailingRepository(repository, failWrites: true),
      );
      await guarded.load();

      await guarded.deleteRole('work');

      expect(guarded.tree.nodeById('work')!.priority, Priority.critical);
      expect(guarded.activeRole!.id, 'work');
    });
  });

  group('the default role', () {
    test('an empty tree gets one red Root on load', () async {
      await vm.load();

      expect(vm.tree.roots.map((n) => n.title), ['Root']);
      expect(vm.activeRole!.priority, Priority.critical);
      // Written through the repository, not just held in memory.
      expect((await repository.getAllNodes()).single.title, 'Root');
    });

    test('a tree that already has roles is left alone', () async {
      await seedRoles();
      expect(vm.tree.nodes, hasLength(3));

      await vm.load();

      expect(vm.tree.nodes, hasLength(3));
      expect(vm.activeRole!.id, 'work');
    });

    test('a read that failed creates nothing', () async {
      final guarded = NodeTreeViewModel(
        _FailingRepository(repository, failReads: true),
      );

      await guarded.load();

      expect(guarded.error, isNotNull);
      expect(guarded.tree.isEmpty, isTrue);
      expect(await repository.getAllNodes(), isEmpty);
    });

    /// The create goes through the same write path as everything else, and
    /// that path re-reads the tree when a write is rejected — which must not
    /// turn into an endless retry.
    test('a rejected create does not loop', () async {
      final guarded = NodeTreeViewModel(
        _FailingRepository(repository, failWrites: true),
      );

      await guarded.load();

      expect(guarded.tree.isEmpty, isTrue);
      expect(guarded.error, isNotNull);
      expect(await repository.getAllNodes(), isEmpty);
    });
  });
}
