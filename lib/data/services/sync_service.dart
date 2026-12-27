import 'dart:async';
import 'dart:developer' as developer;
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:sembast/sembast.dart' show Transaction;
import 'package:supabase_flutter/supabase_flutter.dart'
    show AuthException, PostgrestException;

import '../../domain/repositories/activity_log_repository.dart';
import '../../domain/repositories/priority_node_repository.dart';
import '../local/outbox_store.dart';
import 'network_errors.dart';

/// What the sync status indicator shows.
enum SyncStatus {
  /// Online and nothing left to send: the indicator is hidden.
  synced,

  /// The last attempt to reach the server failed with a network error.
  offline,

  /// The outbox is being sent right now. While the last attempt hit a
  /// network error, a retry still shows [offline], so the icon does not
  /// flicker on every attempt.
  syncing,

  /// Changes are waiting in the outbox, or some were refused for good.
  unsent,
}

/// How the outcome of one send is handled.
enum SyncErrorKind {
  /// The server has the operation: drop it from the outbox.
  success,

  /// The server could not be reached: keep the operation, show offline,
  /// retry with backoff.
  network,

  /// The server answered but may well accept the same request later (5xx,
  /// 408, 429, connection-level SQLSTATEs): retry with backoff.
  transient,

  /// The server said no (RLS, constraints, bad data): a few more attempts,
  /// then the operation is set aside as unsent.
  refusal,
}

final RegExp _http5xx = RegExp(r'^5\d\d$');
final RegExp _pgrstConnection = RegExp(r'^PGRST00[0-3]$');

/// PostgREST's JWT errors (expired, invalid, missing claim) and a bare 401:
/// the session needs a refresh, the operation itself is fine.
final RegExp _pgrstAuth = RegExp(r'^(PGRST30[1-3]|401)$');
const Set<String> _transientSqlStateClasses = {
  '08', // connection exception
  '40', // transaction rollback (serialization failure, deadlock)
  '53', // insufficient resources
  '57', // operator intervention (shutdown, query cancelled)
  '58', // system error
  'XX', // internal error
};

/// Sorts an error raised while sending an outbox operation. [isLog] is true
/// for an activity-log append, where a duplicate key (`23505`) means the row
/// is already there.
SyncErrorKind classifySyncError(Object error, {required bool isLog}) {
  if (isNetworkError(error)) return SyncErrorKind.network;
  // A session that could not be refreshed (gotrue down, clock skew, a token
  // revoked): retried, never counted as a refusal, so a valid operation is
  // not set aside while the session recovers or the user signs in again.
  if (error is AuthException) return SyncErrorKind.transient;
  if (error is PostgrestException) {
    final code = error.code;
    if (isLog && code == '23505') return SyncErrorKind.success;
    // No code at all: a gateway or a non-JSON body, not a PostgREST verdict.
    if (code == null || code.isEmpty || code == 'null') {
      return SyncErrorKind.transient;
    }
    if (code == '408' || code == '429' || _http5xx.hasMatch(code)) {
      return SyncErrorKind.transient;
    }
    if (_pgrstConnection.hasMatch(code) || _pgrstAuth.hasMatch(code)) {
      return SyncErrorKind.transient;
    }
    if (code.length == 5 &&
        _transientSqlStateClasses.contains(code.substring(0, 2))) {
      return SyncErrorKind.transient;
    }
    return SyncErrorKind.refusal;
  }
  return SyncErrorKind.refusal;
}

/// Sends one user's outbox to the server, oldest operation first, one at a
/// time.
///
/// - An operation leaves the outbox only once the server confirmed it. A
///   network error, a transient server error or a crash mid-send leaves it at
///   the head, and it is sent again later; every operation is idempotent.
/// - Reachability is the outcome of the last send or refresh: a network error
///   means offline, and the next attempt follows a capped exponential backoff.
///   [kick] (on every enqueue, on app resume, after a successful refresh)
///   cuts a network backoff short.
/// - A refusal gets [maxRefusalAttempts] attempts with backoff; then the
///   operation moves to the user's unsent list and the queue goes on. [kick]
///   does not shorten a refusal backoff, so busy editing cannot use up the
///   attempts.
/// - Nothing is sent unless [currentUserId] is [userId]: one user's queue is
///   never sent under another user's session.
class SyncService {
  final String userId;
  final OutboxStore outbox;
  final PriorityNodeRepository nodeRemote;
  final ActivityLogRepository logRemote;
  final String? Function() currentUserId;
  final DateTime Function() now;
  final Timer Function(Duration, void Function()) timer;
  final int maxRefusalAttempts;
  final Duration baseDelay;
  final Duration maxDelay;

