import 'package:sembast/sembast.dart';

import '../../domain/models/priority_node.dart';
import '../dto/priority_node_dto.dart';

/// This device's copy of every user's priority tree, as last read from or
/// written to the server.
///
/// Each user gets a store of their own (`nodes_<userId>`) and each node is one
/// record in it, keyed by the node id, with [PriorityNodeDto.toJson] as the
/// value. An edit therefore rewrites one record, never the whole tree, which
/// matters on native where sembast appends every write to its file.
///
/// Every method takes the user id explicitly: nothing here knows who is signed
/// in, and no call can reach another user's store by accident.
class NodeCacheStore {
  final Database _db;

  NodeCacheStore(this._db);

  StoreRef<String, Map<String, Object?>> _store(String userId) {
    if (userId.isEmpty) throw ArgumentError.value(userId, 'userId');
    return stringMapStoreFactory.store('nodes_$userId');
  }

  /// The cached tree of [userId], in no particular order. Empty when nothing
  /// was ever cached for them.
  Future<List<PriorityNode>> load(String userId) async {
    final records = await _store(userId).find(_db);
    return [for (final record in records) _decode(record.value)];
  }

  /// Makes the cached tree of [userId] exactly [nodes]: records that are not
  /// in [nodes] are deleted, and only records whose content changed are
  /// written. One transaction, so a reader never sees half of it.
  ///
  /// Returns whether anything changed.
  ///
  /// [onlyIf], when given, is checked inside the transaction before anything
  /// is written: if it returns false nothing is written and the result is
  /// false. Writes are serialized by sembast, so a write queued behind this
  /// transaction always lands after it.
  Future<bool> replaceAll(
    String userId,
    List<PriorityNode> nodes, {
    bool Function()? onlyIf,
  }) async {
    final store = _store(userId);
    return _db.transaction((txn) async {
      if (onlyIf != null && !onlyIf()) return false;
      var changed = false;
      final existing = {
        for (final record in await store.find(txn)) record.key: record.value,
      };
      final keep = <String>{};
      for (final node in nodes) {
        keep.add(node.id);
        final value = PriorityNodeDto.fromEntity(node).toJson();
        final old = existing[node.id];
        if (old != null && _sameFlatMap(old, value)) continue;
        await store.record(node.id).put(txn, value);
        changed = true;
      }
      final gone = [
        for (final key in existing.keys)
          if (!keep.contains(key)) key,
      ];
      if (gone.isNotEmpty) {
        await store.records(gone).delete(txn);
        changed = true;
      }
      return changed;
    });
  }

  /// Inserts or overwrites [nodes] in the cached tree of [userId], leaving
  /// every other record alone.
  Future<void> putAll(String userId, List<PriorityNode> nodes) async {
    if (nodes.isEmpty) return;
    await _db.transaction((txn) => putAllIn(txn, userId, nodes));
  }

  /// [putAll] as part of the caller's transaction [txn], so it commits or
  /// rolls back together with whatever else the transaction writes.
  Future<void> putAllIn(
    Transaction txn,
    String userId,
    List<PriorityNode> nodes,
  ) async {
    final store = _store(userId);
    for (final node in nodes) {
      await store
          .record(node.id)
          .put(txn, PriorityNodeDto.fromEntity(node).toJson());
    }
  }

  /// Deletes node [id] and, as the server's `ON DELETE CASCADE` does, every
  /// cached node under it.
  Future<void> deleteSubtree(String userId, String id) =>
      _db.transaction((txn) => deleteSubtreeIn(txn, userId, id));

  /// [deleteSubtree] as part of the caller's transaction [txn].
  Future<void> deleteSubtreeIn(
    Transaction txn,
    String userId,
    String id,
  ) async {
    final store = _store(userId);
    final children = <String, List<String>>{};
    for (final record in await store.find(txn)) {
      final parentId = record.value['parentId'];
      if (parentId is String) {
        children.putIfAbsent(parentId, () => []).add(record.key);
      }
    }
    final doomed = <String>{};
    final pending = [id];
    while (pending.isNotEmpty) {
      final next = pending.removeLast();
      if (!doomed.add(next)) continue;
      pending.addAll(children[next] ?? const []);
    }
    await store.records(doomed.toList()).delete(txn);
  }

  static PriorityNode _decode(Map<String, Object?> value) =>
      PriorityNodeDto.fromJson(Map<String, dynamic>.from(value)).toEntity();

  /// The DTO's JSON is flat (strings, numbers, booleans, null), so a shallow
  /// comparison is a full one.
  static bool _sameFlatMap(Map<String, Object?> a, Map<String, Object?> b) {
    if (a.length != b.length) return false;
    for (final entry in b.entries) {
      if (!a.containsKey(entry.key) || a[entry.key] != entry.value) {
        return false;
      }
    }
    return true;
  }
}
