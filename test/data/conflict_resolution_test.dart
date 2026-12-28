import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/services/sync_service.dart';
import 'package:priority_lists/domain/models/priority.dart';
import 'package:priority_lists/domain/models/priority_node.dart';
import 'package:sembast/sembast_memory.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import '../support/conflict_fake_server.dart';
import '../support/node_cache_fakes.dart';

/// A node as a device writes it, stamped by that device's clock on [day]
/// (of February 2026, hours for finer steps).
PriorityNode item(
  String id, {
  String? parentId,
  String? title,
  String description = '',
  int day = 1,
  int hour = 0,
}) =>
    PriorityNode(
      id: id,
      parentId: parentId,
      title: title ?? id,
      description: description,
      priority: Priority.medium,
      createdAt: DateTime.utc(2026, 1, 1),
      updatedAt: DateTime.utc(2026, 2, day, hour),
    );

/// Two devices of one user, sharing [server], each with its own database.
class TwoDevices {
  final ConflictFakeServer server;
  final Device a;
  final Device b;

  TwoDevices(this.server, this.a, this.b);

  static Future<TwoDevices> open(List<PriorityNode> tree) async {
    final server = ConflictFakeServer(initial: tree);
    final factory = newDatabaseFactoryMemory();
    final a = await Device.open('a', server, factory);
    final b = await Device.open('b', server, factory);
    return TwoDevices(server, a, b);
  }

  Future<void> close() async {
    await a.close();
    await b.close();
  }

  /// Every node's parent chain ends at the top level: no cycle anywhere.
  static void expectNoCycle(Map<String, PriorityNode> tree) {
    for (final start in tree.keys) {
      final seen = <String>{};
      String? cursor = start;
      while (cursor != null) {
        expect(seen.add(cursor), isTrue, reason: 'cycle through $start');
        cursor = tree[cursor]?.parentId;
      }
    }
  }

  /// Both devices refreshed, and both show exactly what the server holds.
  Future<void> expectConverged() async {
    final onServer = {for (final n in server.read()) n.id: n};
    for (final device in [a, b]) {
      final cached = await device.refresh();
      expect(cached.keys.toSet(), onServer.keys.toSet(),
          reason: 'device ${device.name} sees other nodes than the server');
      for (final n in onServer.values) {
        final mine = cached[n.id]!;
        expect(mine.parentId, n.parentId,
            reason: '${n.id} on device ${device.name}');
        expect(mine.title, n.title, reason: '${n.id} on device ${device.name}');
        expect(mine.updatedAt, n.updatedAt,
            reason: '${n.id} on device ${device.name}');
      }
      expect(await device.pendingCount(), 0,
          reason: 'device ${device.name} still has a queue');
      expect(await device.unsentCount(), 0,
          reason: 'device ${device.name} set something aside');
      expect(device.sync.status.value, SyncStatus.synced);
      expectNoCycle(cached);
    }
  }
}

