import 'package:priority_lists/data/local/node_cache_store.dart';
import 'package:priority_lists/data/local/outbox_store.dart';
import 'package:priority_lists/data/repositories/caching_priority_node_repository.dart';
import 'package:priority_lists/data/services/sync_service.dart';
import 'package:priority_lists/domain/models/priority_node.dart';
import 'package:priority_lists/domain/repositories/node_tombstone_source.dart';
import 'package:priority_lists/domain/repositories/priority_node_repository.dart';
import 'package:sembast/sembast.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import 'node_cache_fakes.dart';

/// An in-memory `nodes` + `node_tombstones` with the conflict rules of
/// migration 011, written out independently of the client's mirror in
/// `applyPending`:
/// - an INSERT of an id with a tombstone and no live row is skipped;
/// - `updated_at` is clamped to [now]; an update older than the row
///   (compared to `min(row, now)`) is skipped, an equal one applies;
/// - a parent that is not live but has a tombstone is replaced by its nearest
///   live ancestor through the tombstones' parents, or the top level;
/// - a move of an existing row that would close a cycle keeps its parent;
/// - what is left of `nodes_guard_parent`: a parent that does not exist is
///   refused with a PostgREST error.
/// Every resolved case returns normally, as the server answers 2xx. A delete
/// takes the subtree and records a tombstone for each removed row.
///
/// One user only: the rules' user_id filters are checked in verify_011.sh.
class ConflictFakeServer {
  final Map<String, PriorityNode> nodes = {};

  /// Deleted node id to its parent at deletion.
  final Map<String, String?> tombstones = {};

  /// The server's clock.
  DateTime Function() now;

  /// When true, a tombstone read answers as a server without migration 011.
  bool tombstoneTableMissing = false;

  /// Every write applied, in arrival order: `save:a`, `delete:a`.
  final List<String> writeLog = [];

  ConflictFakeServer({
    List<PriorityNode> initial = const [],
    DateTime Function()? now,
  }) : now = now ?? (() => DateTime.utc(2030)) {
    for (final n in initial) {
      nodes[n.id] = n;
    }
  }

  List<PriorityNode> read() => nodes.values.toList();

  Map<String, String?> readTombstones() {
    if (tombstoneTableMissing) {
      throw const PostgrestException(
        message: 'Could not find the table public.node_tombstones',
        code: 'PGRST205',
      );
    }
    return Map.of(tombstones);
  }

  void save(PriorityNode incoming) {
    writeLog.add('save:${incoming.id}');
    final existing = nodes[incoming.id];
    if (existing == null && tombstones.containsKey(incoming.id)) return;

    final serverNow = now();
    final stamped = incoming.updatedAt.isAfter(serverNow)
        ? serverNow
        : incoming.updatedAt;
    if (existing != null) {
      final current = existing.updatedAt.isAfter(serverNow)
          ? serverNow
          : existing.updatedAt;
      if (stamped.isBefore(current)) return;
    }

    var parentId = incoming.parentId;
    if (parentId != null &&
        !nodes.containsKey(parentId) &&
        tombstones.containsKey(parentId)) {
      parentId = _rescue(parentId);
    }
    if (parentId != null && existing != null && _closesCycle(incoming.id, parentId)) {
      parentId = existing.parentId;
    }
    if (parentId != null && !nodes.containsKey(parentId)) {
      throw PostgrestException(
        message: 'parent node $parentId does not exist',
        code: 'P0001',
      );
    }
    nodes[incoming.id] = incoming.withParent(parentId, updatedAt: stamped);
  }

  void delete(String id) {
    writeLog.add('delete:$id');
    if (!nodes.containsKey(id)) return;
    final doomed = <String>{id};
    var grew = true;
    while (grew) {
      grew = false;
      for (final n in nodes.values) {
        if (n.parentId != null &&
            doomed.contains(n.parentId) &&
            doomed.add(n.id)) {
          grew = true;
        }
      }
    }
    for (final gone in doomed) {
      tombstones[gone] = nodes.remove(gone)!.parentId;
    }
  }

  String? _rescue(String deleted) {
    final seen = <String>{deleted};
    String? cursor = deleted;
    while (cursor != null && tombstones.containsKey(cursor)) {
      final up = tombstones[cursor];
      if (up == null) return null;
      if (nodes.containsKey(up)) return up;
      if (!seen.add(up)) return null;
      cursor = up;
    }
    return null;
  }

