import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/local/node_cache_store.dart';
import 'package:priority_lists/data/repositories/caching_priority_node_repository.dart';
import 'package:priority_lists/domain/models/priority.dart';
import 'package:priority_lists/domain/models/priority_node.dart';
import 'package:priority_lists/presentation/view_models/node_tree_view_model.dart';
import 'package:sembast/sembast_memory.dart';

import '../../support/node_cache_fakes.dart';

/// The tree view model over `CachingPriorityNodeRepository`: what an offline
/// launch shows, and how fresh server data reaches the screen.
void main() {
  late Database db;
  late NodeCacheStore store;
  late FakeRemote remote;
  var dbCount = 0;

  setUp(() async {
    db = await databaseFactoryMemory.openDatabase('vm_offline_${dbCount++}.db');
    store = NodeCacheStore(db);
    remote = FakeRemote();
  });

  tearDown(() => db.close());

  final role = node('role', priority: Priority.critical);

  ({CachingPriorityNodeRepository repo, NodeTreeViewModel vm}) build() {
    final sync = fakeSync(db, remote: remote);
    final repo = CachingPriorityNodeRepository(
      remote: remote,
      store: store,
      userId: 'alice',
      sync: sync,
    );
    final vm = NodeTreeViewModel(
      repo,
      serverUpdates: repo.serverUpdates,
      minRefreshAge: Duration.zero,
    );
    addTearDown(() async {
      vm.dispose();
      sync.dispose();
      await repo.close();
    });
    return (repo: repo, vm: vm);
  }

  Set<String> visible(NodeTreeViewModel vm) =>
      {for (final n in vm.tree.nodes) n.id};

  test('offline with a cache: the cached tree is shown and nothing is written',
      () async {
    await store.replaceAll('alice', [role, node('task', parentId: 'role')]);
    remote.offline = true;
    final (:repo, :vm) = build();

    await vm.load();
    await repo.pendingRefresh;

    expect(vm.error, isNull);
    expect(visible(vm), {'role', 'task'});
    expect(remote.writes, 0);
  });

  test('offline with an empty cache: an error, and no default role is written',
      () async {
    remote.offline = true;
    final (:repo, :vm) = build();

    await vm.load();

    expect(vm.error, isNotNull);
    expect(vm.tree.roots, isEmpty);
    expect(remote.writes, 0);
    expect(await store.load('alice'), isEmpty);
  });

  test('newer server data replaces the visible tree', () async {
    await store.replaceAll('alice', [role, node('stale', parentId: 'role')]);
    remote = FakeRemote([role, node('fresh', parentId: 'role')]);
    final (:repo, :vm) = build();
    var notified = 0;
    vm.addListener(() => notified++);

    await vm.load();
    expect(visible(vm), {'role', 'stale'});
    final before = notified;

    await repo.pendingRefresh;

    expect(visible(vm), {'role', 'fresh'});
    expect(notified, greaterThan(before));
    expect(remote.writes, 0);
  });

  test('an edit made after the read started survives its late result',
      () async {
    await store.replaceAll('alice', [role]);
    remote = FakeRemote([role]);
    final (:repo, :vm) = build();

    final hold = Completer<void>();
    remote.holdRead = hold;
    await vm.load();

    final added = await vm.addChild(
      parentId: 'role',
      title: 'mine',
      priority: Priority.medium,
    );
    expect(added, isNotNull);
    // The held read answers with a tree from before the edit.
    remote.nodes
      ..remove(added!.id)
      ..['elsewhere'] = node('elsewhere', parentId: 'role');
    hold.complete();
    await repo.pendingRefresh;

    expect(visible(vm), contains(added.id));
    expect(visible(vm), isNot(contains('elsewhere')));
    expect(
      {for (final n in await store.load('alice')) n.id},
      contains(added.id),
    );
  });

  test('refresh() still brings in what another device wrote', () async {
    await store.replaceAll('alice', [role]);
    remote = FakeRemote([role]);
    final (:repo, :vm) = build();
    await vm.load();
    await repo.pendingRefresh;

    remote.nodes['other-device'] = node('other-device', parentId: 'role');
    await vm.refresh();
    await repo.pendingRefresh;

    expect(visible(vm), contains('other-device'));
  });

  test('a server update that lands during load() is not overwritten by it',
      () async {
    final updates = StreamController<List<PriorityNode>>.broadcast(sync: true);
    final gate = Completer<List<PriorityNode>>();
    final repo = _HeldReadRepository(gate.future);
    final vm = NodeTreeViewModel(repo, serverUpdates: updates.stream);
    addTearDown(() {
      vm.dispose();
      updates.close();
    });

    final loading = vm.load();
    updates.add([role, node('fresh', parentId: 'role')]);
    gate.complete([role, node('older', parentId: 'role')]);
    await loading;

    expect(visible(vm), {'role', 'fresh'});
  });
}

class _HeldReadRepository extends FakeRemote {
  final Future<List<PriorityNode>> answer;

  _HeldReadRepository(this.answer);

  @override
  Future<List<PriorityNode>> getAllNodes() => answer;
}
