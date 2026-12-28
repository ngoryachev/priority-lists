import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/repositories/caching_priority_node_repository.dart';
import 'package:priority_lists/data/services/sync_service.dart';
import 'package:priority_lists/domain/models/priority_node.dart';
import 'package:sembast/sembast_memory.dart';

import '../../support/node_cache_fakes.dart';

/// Edge cases of the retry that follows a background refresh cut short by a
/// write after its cache commit.
void main() {
  late Database db;
  late HookedNodeCacheStore store;
  late SyncService sync;
  late FakeScheduler scheduler;
  var dbCount = 0;

  setUp(() async {
    db = await databaseFactoryMemory.openDatabase('retry_${dbCount++}.db');
    store = HookedNodeCacheStore(db);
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
    scheduler = FakeScheduler();
    sync = fakeSync(db, remote: remote, scheduler: scheduler);
    final repo = CachingPriorityNodeRepository(
      remote: remote,
      store: store,
      userId: 'alice',
      sync: sync,
    );
    addTearDown(() async {
      sync.dispose();
      await repo.close();
    });
    return repo;
  }

  test('a write that finishes before the refresh resumes still triggers the '
      'retry', () async {
    final remote = FakeRemote([node('a'), node('other-device')]);
    final repo = wrapper(remote);
    final updates = <List<PriorityNode>>[];
    repo.serverUpdates.listen(updates.add);

    Future<void>? write;
    store.afterCommit = () => write = repo.saveNode(node('mine'));
    await repo.getAllNodes();
    await repo.pendingRefresh;
    await write;
    await settle();
    await repo.pendingRefresh;

    expect(remote.reads, 2, reason: 'the first refresh plus one retry');
    expect(updates.map(ids), [
      {'a', 'other-device', 'mine'},
    ]);
  });

  test('a retry cut short by another write is re-armed and still reaches '
      'the UI', () async {
    final remote = FakeRemote([node('a'), node('other-device')]);
    final repo = wrapper(remote);
    final updates = <List<PriorityNode>>[];
    repo.serverUpdates.listen(updates.add);

    // R1 commits the other device's node, then W1 cuts it short; the retry's
    // read is held.
    final hold = Completer<void>();
    Future<void>? first;
    store.afterCommit = () {
      remote.holdRead = hold;
      first = repo.saveNode(node('mine'));
    };
    await repo.getAllNodes();
    await repo.pendingRefresh;
    await first;
    await settle();
    expect(remote.reads, 2, reason: 'the retry is reading');

    // W2 starts and finishes while the retry reads.
    await repo.saveNode(node('mine-2'));
    hold.complete();
    await settle();
    await repo.pendingRefresh;

    expect(remote.reads, 3, reason: 'the cut-short retry ran once more');
    expect(updates.map(ids), [
      {'a', 'other-device', 'mine', 'mine-2'},
    ]);
    expect(repo.pendingRefresh, isNull);
  });

  test('a retry that fails offline is not repeated', () async {
    final remote = FakeRemote([node('a'), node('other-device')]);
    final repo = wrapper(remote);
    final updates = <List<PriorityNode>>[];
    repo.serverUpdates.listen(updates.add);

    final gate = Completer<void>();
    Future<void>? write;
    store.afterCommit = () {
      store.writeGate = gate;
      write = repo.saveNode(node('mine'));
    };
    await repo.getAllNodes();
    await repo.pendingRefresh;

    // The network drops while the local write is still held, before the
    // retry reads.
    gate.future.then((_) => remote.offline = true);
    gate.complete();
    await write;
    await repo.pendingRefresh;
    await settle();

    expect(remote.reads, 2);
    expect(updates, isEmpty);
    expect(repo.pendingRefresh, isNull);
    expect(ids(await store.load('alice')), {'a', 'other-device', 'mine'});
  });

  test('a write the server refuses stays on screen until it is set aside',
      () async {
    final remote = FakeRemote([node('a'), node('other-device')]);
    final repo = wrapper(remote);
    final updates = <List<PriorityNode>>[];
    repo.serverUpdates.listen(updates.add);

    final gate = Completer<void>();
    Future<void>? write;
    store.afterCommit = () {
      store.writeGate = gate;
      write = repo.saveNode(node('mine'));
    };
    await repo.getAllNodes();
    await repo.pendingRefresh;

    remote.rejectWrites = true;
    gate.complete();
    await write;
    await repo.pendingRefresh;
    await settle();

    expect(updates.map(ids), [
      {'a', 'other-device', 'mine'},
    ], reason: 'still queued, so laid over the server tree');

    // Refused for good: the next refresh shows the server's tree.
    await sync.whenIdle();
    for (var i = 0; i < 2; i++) {
      scheduler.fireAll();
      await sync.whenIdle();
    }
    expect(sync.status.value, SyncStatus.unsent);
    expect(sync.unsentCount.value, 1);

    await repo.getAllNodes();
    await repo.pendingRefresh;
    expect(updates.map(ids).last, {'a', 'other-device'});
    expect(ids(await store.load('alice')), {'a', 'other-device'});
  });

  test('a read handed the cache in between makes the retry stay silent when '
      'nothing else changed', () async {
    final remote = FakeRemote([node('a'), node('other-device')]);
    final repo = wrapper(remote);
    final updates = <List<PriorityNode>>[];
    repo.serverUpdates.listen(updates.add);

    final gate = Completer<void>();
    Future<void>? write;
    store.afterCommit = () {
      store.writeGate = gate;
      write = repo.saveNode(node('mine'));
    };
    await repo.getAllNodes();
    await repo.pendingRefresh;

    // The UI re-reads (resume) while the write is still in flight: it gets
    // the cache, which already holds the other device's node.
    expect(ids(await repo.getAllNodes()), {'a', 'other-device'});

    gate.complete();
    await write;
    await settle();
    await repo.pendingRefresh;

    expect(updates, isEmpty);
    expect(ids(await store.load('alice')), {'a', 'other-device', 'mine'});
  });

  test('a later server change after the retry is still pushed', () async {
    final remote = FakeRemote([node('a'), node('other-device')]);
    final repo = wrapper(remote);
    final updates = <List<PriorityNode>>[];
    repo.serverUpdates.listen(updates.add);

    final gate = Completer<void>();
    Future<void>? write;
    store.afterCommit = () {
      store.writeGate = gate;
      write = repo.saveNode(node('mine'));
    };
    await repo.getAllNodes();
    await repo.pendingRefresh;
    gate.complete();
    await write;
    await settle();
    await repo.pendingRefresh;
    expect(updates, hasLength(1));

    // No change on the server: nothing more is pushed.
    await repo.getAllNodes();
    await repo.pendingRefresh;
    expect(updates, hasLength(1));

    remote.nodes['third'] = node('third');
    await repo.getAllNodes();
    await repo.pendingRefresh;
    expect(updates.map(ids).last, {'a', 'other-device', 'mine', 'third'});
    expect(updates, hasLength(2));
  });
}
