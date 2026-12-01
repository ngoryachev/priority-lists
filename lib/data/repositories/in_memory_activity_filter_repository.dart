import '../../domain/models/activity_event.dart';
import '../../domain/repositories/activity_filter_repository.dart';

/// History filter storage for tests and for entry points without local
/// settings. Lives only as long as the process does.
class InMemoryActivityFilterRepository implements ActivityFilterRepository {
  Set<ActivityAction> _hidden;

  /// The optional seed stands in for "the user hid these last time".
  InMemoryActivityFilterRepository([Set<ActivityAction> hidden = const {}])
    : _hidden = {...hidden};

  @override
  Future<Set<ActivityAction>> loadHidden() async => {..._hidden};

  @override
  Future<void> saveHidden(Set<ActivityAction> hidden) async =>
      _hidden = {...hidden};
}
