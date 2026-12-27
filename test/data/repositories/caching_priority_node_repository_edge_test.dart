import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/local/node_cache_store.dart';
import 'package:priority_lists/data/local/outbox_store.dart';
import 'package:priority_lists/data/repositories/caching_priority_node_repository.dart';
import 'package:priority_lists/domain/models/priority_node.dart';
import 'package:priority_lists/presentation/view_models/node_tree_view_model.dart';
import 'package:sembast/sembast_memory.dart';

import '../../support/node_cache_fakes.dart';

void main() {
  late Database db;
  late NodeCacheStore store;
  late FakeRemote remote;
  var dbCount = 0;

  setUp(() async {
    db = await databaseFactoryMemory.openDatabase('caching_edge_${dbCount++}.db');
    store = NodeCacheStore(db);
    remote = FakeRemote();
  });

  tearDown(() => db.close());

  CachingPriorityNodeRepository wrapper() {
    final sync = fakeSync(db, remote: remote);
    addTearDown(sync.dispose);
    return CachingPriorityNodeRepository(
      remote: remote,
      store: store,
      userId: 'alice',
      sync: sync,
    );
  }

  Set<String> ids(List<PriorityNode> nodes) => {for (final n in nodes) n.id};

  test('closing while a background refresh is in flight neither throws nor '
      'pushes', () async {
    await store.replaceAll('alice', [node('a')]);
    remote.nodes['b'] = node('b');
    final repo = wrapper();
    final pushed = <List<PriorityNode>>[];
    repo.serverUpdates.listen(pushed.add);

    final hold = Completer<void>();
    remote.holdRead = hold;
    expect(ids(await repo.getAllNodes()), {'a'});
    final refresh = repo.pendingRefresh!;
    await repo.close();
    hold.complete();
    await refresh;

    expect(pushed, isEmpty);
  });

  test('a closed wrapper starts no further background refreshes', () async {
    await store.replaceAll('alice', [node('a')]);
    final repo = wrapper();
    await repo.close();
    final readsBefore = remote.reads;
    expect(ids(await repo.getAllNodes()), {'a'});
    expect(repo.pendingRefresh, isNull);
    expect(remote.reads, readsBefore);
  });

  test('offline writes succeed locally, are queued, and the cached tree '
      'served afterwards shows them', () async {
    await store.replaceAll('alice', [node('a'), node('b', parentId: 'a')]);
    remote.offline = true;
    final repo = wrapper();
    addTearDown(repo.close);

    await repo.saveNode(node('c'));
    await repo.deleteNode('a');
    expect(ids(await repo.getAllNodes()), {'c'});
    await repo.pendingRefresh;
    expect(ids(await store.load('alice')), {'c'});
    expect(await OutboxStore(db).pendingCount('alice'), 2);
    expect(remote.nodes, isEmpty);
  });

  test('a local database failure fails the write and queues nothing',
      () async {
    await store.replaceAll('alice', [node('a')]);
    final sync = fakeSync(db, remote: remote);
    addTearDown(sync.dispose);
    final repo = CachingPriorityNodeRepository(
      remote: remote,
      store: _BrokenWriteStore(db),
      userId: 'alice',
      sync: sync,
    );
    addTearDown(repo.close);

    await expectLater(repo.saveNode(node('b')), throwsStateError);
    expect(await OutboxStore(db).pendingCount('alice'), 0);
  });

  test('the cache write and the outbox append commit together: a failed '
      'append leaves the cache unchanged', () async {
    await store.replaceAll('alice', [node('a'), node('kid', parentId: 'a')]);
    final sync = fakeSync(db, remote: remote, outbox: _FailingOutbox(db));
    addTearDown(sync.dispose);
    final repo = CachingPriorityNodeRepository(
      remote: remote,
      store: store,
      userId: 'alice',
      sync: sync,
    );
    addTearDown(repo.close);

    await expectLater(repo.saveNode(node('b')), throwsStateError);
    await expectLater(repo.saveNodes([node('a', title: 'A2')]),
        throwsStateError);
    await expectLater(repo.deleteNode('a'), throwsStateError);

    final cached = await store.load('alice');
    expect(ids(cached), {'a', 'kid'});
    expect(cached.firstWhere((n) => n.id == 'a').title, 'a');
    expect(await OutboxStore(db).pendingCount('alice'), 0);
    expect(remote.writes, 0);
  });

  group('NodeTreeViewModel over the real wrapper', () {
    test('another device emptying the tree reaches the screen without the '
        'default role being written', () async {
      await store.replaceAll('alice', [node('root')]);
      // The server no longer has the root: another device deleted it.
      final repo = wrapper();
      addTearDown(repo.close);
      final vm = NodeTreeViewModel(repo, serverUpdates: repo.serverUpdates);
      addTearDown(vm.dispose);

      await vm.load();
      expect(vm.tree.roots.map((n) => n.id), ['root']);
      await repo.pendingRefresh;

      expect(vm.tree.roots, isEmpty);
      expect(remote.writes, 0);
      expect(await store.load('alice'), isEmpty);
    });

    test('a write made offline fails, keeps the cached tree on screen and '
        'leaves the cache unchanged', () async {
      await store.replaceAll('alice', [node('root')]);
      remote
        ..nodes['root'] = node('root')
        ..offline = true;
      final repo = wrapper();
      addTearDown(repo.close);
      final vm = NodeTreeViewModel(repo, serverUpdates: repo.serverUpdates);
      addTearDown(vm.dispose);

      await vm.load();
      await repo.pendingRefresh;
      final added = await vm.addChild(
        parentId: 'root',
        title: 'child',
        priority: node('x').priority,
      );

      expect(added, isNotNull);
      expect(vm.error, isNull);
      expect(vm.tree.roots.map((n) => n.id), ['root']);
      expect(ids(vm.tree.nodes), {'root', added!.id});
      expect(ids(await store.load('alice')), {'root', added.id});
      expect(remote.nodes.keys, ['root']);
    });
  });
}

class _BrokenWriteStore extends NodeCacheStore {
  _BrokenWriteStore(super.db);

  @override
  Future<void> putAllIn(
    Transaction txn,
    String userId,
    List<PriorityNode> nodes,
  ) async =>
      throw StateError('disk full');
}

/// An outbox whose append fails after the cache write in the same
/// transaction.
class _FailingOutbox extends OutboxStore {
  _FailingOutbox(super.db);

  @override
  Future<int> enqueue(
    String userId,
    OutboxOp op, {
    DateTime? queuedAt,
    Future<void> Function(Transaction txn)? alongWith,
  }) =>
      super.enqueue(userId, op, queuedAt: queuedAt, alongWith: (txn) async {
        await alongWith?.call(txn);
        throw StateError('outbox write failed');
      });
}
