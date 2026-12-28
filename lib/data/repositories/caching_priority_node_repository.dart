import 'dart:async';
import 'dart:developer' as developer;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:sembast/sembast.dart' show Transaction;

import '../../domain/models/priority_node.dart';
import '../../domain/repositories/node_tombstone_source.dart';
import '../../domain/repositories/priority_node_repository.dart';
import '../local/node_cache_store.dart';
import '../local/outbox_store.dart';
import '../services/network_errors.dart';
import '../services/sync_service.dart';

/// The server's tree, read through this device's copy of it, with this
/// device's writes applied locally first and sent through the outbox.
///
/// - Reads answer from the cache whenever it has data and refresh it from
///   [remote] in the background; the fresh list replaces the cached tree
///   (deletions included) and is pushed through [serverUpdates]. With an empty
///   cache a read waits for the server, and a server failure is rethrown,
///   never turned into an empty list: an "empty" tree would make the caller
///   create a new root.
/// - Before a server tree replaces the cache or is pushed, the operations
///   still waiting in [sync]'s outbox are laid over it ([applyPending]), so a
///   refresh never takes back an edit the server has not received yet. They
///   go through the server's conflict rules on the way: when [remote] is a
///   [NodeTombstoneSource], its tombstones are read after the tree (only when
///   something is pending), so a pending save of a node another device
///   deleted does not flash back, and one under a deleted parent shows where
///   the server will put it. A failed tombstone read fails the refresh like a
///   failed tree read; only "the table does not exist yet" reads as none.
/// - Writes go to the cache and the durable outbox in one transaction, and
///   return; [sync] sends them to the server in the background. Only a
///   failure of the local database fails a write, and then neither changed.
/// - Every refresh tells [sync] whether the server was reachable.
/// - Everything is scoped to [userId], fixed at construction: the wrapper
///   never reads or writes another user's cache.
class CachingPriorityNodeRepository implements PriorityNodeRepository {
  final PriorityNodeRepository remote;
  final NodeCacheStore store;
  final String userId;
  final SyncService sync;

  // Synchronous on purpose: the list reaches the listener inside the same
  // call that checked no write overlapped the read, so no edit can slip in
  // between that check and the UI applying it.
  final StreamController<List<PriorityNode>> _updates =
      StreamController<List<PriorityNode>>.broadcast(sync: true);

  /// Bumped when a write starts and again when it ends, so a read can tell
  /// whether any write started or finished while it was in flight.
  int _writeSeq = 0;
  int _writesInFlight = 0;

  Future<void>? _refreshing;
  bool _closed = false;

  /// Whether the cache took a server tree that the UI never received: a write
  /// started between the cache commit and the emit. The UI then lags the
  /// cache, and later refreshes would see "no change" and stay silent, so the
  /// tree is emitted on the next refresh even if the cache did not change.
  bool _uiBehindCache = false;

  /// Set together with [_uiBehindCache]: once the writes settle, one more
  /// refresh runs to bring the UI up to date.
  bool _retryAfterWrites = false;

  CachingPriorityNodeRepository({
    required this.remote,
    required this.store,
    required this.userId,
    required this.sync,
  });

  /// Fresh server trees that differ from what the cache held, pushed after a
  /// background refresh. Never carries data a local write made stale.
  Stream<List<PriorityNode>> get serverUpdates => _updates.stream;

  /// The background refresh in flight, if any.
  @visibleForTesting
  Future<void>? get pendingRefresh => _refreshing;

  @override
  Future<List<PriorityNode>> getAllNodes() async {
    // Cleared before the read: the caller receives the cache, so the UI
    // catches up with it. A commit landing after the read sets it again.
    _uiBehindCache = false;
    final cached = await _readCache();
    if (cached.isNotEmpty) {
      _startBackgroundRefresh();
      return cached;
    }

    final startSeq = _writeSeq;
    final quiet = _writesInFlight == 0;
    final before = await _pendingOps();
    // An empty cache has nothing to fall back on: the server's error is the
    // answer, never an empty list.
    final List<PriorityNode> fresh;
    try {
      fresh = await _overlay(await remote.getAllNodes(), before);
    } catch (e) {
      if (isNetworkError(e)) sync.reportRefresh(reachable: false);
      rethrow;
    }
    sync.reportRefresh(reachable: true);
    if (quiet) {
      await _safely(() => store.replaceAll(
            userId,
            fresh,
            onlyIf: () => _untouchedSince(startSeq),
          ));
    }
    return fresh;
  }

  @override
  Future<void> saveNode(PriorityNode node) => _write(
        (txn) => store.putAllIn(txn, userId, [node]),
        SaveNodeOp(node),
      );

  @override
  Future<void> saveNodes(List<PriorityNode> nodes) => _write(
        (txn) => store.putAllIn(txn, userId, nodes),
        SaveNodesOp(nodes),
      );

  @override
  Future<void> deleteNode(String id) => _write(
        (txn) => store.deleteSubtreeIn(txn, userId, id),
        DeleteNodeOp(id),
      );

  /// Starts a background refresh unless one is already running. Used as the
  /// sync service's reachability probe while it is offline with nothing to
  /// send.
  void refreshInBackground() => _startBackgroundRefresh();