  /// How long one send may take before the service shows offline and backs
  /// off. The request itself is not abandoned: it may still reach the server,
  /// so nothing else is sent until it settles (see [_stale]).
  final Duration sendTimeout;

  /// Checks whether the server is reachable again when there is nothing to
  /// send (the caching repository's background refresh, which reports back
  /// through [reportRefresh]). Without it, "offline" would only clear on the
  /// next write or resume.
  void Function()? probe;

  final ValueNotifier<SyncStatus> _status =
      ValueNotifier<SyncStatus>(SyncStatus.synced);
  final ValueNotifier<int> _unsentCount = ValueNotifier<int>(0);

  /// Refusals per outbox key. In memory only: after a restart a refused head
  /// gets its attempts again.
  final Map<int, int> _refusals = {};

  bool _disposed = false;
  bool _draining = false;
  bool _kickAgain = false;

  /// Set once the current drain found something to send, so an empty drain
  /// does not flash "syncing".
  bool _sending = false;
  bool _offline = false;
  int _pendingCount = 0;
  int _backoffStep = 0;

  /// A send that outlived [sendTimeout] and is still running. Until it
  /// settles nothing is sent, neither its operation again nor a later one,
  /// so the server still sees one operation at a time, in order: a late
  /// upsert can never land after the delete queued behind it.
  ({OutboxEntry entry, Future<Object?> outcome})? _stale;

  /// The send in flight for each user, across instances: a service built
  /// after a sign-out and sign-in waits for the previous one's request.
  static final Map<String, ({SyncService owner, Future<Object?> outcome})>
      _inFlight = {};

  static final Object _timedOut = Object();

  Timer? _retryTimer;
  bool _retryAfterRefusal = false;
  Future<void>? _drainFuture;

  SyncService({
    required this.userId,
    required this.outbox,
    required this.nodeRemote,
    required this.logRemote,
    required this.currentUserId,
    this.now = DateTime.now,
    this.timer = Timer.new,
    this.maxRefusalAttempts = 3,
    this.baseDelay = const Duration(seconds: 1),
    this.maxDelay = const Duration(seconds: 60),
    this.sendTimeout = const Duration(seconds: 30),
  });

  /// What the indicator shows; see [SyncStatus].
  ValueListenable<SyncStatus> get status => _status;

  /// How many operations sit in the unsent list.
  ValueListenable<int> get unsentCount => _unsentCount;

  /// Whether a retry is scheduled.
  @visibleForTesting
  bool get retryScheduled => _retryTimer != null;

  /// Completes once the drain in progress (if any) has stopped.
  @visibleForTesting
  Future<void> whenIdle() async {
    while (_drainFuture != null) {
      await _drainFuture;
    }
  }

  /// Reads the outbox state and starts sending whatever is left from an
  /// earlier session.
  Future<void> start() async {
    await _recountSafely();
    kick();
  }

  /// Appends [op] to the outbox and starts sending. Returns once the
  /// operation is stored durably, not when the server has it. [alongWith]
  /// runs in the same transaction (see [OutboxStore.enqueue]).
  Future<void> enqueue(
    OutboxOp op, {
    Future<void> Function(Transaction txn)? alongWith,
  }) async {
    await outbox.enqueue(userId, op, queuedAt: now(), alongWith: alongWith);
    if (_disposed) return;
    // The operation is stored: from here on nothing may fail the write.
    await _recountSafely();
    kick();
  }

