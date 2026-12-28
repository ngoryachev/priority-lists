import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/local/outbox_store.dart';
import 'package:priority_lists/domain/models/priority.dart';
import 'package:priority_lists/domain/models/priority_node.dart';
import 'package:sembast/sembast_memory.dart';

import '../support/conflict_fake_server.dart';

/// A node stamped on [day] of February 2026.
PriorityNode item(
  String id, {
  String? parentId,
  String? title,
  String description = '',
  int day = 1,
}) =>
    PriorityNode(
      id: id,
      parentId: parentId,
      title: title ?? id,
      description: description,
      priority: Priority.medium,
      createdAt: DateTime.utc(2026, 1, 1),
      updatedAt: DateTime.utc(2026, 2, day),
    );

PriorityNode? find(Iterable<PriorityNode> nodes, String id) {
  for (final n in nodes) {
    if (n.id == id) return n;
  }
  return null;
}

void main() {
  group('applyPending edge cases', () {
    test('one batch with a tombstoned node and a live one: only the live one '
        'applies', () {
      final result = applyPending(
        [item('r'), item('x', parentId: 'r', title: 'old')],
        [
          SaveNodesOp([
            item('gone', parentId: 'r', title: 'edited', day: 5),
            item('x', parentId: 'r', title: 'new', day: 5),
          ]),
        ],
        tombstones: const {'gone': 'r'},
      );
      expect(find(result, 'gone'), isNull);
      expect(find(result, 'x')!.title, 'new');
    });

    test('a stale save that also moves into a deleted parent changes nothing',
        () {
      final result = applyPending(
        [item('r'), item('h', parentId: 'r'), item('x', parentId: 'h', day: 9)],
        [SaveNodeOp(item('x', parentId: 'd', title: 'stale', day: 3))],
        tombstones: const {'d': 'r'},
      );
      final x = find(result, 'x')!;
      expect(x.parentId, 'h');
      expect(x.title, 'x');
    });
  });

  group('two devices, edge cases', () {
    late ConflictFakeServer server;
    late Device a;
    late Device b;

    setUp(() async {
      server = ConflictFakeServer(initial: [
        item('r'),
        item('d', parentId: 'r'),
        item('e', parentId: 'd'),
        item('f', parentId: 'e'),
        item('x', parentId: 'r', title: 'x'),
        item('s'),
        item('q', parentId: 's', title: 'q', description: 'keep me'),
      ]);
      final factory = newDatabaseFactoryMemory();
      a = await Device.open('a', server, factory);
      b = await Device.open('b', server, factory);
    });

    tearDown(() async {
      await a.close();
      await b.close();
    });

    test('a queued batch mixing a deleted node and a live one delivers the '
        'live edit and drops the other', () async {
      a.goOffline();
      b.goOffline();
      await a.repo.deleteNode('d');
      await b.repo.saveNodes([
        item('e', parentId: 'd', title: 'e edited', day: 5),
        item('x', parentId: 'r', title: 'x edited', day: 5),
      ]);
      await a.goOnline();
      await b.goOnline();

      expect(server.nodes.containsKey('e'), isFalse);
      expect(server.nodes['x']!.title, 'x edited');
      expect(await b.unsentCount(), 0);
      expect(await b.pendingCount(), 0);
      final onB = await b.refresh();
      expect(onB.containsKey('e'), isFalse);
      expect(onB['x']!.title, 'x edited');
    });

    test('the whole tree deleted: a move into its deepest node lands at the '
        'top level, data intact', () async {
      a.goOffline();
      b.goOffline();
      await a.repo.deleteNode('r');
      await b.repo.saveNode(item('q',
          parentId: 'f', title: 'q', description: 'keep me', day: 5));
      await a.goOnline();
      await b.goOnline();

      final q = server.nodes['q']!;
      expect(q.parentId, isNull);
      expect(q.description, 'keep me');
      expect(server.tombstones.keys.toSet(), {'r', 'd', 'e', 'f', 'x'});
      for (final device in [a, b]) {
        final cached = await device.refresh();
        expect(cached.keys.toSet(), {'s', 'q'}, reason: device.name);
        expect(cached['q']!.parentId, isNull, reason: device.name);
      }
      expect(await b.unsentCount(), 0);
    });

    test('a stale move into a deleted parent leaves the node where the newer '
        'write put it', () async {
      a.goOffline();
      b.goOffline();
      // B moves x into d early; A later renames x and deletes d.
      await b.repo.saveNode(item('x', parentId: 'd', title: 'B moved', day: 2));
      await a.repo.saveNode(item('x', parentId: 'r', title: 'A renamed', day: 4));
      await a.repo.deleteNode('d');
      await a.goOnline();
      await b.goOnline();

      final x = server.nodes['x']!;
      expect(x.parentId, 'r');
      expect(x.title, 'A renamed');
      for (final device in [a, b]) {
        final cached = await device.refresh();
        expect(cached['x']!.parentId, 'r', reason: device.name);
        expect(cached['x']!.title, 'A renamed', reason: device.name);
        expect(cached.containsKey('d'), isFalse, reason: device.name);
      }
      expect(await b.unsentCount(), 0);
    });
  });
}