void main() {
  group('(a) two devices edit one node', () {
    final tree = [item('r'), item('n', parentId: 'r', title: 'original')];

    for (final laterFirst in [true, false]) {
      test(
          'the later updatedAt wins when the '
          '${laterFirst ? 'later' : 'earlier'} write arrives first', () async {
        final d = await TwoDevices.open(tree);
        addTearDown(d.close);
        d.a.goOffline();
        d.b.goOffline();
        await d.a.repo.saveNode(
            item('n', parentId: 'r', title: 'from A, earlier', day: 2));
        await d.b.repo.saveNode(
            item('n', parentId: 'r', title: 'from B, later', day: 3));

        if (laterFirst) {
          await d.b.goOnline();
          await d.a.goOnline();
        } else {
          await d.a.goOnline();
          await d.b.goOnline();
        }

        expect(d.server.nodes['n']!.title, 'from B, later');
        expect(d.server.writeLog, ['save:n', 'save:n']);
        await d.expectConverged();
        expect((await d.a.cached())['n']!.title, 'from B, later');
      });
    }

    test('a device whose clock runs ahead cannot win forever', () async {
      final d = await TwoDevices.open(tree);
      addTearDown(d.close);
      d.server.now = () => DateTime.utc(2026, 2, 1);
      // A's clock is a year ahead: the server stamps its write with its own
      // time instead.
      await d.a.repo.saveNode(PriorityNode(
        id: 'n',
        parentId: 'r',
        title: 'from the future',
        priority: Priority.medium,
        createdAt: DateTime.utc(2026, 1, 1),
        updatedAt: DateTime.utc(2027, 2, 1),
      ));
      await d.a.drain();
      expect(d.server.nodes['n']!.updatedAt, DateTime.utc(2026, 2, 1));

      d.server.now = () => DateTime.utc(2026, 2, 2);
      await d.b.repo
          .saveNode(item('n', parentId: 'r', title: 'honest', day: 1, hour: 12));
      await d.b.drain();

      expect(d.server.nodes['n']!.title, 'honest');
      await d.expectConverged();
    });

    test('a stale queued edit does not flash over the newer one', () async {
      final d = await TwoDevices.open(tree);
      addTearDown(d.close);
      d.a.goOffline();
      await d.a.repo.saveNode(item('n', parentId: 'r', title: 'stale', day: 2));
      await d.b.repo.saveNode(item('n', parentId: 'r', title: 'fresh', day: 3));
      await d.b.drain();

      final pushed = <List<PriorityNode>>[];
      final sub = d.a.repo.serverUpdates.listen(pushed.add);
      addTearDown(sub.cancel);
      d.a.link.offline = false;
      // The refresh lays A's still-queued edit over the server's newer row.
      await d.a.refresh();
      await d.a.drain();

      expect(pushed, isNotEmpty);
      for (final tree in pushed) {
        expect(tree.firstWhere((n) => n.id == 'n').title, 'fresh');
      }
      await d.expectConverged();
    });
  });

  group('(b) a subtree deleted on one device, edited on another', () {
    // r ─ d ─ e ─ g
    final tree = [
      item('r'),
      item('d', parentId: 'r'),
      item('e', parentId: 'd'),
      item('g', parentId: 'e', title: 'grandchild'),
    ];

    test('the edit arrives first: the delete still takes it', () async {
      final d = await TwoDevices.open(tree);
      addTearDown(d.close);
      d.a.goOffline();
      await d.a.repo.deleteNode('d');
      await d.b.repo
          .saveNode(item('g', parentId: 'e', title: 'edited on B', day: 5));
      await d.b.drain();
      expect(d.server.nodes['g']!.title, 'edited on B');

      await d.a.goOnline();

      expect(d.server.nodes.keys, ['r']);
      expect(d.server.tombstones, {'d': 'r', 'e': 'd', 'g': 'e'});
      await d.expectConverged();
    });

    test('the delete arrives first: the queued edit does not bring it back',
        () async {
      final d = await TwoDevices.open(tree);
      addTearDown(d.close);
      d.a.goOffline();
      d.b.goOffline();
      await d.a.repo.deleteNode('d');
      await d.b.repo
          .saveNode(item('g', parentId: 'e', title: 'edited on B', day: 5));
      // B also re-files e's child under e's parent, still inside the subtree.
      await d.b.repo.saveNodes([
        item('e', parentId: 'd', title: 'e edited', day: 5),
        item('g', parentId: 'e', title: 'edited again', day: 6),
      ]);

      await d.a.goOnline();
      final pushed = <List<PriorityNode>>[];
      final sub = d.b.repo.serverUpdates.listen(pushed.add);
      addTearDown(sub.cancel);
      d.b.link.offline = false;
      // B reads while its edits are still queued: they must not show.
      await d.b.refresh();
      await d.b.drain();

      expect(pushed, isNotEmpty);
      for (final tree in pushed) {
        expect(tree.map((n) => n.id), ['r']);
      }
      expect(d.server.nodes.keys, ['r']);
      expect(d.server.writeLog, ['delete:d', 'save:g', 'save:e', 'save:g']);
      await d.expectConverged();
    });
  });

  group('(c) a move into a deleted node', () {
    // r ─ h ─ d ─ e      s ─ s1
    //   └ x
    final tree = [
      item('r'),
      item('h', parentId: 'r'),
      item('d', parentId: 'h'),
      item('e', parentId: 'd'),
      item('x', parentId: 'r', title: 'X', description: 'precious'),
      item('s'),
      item('s1', parentId: 's'),
    ];

    Future<void> moveIntoDeleted({
      required String deleted,
      required String target,
      required String? expectedParent,
    }) async {
      final d = await TwoDevices.open(tree);
      addTearDown(d.close);
      d.a.goOffline();
      d.b.goOffline();
      await d.b.repo.deleteNode(deleted);
      await d.a.repo.saveNode(item('x',
          parentId: target, title: 'X moved', description: 'precious', day: 4));
      await d.b.goOnline();

      final pushed = <List<PriorityNode>>[];
      final sub = d.a.repo.serverUpdates.listen(pushed.add);
      addTearDown(sub.cancel);
      d.a.link.offline = false;
      // A reads while its move is still queued: x shows where it will land.
      await d.a.refresh();
      await d.a.drain();

      expect(pushed, isNotEmpty);
      for (final tree in pushed) {
        expect(tree.firstWhere((n) => n.id == 'x').parentId, expectedParent);
      }
      final x = d.server.nodes['x']!;
      expect(x.parentId, expectedParent);
      expect(x.title, 'X moved');
      expect(x.description, 'precious');
      await d.expectConverged();
    }

    test('lands on the nearest live ancestor', () async {
      await moveIntoDeleted(deleted: 'd', target: 'e', expectedParent: 'h');
    });

    test('climbs past a deleted parent of the deleted node', () async {
      await moveIntoDeleted(deleted: 'h', target: 'e', expectedParent: 'r');
    });

    test('goes to the top level when no ancestor is alive', () async {
      await moveIntoDeleted(deleted: 's', target: 's1', expectedParent: null);
    });

    test('a node created offline under a deleted parent is kept', () async {
      final d = await TwoDevices.open(tree);
      addTearDown(d.close);
      d.a.goOffline();
      await d.b.repo.deleteNode('d');
      await d.b.drain();
      await d.a.repo.saveNode(
          item('born', parentId: 'e', title: 'born offline', day: 4));
      await d.a.goOnline();

      expect(d.server.nodes['born']!.parentId, 'h');
      expect(d.server.nodes['born']!.title, 'born offline');
      await d.expectConverged();
    });
  });

  group('(d) a move that would close a cycle', () {
    // r ─ p      r ─ c
    final tree = [item('r'), item('p', parentId: 'r'), item('c', parentId: 'r')];

    for (final aFirst in [true, false]) {
      test('crossed moves, ${aFirst ? 'A' : 'B'} first: the second is dropped',
          () async {
        final d = await TwoDevices.open(tree);
        addTearDown(d.close);
        d.a.goOffline();
        d.b.goOffline();
        await d.a.repo
            .saveNode(item('p', parentId: 'c', title: 'p moved by A', day: 2));
        await d.b.repo
            .saveNode(item('c', parentId: 'p', title: 'c moved by B', day: 3));

        final (first, second) = aFirst ? (d.a, d.b) : (d.b, d.a);
        await first.goOnline();
        await second.goOnline();

        final p = d.server.nodes['p']!;
        final c = d.server.nodes['c']!;
        // Both renames apply; only the second move is dropped.
        expect(p.title, 'p moved by A');
        expect(c.title, 'c moved by B');
        if (aFirst) {
          expect(p.parentId, 'c');
          expect(c.parentId, 'r');
        } else {
          expect(c.parentId, 'p');
          expect(p.parentId, 'r');
        }
        await d.expectConverged();
      }, timeout: const Timeout(Duration(seconds: 10)));
    }

    test('a queued move never shows a cycle on screen', () async {
      final d = await TwoDevices.open(tree);
      addTearDown(d.close);
      d.b.goOffline();
      await d.a.repo.saveNode(item('p', parentId: 'c', day: 2));
      await d.a.drain();
      await d.b.repo.saveNode(item('c', parentId: 'p', title: 'c2', day: 3));

      final pushed = <List<PriorityNode>>[];
      final sub = d.b.repo.serverUpdates.listen(pushed.add);
      addTearDown(sub.cancel);
      d.b.link.offline = false;
      await d.b.refresh();
      await d.b.drain();

      expect(pushed, isNotEmpty);
      for (final tree in pushed) {
        TwoDevices.expectNoCycle({for (final n in tree) n.id: n});
        expect(tree.firstWhere((n) => n.id == 'c').title, 'c2');
      }
      await d.expectConverged();
    }, timeout: const Timeout(Duration(seconds: 10)));
  });

  group('(e) a restart with an unsent outbox', () {
    // r ─ n      r ─ d ─ g      r ─ h ─ k      r ─ x
    final tree = [
      item('r'),
      item('n', parentId: 'r', title: 'n'),
      item('d', parentId: 'r'),
      item('g', parentId: 'd'),
      item('h', parentId: 'r'),
      item('k', parentId: 'h'),
      item('x', parentId: 'r', description: 'precious'),
      item('p', parentId: 'r'),
      item('c', parentId: 'r'),
    ];

    test('the reopened queue is delivered and resolved the same way',
        () async {
      final d = await TwoDevices.open(tree);
      addTearDown(d.close);
      d.a.goOffline();
      await d.a.repo.saveNode(item('n', parentId: 'r', title: 'A, older', day: 2));
      await d.a.repo.saveNode(item('g', parentId: 'd', title: 'A edits g', day: 9));
      await d.a.repo.saveNode(item('x', parentId: 'k', title: 'x moved', description: 'precious', day: 9));
      await d.a.repo.saveNode(item('p', parentId: 'c', day: 9));
      expect(await d.a.pendingCount(), 4);

      // The app is killed and started again, still offline.
      await d.a.restart();
      expect(await d.a.pendingCount(), 4);
      expect((await d.a.cached())['n']!.title, 'A, older');

      // Meanwhile B, online: a newer edit, two deletes and the crossing move.
      await d.b.repo.saveNode(item('n', parentId: 'r', title: 'B, newer', day: 3));
      await d.b.repo.deleteNode('d');
      await d.b.repo.deleteNode('h');
      await d.b.repo.saveNode(item('c', parentId: 'p', day: 8));
      await d.b.drain();

      await d.a.goOnline();

      expect(d.server.nodes['n']!.title, 'B, newer');
      expect(d.server.nodes.containsKey('g'), isFalse);
      expect(d.server.nodes['x']!.parentId, 'r');
      expect(d.server.nodes['x']!.description, 'precious');
      expect(d.server.nodes['p']!.parentId, 'r');
      expect(d.server.nodes['c']!.parentId, 'p');
      await d.expectConverged();
    });
  });

  group('reading tombstones', () {
    final tree = [item('r'), item('d', parentId: 'r'), item('g', parentId: 'd')];

    test('a server without the table is read as having none', () async {
      final d = await TwoDevices.open(tree);
      addTearDown(d.close);
      d.server.tombstoneTableMissing = true;
      d.a.goOffline();
      await d.a.repo.saveNode(item('n', parentId: 'r', day: 2));
      d.a.link.offline = false;
      final cached = await d.a.refresh();
      expect(cached.keys, containsAll(['r', 'd', 'g', 'n']));
      await d.a.drain();
      expect(d.server.nodes.containsKey('n'), isTrue);
    });

    test('a failed read fails the refresh instead of reading as none',
        () async {
      final d = await TwoDevices.open(tree);
      addTearDown(d.close);
      d.a.goOffline();
      await d.a.repo.saveNode(item('g', parentId: 'd', title: 'queued', day: 2));
      await d.b.repo.deleteNode('d');
      await d.b.drain();

      final pushed = <List<PriorityNode>>[];
      final sub = d.a.repo.serverUpdates.listen(pushed.add);
      addTearDown(sub.cancel);
      d.a.link.offline = false;
      d.a.link.failTombstones = FakeRemote.offlineError;
      await d.a.refresh();
      // Read as "none", the queued edit would have been pushed back on
      // screen under a parent that is gone. Instead the cache stays as it was.
      expect(pushed, isEmpty);
      expect((await d.a.cached())['g']!.title, 'queued');

      d.a.link.failTombstones =
          const PostgrestException(message: 'denied', code: '42501');
      await d.a.refresh();
      expect(pushed, isEmpty);

      await d.a.drain();
      await d.expectConverged();
    });

    test('with an empty cache a failed read is thrown', () async {
      final server = ConflictFakeServer(initial: tree);
      final factory = newDatabaseFactoryMemory();
      final a = await Device.open('a', server, factory);
      addTearDown(a.close);
      // Pending work but nothing cached: the read has to go to the server.
      a.goOffline();
      await a.repo.saveNode(item('n', parentId: 'r', day: 2));
      await a.store.replaceAll(Device.userId, const []);
      a.link.offline = false;
      a.link.failTombstones =
          const PostgrestException(message: 'denied', code: '42501');
      await expectLater(
        a.repo.getAllNodes(),
        throwsA(isA<PostgrestException>()),
      );
      a.link.failTombstones = FakeRemote.offlineError;
      await expectLater(
        a.repo.getAllNodes(),
        throwsA(same(FakeRemote.offlineError)),
      );
      expect(a.sync.status.value, SyncStatus.offline);
    });
  });
}
