import 'dart:async';
import 'dart:developer' as developer;

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../domain/models/priority_node.dart';
import '../../domain/repositories/priority_node_repository.dart';
import '../local/node_cache_store.dart';

/// The server's tree, read through this device's copy of it.
///
/// - Reads answer from the cache whenever it has data and refresh it from
///   [remote] in the background; the fresh list replaces the cached tree
///   (deletions included) and is pushed through [serverUpdates]. With an empty
///   cache a read waits for the server, and a server failure is rethrown,
///   never turned into an empty list: an "empty" tree would make the caller
///   create a new root.
/// - Writes go to the server exactly as before. Only once the server accepted
///   one is it mirrored into the cache (write-through); a rejected write is
///   rethrown with the cache untouched. Nothing is queued.
/// - Everything is scoped to [userId], fixed at construction: the wrapper
///   never reads or writes another user's cache.
class CachingPriorityNodeRepository implements PriorityNodeRepository {
  final PriorityNodeRepository remote;
  final NodeCacheStore store;
  final String userId;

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
    // An empty cache has nothing to fall back on: the server's error is the
    // answer, never an empty list.
    final fresh = await remote.getAllNodes();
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
        () => remote.saveNode(node),
        () => store.putAll(userId, [node]),
      );

  @override
  Future<void> saveNodes(List<PriorityNode> nodes) => _write(
        () => remote.saveNodes(nodes),
        () => store.putAll(userId, nodes),
      );

  @override
  Future<void> deleteNode(String id) => _write(
        () => remote.deleteNode(id),
        () => store.deleteSubtree(userId, id),
      );

  /// Stops pushing updates. A refresh still in flight finishes silently.
  Future<void> close() async {
    _closed = true;
    await _updates.close();
  }

  Future<void> _write(
    Future<void> Function() server,
    Future<void> Function() mirror,
  ) async {
    _writeSeq++;
    _writesInFlight++;
    try {
      // A failure propagates as it always has, before the cache is touched.
      await server();
      // The server's state is what counts; a cache that failed to follow is
      // corrected by the next successful read.
      await _safely(mirror);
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
      final fresh = await remote.getAllNodes();
      if (_closed) return;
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
