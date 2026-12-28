import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/local/outbox_store.dart';
import 'package:priority_lists/data/services/sync_service.dart';
import 'package:sembast/sembast_memory.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show AuthException;

import '../../support/node_cache_fakes.dart';

void main() {
  late Database db;
  late FakeRemote remote;
  late FakeLogRemote logRemote;
  late FakeScheduler scheduler;
  var dbCount = 0;

  setUp(() async {
    db = await databaseFactoryMemory.openDatabase('sync_${dbCount++}.db');
    remote = FakeRemote();
    logRemote = FakeLogRemote();
    scheduler = FakeScheduler();
  });

  tearDown(() => db.close());

  SyncService service({
    String userId = 'alice',
    String? Function()? currentUserId,
    Duration sendTimeout = const Duration(seconds: 30),
  }) {
    final sync = fakeSync(
      db,
      remote: remote,
      logRemote: logRemote,
      userId: userId,
      currentUserId: currentUserId,
      scheduler: scheduler,
      sendTimeout: sendTimeout,
    );
    addTearDown(sync.dispose);
    return sync;
  }

  Future<int> queued([String userId = 'alice']) =>
      OutboxStore(db).pendingCount(userId);

  /// Fires the scheduled retry and waits for the drain it starts.
  Future<void> fireRetry(SyncService sync) async {
    expect(scheduler.active, hasLength(1), reason: 'a retry is scheduled');
    scheduler.fireAll();
    await sync.whenIdle();
  }

  test('operations reach the server in the order they were made', () async {
    final sync = service();
    remote.offline = true;
    await sync.enqueue(SaveNodeOp(node('a')));
    await sync.enqueue(SaveNodesOp([node('b'), node('c')]));
    await sync.enqueue(AppendLogOp(event('e1')));
    await sync.enqueue(const DeleteNodeOp('a'));
    await sync.whenIdle();
    expect(remote.writeLog, isEmpty);

    remote.offline = false;
    sync.kick();
    await sync.whenIdle();

    expect(remote.writeLog, ['save:a', 'saveAll:b,c', 'delete:a']);
    expect(logRemote.appendLog, ['e1']);
    expect(await queued(), 0);
  });

  test('a network error keeps the head and retries with a growing, capped '
      'backoff', () async {
    final sync = SyncService(
      userId: 'alice',
      outbox: OutboxStore(db),
      nodeRemote: remote,
      logRemote: logRemote,
      currentUserId: () => 'alice',
      timer: scheduler.call,
      baseDelay: const Duration(seconds: 1),
      maxDelay: const Duration(seconds: 5),
    );
    addTearDown(sync.dispose);
    remote.offline = true;
    await sync.enqueue(SaveNodeOp(node('a')));
    await sync.whenIdle();

    for (var i = 0; i < 4; i++) {
      await fireRetry(sync);
    }
    expect(scheduler.delays, const [
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 4),
      Duration(seconds: 5),
      Duration(seconds: 5),
    ]);
    expect(await queued(), 1);
    expect(sync.status.value, SyncStatus.offline);

    remote.offline = false;
    await fireRetry(sync);
    expect(remote.writeLog, ['save:a']);
    expect(await queued(), 0);
    expect(sync.status.value, SyncStatus.synced);
    expect(sync.retryScheduled, isFalse);
  });

  test('a lost answer leaves the operation queued; it is sent once more and '
      'the server ends up the same', () async {
    final sync = service();
    remote.loseAcks = 1;
    await sync.enqueue(SaveNodeOp(node('a', title: 'A')));
    await sync.whenIdle();

    expect(remote.nodes['a']!.title, 'A', reason: 'the server applied it');
    expect(await queued(), 1, reason: 'but never confirmed it');

    await fireRetry(sync);
    expect(remote.writeLog, ['save:a', 'save:a']);
    expect(remote.nodes.keys, ['a']);
    expect(await queued(), 0);
  });

  test('a restart drains what the previous instance left behind', () async {
    final factory = newDatabaseFactoryMemory();
    final first = await factory.openDatabase('restart.db');
    final before = fakeSync(first, remote: remote, logRemote: logRemote);
    remote.offline = true;
    await before.enqueue(SaveNodeOp(node('a')));
    await before.enqueue(AppendLogOp(event('e')));
    await before.whenIdle();
    before.dispose();
    await first.close();

    remote.offline = false;
    final second = await factory.openDatabase('restart.db');
    addTearDown(second.close);
    final after = fakeSync(second, remote: remote, logRemote: logRemote);
    addTearDown(after.dispose);
    await after.start();
    await after.whenIdle();

    expect(remote.writeLog, ['save:a']);
    expect(logRemote.appendLog, ['e']);
    expect(await OutboxStore(second).pendingCount('alice'), 0);
  });

  test('create, edit and delete of one node made offline leave it absent on '
      'the server', () async {
    final sync = service();
    remote
      ..nodes['root'] = node('root')
      ..offline = true;
    await sync.enqueue(SaveNodeOp(node('n', parentId: 'root', title: 'new')));
    await sync.enqueue(SaveNodeOp(node('n', parentId: 'root', title: 'edit')));
    await sync.enqueue(const DeleteNodeOp('n'));
    await sync.whenIdle();

    remote.offline = false;
    await fireRetry(sync);

    expect(remote.writeLog, ['save:n', 'save:n', 'delete:n']);
    expect(remote.nodes.keys, ['root']);
  });

  test('a log event sent again leaves one row', () async {
    final sync = service();
    final e = event('e');
    await sync.enqueue(AppendLogOp(e));
    await sync.enqueue(AppendLogOp(e));
    await sync.whenIdle();

    expect(logRemote.rows.keys, ['e']);
    expect(logRemote.appends, 2);
    expect(await queued(), 0);
  });

  test('23505 on a log append counts as sent', () async {
    final sync = service();
    logRemote
      ..duplicatesThrow = true
      ..rows['e'] = event('e');
    await sync.enqueue(AppendLogOp(event('e')));
    await sync.enqueue(SaveNodeOp(node('after')));
    await sync.whenIdle();

    expect(await queued(), 0);
    expect(await OutboxStore(db).unsentCount('alice'), 0);
    expect(remote.writeLog, ['save:after']);
  });

  group('a send that outlives the timeout', () {
    test('shows offline, keeps the op at the head and is waited for, not '
        'resent; once it lands the op is confirmed', () async {
      final sync = service(sendTimeout: const Duration(milliseconds: 20));
      final stalled = Completer<void>();
      remote.holdWrite = stalled;
      await sync.enqueue(SaveNodeOp(node('a')));
      await sync.whenIdle();

      expect(sync.status.value, SyncStatus.offline);
      expect(await queued(), 1);
      expect(sync.retryScheduled, isTrue);

      // Neither a kick nor the backoff sends anything while it runs.
      sync.kick();
      await pumpEventQueue();
      scheduler.fireAll();
      await pumpEventQueue();
      expect(remote.writes, 1);
      expect(sync.status.value, SyncStatus.offline);

      stalled.complete();
      await sync.whenIdle();
      expect(remote.writeLog, ['save:a'], reason: 'confirmed, not resent');
      expect(remote.writes, 1);
      expect(await queued(), 0);
      expect(sync.status.value, SyncStatus.synced);
    });

    test('a late upsert of X lands before the delete of X queued behind it, '
        'so X stays deleted', () async {
      final sync = service(sendTimeout: const Duration(milliseconds: 20));
      remote.nodes['root'] = node('root');
      final stalled = Completer<void>();
      remote.holdWrite = stalled;
      await sync.enqueue(SaveNodeOp(node('x', parentId: 'root')));
      await sync.enqueue(const DeleteNodeOp('x'));
      await sync.whenIdle();
      expect(sync.status.value, SyncStatus.offline);

      // Time passes: retries and kicks come and go, the delete waits.
      for (var i = 0; i < 3; i++) {
        scheduler.fireAll();
        sync.kick();
        await pumpEventQueue();
      }
      expect(remote.writes, 1, reason: 'only the original upsert went out');
      expect(remote.writeLog, isEmpty);

      // The original upsert finally applies; only then the delete goes.
      stalled.complete();
      await sync.whenIdle();
      expect(remote.writeLog, ['save:x', 'delete:x']);
      expect(remote.nodes.keys, ['root']);
      expect(await queued(), 0);
    });

    test('a timed-out request that then fails is handled like any failure: '
        'the head is retried and the order is kept', () async {
      final sync = service(sendTimeout: const Duration(milliseconds: 20));
      final stalled = Completer<void>();
      remote.holdWrite = stalled;
      await sync.enqueue(SaveNodeOp(node('x')));
      await sync.enqueue(const DeleteNodeOp('x'));
      await sync.whenIdle();

      // It fails with a network error after the timeout.
      remote.offline = true;
      stalled.complete();
      await pumpEventQueue();
      await sync.whenIdle();
      expect(remote.writeLog, isEmpty);
      expect(await queued(), 2);
      expect(sync.status.value, SyncStatus.offline);
      expect(sync.retryScheduled, isTrue);

      remote.offline = false;
      await fireRetry(sync);
      expect(remote.writeLog, ['save:x', 'delete:x']);
      expect(remote.nodes, isEmpty);
    });

    test('a timed-out request refused by the server counts as a refusal',
        () async {
      final sync = service(sendTimeout: const Duration(milliseconds: 20));
      final stalled = Completer<void>();
      remote
        ..holdWrite = stalled
        ..failNext.add(postgrestError('42501'));
      await sync.enqueue(SaveNodeOp(node('x')));
      await sync.whenIdle();

      stalled.complete();
      await pumpEventQueue();
      await sync.whenIdle();
      expect(sync.status.value, SyncStatus.unsent,
          reason: 'the server answered: not offline');
      expect(await queued(), 1);

      await fireRetry(sync);
      expect(remote.writeLog, ['save:x']);
      expect(await queued(), 0);
    });

    test('a log append that outlives the timeout is waited for and written '
        'once', () async {
      final sync = service(sendTimeout: const Duration(milliseconds: 20));
      final stalled = Completer<void>();
      logRemote.holdAppend = stalled;
      await sync.enqueue(AppendLogOp(event('e')));
      await sync.enqueue(SaveNodeOp(node('after')));
      await sync.whenIdle();
      expect(sync.status.value, SyncStatus.offline);

      scheduler.fireAll();
      await pumpEventQueue();
      expect(remote.writes, 0, reason: 'the next op waits');

      stalled.complete();
      await sync.whenIdle();
      expect(logRemote.appendLog, ['e']);
      expect(logRemote.appends, 1);
      expect(remote.writeLog, ['save:after']);
      expect(await queued(), 0);
    });

    test("a new service for the same user waits for the previous one's "
        'request', () async {
      final first = service(sendTimeout: const Duration(milliseconds: 20));
      final stalled = Completer<void>();
      remote.holdWrite = stalled;
      await first.enqueue(SaveNodeOp(node('x')));
      await first.enqueue(const DeleteNodeOp('x'));
      await first.whenIdle();
      first.dispose();

      final second = service();
      await second.start();
      await pumpEventQueue();
      expect(remote.writes, 1, reason: 'the old upsert is still running');

      stalled.complete();
      await second.whenIdle();
      expect(remote.writeLog.last, 'delete:x');
      expect(remote.nodes, isEmpty);
      expect(await queued(), 0);
    });
  });

  test('a refusal is retried, then set aside after three attempts, and the '
      'queue goes on', () async {
    final sync = service();
    remote.failNext.addAll([
      postgrestError('42501'),
      postgrestError('42501'),
      postgrestError('42501'),
    ]);
    await sync.enqueue(SaveNodeOp(node('denied')));
    await sync.enqueue(SaveNodeOp(node('fine')));
    await sync.whenIdle();
    expect(remote.writes, 1);

    // A new enqueue does not cut a refusal backoff short.
    await sync.enqueue(AppendLogOp(event('e')));
    await sync.whenIdle();
    expect(remote.writes, 1);

    await fireRetry(sync);
    expect(remote.writes, 2);
    await fireRetry(sync);

    expect(remote.writeLog, ['save:fine']);
    expect(logRemote.appendLog, ['e']);
    expect(await queued(), 0);
    final unsent = await OutboxStore(db).unsent('alice');
    expect([for (final u in unsent) (u.op as SaveNodeOp).node.id], ['denied']);
    expect(unsent.single.attempts, 3);
    expect(unsent.single.error, contains('42501'));
    expect(sync.unsentCount.value, 1);
    expect(sync.status.value, SyncStatus.unsent);
  });

  test('5xx, PGRST00x and a missing code are transient: retried, never set '
      'aside', () async {
    final sync = service();
    remote.failNext.addAll([
      postgrestError('503'),
      postgrestError('PGRST001'),
      postgrestError(null),
      postgrestError('40001'),
      postgrestError('429'),
    ]);
    await sync.enqueue(SaveNodeOp(node('a')));
    await sync.whenIdle();
    for (var i = 0; i < 5; i++) {
      expect(sync.status.value, SyncStatus.unsent,
          reason: 'the server answered: not offline');
      await fireRetry(sync);
    }

    expect(remote.writeLog, ['save:a']);
    expect(await OutboxStore(db).unsentCount('alice'), 0);
  });

  group('classifySyncError', () {
    test('sorts errors', () {
      SyncErrorKind node(Object e) => classifySyncError(e, isLog: false);
      expect(node(FakeRemote.offlineError), SyncErrorKind.network);
      expect(node(TimeoutException('slow')), SyncErrorKind.network);
      for (final code in ['500', '502', '408', '429', 'PGRST000', 'PGRST003',
          '08006', '53300', '57014', 'XX000', 'null', 'PGRST301', 'PGRST302',
          'PGRST303', '401']) {
        expect(node(postgrestError(code)), SyncErrorKind.transient,
            reason: code);
      }
      for (final code in ['42501', '23503', '23514', '22P02', 'PGRST116',
          'PGRST204', '400', '404', '23505']) {
        expect(node(postgrestError(code)), SyncErrorKind.refusal,
            reason: code);
      }
      expect(node(StateError('bug')), SyncErrorKind.refusal);
      expect(node(const AuthException('Invalid Refresh Token')),
          SyncErrorKind.transient);
      expect(classifySyncError(postgrestError('23505'), isLog: true),
          SyncErrorKind.success);
    });
  });

  test('an expired session never sets a valid operation aside', () async {
    final sync = service();
    remote.failNext.addAll([
      const AuthException('refresh failed', statusCode: '500'),
      postgrestError('PGRST301'),
      postgrestError('401'),
      const AuthException('Invalid Refresh Token'),
    ]);
    await sync.enqueue(SaveNodeOp(node('a')));
    await sync.whenIdle();
    for (var i = 0; i < 4; i++) {
      await fireRetry(sync);
    }

    expect(remote.writeLog, ['save:a']);
    expect(await OutboxStore(db).unsentCount('alice'), 0);
  });

  test('offline with nothing to send: the probe runs with backoff until the '
      'server is back, then offline clears', () async {
    final sync = service();
    var probes = 0;
    var reachable = false;
    sync.probe = () {
      probes++;
      sync.reportRefresh(reachable: reachable);
    };
    await sync.start();
    await sync.whenIdle();

    sync.reportRefresh(reachable: false);
    expect(sync.status.value, SyncStatus.offline);
    expect(sync.retryScheduled, isTrue);

    await fireRetry(sync);
    expect(probes, 1);
    expect(sync.status.value, SyncStatus.offline);
    expect(sync.retryScheduled, isTrue, reason: 'still probing');

    reachable = true;
    await fireRetry(sync);
    expect(probes, 2);
    expect(sync.status.value, SyncStatus.synced);
    expect(sync.retryScheduled, isFalse);
    expect(scheduler.delays, const [Duration(seconds: 1), Duration(seconds: 2)]);
  });

  test("user B's service never sends user A's operations", () async {
    final alice = OutboxStore(db);
    await alice.enqueue('alice', SaveNodeOp(node('alice-node')));
    final bob = service(userId: 'bob');
    await bob.start();
    await bob.enqueue(SaveNodeOp(node('bob-node')));
    await bob.whenIdle();

    expect(remote.writeLog, ['save:bob-node']);
    expect(await queued('alice'), 1);
  });

  test('nothing is sent while another user is signed in', () async {
    String? signedIn = 'bob';
    final sync = service(currentUserId: () => signedIn);
    await sync.enqueue(SaveNodeOp(node('a')));
    await sync.whenIdle();
    expect(remote.writes, 0);
    expect(await queued(), 1);
    expect(sync.retryScheduled, isFalse);

    signedIn = null;
    sync.kick();
    await sync.whenIdle();
    expect(remote.writes, 0);

    signedIn = 'alice';
    sync.kick();
    await sync.whenIdle();
    expect(remote.writeLog, ['save:a']);
  });

  test('status: synced, unsent, syncing, synced; offline on a network error',
      () async {
    final sync = service();
    final seen = <SyncStatus>[];
    sync.status.addListener(() => seen.add(sync.status.value));
    await sync.start();
    await sync.whenIdle();
    expect(sync.status.value, SyncStatus.synced);
    expect(seen, isEmpty, reason: 'an empty drain does not flash syncing');

    final hold = Completer<void>();
    remote.holdWrite = hold;
    await sync.enqueue(SaveNodeOp(node('a')));
    await pumpEventQueue();
    expect(sync.status.value, SyncStatus.syncing);
    hold.complete();
    await sync.whenIdle();
    expect(seen, [SyncStatus.unsent, SyncStatus.syncing, SyncStatus.synced]);

    seen.clear();
    remote.offline = true;
    await sync.enqueue(SaveNodeOp(node('b')));
    await sync.whenIdle();
    expect(seen.last, SyncStatus.offline);
    expect(seen, contains(SyncStatus.syncing));

    // Retries while the network is still down stay "offline": no flicker.
    seen.clear();
    for (var i = 0; i < 2; i++) {
      scheduler.fireAll();
      await sync.whenIdle();
    }
    sync.kick();
    await sync.whenIdle();
    expect(remote.writes, greaterThan(3), reason: 'it did retry');
    expect(seen, isEmpty);
    expect(sync.status.value, SyncStatus.offline);

    // The first answer clears offline; the rest of the queue shows syncing.
    remote.offline = false;
    final hold2 = Completer<void>();
    remote.holdWrite = hold2;
    await sync.enqueue(SaveNodeOp(node('c')));
    await pumpEventQueue();
    expect(sync.status.value, SyncStatus.offline,
        reason: 'the head is in flight but nothing answered yet');
    hold2.complete();
    await sync.whenIdle();
    expect(seen, [SyncStatus.syncing, SyncStatus.synced]);
    expect(remote.writeLog, ['save:a', 'save:b', 'save:c']);

    // A refresh that reached the server clears offline and sends at once.
    remote.offline = true;
    await sync.enqueue(SaveNodeOp(node('d')));
    await sync.whenIdle();
    expect(sync.status.value, SyncStatus.offline);
    remote.offline = false;
    sync.reportRefresh(reachable: true);
    await sync.whenIdle();
    expect(sync.status.value, SyncStatus.synced);
    expect(sync.retryScheduled, isFalse);

    sync.reportRefresh(reachable: false);
    expect(sync.status.value, SyncStatus.offline);
  });

  test('the unsent list keeps the status at unsent', () async {
    final store = OutboxStore(db);
    final key = await store.enqueue('alice', SaveNodeOp(node('x')));
    await store.moveToUnsent('alice', key,
        error: 'denied', failedAt: DateTime.utc(2026), attempts: 3);
    final sync = service();
    await sync.start();
    await sync.whenIdle();

    expect(sync.status.value, SyncStatus.unsent);
    expect(sync.unsentCount.value, 1);
    expect(remote.writes, 0);
  });

  test('kick cuts a network backoff short', () async {
    final sync = service();
    remote.offline = true;
    await sync.enqueue(SaveNodeOp(node('a')));
    await sync.whenIdle();
    expect(sync.retryScheduled, isTrue);

    remote.offline = false;
    sync.kick();
    await sync.whenIdle();
    expect(remote.writeLog, ['save:a']);
    expect(scheduler.active, isEmpty);
  });

  test('dispose stops sending; a send in flight that succeeds still leaves '
      'the outbox', () async {
    final sync = service();
    final hold = Completer<void>();
    remote.holdWrite = hold;
    await sync.enqueue(SaveNodeOp(node('a')));
    await sync.enqueue(SaveNodeOp(node('b')));
    await pumpEventQueue();

    sync.dispose();
    hold.complete();
    await sync.whenIdle();

    expect(remote.writeLog, ['save:a']);
    expect(await queued(), 1, reason: 'b waits for the next session');
    sync.kick();
    await sync.whenIdle();
    expect(remote.writeLog, ['save:a']);
    expect(scheduler.active, isEmpty);
  });
}
