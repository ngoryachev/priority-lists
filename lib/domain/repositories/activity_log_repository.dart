import '../models/activity_event.dart';

/// Append-only history of tree mutations.
///
/// Deliberately separate from `PriorityNodeRepository`: the log is a side
/// record, it never participates in a write that changes the tree, and losing
/// it must never fail a mutation.
abstract class ActivityLogRepository {
  /// Records one event. Implementations should be cheap; callers do not await
  /// this on the UI path.
  Future<void> append(ActivityEvent event);

  /// Events newest first, at most [limit] of them, optionally only those at or
  /// after [since].
  ///
  /// [actions] narrows the result to those kinds *before* the limit applies,
  /// so a flood of one kind cannot push the others out of the page. Null — or
  /// a set holding every kind — means no filter at all, which also keeps rows
  /// whose stored action this build does not know. An empty set matches
  /// nothing and must return `[]` without asking the storage (an empty `IN`
  /// is not something to send to a server). See [isActionFilter].
  Future<List<ActivityEvent>> recent({
    int limit = 500,
    DateTime? since,
    Set<ActivityAction>? actions,
  });
}

/// Whether [actions], as passed to [ActivityLogRepository.recent], actually
/// narrows the result: false for null and for a set that names every kind.
/// Shared by the implementations so they agree on when to filter.
bool isActionFilter(Set<ActivityAction>? actions) =>
    actions != null && !actions.containsAll(ActivityAction.values);
