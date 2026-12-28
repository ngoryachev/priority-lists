import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/local/outbox_store.dart';
import 'package:priority_lists/domain/models/activity_event.dart';
import 'package:priority_lists/domain/models/priority.dart';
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

  group('applyPending conflict rules', () {
    PriorityNode at(PriorityNode n, int day) =>
        n.copyWith(updatedAt: DateTime.utc(2026, 2, day));
    PriorityNode? find(List<PriorityNode> nodes, String id) {
      for (final n in nodes) {
        if (n.id == id) return n;
      }
      return null;
    }

    test('an older save does not replace a newer node, an equal one does', () {
      final server = [at(node('a', title: 'server'), 10)];
      expect(
        find(applyPending(server, [SaveNodeOp(at(node('a', title: 'old'), 9))]),
                'a')!
            .title,
        'server',
      );
      expect(
        find(applyPending(server, [SaveNodeOp(at(node('a', title: 'same'), 10))]),
                'a')!
            .title,
        'same',
      );
      expect(
        find(applyPending(server, [SaveNodeOp(at(node('a', title: 'new'), 11))]),
                'a')!
            .title,
        'new',
      );
    });

    test('a tombstoned node and its tombstoned descendants stay deleted', () {
      final result = applyPending(
        [node('root')],
        [
          SaveNodeOp(at(node('gone', parentId: 'root'), 20)),
          SaveNodesOp([
            at(node('gone', parentId: 'root'), 20),
            at(node('grandkid', parentId: 'kid'), 20),
          ]),
        ],
        tombstones: const {'gone': 'root', 'kid': 'gone', 'grandkid': 'kid'},
      );
      expect(find(result, 'gone'), isNull);
      expect(find(result, 'grandkid'), isNull);
      expect(result.map((n) => n.id), ['root']);
    });

    test('a tombstone does not hide a node that is live on the server', () {
      final result = applyPending(
        [node('root'), node('back', parentId: 'root')],
        [SaveNodeOp(node('back', parentId: 'root', title: 'edited'))],
        tombstones: const {'back': 'root'},
      );
      expect(find(result, 'back')!.title, 'edited');
    });

    test('a save under a deleted parent lands on its nearest live ancestor',
        () {
      final moved = PriorityNode(
        id: 'm',
        parentId: 'k2',
        title: 'Moved',
        description: 'keeps its data',
        priority: Priority.high,
        position: 3,
        createdAt: DateTime.utc(2026, 1, 1),
        updatedAt: DateTime.utc(2026, 2, 1),
      );
      final result = applyPending(
        [node('root'), node('h', parentId: 'root'), node('m', parentId: 'root')],
        [SaveNodeOp(moved), SaveNodeOp(at(node('born', parentId: 'k2'), 2))],
        tombstones: const {'k1': 'h', 'k2': 'k1'},
      );
      final m = find(result, 'm')!;
      expect(m.parentId, 'h');
      expect(m.title, 'Moved');
      expect(m.description, 'keeps its data');
      expect(m.priority, Priority.high);
      expect(m.position, 3);
      expect(find(result, 'born')!.parentId, 'h');
    });

    test('with no live ancestor the node goes to the top level', () {
      final result = applyPending(
        [node('root'), node('n', parentId: 'root')],
        [SaveNodeOp(at(node('n', parentId: 'q'), 2))],
        tombstones: const {'s': null, 'q': 's'},
      );
      expect(find(result, 'n')!.parentId, isNull);
    });

    test('a loop in the tombstones ends at the top level', () {
      final result = applyPending(
        [node('root')],
        [SaveNodeOp(at(node('n', parentId: 'x'), 2))],
        tombstones: const {'x': 'y', 'y': 'x'},
      );
      expect(find(result, 'n')!.parentId, isNull);
    });

    test('a parent that is neither live nor tombstoned is left alone', () {
      final result = applyPending(
        [node('root')],
        [SaveNodeOp(node('n', parentId: 'nowhere'))],
        tombstones: const {'other': 'root'},
      );
      expect(find(result, 'n')!.parentId, 'nowhere');
    });

    test('a move that would close a cycle keeps the parent, not the rest', () {
      final result = applyPending(
        [
          node('root'),
          node('a', parentId: 'root'),
          node('b', parentId: 'a'),
          node('c', parentId: 'b'),
        ],
        [SaveNodeOp(at(node('a', parentId: 'c', title: 'renamed'), 2))],
      );
      final a = find(result, 'a')!;
      expect(a.parentId, 'root');
      expect(a.title, 'renamed');
      expect(find(result, 'c')!.parentId, 'b');
    });

    test('a rescue onto the node\'s own descendant is dropped as a cycle', () {
      final result = applyPending(
        [node('root'), node('a', parentId: 'root'), node('b', parentId: 'a')],
        [SaveNodeOp(at(node('a', parentId: 't'), 2))],
        tombstones: const {'t': 'b'},
      );
      expect(find(result, 'a')!.parentId, 'root');
    });

    test('a pending delete leaves tombstones for the saves after it', () {
      final result = applyPending(
        [
          node('root'),
          node('d', parentId: 'root'),
          node('e', parentId: 'd'),
          node('x', parentId: 'root'),
        ],
        [
          const DeleteNodeOp('d'),
          SaveNodeOp(at(node('e', parentId: 'd', title: 'edited'), 2)),
          SaveNodeOp(at(node('x', parentId: 'e'), 2)),
        ],
      );
      expect(find(result, 'd'), isNull);
      expect(find(result, 'e'), isNull);
      expect(find(result, 'x')!.parentId, 'root');
    });
  });
}