  bool _closesCycle(String id, String parentId) {
    final seen = <String>{};
    String? cursor = parentId;
    while (cursor != null && seen.add(cursor)) {
      if (cursor == id) return true;
      cursor = nodes[cursor]?.parentId;
    }
    return false;
  }
}

/// One device's connection to the shared [ConflictFakeServer]: the network
/// can be cut per device.
class DeviceLink implements PriorityNodeRepository, NodeTombstoneSource {
  final ConflictFakeServer server;
  bool offline = false;

  /// When set, the next tombstone read throws it instead of answering.
  Object? failTombstones;

  DeviceLink(this.server);

  void _check() {
    if (offline) throw FakeRemote.offlineError;
  }

  @override
  Future<List<PriorityNode>> getAllNodes() async {
    _check();
    return server.read();
  }

  @override
  Future<Map<String, String?>> getTombstones() async {
    _check();
    final failure = failTombstones;
    failTombstones = null;
    if (failure != null) throw failure;
    return server.readTombstones();
  }

  @override
  Future<void> saveNode(PriorityNode node) async {
    _check();
    server.save(node);
  }

  @override
  Future<void> saveNodes(List<PriorityNode> nodes) async {
    _check();
    for (final n in nodes) {
      server.save(n);
    }
  }

  @override
  Future<void> deleteNode(String id) async {
    _check();
    server.delete(id);
  }
}

/// A device: its own sembast database (cache and outbox), sync service and
/// caching repository, talking to the shared server through a [DeviceLink].
class Device {
  static const String userId = 'alice';

  final String name;
  final DeviceLink link;
  final DatabaseFactory factory;
  final FakeScheduler scheduler = FakeScheduler();

  late Database db;
  late NodeCacheStore store;
  late OutboxStore outbox;
  late SyncService sync;
  late CachingPriorityNodeRepository repo;

  Device._(this.name, ConflictFakeServer server, this.factory)
      : link = DeviceLink(server);

  /// Opens the device and loads the server's tree into its cache.
  static Future<Device> open(
    String name,
    ConflictFakeServer server,
    DatabaseFactory factory,
  ) async {
    final device = Device._(name, server, factory);
    await device._start();
    await device.refresh();
    return device;
  }

  String get _path => '$name.db';

  Future<void> _start() async {
    db = await factory.openDatabase(_path);
    store = NodeCacheStore(db);
    outbox = OutboxStore(db);
    sync = SyncService(
      userId: userId,
      outbox: outbox,
      nodeRemote: link,
      logRemote: FakeLogRemote(),
      currentUserId: () => userId,
      now: () => DateTime.utc(2026, 6, 1),
      timer: scheduler.call,
    );
    repo = CachingPriorityNodeRepository(
      remote: link,
      store: store,
      userId: userId,
      sync: sync,
    );
    sync.probe = repo.refreshInBackground;
    await sync.start();
  }

  /// Stops everything and closes the database, as the app being killed would
  /// (the outbox is already durable).
  Future<void> close() async {
    await sync.whenIdle();
    sync.dispose();
    await repo.pendingRefresh;
    await repo.close();
    await db.close();
  }

  /// [close], then a fresh start on the same database file.
  Future<void> restart() async {
    await close();
    await _start();
  }

  void goOffline() => link.offline = true;

  /// Back online: whatever is queued is sent, oldest first.
  Future<void> goOnline() async {
    link.offline = false;
    sync.kick();
    await sync.whenIdle();
  }

  /// Sends what is queued (if online) and waits until the queue is idle.
  Future<void> drain() async {
    sync.kick();
    await sync.whenIdle();
  }

  /// A read as the UI makes it, with its background refresh awaited; returns
  /// the cached tree afterwards.
  Future<Map<String, PriorityNode>> refresh() async {
    await repo.getAllNodes();
    await repo.pendingRefresh;
    return cached();
  }

  Future<Map<String, PriorityNode>> cached() async => {
        for (final n in await store.load(userId)) n.id: n,
      };

  Future<int> pendingCount() => outbox.pendingCount(userId);
  Future<int> unsentCount() => outbox.unsentCount(userId);
}
