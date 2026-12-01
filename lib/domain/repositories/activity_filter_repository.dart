import '../models/activity_event.dart';

/// Which kinds of event the history screen hides, kept per device.
///
/// The *hidden* kinds are stored rather than the visible ones, so a kind
/// added in a later build shows up until the user chooses to hide it.
abstract class ActivityFilterRepository {
  /// The hidden kinds; empty when nothing is stored or it cannot be read.
  Future<Set<ActivityAction>> loadHidden();

  Future<void> saveHidden(Set<ActivityAction> hidden);
}
