import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show ClientException;
import 'package:priority_lists/data/local/node_cache_store.dart';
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

  Set<String> ids(List<PriorityNode> nodes) => {for (final n in nodes) n.id};

  test('closing while a background refresh is in flight neither throws nor '
      'pushes', () async {
    await store.replaceAll('alice', [node('a')]);
    remote.nodes['b'] = node('b');
    final repo = CachingPriorityNodeRepository(
      remote: remote,
      store: store,
      userId: 'alice',
    );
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
    final repo = CachingPriorityNodeRepository(
      remote: remote,
      store: store,
      userId: 'alice',
    );
    await repo.close();
    final readsBefore = remote.reads;
    expect(ids(await repo.getAllNodes()), {'a'});
    expect(repo.pendingRefresh, isNull);
    expect(remote.reads, readsBefore);
  });

  test('offline writes fail without touching the cache, and the cached tree '
      'is still served afterwards', () async {
    await store.replaceAll('alice', [node('a'), node('b', parentId: 'a')]);
    remote.offline = true;
    final repo = CachingPriorityNodeRepository(
      remote: remote,
      store: store,
      userId: 'alice',
    );
    addTearDown(repo.close);

    await expectLater(
        repo.saveNode(node('c')), throwsA(isA<ClientException>()));
    await expectLater(repo.deleteNode('a'), throwsA(isA<ClientException>()));
    expect(ids(await repo.getAllNodes()), {'a', 'b'});
    await repo.pendingRefresh;
    expect(ids(await store.load('alice')), {'a', 'b'});
  });

  group('NodeTreeViewModel over the real wrapper', () {
    test('another device emptying the tree reaches the screen without the '
        'default role being written', () async {
      await store.replaceAll('alice', [node('root')]);
      // The server no longer has the root: another device deleted it.
      final repo = CachingPriorityNodeRepository(
        remote: remote,
        store: store,
        userId: 'alice',
      );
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
      final repo = CachingPriorityNodeRepository(
        remote: remote,
        store: store,
        userId: 'alice',
      );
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

      expect(added, isNull);
      expect(vm.error, isNotNull);
      expect(vm.tree.roots.map((n) => n.id), ['root']);
      expect(ids(vm.tree.nodes), {'root'});
      expect(ids(await store.load('alice')), {'root'});
    });
  });
}
