import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/local/node_cache_store.dart';
import 'package:priority_lists/data/repositories/caching_priority_node_repository.dart';
import 'package:priority_lists/domain/models/priority_node.dart';
import 'package:sembast/sembast_memory.dart';

import '../../support/node_cache_fakes.dart';

/// The retry after a cut-short refresh is re-armed when the retry itself is
/// cut short, even when its own cache commit changed nothing or was aborted
/// inside the transaction.
void main() {
  late Database db;
  late _HookedStore store;
  var dbCount = 0;

  setUp(() async {
    db = await databaseFactoryMemory.openDatabase('rearm_${dbCount++}.db');
    store = _HookedStore(db);
    await store.replaceAll('alice', [node('a')]);
  });

  tearDown(() => db.close());

  Set<String> ids(List<PriorityNode> nodes) => {for (final n in nodes) n.id};

  Future<void> settle() async {
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  CachingPriorityNodeRepository wrapper(FakeRemote remote) {
    final repo = CachingPriorityNodeRepository(
      remote: remote,
      store: store,
      userId: 'alice',
    );
    addTearDown(repo.close);
    return repo;
  }

  test('a retry whose commit changed nothing but was cut short after it is '
      're-armed', () async {
    final remote = FakeRemote([node('a'), node('other-device')]);
    final repo = wrapper(remote);
    final updates = <List<PriorityNode>>[];
    repo.serverUpdates.listen(updates.add);

    final writes = <Future<void>>[];
    // R1 commits the other device's node; W1 cuts it short.
    store.afterCommit = () {
      writes.add(repo.saveNode(node('mine')));
      // The retry's commit is a no-op (the cache already mirrors W1), and W2
      // cuts it short right after.
      store.afterCommit = () => writes.add(repo.saveNode(node('mine-2')));
    };
    await repo.getAllNodes();
    for (var i = 0; i < 5; i++) {
      await settle();
      await Future.wait(writes);
      await repo.pendingRefresh;
    }

    expect(remote.reads, 3, reason: 'refresh, retry, and the re-armed retry');
    expect(updates.map(ids), [
      {'a', 'other-device', 'mine', 'mine-2'},
    ]);
    expect(ids(await store.load('alice')),
        {'a', 'other-device', 'mine', 'mine-2'});
    expect(repo.pendingRefresh, isNull);
  });

  test('a retry whose commit is aborted inside the transaction by a write is '
      're-armed', () async {
    final remote = FakeRemote([node('a'), node('other-device')]);
    final repo = wrapper(remote);
    final updates = <List<PriorityNode>>[];
    repo.serverUpdates.listen(updates.add);

    final writes = <Future<void>>[];
    store.afterCommit = () {
      writes.add(repo.saveNode(node('mine')));
      // The retry passes the pre-commit check; W2 starts before the
      // transaction checks onlyIf, so nothing is written.
      store.beforeReplace = () => writes.add(repo.saveNode(node('mine-2')));
    };
    await repo.getAllNodes();
    for (var i = 0; i < 5; i++) {
      await settle();
      await Future.wait(writes);
      await repo.pendingRefresh;
    }

    expect(store.aborted, 1, reason: 'the retry commit was aborted');
    expect(remote.reads, 3);
    expect(updates.map(ids), [
      {'a', 'other-device', 'mine', 'mine-2'},
    ]);
    expect(repo.pendingRefresh, isNull);
  });

  test('a refresh aborted inside the transaction while the UI is current '
      'does not schedule a retry', () async {
    final remote = FakeRemote([node('a'), node('other-device')]);
    final repo = wrapper(remote);
    final updates = <List<PriorityNode>>[];
    repo.serverUpdates.listen(updates.add);

    final writes = <Future<void>>[];
    store.beforeReplace = () => writes.add(repo.saveNode(node('mine')));
    await repo.getAllNodes();
    await settle();
    await Future.wait(writes);
    await repo.pendingRefresh;
    await settle();

    expect(store.aborted, 1);
    expect(remote.reads, 1, reason: 'nothing reached the cache, so no retry');
    expect(updates, isEmpty);
    expect(ids(await store.load('alice')), {'a', 'mine'});
  });
}

class _HookedStore extends NodeCacheStore {
  void Function()? afterCommit;
  void Function()? beforeReplace;
  int aborted = 0;

  _HookedStore(super.db);

  @override
  Future<bool> replaceAll(
    String userId,
    List<PriorityNode> nodes, {
    bool Function()? onlyIf,
  }) async {
    final before = beforeReplace;
    beforeReplace = null;
    before?.call();
    final changed = await super.replaceAll(userId, nodes, onlyIf: () {
      final ok = onlyIf == null || onlyIf();
      if (!ok) aborted++;
      return ok;
    });
    final hook = afterCommit;
    afterCommit = null;
    hook?.call();
    return changed;
  }
}