  /// The operations still waiting, oldest first.
  Future<List<OutboxEntry>> pending() => outbox.pending(userId);

  /// Tries to send now. A pending network backoff is cut short; a refusal
  /// backoff is not. While a timed-out request is still running, this only
  /// waits for it.
  void kick() {
    if (_disposed) return;
    if (_retryTimer != null) {
      if (_retryAfterRefusal) return;
      _retryTimer!.cancel();
      _retryTimer = null;
    }
    _startDrain();
  }

  /// Told by a background refresh whether it reached the server.
  void reportRefresh({required bool reachable}) {
    if (_disposed) return;
    if (reachable) {
      _offline = false;
      _backoffStep = 0;
      _emit();
      kick();
    } else {
      _offline = true;
      _emit();
      _keepProbing();
    }
  }

  /// Stops sending. A send in flight may still complete and, if the server
  /// confirms it, leave the outbox; nothing new is sent. The outbox and the
  /// unsent list are kept for the user's next session.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _retryTimer?.cancel();
    _retryTimer = null;
    // The notifiers are left alive and simply stop changing: a screen in a
    // route pushed above the signed-in subtree may still be listening.
  }

  void _startDrain() {
    if (_draining) {
      _kickAgain = true;
      return;
    }
    _draining = true;
    _drainFuture = _drain().whenComplete(() {
      _draining = false;
      _sending = false;
      _drainFuture = null;
      _emit();
      // A kick that cancelled the retry this drain had just scheduled.
      final again = _kickAgain && _retryTimer == null;
      _kickAgain = false;
      if (again && !_disposed) {
        _startDrain();
      } else {
        _keepProbing();
      }
    });
  }

  Future<void> _drain() async {
    try {
      do {
        _kickAgain = false;
        final idle = await _drainOnce();
        // Only an empty outbox may hide a racing enqueue; after a failure the
        // scheduled retry takes over.
        if (!idle) return;
      } while (_kickAgain && !_disposed);
    } catch (e) {
      // The outbox itself failed (a broken database): try again later.
      developer.log('Outbox drain failed: $e', name: 'SyncService', level: 900);
      if (!_disposed) _scheduleRetry(afterRefusal: false);
    }
  }

  /// Sends until the outbox is empty (true) or a send failed (false).
  Future<bool> _drainOnce() async {
    while (true) {
      if (_disposed || currentUserId() != userId) return false;
      // A timed-out request first: whatever it ends with decides what the
      // head's fate is, before anything else goes out.
      final stale = _stale;
      if (stale != null) {
        final error = await stale.outcome;
        _stale = null;
        if (!await _settle(stale.entry, error)) return false;
        continue;
      }
      final other = _inFlight[userId];
      if (other != null && !identical(other.owner, this)) {
        await other.outcome;
        continue;
      }
      final entry = await outbox.head(userId);
      if (entry == null) {
        await _recount();
        // Nothing to send, so nothing will find out the network is back:
        // ask the probe.
        if (_offline) probe?.call();
        return true;
      }
      // Checked again right before the send: the repositories read the
      // session's user when the request is built.
      if (_disposed || currentUserId() != userId) return false;
      if (!_sending) {
        _sending = true;
        _emit();
      }

      final outcome = _attempt(entry.op);
      final settled =
          await outcome.timeout(sendTimeout, onTimeout: () => _timedOut);
      if (identical(settled, _timedOut)) {
        // Not abandoned: it may still reach the server. Wait for it before
        // sending anything else, and look again as soon as it settles.
        _stale = (entry: entry, outcome: outcome);
        outcome.then((_) => kick());
        if (_disposed) return false;
        _offline = true;
        _scheduleRetry(afterRefusal: false);
        return false;
      }
      if (!await _settle(entry, settled)) return false;
    }
  }

  /// Starts sending [op]. The future completes with null when the server
  /// confirmed it and with the error otherwise; it never fails.
  Future<Object?> _attempt(OutboxOp op) {
    final outcome = Future.sync(() => _send(op))
        .then<Object?>((_) => null, onError: (Object e) => e);
    _inFlight[userId] = (owner: this, outcome: outcome);
    outcome.whenComplete(() {
      if (identical(_inFlight[userId]?.outcome, outcome)) {
        _inFlight.remove(userId);
      }
    });
    return outcome;
  }

  /// Applies the outcome of sending [entry] ([error] is null on success):
  /// true to go on with the next operation, false to stop draining.
  Future<bool> _settle(OutboxEntry entry, Object? error) async {
    final kind = error == null
        ? SyncErrorKind.success
        : classifySyncError(error, isLog: entry.op is AppendLogOp);

    if (kind == SyncErrorKind.success) {
      // The server has it, even if this service was disposed meanwhile.
      await outbox.remove(userId, entry.key);
      _refusals.remove(entry.key);
      _offline = false;
      _backoffStep = 0;
      await _recount();
      return true;
    }
    if (_disposed) return false;

    switch (kind) {
      case SyncErrorKind.network:
      case SyncErrorKind.transient:
        _offline = kind == SyncErrorKind.network;
        _scheduleRetry(afterRefusal: false);
        return false;
      case SyncErrorKind.refusal:
        // The server answered, so it is reachable.
        _offline = false;
        final attempts = (_refusals[entry.key] ?? 0) + 1;
        _refusals[entry.key] = attempts;
        if (attempts < maxRefusalAttempts) {
          _scheduleRetry(afterRefusal: true);
          return false;
        }
        _refusals.remove(entry.key);
        developer.log(
          'Server refused outbox operation ${entry.key} '
          '(${entry.op.type}) $attempts times, moved to unsent: $error',
          name: 'SyncService',
          level: 900,
        );
        await outbox.moveToUnsent(
          userId,
          entry.key,
          error: '$error',
          failedAt: now(),
          attempts: attempts,
        );
        _backoffStep = 0;
        await _recount();
        return true;
      case SyncErrorKind.success:
        return true;
    }
  }

  Future<void> _send(OutboxOp op) => switch (op) {
        SaveNodeOp(:final node) => nodeRemote.saveNode(node),
        SaveNodesOp(:final nodes) => nodeRemote.saveNodes(nodes),
        DeleteNodeOp(:final id) => nodeRemote.deleteNode(id),
        AppendLogOp(:final event) => logRemote.append(event),
      };

  void _scheduleRetry({required bool afterRefusal}) {
    _retryTimer?.cancel();
    final delay = _nextDelay();
    _retryAfterRefusal = afterRefusal;
    _retryTimer = timer(delay, () {
      _retryTimer = null;
      _retryAfterRefusal = false;
      if (!_disposed) _startDrain();
    });
    _emit();
  }

  /// While offline with no retry pending (an empty outbox), schedules one, so
  /// the next drain runs the [probe] after the usual capped backoff.
  void _keepProbing() {
    if (_disposed || !_offline || _draining || _retryTimer != null) return;
    if (probe == null || currentUserId() != userId) return;
    _scheduleRetry(afterRefusal: false);
  }

  Duration _nextDelay() {
    final factor = math.pow(2, math.min(_backoffStep, 30)).toInt();
    _backoffStep++;
    final micros = baseDelay.inMicroseconds * factor;
    return micros >= maxDelay.inMicroseconds || micros < 0
        ? maxDelay
        : Duration(microseconds: micros);
  }

  Future<void> _recountSafely() async {
    try {
      await _recount();
    } catch (e) {
      developer.log('Outbox count failed: $e', name: 'SyncService', level: 900);
    }
  }

  Future<void> _recount() async {
    final pendingCount = await outbox.pendingCount(userId);
    final unsentCount = await outbox.unsentCount(userId);
    if (_disposed) return;
    _pendingCount = pendingCount;
    _unsentCount.value = unsentCount;
    _emit();
  }

  void _emit() {
    if (_disposed) return;
    _status.value = _offline
        ? SyncStatus.offline
        : _sending
            ? SyncStatus.syncing
            : _pendingCount > 0 || _unsentCount.value > 0
                ? SyncStatus.unsent
                : SyncStatus.synced;
  }
}
