import '../../domain/models/activity_event.dart';
import '../../domain/repositories/activity_log_repository.dart';
import '../local/outbox_store.dart';
import '../services/sync_service.dart';

/// The activity log with appends going through [sync]'s outbox.
///
/// [append] stores the event durably on this device and returns; the outbox
/// sends it once the server is reachable. [recent] still reads from [remote]
/// (and fails offline, as before), then adds the events of this user still
/// waiting in the outbox, so a change made a moment ago shows up at once.
class QueuedActivityLogRepository implements ActivityLogRepository {
  final ActivityLogRepository remote;
  final SyncService sync;

  QueuedActivityLogRepository({required this.remote, required this.sync});

  @override
  Future<void> append(ActivityEvent event) => sync.enqueue(AppendLogOp(event));

  @override
  Future<List<ActivityEvent>> recent({
    int limit = 500,
    DateTime? since,
    Set<ActivityAction>? actions,
  }) async {
    if (actions != null && actions.isEmpty) return [];
    final server =
        await remote.recent(limit: limit, since: since, actions: actions);
    final filtered = isActionFilter(actions);
    final queued = [
      for (final entry in await sync.pending())
        if (entry.op case AppendLogOp(:final event)
            when (since == null || !event.at.isBefore(since)) &&
                (!filtered || actions!.contains(event.action)))
          event,
    ];
    if (queued.isEmpty) return server;

    final byId = <String, ActivityEvent>{
      for (final event in server) event.id: event,
    };
    for (final event in queued) {
      byId.putIfAbsent(event.id, () => event);
    }
    final merged = byId.values.toList()..sort((a, b) => b.at.compareTo(a.at));
    return merged.length > limit ? merged.sublist(0, limit) : merged;
  }
}
