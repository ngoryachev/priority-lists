import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/local/node_cache_store.dart';
import 'package:priority_lists/data/local/outbox_store.dart';
import 'package:priority_lists/data/repositories/caching_priority_node_repository.dart';
import 'package:priority_lists/data/services/sync_service.dart';
import 'package:sembast/sembast_memory.dart';

import '../../support/node_cache_fakes.dart';

/// Edge cases of the outbox drain not covered by sync_service_test.dart.
void main() {
  late Database db;
  late FakeRemote remote;
  late FakeLogRemote logRemote;
  late FakeScheduler scheduler;
  var dbCount = 0;

  setUp(() async {
    db = await databaseFactoryMemory.openDatabase('sync_edge_${dbCount++}.db');
    remote = FakeRemote();
    logRemote = FakeLogRemote();
    scheduler = FakeScheduler();
  });

  tearDown(() => db.close());

  SyncService service({
    String userId = 'alice',
    String? Function()? currentUserId,
  }) {
    final sync = fakeSync(
      db,
      remote: remote,
      logRemote: logRemote,
      userId: userId,
      currentUserId: currentUserId,
      scheduler: scheduler,
    );
    addTearDown(sync.dispose);
    return sync;
  }

  Future<int> queued([String userId = 'alice']) =>
      OutboxStore(db).pendingCount(userId);

  test('writes fired without awaiting keep their order on the server',
      () async {
    final sync = service();
    final repo = CachingPriorityNodeRepository(
      remote: remote,
      store: NodeCacheStore(db),
      userId: 'alice',
      sync: sync,
    );
    addTearDown(repo.close);

    await Future.wait([
      repo.saveNode(node('x')),
      repo.saveNode(node('x', title: 'edited')),
      repo.saveNode(node('y')),
      repo.deleteNode('x'),
    ]);
    await sync.whenIdle();

    expect(remote.writeLog, ['save:x', 'save:x', 'save:y', 'delete:x']);
    expect(remote.nodes.keys, ['y']);
    expect(await queued(), 0);
    expect(sync.status.value, SyncStatus.synced);
  });

  test('an enqueue while a send is in flight that then fails offline is '
      'still sent once the retry fires', () async {
    final sync = service();
    final hold = Completer<void>();
    remote.holdWrite = hold;
    remote.failNext.add(FakeRemote.offlineError);

    await sync.enqueue(SaveNodeOp(node('a')));
    // The first send is held; this enqueue arrives mid-send.
    await sync.enqueue(SaveNodeOp(node('b')));
    hold.complete();
    await sync.whenIdle();
    expect(remote.writeLog, isEmpty);
    expect(sync.status.value, SyncStatus.offline);
    expect(scheduler.active, hasLength(1));

    scheduler.fireAll();
    await sync.whenIdle();
    expect(remote.writeLog, ['save:a', 'save:b']);
    expect(await queued(), 0);
    expect(sync.status.value, SyncStatus.synced);
    expect(scheduler.active, isEmpty);
  });

  test('a transient server error does not show offline', () async {
    final sync = service();
    remote.failNext.add(postgrestError('503'));
    await sync.enqueue(SaveNodeOp(node('a')));
    await sync.whenIdle();
    expect(sync.status.value, SyncStatus.unsent);
    scheduler.fireAll();
    await sync.whenIdle();
    expect(sync.status.value, SyncStatus.synced);
  });

  test('refusals interleaved with network errors still set the op aside '
      'after three refusals', () async {
    final sync = service();
    remote.failNext.addAll([
      postgrestError('23503'),
      FakeRemote.offlineError,
      postgrestError('23503'),
      FakeRemote.offlineError,
      postgrestError('23503'),
    ]);
    await sync.enqueue(SaveNodeOp(node('orphan')));
    await sync.whenIdle();
    for (var i = 0; i < 4; i++) {
      expect(scheduler.active, hasLength(1));
      scheduler.fireAll();
      await sync.whenIdle();
    }
    expect(await queued(), 0);
    expect(await OutboxStore(db).unsentCount('alice'), 1);
    expect(remote.writeLog, isEmpty);
    expect(sync.status.value, SyncStatus.unsent);
  });

  test('an undecodable head is set aside and the queue goes on', () async {
    final sync = service();
    await intMapStoreFactory
        .store('outbox_alice')
        .add(db, {'type': 'mystery', 'queuedAt': 'x'});
    await OutboxStore(db).enqueue('alice', SaveNodeOp(node('ok')));

    await sync.start();
    await sync.whenIdle();

    expect(remote.writeLog, ['save:ok']);
    expect(await queued(), 0);
    expect(await OutboxStore(db).unsentCount('alice'), 1);
    expect(sync.status.value, SyncStatus.unsent);
  });

  test('a refresh that reports the server reachable clears offline and '
      'drains at once', () async {
    final sync = service();
    remote.offline = true;
    await sync.enqueue(SaveNodeOp(node('a')));
    await sync.whenIdle();
    expect(sync.status.value, SyncStatus.offline);

    remote.offline = false;
    sync.reportRefresh(reachable: true);
    await sync.whenIdle();
    expect(remote.writeLog, ['save:a']);
    expect(sync.status.value, SyncStatus.synced);
    expect(scheduler.active, isEmpty, reason: 'the backoff was cancelled');
  });

  test('an unreachable refresh shows offline even with an empty outbox',
      () async {
    final sync = service();
    await sync.start();
    await sync.whenIdle();
    expect(sync.status.value, SyncStatus.synced);
    sync.reportRefresh(reachable: false);
    expect(sync.status.value, SyncStatus.offline);
    sync.reportRefresh(reachable: true);
    await sync.whenIdle();
    expect(sync.status.value, SyncStatus.synced);
  });

  test('sending resumes when the signed-in user becomes the owner again',
      () async {
    String? current = 'bob';
    final sync = service(currentUserId: () => current);
    await sync.enqueue(SaveNodeOp(node('a')));
    await sync.whenIdle();
    expect(remote.writeLog, isEmpty);
    expect(await queued(), 1);

    current = 'alice';
    sync.kick();
    await sync.whenIdle();
    expect(remote.writeLog, ['save:a']);
  });

  test('after dispose an enqueue is stored but not sent, and a pending retry '
      'never fires', () async {
    final sync = service();
    remote.offline = true;
    await sync.enqueue(SaveNodeOp(node('a')));
    await sync.whenIdle();
    expect(scheduler.active, hasLength(1));

    sync.dispose();
    expect(scheduler.active, isEmpty);
    remote.offline = false;
    await sync.enqueue(SaveNodeOp(node('b')));
    sync.kick();
    await sync.whenIdle();
    expect(remote.writeLog, isEmpty);
    expect(await queued(), 2);

    // The next session of the same user sends both, in order.
    final next = service();
    await next.start();
    await next.whenIdle();
    expect(remote.writeLog, ['save:a', 'save:b']);
  });

  test('a lost ack on a delete is resent harmlessly', () async {
    remote = FakeRemote([node('a'), node('k', parentId: 'a')]);
    final sync = service();
    remote.loseAcks = 1;
    await sync.enqueue(const DeleteNodeOp('a'));
    await sync.whenIdle();
    expect(await queued(), 1);
    scheduler.fireAll();
    await sync.whenIdle();
    expect(remote.writeLog, ['delete:a', 'delete:a']);
    expect(await queued(), 0);
    expect(remote.nodes, isEmpty);
  });

  group('classifySyncError edge codes', () {
    SyncErrorKind kind(Object e, {bool isLog = false}) =>
        classifySyncError(e, isLog: isLog);

    test('23505 on a node write is a refusal', () {
      expect(kind(postgrestError('23505')), SyncErrorKind.refusal);
    });
    test('408 is transient, 404 is a refusal', () {
      expect(kind(postgrestError('408')), SyncErrorKind.transient);
      expect(kind(postgrestError('404')), SyncErrorKind.refusal);
    });
    test('a TimeoutException is a network error', () {
      expect(kind(TimeoutException('slow')), SyncErrorKind.network);
    });
    test('connection SQLSTATE 08006 is transient, 22P02 a refusal', () {
      expect(kind(postgrestError('08006')), SyncErrorKind.transient);
      expect(kind(postgrestError('22P02')), SyncErrorKind.refusal);
    });
  });
}
