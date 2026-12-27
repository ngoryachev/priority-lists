import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show ClientException;
import 'package:priority_lists/data/local/outbox_store.dart';
import 'package:priority_lists/data/repositories/queued_activity_log_repository.dart';
import 'package:priority_lists/data/services/sync_service.dart';
import 'package:priority_lists/domain/models/activity_event.dart';
import 'package:sembast/sembast_memory.dart';

import '../../support/node_cache_fakes.dart';

void main() {
  late Database db;
  late FakeLogRemote logRemote;
  late FakeRemote remote;
  late SyncService sync;
  late QueuedActivityLogRepository repo;
  var dbCount = 0;

  setUp(() async {
    db = await databaseFactoryMemory.openDatabase('queued_log_${dbCount++}.db');
    logRemote = FakeLogRemote();
    remote = FakeRemote();
    sync = fakeSync(db, remote: remote, logRemote: logRemote);
    repo = QueuedActivityLogRepository(remote: logRemote, sync: sync);
  });

  tearDown(() async {
    sync.dispose();
    await db.close();
  });

  DateTime at(int hour) => DateTime(2026, 1, 1, hour);

  test('append goes through the outbox and reaches the server', () async {
    await repo.append(event('e', at: at(10)));
    await sync.whenIdle();

    expect(logRemote.appendLog, ['e']);
    expect(await OutboxStore(db).pendingCount('alice'), 0);
  });

  test('recent merges queued events, without duplicates, newest first and '
      'within the limit', () async {
    logRemote.rows
      ..['old'] = event('old', at: at(8))
      ..['dup'] = event('dup', at: at(11));
    logRemote.offline = true;
    await repo.append(event('dup', at: at(11)));
    await repo.append(event('q1', at: at(12)));
    await repo.append(event('q2', at: at(9)));
    await sync.whenIdle();
    logRemote.offline = false;

    final all = await repo.recent();
    expect(all.map((e) => e.id), ['q1', 'dup', 'q2', 'old']);

    final limited = await repo.recent(limit: 2);
    expect(limited.map((e) => e.id), ['q1', 'dup']);
  });

  test('recent applies since and the action filter to queued events',
      () async {
    logRemote.offline = true;
    await repo.append(event('early', at: at(6)));
    await repo.append(event('moved', at: at(12), action: ActivityAction.moved));
    await repo.append(event('edited', at: at(13)));
    await sync.whenIdle();
    logRemote.offline = false;

    expect((await repo.recent(since: at(10))).map((e) => e.id),
        ['edited', 'moved']);
    expect(
      (await repo.recent(actions: {ActivityAction.moved})).map((e) => e.id),
      ['moved'],
    );
    expect(await repo.recent(actions: {}), isEmpty);
  });

  test('recent still fails offline', () async {
    logRemote.offline = true;
    await repo.append(event('q'));
    await expectLater(repo.recent(), throwsA(isA<ClientException>()));
  });
}
