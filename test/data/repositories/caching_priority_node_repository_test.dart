import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show ClientException;
import 'package:priority_lists/data/local/node_cache_store.dart';
import 'package:priority_lists/data/repositories/caching_priority_node_repository.dart';
import 'package:priority_lists/domain/models/priority_node.dart';
import 'package:sembast/sembast_memory.dart';

import '../../support/node_cache_fakes.dart';

void main() {
  late Database db;
  late NodeCacheStore store;
  late FakeRemote remote;
  var dbCount = 0;

  setUp(() async {
    db = await databaseFactoryMemory.openDatabase('caching_${dbCount++}.db');
    store = NodeCacheStore(db);
    remote = FakeRemote();
  });

  tearDown(() => db.close());

  CachingPriorityNodeRepository wrapper([String userId = 'alice']) {
    final repo = CachingPriorityNodeRepository(
      remote: remote,
      store: store,
      userId: userId,
    );
    addTearDown(repo.close);
    return repo;
  }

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

  group('write-through', () {
    test('saveNode, saveNodes and deleteNode reach the cache after the server',
        () async {
      await store.replaceAll('alice', [node('root'), node('kid', parentId: 'root')]);
      remote = FakeRemote([node('root'), node('kid', parentId: 'root')]);
      final repo = wrapper();

      await repo.saveNode(node('one'));
      expect(remote.nodes.keys, contains('one'));
      expect(ids(await store.load('alice')), {'root', 'kid', 'one'});

      await repo.saveNodes([node('two'), node('one', title: 'ONE')]);
      final afterBatch = await store.load('alice');
      expect(ids(afterBatch), {'root', 'kid', 'one', 'two'});
      expect(afterBatch.firstWhere((n) => n.id == 'one').title, 'ONE');

      await repo.deleteNode('root');
      expect(ids(await store.load('alice')), {'one', 'two'},
          reason: 'the subtree goes with it, as on the server');
    });

    test('a write the server rejects is rethrown and leaves the cache alone',
        () async {
      await store.replaceAll('alice', [node('a')]);
      final repo = wrapper();

      remote.rejectWrites = true;
      await expectLater(repo.saveNode(node('b')), throwsStateError);
      await expectLater(repo.saveNodes([node('c')]), throwsStateError);
      await expectLater(repo.deleteNode('a'), throwsStateError);

      remote
        ..rejectWrites = false
        ..offline = true;
      await expectLater(
          repo.saveNode(node('d')), throwsA(isA<ClientException>()));

      expect(ids(await store.load('alice')), {'a'});
    });
  });

  test("another user's cache is never shown", () async {
    await store.replaceAll('alice', [node('alice-root')]);
    remote.offline = true;
    final bob = wrapper('bob');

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
      await store.replaceAll('alice', [node('a')]);
      final slowRemote = _SlowWriteRemote([node('a'), node('x')]);
      final repo = CachingPriorityNodeRepository(
        remote: slowRemote,
        store: store,
        userId: 'alice',
      );
      addTearDown(repo.close);
      final updates = <List<PriorityNode>>[];
      repo.serverUpdates.listen(updates.add);

      final hold = Completer<void>();
      slowRemote.holdRead = hold;
      await repo.getAllNodes();
      final write = repo.saveNode(node('b'));
      hold.complete();
      await repo.pendingRefresh;
      expect(updates, isEmpty);
      expect(ids(await store.load('alice')), {'a'});

      slowRemote.writeGate.complete();
      await write;
      expect(ids(await store.load('alice')), {'a', 'b'});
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
    final hookedStore = _AfterCommitStore(db);
    await hookedStore.replaceAll('alice', [node('a')]);
    final slowRemote = _SlowWriteRemote([node('a'), node('other-device')]);
    final repo = CachingPriorityNodeRepository(
      remote: slowRemote,
      store: hookedStore,
      userId: 'alice',
    );
    addTearDown(repo.close);
    final updates = <List<PriorityNode>>[];
    repo.serverUpdates.listen(updates.add);

    // A tap lands between the cache commit and the emit.
    Future<void>? write;
    hookedStore.afterCommit = () => write = repo.saveNode(node('mine'));
    await repo.getAllNodes();
    await repo.pendingRefresh;
    expect(updates, isEmpty, reason: 'the overlapped result is not emitted');
    expect(ids(await hookedStore.load('alice')), {'a', 'other-device'});

    // The write finishes; the retry brings the UI up to date even though the
    // cache already held the other device's node.
    slowRemote.writeGate.complete();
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

/// A remote whose writes wait for [writeGate].
class _SlowWriteRemote extends FakeRemote {
  final Completer<void> writeGate = Completer<void>();

  _SlowWriteRemote(super.initial);

  @override
  Future<void> saveNode(PriorityNode node) async {
    await writeGate.future;
    await super.saveNode(node);
  }
}

/// A store that runs [afterCommit] once, right after a successful
/// `replaceAll` commit and before the caller sees its result.
class _AfterCommitStore extends NodeCacheStore {
  void Function()? afterCommit;

  _AfterCommitStore(super.db);

  @override
  Future<bool> replaceAll(
    String userId,
    List<PriorityNode> nodes, {
    bool Function()? onlyIf,
  }) async {
    final changed = await super.replaceAll(userId, nodes, onlyIf: onlyIf);
    final hook = afterCommit;
    afterCommit = null;
    hook?.call();
    return changed;
  }
}
