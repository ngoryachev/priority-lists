import 'dart:developer' as developer;

import 'package:sembast/sembast.dart';

import '../../domain/models/activity_event.dart';
import '../../domain/models/priority_node.dart';
import '../dto/priority_node_dto.dart';

/// One write made on this device that the server has not confirmed yet.
///
/// Every operation is idempotent on the server (upsert by id, delete by id,
/// log insert that ignores duplicates), so sending one twice is harmless.
sealed class OutboxOp {
  const OutboxOp();

  String get type;

  Map<String, Object?> toJson();

  /// Decodes what [toJson] wrote. Throws [FormatException] on anything else.
  static OutboxOp fromJson(Map<String, Object?> json) {
    final type = json['type'];
    switch (type) {
      case SaveNodeOp.typeName:
        return SaveNodeOp(_decodeNode(json['node']));
      case SaveNodesOp.typeName:
        final nodes = json['nodes'];
        if (nodes is! List) throw const FormatException('nodes is not a list');
        return SaveNodesOp([for (final n in nodes) _decodeNode(n)]);
      case DeleteNodeOp.typeName:
        final id = json['id'];
        if (id is! String) throw const FormatException('id is not a string');
        return DeleteNodeOp(id);
      case AppendLogOp.typeName:
        return AppendLogOp(_decodeEvent(json['event']));
    }
    throw FormatException('Unknown outbox operation type: $type');
  }
}

/// `PriorityNodeRepository.saveNode`.
class SaveNodeOp extends OutboxOp {
  static const String typeName = 'saveNode';
  final PriorityNode node;

  const SaveNodeOp(this.node);

  @override
  String get type => typeName;

  @override
  Map<String, Object?> toJson() =>
      {'type': type, 'node': PriorityNodeDto.fromEntity(node).toJson()};
}

/// `PriorityNodeRepository.saveNodes`.
class SaveNodesOp extends OutboxOp {
  static const String typeName = 'saveNodes';
  final List<PriorityNode> nodes;

  SaveNodesOp(List<PriorityNode> nodes) : nodes = List.unmodifiable(nodes);

  @override
  String get type => typeName;

  @override
  Map<String, Object?> toJson() => {
        'type': type,
        'nodes': [
          for (final n in nodes) PriorityNodeDto.fromEntity(n).toJson(),
        ],
      };
}

/// `PriorityNodeRepository.deleteNode` (the server cascades to the subtree).
class DeleteNodeOp extends OutboxOp {
  static const String typeName = 'deleteNode';
  final String id;

  const DeleteNodeOp(this.id);

  @override
  String get type => typeName;

  @override
  Map<String, Object?> toJson() => {'type': type, 'id': id};
}

/// `ActivityLogRepository.append`.
class AppendLogOp extends OutboxOp {
  static const String typeName = 'appendLog';
  final ActivityEvent event;

  const AppendLogOp(this.event);

  @override
  String get type => typeName;

  @override
  Map<String, Object?> toJson() => {
        'type': type,
        'event': {
          'id': event.id,
          'at': event.at.toUtc().toIso8601String(),
          'action': event.action.name,
          'nodeId': event.nodeId,
          'nodeTitle': event.nodeTitle,
          'path': event.path,
          'details': event.details,
        },
      };
}

PriorityNode _decodeNode(Object? json) {
  if (json is! Map) throw const FormatException('node is not a map');
  return PriorityNodeDto.fromJson(Map<String, dynamic>.from(json)).toEntity();
}

ActivityEvent _decodeEvent(Object? json) {
  if (json is! Map) throw const FormatException('event is not a map');
  return ActivityEvent(
    id: json['id'] as String,
    at: DateTime.parse(json['at'] as String).toLocal(),
    action: ActivityAction.fromName(json['action'] as String),
    nodeId: json['nodeId'] as String?,
    nodeTitle: json['nodeTitle'] as String? ?? '',
    path: [
      for (final part in (json['path'] as List<Object?>? ?? const []))
        part as String,
    ],
    details: json['details'] as String? ?? '',
  );
}

/// An operation waiting in the outbox, with the key that orders it.
class OutboxEntry {
  final int key;
  final OutboxOp op;

  const OutboxEntry(this.key, this.op);
}

/// An operation the server kept refusing, set aside so the queue can go on.
class UnsentEntry {
  final int key;

  /// Null when the stored operation could not even be decoded.
  final OutboxOp? op;
  final String error;
  final DateTime failedAt;
  final int attempts;

  const UnsentEntry({
    required this.key,
    required this.op,
    required this.error,
    required this.failedAt,
    required this.attempts,
  });
}

/// This device's durable queue of writes not yet confirmed by the server,
/// in the same sembast database as the node cache.
///
/// Each user has two stores of their own: `outbox_<userId>`, the FIFO queue,
/// and `unsent_<userId>`, the operations the server refused for good. Keys
/// are ints assigned by sembast's `add`, which only ever grow, so key order is
/// the order the writes were made in. Both stores survive restarts and
/// sign-outs; nothing here knows who is signed in.
class OutboxStore {
  final Database _db;

  OutboxStore(this._db);

  StoreRef<int, Map<String, Object?>> _outbox(String userId) {
    if (userId.isEmpty) throw ArgumentError.value(userId, 'userId');
    return intMapStoreFactory.store('outbox_$userId');
  }

  StoreRef<int, Map<String, Object?>> _unsent(String userId) {
    if (userId.isEmpty) throw ArgumentError.value(userId, 'userId');
    return intMapStoreFactory.store('unsent_$userId');
  }

