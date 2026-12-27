import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/local/outbox_store.dart';
import 'package:priority_lists/domain/models/activity_event.dart';
import 'package:priority_lists/domain/models/priority_node.dart';
import 'package:sembast/sembast_memory.dart';

import '../../support/node_cache_fakes.dart';

void main() {
  late Database db;
  late OutboxStore outbox;
  var dbCount = 0;

  setUp(() async {
    db = await databaseFactoryMemory.openDatabase('outbox_${dbCount++}.db');
    outbox = OutboxStore(db);
  });

  tearDown(() => db.close());

  List<String> describe(List<OutboxEntry> entries) => [
        for (final e in entries)
          switch (e.op) {
            SaveNodeOp(:final node) => 'save:${node.id}',
            SaveNodesOp(:final nodes) =>
              'saveAll:${nodes.map((n) => n.id).join(',')}',
            DeleteNodeOp(:final id) => 'delete:$id',
            AppendLogOp(:final event) => 'log:${event.id}',
          },
      ];

  test('keys grow in enqueue order, and head is the oldest', () async {
    final k1 = await outbox.enqueue('alice', SaveNodeOp(node('a')));
    final k2 = await outbox.enqueue('alice', const DeleteNodeOp('b'));
    final k3 = await outbox.enqueue('alice', AppendLogOp(event('e')));
    expect(k1 < k2 && k2 < k3, isTrue);

    expect(describe(await outbox.pending('alice')),
        ['save:a', 'delete:b', 'log:e']);
    expect((await outbox.head('alice'))!.key, k1);

    await outbox.remove('alice', k1);
    expect((await outbox.head('alice'))!.key, k2);
    expect(await outbox.pendingCount('alice'), 2);
  });

  test('each user has a queue of their own', () async {
    await outbox.enqueue('alice', SaveNodeOp(node('a')));
    await outbox.enqueue('bob', SaveNodeOp(node('b')));

    expect(describe(await outbox.pending('alice')), ['save:a']);
    expect(describe(await outbox.pending('bob')), ['save:b']);
    expect(() => outbox.pending(''), throwsArgumentError);
  });

  test('moveToUnsent takes the operation out of the queue in one go',
      () async {
    final k1 = await outbox.enqueue('alice', SaveNodeOp(node('a')));
    await outbox.enqueue('alice', SaveNodeOp(node('b')));

    await outbox.moveToUnsent('alice', k1,
        error: 'denied', failedAt: DateTime.utc(2026, 2, 3), attempts: 3);

    expect(describe(await outbox.pending('alice')), ['save:b']);
    final unsent = await outbox.unsent('alice');
    expect(unsent, hasLength(1));
    expect((unsent.single.op as SaveNodeOp).node.id, 'a');
    expect(unsent.single.error, 'denied');
    expect(unsent.single.attempts, 3);
    expect(unsent.single.failedAt.toUtc(), DateTime.utc(2026, 2, 3));
    expect(await outbox.unsentCount('alice'), 1);
    expect(await outbox.unsentCount('bob'), 0);

    // A key that is gone is ignored.
    await outbox.moveToUnsent('alice', k1,
        error: 'again', failedAt: DateTime.utc(2026), attempts: 1);
    expect(await outbox.unsentCount('alice'), 1);
  });

  test('every operation survives the JSON round trip', () async {
    final full = fullNode();
    final logged = ActivityEvent(
      id: 'ev',
      at: DateTime.utc(2026, 4, 5, 6, 7, 8, 9).toLocal(),
      action: ActivityAction.moved,
      nodeId: 'n',
      nodeTitle: 'Title',
      path: const ['A', 'B'],
      details: 'Root → Work',
    );
    await outbox.enqueue('alice', SaveNodeOp(full));
    await outbox.enqueue('alice', SaveNodesOp([full, node('x')]));
    await outbox.enqueue('alice', const DeleteNodeOp('gone'));
    await outbox.enqueue('alice', AppendLogOp(logged));

    final ops = [for (final e in await outbox.pending('alice')) e.op];
    void expectFull(PriorityNode n) {
      expect(n.id, full.id);
      expect(n.parentId, full.parentId);
      expect(n.title, full.title);
      expect(n.description, full.description);
      expect(n.priority, full.priority);
      expect(n.position, full.position);
      expect(n.colorPreset, full.colorPreset);
      expect(n.mark, full.mark);
      expect(n.unfocused, full.unfocused);
      expect(n.createdAt.toUtc(), full.createdAt);
      expect(n.updatedAt.toUtc(), full.updatedAt);
    }

    expectFull((ops[0] as SaveNodeOp).node);
    final batch = (ops[1] as SaveNodesOp).nodes;
    expectFull(batch.first);
    expect(batch.last.id, 'x');
    expect((ops[2] as DeleteNodeOp).id, 'gone');
    final e = (ops[3] as AppendLogOp).event;
    expect(e.id, logged.id);
    expect(e.at, logged.at);
    expect(e.action, logged.action);
    expect(e.nodeId, logged.nodeId);
    expect(e.nodeTitle, logged.nodeTitle);
    expect(e.path, logged.path);
    expect(e.details, logged.details);
  });

  test('a database opened again keeps the queue and its order', () async {
    final factory = newDatabaseFactoryMemory();
    final first = await factory.openDatabase('reopen.db');
    await OutboxStore(first).enqueue('alice', SaveNodeOp(node('a')));
    await OutboxStore(first).enqueue('alice', SaveNodeOp(node('b')));
    final firstKey = (await OutboxStore(first).head('alice'))!.key;
    await OutboxStore(first).remove('alice', firstKey);
    await OutboxStore(first).enqueue('alice', SaveNodeOp(node('c')));
    await first.close();

    final second = await factory.openDatabase('reopen.db');
    addTearDown(second.close);
    final reopened = OutboxStore(second);
    await reopened.enqueue('alice', SaveNodeOp(node('d')));
    expect(describe(await reopened.pending('alice')),
        ['save:b', 'save:c', 'save:d']);
  });

  test('an undecodable record is set aside instead of blocking the queue',
      () async {
    await intMapStoreFactory
        .store('outbox_alice')
        .add(db, {'type': 'fromTheFuture'});
    await outbox.enqueue('alice', SaveNodeOp(node('a')));

    expect(describe(await outbox.pending('alice')), ['save:a']);
    final head = await outbox.head('alice');
    expect((head!.op as SaveNodeOp).node.id, 'a');
    expect(await outbox.unsentCount('alice'), 1);
    expect((await outbox.unsent('alice')).single.op, isNull);
  });

  group('applyPending', () {
    Set<String> ids(List<PriorityNode> nodes) => {for (final n in nodes) n.id};

    test('a save replaces the node with its id or adds it', () {
      final result = applyPending(
        [node('a', title: 'old'), node('b')],
        [
          SaveNodeOp(node('a', title: 'new')),
          SaveNodesOp([node('c'), node('b', title: 'B2')]),
        ],
      );
      expect(ids(result), {'a', 'b', 'c'});
      expect(result.firstWhere((n) => n.id == 'a').title, 'new');
      expect(result.firstWhere((n) => n.id == 'b').title, 'B2');
    });

    test('a delete takes the whole subtree, later saves still apply', () {
      final result = applyPending(
        [
          node('root'),
          node('kid', parentId: 'root'),
          node('grandkid', parentId: 'kid'),
          node('other'),
        ],
        [
          SaveNodeOp(node('new-kid', parentId: 'root')),
          const DeleteNodeOp('root'),
          SaveNodeOp(node('after')),
        ],
      );
      expect(ids(result), {'other', 'after'});
    });

    test('log events change nothing', () {
      final server = [node('a')];
      expect(ids(applyPending(server, [AppendLogOp(event('e'))])), {'a'});
      expect(identical(applyPending(server, const []), server), isTrue);
    });
  });
}
