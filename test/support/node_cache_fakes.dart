import 'dart:async';

import 'package:priority_lists/data/local/node_cache_store.dart';
import 'package:priority_lists/data/local/outbox_store.dart';
import 'package:priority_lists/data/services/sync_service.dart';
import 'package:priority_lists/domain/models/activity_event.dart';
import 'package:priority_lists/domain/models/color_preset.dart';
import 'package:priority_lists/domain/models/node_mark.dart';
import 'package:priority_lists/domain/models/priority.dart';
import 'package:priority_lists/domain/models/priority_node.dart';
import 'package:priority_lists/domain/repositories/activity_log_repository.dart';
import 'package:priority_lists/domain/repositories/priority_node_repository.dart';
import 'package:http/http.dart' show ClientException;
import 'package:sembast/sembast.dart' show Database, Transaction;
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

PriorityNode node(
  String id, {
  String? parentId,
  String? title,
  Priority priority = Priority.medium,
  int position = 0,
}) =>
    PriorityNode(
      id: id,
      parentId: parentId,
      title: title ?? id,
      priority: priority,
      position: position,
      createdAt: DateTime.utc(2026, 1, 1),
      updatedAt: DateTime.utc(2026, 1, 1),
    );

/// A node with every optional field set, to check nothing is lost on the way.
PriorityNode fullNode() => PriorityNode(
      id: 'full',
      parentId: 'parent',
      title: 'Full',
      description: 'Every field',
      priority: Priority.high,
      position: 7,
      colorPreset: ColorPreset.values.last,
      mark: NodeMark.values.first,
      unfocused: true,
      createdAt: DateTime.utc(2026, 3, 4, 5, 6, 7, 8),
      updatedAt: DateTime.utc(2026, 5, 6, 7, 8, 9, 10),
    );

/// A server stand-in: an in-memory tree that can be switched offline, made
/// to reject writes, or held mid-read with a completer.
class FakeRemote implements PriorityNodeRepository {
  final Map<String, PriorityNode> nodes = {};
  bool offline = false;
  bool rejectWrites = false;
  int reads = 0;
  int writes = 0;

  /// Errors the next writes throw, one per write, before touching [nodes].
  final List<Object> failNext = [];

  /// The next this-many writes are applied, then answer with a network error:
  /// the server has the change, the client never hears so.
  int loseAcks = 0;

  /// Every write the server applied, in order: `save:a`, `saveAll:a,b`,
  /// `delete:a`.
  final List<String> writeLog = [];

  /// When set, the next write waits for it before doing anything.
  Completer<void>? holdWrite;

  /// When set, the next read waits for it before answering.
  Completer<void>? holdRead;

  FakeRemote([List<PriorityNode> initial = const []]) {
    for (final n in initial) {
      nodes[n.id] = n;
    }
  }

  static final ClientException offlineError =
      ClientException('Failed host lookup');

  @override
  Future<List<PriorityNode>> getAllNodes() async {
    reads++;
    final hold = holdRead;
    holdRead = null;
    if (hold != null) await hold.future;
    if (offline) throw offlineError;
    return nodes.values.toList();
  }

  Future<void> _checkWrite() async {
    writes++;
    final hold = holdWrite;
    holdWrite = null;
    if (hold != null) await hold.future;
    if (offline) throw offlineError;
    if (failNext.isNotEmpty) throw failNext.removeAt(0);
    if (rejectWrites) throw StateError('rejected');
  }

  void _ack() {
    if (loseAcks > 0) {
      loseAcks--;
      throw offlineError;
    }
  }

  @override
  Future<void> saveNode(PriorityNode node) async {
    await _checkWrite();
    nodes[node.id] = node;
    writeLog.add('save:${node.id}');
    _ack();
  }

  @override
  Future<void> saveNodes(List<PriorityNode> list) async {
    await _checkWrite();
    for (final n in list) {
      nodes[n.id] = n;
    }
    writeLog.add('saveAll:${list.map((n) => n.id).join(',')}');
    _ack();
  }

  @override
  Future<void> deleteNode(String id) async {
    await _checkWrite();
    writeLog.add('delete:$id');
    final doomed = {id};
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
    nodes.removeWhere((key, _) => doomed.contains(key));
    _ack();
  }
}

/// A PostgREST error with [code], as the client raises it.
PostgrestException postgrestError(String? code) =>
    PostgrestException(message: 'server said $code', code: code);

ActivityEvent event(
  String id, {
  DateTime? at,
  ActivityAction action = ActivityAction.updated,
}) =>
    ActivityEvent(
      id: id,
      at: at ?? DateTime(2026, 1, 1, 12),
      action: action,
      nodeId: 'n-$id',
      nodeTitle: 'title $id',
      path: const ['Root', 'Work'],
      details: 'details $id',
    );

