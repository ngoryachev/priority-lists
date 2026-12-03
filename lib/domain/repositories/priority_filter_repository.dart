import '../models/priority.dart';

/// Stores the header's priority filter (buttons 1–4), one value per user.
///
/// The user id is always passed in rather than looked up: reads and writes
/// finish long after they were asked for, and by then somebody else may be
/// signed in.
///
/// A side record, like `LastNodeRepository`: losing it must never break the
/// screen, and callers treat every failure as "nothing stored".
abstract class PriorityFilterRepository {
  /// The level stored for [userId], or null when there is none (or the stored
  /// value cannot be made sense of).
  Future<int?> load(String userId);

  /// Overwrites the level stored for [userId].
  Future<void> save(String userId, int level);
}

/// [raw] as a filter level, or null for anything that is not one: a level is
/// the value of the lowest [Priority] still shown.
int? parsePriorityFilter(Object? raw) =>
    raw is int && Priority.values.any((p) => p.value == raw) ? raw : null;