  /// Appends [op] to the end of [userId]'s queue and returns its key.
  ///
  /// [alongWith], when given, runs in the same transaction before the append
  /// (the local cache write the operation mirrors): both commit or neither
  /// does, so a crash or a failure in between can never leave an edit in the
  /// cache that the outbox will not send. It must write to this database.
  Future<int> enqueue(
    String userId,
    OutboxOp op, {
    DateTime? queuedAt,
    Future<void> Function(Transaction txn)? alongWith,
  }) {
    final store = _outbox(userId);
    final value = {
      ...op.toJson(),
      'queuedAt': (queuedAt ?? DateTime.now()).toUtc().toIso8601String(),
    };
    if (alongWith == null) return store.add(_db, value);
    return _db.transaction((txn) async {
      await alongWith(txn);
      return store.add(txn, value);
    });
  }

  /// The oldest queued operation of [userId], or null when the queue is
  /// empty. A record that cannot be decoded is moved to the unsent list on
  /// the way, so it can never block the queue.
  Future<OutboxEntry?> head(String userId) async {
    final store = _outbox(userId);
    while (true) {
      final record =
          await store.findFirst(_db, finder: Finder(sortOrders: [SortOrder(Field.key)]));
      if (record == null) return null;
      final op = _tryDecode(record.value);
      if (op != null) return OutboxEntry(record.key, op);
      developer.log(
        'Undecodable outbox record ${record.key} set aside',
        name: 'OutboxStore',
        level: 900,
      );
      await moveToUnsent(
        userId,
        record.key,
        error: 'Undecodable outbox record',
        failedAt: DateTime.now(),
        attempts: 0,
      );
    }
  }

  /// Every queued operation of [userId], oldest first. Undecodable records
  /// are skipped here; [head] sets them aside.
  Future<List<OutboxEntry>> pending(String userId) async {
    final records = await _outbox(userId)
        .find(_db, finder: Finder(sortOrders: [SortOrder(Field.key)]));
    return [
      for (final record in records)
        if (_tryDecode(record.value) case final op?) OutboxEntry(record.key, op),
    ];
  }

  /// Number of queued operations of [userId].
  Future<int> pendingCount(String userId) => _outbox(userId).count(_db);

  /// Drops a confirmed operation from [userId]'s queue. A missing key is not
  /// an error: another instance may have confirmed it already.
  Future<void> remove(String userId, int key) =>
      _outbox(userId).record(key).delete(_db);

  /// Moves operation [key] from [userId]'s queue to their unsent list, in one
  /// transaction. Does nothing if the key is no longer queued.
  Future<void> moveToUnsent(
    String userId,
    int key, {
    required String error,
    required DateTime failedAt,
    required int attempts,
  }) async {
    final outbox = _outbox(userId);
    final unsent = _unsent(userId);
    await _db.transaction((txn) async {
      final value = await outbox.record(key).get(txn);
      if (value == null) return;
      await unsent.add(txn, {
        ...value,
        'outboxKey': key,
        'error': error,
        'failedAt': failedAt.toUtc().toIso8601String(),
        'attempts': attempts,
      });
      await outbox.record(key).delete(txn);
    });
  }

  /// The operations of [userId] the server refused for good, oldest first.
  Future<List<UnsentEntry>> unsent(String userId) async {
    final records = await _unsent(userId)
        .find(_db, finder: Finder(sortOrders: [SortOrder(Field.key)]));
    return [
      for (final record in records)
        UnsentEntry(
          key: record.key,
          op: _tryDecode(record.value),
          error: record.value['error'] as String? ?? '',
          failedAt: DateTime.tryParse(record.value['failedAt'] as String? ?? '')
                  ?.toLocal() ??
              DateTime.fromMillisecondsSinceEpoch(0),
          attempts: record.value['attempts'] as int? ?? 0,
        ),
    ];
  }

  /// Number of operations in [userId]'s unsent list.
  Future<int> unsentCount(String userId) => _unsent(userId).count(_db);

  static OutboxOp? _tryDecode(Map<String, Object?> value) {
    try {
      return OutboxOp.fromJson(value);
    } catch (_) {
      return null;
    }
  }
}

/// [server] as it will look once [ops] (oldest first) reach the server: a
/// saved node replaces the one with its id (or is added), a deleted node goes
/// with its whole subtree, and log events change nothing.
///
/// Used to lay still-pending local edits over a fresh server read, so a
/// background refresh never takes back what the user just did.
List<PriorityNode> applyPending(
  List<PriorityNode> server,
  Iterable<OutboxOp> ops,
) {
  if (ops.isEmpty) return server;
  final byId = <String, PriorityNode>{for (final n in server) n.id: n};
  for (final op in ops) {
    switch (op) {
      case SaveNodeOp(:final node):
        byId[node.id] = node;
      case SaveNodesOp(:final nodes):
        for (final n in nodes) {
          byId[n.id] = n;
        }
      case DeleteNodeOp(:final id):
        _removeSubtree(byId, id);
      case AppendLogOp():
        break;
    }
  }
  return byId.values.toList();
}

void _removeSubtree(Map<String, PriorityNode> byId, String id) {
  final children = <String, List<String>>{};
  for (final n in byId.values) {
    final parentId = n.parentId;
    if (parentId != null) children.putIfAbsent(parentId, () => []).add(n.id);
  }
  final pending = [id];
  final doomed = <String>{};
  while (pending.isNotEmpty) {
    final next = pending.removeLast();
    if (!doomed.add(next)) continue;
    pending.addAll(children[next] ?? const []);
  }
  byId.removeWhere((key, _) => doomed.contains(key));
}