/// The log table stand-in. [append] is idempotent by id, like the upsert
/// with `ignoreDuplicates`; with [duplicatesThrow] it raises `23505` instead,
/// like a plain insert.
class FakeLogRemote implements ActivityLogRepository {
  final Map<String, ActivityEvent> rows = {};
  final List<String> appendLog = [];
  final List<Object> failNext = [];
  bool offline = false;
  bool duplicatesThrow = false;
  int appends = 0;

  /// When set, the next append waits for it before doing anything.
  Completer<void>? holdAppend;

  @override
  Future<void> append(ActivityEvent event) async {
    appends++;
    final hold = holdAppend;
    holdAppend = null;
    if (hold != null) await hold.future;
    if (offline) throw FakeRemote.offlineError;
    if (failNext.isNotEmpty) throw failNext.removeAt(0);
    if (rows.containsKey(event.id)) {
      if (duplicatesThrow) throw postgrestError('23505');
      return;
    }
    rows[event.id] = event;
    appendLog.add(event.id);
  }

  @override
  Future<List<ActivityEvent>> recent({
    int limit = 500,
    DateTime? since,
    Set<ActivityAction>? actions,
  }) async {
    if (actions != null && actions.isEmpty) return [];
    if (offline) throw FakeRemote.offlineError;
    final filtered = isActionFilter(actions);
    final list = [
      for (final e in rows.values)
        if ((since == null || !e.at.isBefore(since)) &&
            (!filtered || actions!.contains(e.action)))
          e,
    ]..sort((a, b) => b.at.compareTo(a.at));
    return list.take(limit).toList();
  }
}

/// Timers that only fire when the test says so.
class FakeScheduler {
  final List<FakeTimer> timers = [];

  /// Delays of every timer ever created, in order.
  final List<Duration> delays = [];

  Timer call(Duration delay, void Function() callback) {
    final timer = FakeTimer(delay, callback);
    timers.add(timer);
    delays.add(delay);
    return timer;
  }

  List<FakeTimer> get active => [
        for (final t in timers)
          if (t.isActive) t,
      ];

  /// Fires every active timer once.
  void fireAll() {
    for (final t in active) {
      t.fire();
    }
  }
}

class FakeTimer implements Timer {
  final Duration delay;
  final void Function() _callback;
  bool _active = true;

  FakeTimer(this.delay, this._callback);

  void fire() {
    if (!_active) return;
    _active = false;
    _callback();
  }

  @override
  void cancel() => _active = false;

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;
}

/// A sync service over [db] with fake time, sending to [remote] and
/// [logRemote].
SyncService fakeSync(
  Database db, {
  required FakeRemote remote,
  FakeLogRemote? logRemote,
  String userId = 'alice',
  String? Function()? currentUserId,
  FakeScheduler? scheduler,
  OutboxStore? outbox,
  Duration sendTimeout = const Duration(seconds: 30),
}) {
  final sched = scheduler ?? FakeScheduler();
  return SyncService(
    userId: userId,
    outbox: outbox ?? OutboxStore(db),
    nodeRemote: remote,
    logRemote: logRemote ?? FakeLogRemote(),
    currentUserId: currentUserId ?? () => userId,
    now: () => DateTime.utc(2026, 6, 1),
    timer: sched.call,
    sendTimeout: sendTimeout,
  );
}

/// A cache whose local writes (`putAllIn`, `deleteSubtreeIn`) and
/// `replaceAll` can be held or hooked, to land a local write at a precise
/// point of a refresh.
class HookedNodeCacheStore extends NodeCacheStore {
  /// Runs once, right after a `replaceAll` commit and before its caller sees
  /// the result.
  void Function()? afterCommit;

  /// Runs once, right before a `replaceAll` starts its transaction.
  void Function()? beforeReplace;

  /// When set, the next `putAllIn` or `deleteSubtreeIn` waits for it (inside
  /// the write's transaction; reads are not blocked by it).
  Completer<void>? writeGate;

  /// `replaceAll` calls whose `onlyIf` said no.
  int aborted = 0;

  HookedNodeCacheStore(super.db);

  Future<void> _gate() async {
    final gate = writeGate;
    writeGate = null;
    if (gate != null) await gate.future;
  }

  @override
  Future<void> putAllIn(
    Transaction txn,
    String userId,
    List<PriorityNode> nodes,
  ) async {
    await _gate();
    await super.putAllIn(txn, userId, nodes);
  }

  @override
  Future<void> deleteSubtreeIn(Transaction txn, String userId, String id) async {
    await _gate();
    await super.deleteSubtreeIn(txn, userId, id);
  }

  @override
  Future<bool> replaceAll(
    String userId,
    List<PriorityNode> nodes, {
    bool Function()? onlyIf,
  }) async {
    final before = beforeReplace;
    beforeReplace = null;
    before?.call();
    final changed = await super.replaceAll(userId, nodes, onlyIf: () {
      final ok = onlyIf == null || onlyIf();
      if (!ok) aborted++;
      return ok;
    });
    final hook = afterCommit;
    afterCommit = null;
    hook?.call();
    return changed;
  }
}