  /// Stops pushing updates. A refresh still in flight finishes silently.
  Future<void> close() async {
    _closed = true;
    await _updates.close();
  }

  Future<void> _write(
    Future<void> Function(Transaction txn) local,
    OutboxOp op,
  ) async {
    _writeSeq++;
    _writesInFlight++;
    try {
      // The cache and the outbox in one transaction: the edit is on screen
      // and survives a restart, and it is queued for the server, or neither.
      // [store] and the outbox share one database.
      await sync.enqueue(op, alongWith: local);
    } finally {
      _writesInFlight--;
      _writeSeq++;
      _maybeRetryAfterWrites();
    }
  }

  void _startBackgroundRefresh() {
    if (_refreshing != null || _closed) return;
    _refreshing = _refresh().whenComplete(() {
      _refreshing = null;
      _maybeRetryAfterWrites();
    });
  }

  /// Re-runs a refresh a write cut short after its cache commit, once no
  /// write is in flight. One retry per cut-short refresh, so an offline
  /// failure does not loop.
  void _maybeRetryAfterWrites() {
    if (!_retryAfterWrites || _writesInFlight > 0 || _refreshing != null) {
      return;
    }
    _retryAfterWrites = false;
    _startBackgroundRefresh();
  }

  Future<void> _refresh() async {
    // A write already underway would make whatever we read stale on arrival.
    // Skip this round; the next read refreshes again.
    if (_writesInFlight > 0) return;
    final startSeq = _writeSeq;
    try {
      // Taken before the read: an operation the outbox sends while the read
      // is in flight may or may not be in the answer, so it is laid over it
      // all the same.
      final before = await _pendingOps();
      final List<PriorityNode> fresh;
      try {
        fresh = await _overlay(await remote.getAllNodes(), before);
      } catch (e) {
        if (isNetworkError(e) && !_closed) {
          sync.reportRefresh(reachable: false);
        }
        rethrow;
      }
      if (_closed) return;
      sync.reportRefresh(reachable: true);
      if (!_untouchedSince(startSeq)) {
        // Cut short before the commit: if the UI was already behind, try
        // again once the writes settle.
        if (_uiBehindCache) _retryAfterWrites = true;
        return;
      }
      final changed = await store.replaceAll(
        userId,
        fresh,
        onlyIf: () => _untouchedSince(startSeq),
      );
      if (_closed) return;
      if (!_untouchedSince(startSeq)) {
        // Cut short after the commit: the cache may now be ahead of the UI.
        // Re-armed on every cut-short attempt; each retry waits for a write
        // to finish, so the count is bounded by the user's writes, and an
        // offline failure lands in the catch below without re-arming.
        if (changed || _uiBehindCache) {
          _uiBehindCache = true;
          _retryAfterWrites = true;
        }
        return;
      }
      if (!changed && !_uiBehindCache) return;
      _uiBehindCache = false;
      _updates.add(fresh);
    } catch (e) {
      // Offline, or the server refused: the cached tree stays on screen.
      developer.log(
        'Background refresh failed: $e',
        name: 'CachingPriorityNodeRepository',
        level: 500,
      );
    }
  }

  Future<List<OutboxEntry>> _pendingOps() async {
    try {
      return await sync.pending();
    } catch (e) {
      developer.log(
        'Outbox read failed: $e',
        name: 'CachingPriorityNodeRepository',
        level: 900,
      );
      return const [];
    }
  }

  /// [server] with the operations still queued laid over it: those taken
  /// before the read ([before]) and those queued now, oldest first, under the
  /// server's conflict rules. Reads the tombstones only when something is
  /// queued; their errors are thrown, like the tree read's.
  Future<List<PriorityNode>> _overlay(
    List<PriorityNode> server,
    List<OutboxEntry> before,
  ) async {
    final byKey = <int, OutboxOp>{
      for (final entry in before) entry.key: entry.op,
      for (final entry in await _pendingOps()) entry.key: entry.op,
    };
    if (byKey.isEmpty) return server;
    final keys = byKey.keys.toList()..sort();
    return applyPending(
      server,
      [for (final key in keys) byKey[key]!],
      tombstones: await _tombstones(),
    );
  }

  /// The server's tombstones, or none when [remote] keeps none or its table
  /// does not exist yet. Read after the tree: a node deleted in between is
  /// then at worst still in the tree, never missing from both.
  Future<Map<String, String?>> _tombstones() async {
    if (remote case final NodeTombstoneSource source) {
      try {
        return await source.getTombstones();
      } catch (e) {
        if (isMissingTableError(e)) return const {};
        rethrow;
      }
    }
    return const {};
  }

  bool _untouchedSince(int startSeq) =>
      _writeSeq == startSeq && _writesInFlight == 0;

  Future<List<PriorityNode>> _readCache() async {
    try {
      return await store.load(userId);
    } catch (e) {
      // A broken cache must not cost the user the server read.
      developer.log(
        'Cache read failed: $e',
        name: 'CachingPriorityNodeRepository',
        level: 900,
      );
      return const [];
    }
  }

  Future<void> _safely(Future<Object?> Function() cacheWrite) async {
    try {
      await cacheWrite();
    } catch (e) {
      developer.log(
        'Cache write failed: $e',
        name: 'CachingPriorityNodeRepository',
        level: 900,
      );
    }
  }
}
