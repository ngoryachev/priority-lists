import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/local/node_cache_store.dart';
import 'package:priority_lists/data/local/outbox_store.dart';
import 'package:priority_lists/data/repositories/caching_priority_node_repository.dart';
import 'package:priority_lists/data/services/sync_service.dart';
import 'package:sembast/sembast_memory.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show AuthException;

import '../../support/node_cache_fakes.dart';

/// The offline reachability probe and the auth-error classification, wired
/// to a real caching repository the way auth_gate.dart does it.
void main() {
  late Database db;
  late FakeRemote remote;
  late FakeLogRemote logRemote;
  late FakeScheduler scheduler;
  var dbCount = 0;

  setUp(() async {
    db = await databaseFactoryMemory.openDatabase('sync_probe_${dbCount++}.db');
    remote = FakeRemote([node('a')]);
    logRemote = FakeLogRemote();
    scheduler = FakeScheduler();
  });

  tearDown(() => db.close());

  SyncService service({String? Function()? currentUserId}) {
    final sync = fakeSync(
      db,
      remote: remote,
      logRemote: logRemote,
      currentUserId: currentUserId,
      scheduler: scheduler,
    );
    addTearDown(sync.dispose);
    return sync;
  }

  CachingPriorityNodeRepository wire(SyncService sync) {
    final repo = CachingPriorityNodeRepository(
      remote: remote,
      store: NodeCacheStore(db),
      userId: 'alice',
      sync: sync,
    );
    addTearDown(repo.close);
    sync.probe = repo.refreshInBackground;
    return repo;
  }

  Future<void> settle(SyncService sync, CachingPriorityNodeRepository repo) async {
    for (var i = 0; i < 3; i++) {
      await sync.whenIdle();
      await repo.pendingRefresh;
    }
  }

  Future<void> goOffline(
      SyncService sync, CachingPriorityNodeRepository repo) async {
    await NodeCacheStore(db).replaceAll('alice', [node('a')]);
    remote.offline = true;
    await repo.getAllNodes();
    await settle(sync, repo);
    expect(sync.status.value, SyncStatus.offline);
  }

  test('probing keeps exactly one timer, backs off and caps the delay',
      () async {
    final sync = service();
    final repo = wire(sync);
    await goOffline(sync, repo);
    final readsBefore = remote.reads;

    for (var i = 0; i < 9; i++) {
      expect(scheduler.active, hasLength(1), reason: 'cycle $i');
      scheduler.fireAll();
      await settle(sync, repo);
    }

    expect(remote.reads - readsBefore, 9, reason: 'one refresh per probe');
    expect(scheduler.active, hasLength(1));
    expect(scheduler.delays.last, const Duration(seconds: 60));
    expect(scheduler.delays.take(4), const [
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 4),
      Duration(seconds: 8),
    ]);
    expect(sync.status.value, SyncStatus.offline);

    remote.offline = false;
    scheduler.fireAll();
    await settle(sync, repo);
    expect(sync.status.value, SyncStatus.synced);
    expect(scheduler.active, isEmpty);

    // A later outage starts from the base delay again.
    remote.offline = true;
    unawaited(repo.getAllNodes());
    await settle(sync, repo);
    expect(scheduler.delays.last, const Duration(seconds: 1));
  });

  test('a probe that fires while the previous refresh still hangs does not '
      'start a second read or a second timer', () async {
    final sync = service();
    final repo = wire(sync);
    await goOffline(sync, repo);

    final hold = Completer<void>();
    remote.holdRead = hold;
    scheduler.fireAll();
    await sync.whenIdle();
    expect(repo.pendingRefresh, isNotNull, reason: 'refresh hangs');
    // Let the refresh reach the held read.
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    final reads = remote.reads;
    expect(scheduler.active, hasLength(1));

    scheduler.fireAll();
    await sync.whenIdle();
    expect(remote.reads, reads, reason: 'refresh already running');
    expect(scheduler.active, hasLength(1));

    remote.offline = false;
    hold.complete();
    await settle(sync, repo);
    expect(sync.status.value, SyncStatus.synced);
    expect(scheduler.active, isEmpty);
  });

  test('with operations queued the retry sends them and the probe stays '
      'unused', () async {
    final sync = service();
    var probes = 0;
    final repo = wire(sync);
    sync.probe = () {
      probes++;
      repo.refreshInBackground();
    };
    remote.offline = true;
    await repo.saveNode(node('b'));
    await sync.whenIdle();
    expect(sync.status.value, SyncStatus.offline);

    remote.offline = false;
    scheduler.fireAll();
    await settle(sync, repo);

    expect(remote.writeLog, ['save:b']);
    expect(probes, 0);
    expect(sync.status.value, SyncStatus.synced);
    expect(scheduler.active, isEmpty);
  });

  test('signed out while offline: probing stops', () async {
    String? current = 'alice';
    final sync = service(currentUserId: () => current);
    final repo = wire(sync);
    await goOffline(sync, repo);
    expect(scheduler.active, hasLength(1));

    current = null;
    final reads = remote.reads;
    scheduler.fireAll();
    await settle(sync, repo);
    expect(remote.reads, reads);
    expect(scheduler.active, isEmpty);

    // A refresh reporting offline does not restart it for a foreign session.
    sync.reportRefresh(reachable: false);
    expect(scheduler.active, isEmpty);
  });

  test('dispose cancels probing', () async {
    final sync = service();
    final repo = wire(sync);
    await goOffline(sync, repo);
    final pending = scheduler.active.single;

    sync.dispose();
    await repo.close();
    expect(pending.isActive, isFalse);
    sync.reportRefresh(reachable: false);
    expect(scheduler.active, isEmpty);
  });

  test('a successful refresh does not cut a refusal backoff short and the '
      'refused operation still lands in unsent after 3 attempts', () async {
    final sync = service();
    final repo = wire(sync);
    remote.failNext.addAll([
      postgrestError('42501'),
      postgrestError('42501'),
      postgrestError('42501'),
    ]);
    await repo.saveNode(node('bad'));
    await repo.saveNode(node('good'));
    await sync.whenIdle();
    expect(remote.writes, 1);
    final timer = scheduler.active.single;

    sync.reportRefresh(reachable: true);
    await sync.whenIdle();
    expect(timer.isActive, isTrue, reason: 'refusal backoff kept');
    expect(remote.writes, 1);

    for (var i = 0; i < 2; i++) {
      scheduler.fireAll();
      await sync.whenIdle();
    }
    expect(remote.writeLog, ['save:good']);
    expect(await OutboxStore(db).unsentCount('alice'), 1);
    expect(sync.status.value, SyncStatus.unsent);
  });

  test('an AuthException on a log append is retried, never set aside, and '
      'shows unsent rather than offline', () async {
    final sync = service();
    logRemote.failNext.addAll([
      const AuthException('Invalid Refresh Token'),
      const AuthException('Invalid Refresh Token'),
      const AuthException('Invalid Refresh Token'),
      const AuthException('Invalid Refresh Token'),
    ]);
    await sync.enqueue(AppendLogOp(event('e1')));
    await sync.whenIdle();
    expect(sync.status.value, SyncStatus.unsent);

    for (var i = 0; i < 4; i++) {
      scheduler.fireAll();
      await sync.whenIdle();
    }
    expect(logRemote.appendLog, ['e1']);
    expect(await OutboxStore(db).unsentCount('alice'), 0);
    expect(sync.status.value, SyncStatus.synced);
  });
}
