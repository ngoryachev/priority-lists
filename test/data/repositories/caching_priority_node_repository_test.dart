import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show ClientException;
import 'package:priority_lists/data/local/node_cache_store.dart';
import 'package:priority_lists/data/local/outbox_store.dart';
import 'package:priority_lists/data/repositories/caching_priority_node_repository.dart';
import 'package:priority_lists/data/services/sync_service.dart';
import 'package:priority_lists/domain/models/priority_node.dart';
import 'package:sembast/sembast_memory.dart';

import '../../support/node_cache_fakes.dart';

void main() {
  late Database db;
  late NodeCacheStore store;
  late FakeRemote remote;
  late FakeScheduler scheduler;
  var dbCount = 0;

  setUp(() async {
    db = await databaseFactoryMemory.openDatabase('caching_${dbCount++}.db');
    store = NodeCacheStore(db);
    remote = FakeRemote();
    scheduler = FakeScheduler();
  });

  tearDown(() => db.close());

  /// The sync service of the last [wrapper], to wait for its drain.
  late SyncService sync;

  CachingPriorityNodeRepository wrapper({
    String userId = 'alice',
    NodeCacheStore? cache,
    FakeRemote? server,
  }) {
    sync = fakeSync(
      db,
      remote: server ?? remote,
      userId: userId,
      scheduler: scheduler,
    );
    final repo = CachingPriorityNodeRepository(
      remote: server ?? remote,
      store: cache ?? store,
      userId: userId,
      sync: sync,
    );
    addTearDown(() async {
      sync.dispose();
      await repo.close();
    });
    return repo;
  }

  Future<List<String>> queued([String userId = 'alice']) async => [
        for (final e in await OutboxStore(db).pending(userId))
          switch (e.op) {
            SaveNodeOp(:final node) => 'save:${node.id}',
            SaveNodesOp(:final nodes) =>
              'saveAll:${nodes.map((n) => n.id).join(',')}',
            DeleteNodeOp(:final id) => 'delete:$id',
            AppendLogOp(:final event) => 'log:${event.id}',
          },
      ];

  Set<String> ids(List<PriorityNode> nodes) => {for (final n in nodes) n.id};

  group('no network at startup', () {
    test('the cached tree is served', () async {
      await store.replaceAll('alice', [node('a'), node('b')]);
      remote.offline = true;
      final repo = wrapper();

      expect(ids(await repo.getAllNodes()), {'a', 'b'});
      // The background refresh fails quietly and changes nothing.
      await repo.pendingRefresh;
      expect(ids(await store.load('alice')), {'a', 'b'});
    });

    test('an empty cache rethrows the server error instead of an empty list',
        () async {
      remote.offline = true;
      final repo = wrapper();

      await expectLater(repo.getAllNodes(), throwsA(isA<ClientException>()));
      expect(await store.load('alice'), isEmpty);
    });
  });

  test('an empty cache waits for the server and stores its answer', () async {
    remote = FakeRemote([node('a')]);
    final repo = wrapper();

    expect(ids(await repo.getAllNodes()), {'a'});
    expect(ids(await store.load('alice')), {'a'});
  });

  test('newer server data replaces the cache, deletions included, and is '
      'pushed as an update', () async {
    await store.replaceAll('alice', [node('a'), node('stale')]);
    remote = FakeRemote([node('a', title: 'A2'), node('new')]);
    final repo = wrapper();
    final updates = <List<PriorityNode>>[];
    repo.serverUpdates.listen(updates.add);

    // Answered from the cache first.
    expect(ids(await repo.getAllNodes()), {'a', 'stale'});
    await repo.pendingRefresh;

    final cached = await store.load('alice');
    expect(ids(cached), {'a', 'new'});
    expect(cached.firstWhere((n) => n.id == 'a').title, 'A2');
    expect(updates, hasLength(1));
    expect(ids(updates.single), {'a', 'new'});
  });

  test('a server answer equal to the cache pushes nothing', () async {
    await store.replaceAll('alice', [node('a')]);
    remote = FakeRemote([node('a')]);
    final repo = wrapper();
    final updates = <List<PriorityNode>>[];
    repo.serverUpdates.listen(updates.add);

    await repo.getAllNodes();
    await repo.pendingRefresh;

    expect(updates, isEmpty);
  });

  group('local-first writes', () {
    test('saveNode, saveNodes and deleteNode land in the cache and the outbox '
        'at once, even offline, and reach the server once it is back',
        () async {
      await store.replaceAll(
          'alice', [node('root'), node('kid', parentId: 'root')]);
      remote = FakeRemote([node('root'), node('kid', parentId: 'root')])
        ..offline = true;
      final repo = wrapper();

      await repo.saveNode(node('one'));
      expect(ids(await store.load('alice')), {'root', 'kid', 'one'});

      await repo.saveNodes([node('two'), node('one', title: 'ONE')]);
      final afterBatch = await store.load('alice');
      expect(ids(afterBatch), {'root', 'kid', 'one', 'two'});
      expect(afterBatch.firstWhere((n) => n.id == 'one').title, 'ONE');

      await repo.deleteNode('root');
      expect(ids(await store.load('alice')), {'one', 'two'},
          reason: 'the subtree goes with it, as on the server');
      expect(await queued(), ['save:one', 'saveAll:two,one', 'delete:root']);
      expect(remote.writeLog, isEmpty);

      remote.offline = false;
      sync.kick();
      await sync.whenIdle();
      expect(remote.writeLog, ['save:one', 'saveAll:two,one', 'delete:root']);
      expect(ids(remote.nodes.values.toList()), {'one', 'two'});
      expect(await queued(), isEmpty);
    });

    test('a write does not wait for the server', () async {
      await store.replaceAll('alice', [node('a')]);
      final repo = wrapper();
      final hold = remote.holdWrite = Completer<void>();

      await repo.saveNode(node('b'));

      expect(ids(await store.load('alice')), {'a', 'b'});
      expect(remote.writeLog, isEmpty, reason: 'the send is still held');
      // Released, so no request is left running into the next test.
      hold.complete();
      await sync.whenIdle();
    });

    test('a write the server refuses stays local and is set aside after the '
        'retries', () async {
      await store.replaceAll('alice', [node('a')]);
      final repo = wrapper();
      remote.rejectWrites = true;

      await repo.saveNode(node('b'));
      await sync.whenIdle();
      expect(ids(await store.load('alice')), {'a', 'b'});
      for (var i = 0; i < 2; i++) {
        scheduler.fireAll();
        await sync.whenIdle();
      }

      expect(await queued(), isEmpty);
      expect(await OutboxStore(db).unsentCount('alice'), 1);
      expect(sync.status.value, SyncStatus.unsent);
    });
  });

  group('pending edits under a background refresh', () {
    test('are laid over the server tree in the cache and in the update',
        () async {
      await store.replaceAll('alice', [node('a'), node('b')]);
      remote = FakeRemote([node('a'), node('b')]);
      final repo = wrapper();
      final updates = <List<PriorityNode>>[];
      repo.serverUpdates.listen(updates.add);

      // The server answers reads but will not take writes for now.
      remote.failNext.addAll(List.filled(5, postgrestError('503')));
      await repo.saveNode(node('a', title: 'mine'));
      await repo.saveNode(node('new'));
      await sync.whenIdle();
      expect(await queued(), ['save:a', 'save:new']);

      remote.nodes['other-device'] = node('other-device');
      await repo.getAllNodes();
      await repo.pendingRefresh;

      final cached = await store.load('alice');
      expect(ids(cached), {'a', 'b', 'new', 'other-device'});
      expect(cached.firstWhere((n) => n.id == 'a').title, 'mine');
      expect(updates, hasLength(1));
      expect(ids(updates.single), {'a', 'b', 'new', 'other-device'});
      expect(updates.single.firstWhere((n) => n.id == 'a').title, 'mine');
    });

    test('a pending delete keeps the subtree hidden', () async {
      final tree = [
        node('root'),
        node('kid', parentId: 'root'),
        node('grandkid', parentId: 'kid'),
        node('other'),
      ];
      await store.replaceAll('alice', tree);
      remote = FakeRemote(tree)
        ..failNext.addAll(List.filled(5, postgrestError('503')));
      final repo = wrapper();
      final updates = <List<PriorityNode>>[];
      repo.serverUpdates.listen(updates.add);

      await repo.deleteNode('kid');
      await sync.whenIdle();
      remote.nodes
        ..['under-kid'] = node('under-kid', parentId: 'kid')
        ..['fresh'] = node('fresh', parentId: 'root');
      await repo.getAllNodes();
      await repo.pendingRefresh;

      expect(ids(await store.load('alice')), {'root', 'other', 'fresh'});
      expect(ids(updates.single), {'root', 'other', 'fresh'});
    });

    test('an operation sent while the read was in flight is still laid over '
        'a read that predates it', () async {
      await store.replaceAll('alice', [node('a')]);
      remote = FakeRemote([node('a')]);
      final repo = wrapper();

      final sending = Completer<void>();
      remote.holdWrite = sending;
      await repo.saveNode(node('mine'));
      await pumpEventQueue();

      final reading = Completer<void>();
      remote.holdRead = reading;
      await repo.getAllNodes();
      // The outbox delivers 'mine' and drops it while the read is held.
      sending.complete();
      await sync.whenIdle();
      expect(await queued(), isEmpty);
      // The held read answers with a tree from before the write.
      remote.nodes
        ..remove('mine')
        ..['other-device'] = node('other-device');
      reading.complete();
      await repo.pendingRefresh;

      expect(ids(await store.load('alice')), {'a', 'mine', 'other-device'});
    });

    test('an empty cache read lays pending operations over the server tree',
        () async {
      remote = FakeRemote([node('a')])..failNext.add(postgrestError('503'));
      final repo = wrapper();
      await repo.saveNode(node('b'));
      await sync.whenIdle();
      await store.replaceAll('alice', const []);

      expect(ids(await repo.getAllNodes()), {'a', 'b'});
      expect(ids(await store.load('alice')), {'a', 'b'});
    });
  });

  group('reachability', () {
    test('a failed refresh with nothing queued is retried until the server '
        'is back, and offline clears without any write', () async {
      await store.replaceAll('alice', [node('a')]);
      remote = FakeRemote([node('a')])..offline = true;
      final repo = wrapper();
      sync.probe = repo.refreshInBackground;

      await repo.getAllNodes();
      await repo.pendingRefresh;
      expect(sync.status.value, SyncStatus.offline);
      expect(sync.retryScheduled, isTrue);

      remote.offline = false;
      scheduler.fireAll();
      await sync.whenIdle();
      await repo.pendingRefresh;
      await sync.whenIdle();

      expect(sync.status.value, SyncStatus.synced);
      expect(sync.retryScheduled, isFalse);
      expect(remote.writes, 0);
    });

    test('a refresh that fails offline shows offline; one that succeeds '
        'clears it and sends at once', () async {
      await store.replaceAll('alice', [node('a')]);
      remote = FakeRemote([node('a')])..offline = true;
      final repo = wrapper();

      await repo.saveNode(node('b'));
      await sync.whenIdle();
      await repo.getAllNodes();
      await repo.pendingRefresh;
      expect(sync.status.value, SyncStatus.offline);
      expect(sync.retryScheduled, isTrue);

      remote.offline = false;
      await repo.getAllNodes();
      await repo.pendingRefresh;
      await sync.whenIdle();

      expect(remote.writeLog, ['save:b']);
      expect(sync.status.value, SyncStatus.synced);
    });
  });

  test("another user's cache is never shown", () async {
    await store.replaceAll('alice', [node('alice-root')]);
    remote.offline = true;
    final bob = wrapper(userId: 'bob');

    await expectLater(bob.getAllNodes(), throwsA(isA<ClientException>()),
        reason: "bob has no cache of his own, and alice's is not his");

    remote
      ..offline = false
      ..nodes['bob-root'] = node('bob-root');
    expect(ids(await bob.getAllNodes()), {'bob-root'});
    expect(ids(await store.load('alice')), {'alice-root'},
        reason: "bob's read does not touch alice's cache");
    expect(ids(await store.load('bob')), {'bob-root'});
  });

  group('a late background result', () {
    test('is dropped when a write finished while it was in flight', () async {
      await store.replaceAll('alice', [node('a')]);
      remote = FakeRemote([node('a')]);
      final repo = wrapper();
      final updates = <List<PriorityNode>>[];
      repo.serverUpdates.listen(updates.add);

      final hold = Completer<void>();
      remote.holdRead = hold;
      await repo.getAllNodes();
      // The read is now in flight; it captured the tree without 'b'.
      final staleSnapshot = remote.nodes.values.toList();

      await repo.saveNode(node('b'));
      // Make the held read answer with what it saw when it started.
      remote.nodes
        ..clear()
        ..addEntries(staleSnapshot.map((n) => MapEntry(n.id, n)))
        ..addAll({'other': node('other')});
      hold.complete();
      await repo.pendingRefresh;

      expect(updates, isEmpty);
      expect(ids(await store.load('alice')), {'a', 'b'},
          reason: 'the edit is not overwritten by the older read');
    });

    test('is dropped when a write started and is still in flight', () async {
      final slowStore = HookedNodeCacheStore(db);
      await slowStore.replaceAll('alice', [node('a')]);
      remote = FakeRemote([node('a'), node('x')]);
      final repo = wrapper(cache: slowStore);
      final updates = <List<PriorityNode>>[];
      repo.serverUpdates.listen(updates.add);

      final hold = Completer<void>();
      remote.holdRead = hold;
      await repo.getAllNodes();
      final gate = slowStore.writeGate = Completer<void>();
      final write = repo.saveNode(node('b'));
      hold.complete();
      await repo.pendingRefresh;
      expect(updates, isEmpty);
      expect(ids(await slowStore.load('alice')), {'a'});

      gate.complete();
      await write;
      expect(ids(await slowStore.load('alice')), {'a', 'b'});
    });

    test('is applied when no write overlapped it', () async {
      await store.replaceAll('alice', [node('a')]);
      remote = FakeRemote([node('a'), node('b')]);
      final repo = wrapper();
      final updates = <List<PriorityNode>>[];
      repo.serverUpdates.listen(updates.add);

      final hold = Completer<void>();
      remote.holdRead = hold;
      await repo.getAllNodes();
      hold.complete();
      await repo.pendingRefresh;

      expect(updates.map(ids), [
        {'a', 'b'},
      ]);
    });
  });

  test('a refresh cut short after its cache commit is re-emitted once the '
      'write settles', () async {
    final hookedStore = HookedNodeCacheStore(db);
    await hookedStore.replaceAll('alice', [node('a')]);
    remote = FakeRemote([node('a'), node('other-device')]);
    final repo = wrapper(cache: hookedStore);
    final updates = <List<PriorityNode>>[];
    repo.serverUpdates.listen(updates.add);

    // A tap lands between the cache commit and the emit; its local write is
    // held.
    final gate = Completer<void>();
    Future<void>? write;
    hookedStore.afterCommit = () {
      hookedStore.writeGate = gate;
      write = repo.saveNode(node('mine'));
    };
    await repo.getAllNodes();
    await repo.pendingRefresh;
    expect(updates, isEmpty, reason: 'the overlapped result is not emitted');
    expect(ids(await hookedStore.load('alice')), {'a', 'other-device'});

    // The write finishes; the retry brings the UI up to date even though the
    // cache already held the other device's node.
    gate.complete();
    await write;
    await repo.pendingRefresh;
    expect(updates.map(ids), [
      {'a', 'other-device', 'mine'},
    ]);
  });

  test('only one background refresh runs at a time', () async {
    await store.replaceAll('alice', [node('a')]);
    remote = FakeRemote([node('a')]);
    final repo = wrapper();

    final hold = Completer<void>();
    remote.holdRead = hold;
    await repo.getAllNodes();
    await repo.getAllNodes();
    await repo.getAllNodes();
    hold.complete();
    await repo.pendingRefresh;

    expect(remote.reads, 1);
  });
}
