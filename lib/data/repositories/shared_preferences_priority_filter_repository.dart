import 'package:shared_preferences/shared_preferences.dart';

import '../../domain/repositories/priority_filter_repository.dart';

/// This device's copy of the priority filter, kept in `shared_preferences` so
/// the last known filter survives a restart without the server.
///
/// One key per user: an account signing in on a shared device neither sees nor
/// overwrites what another one left.
class SharedPreferencesPriorityFilterRepository
    implements PriorityFilterRepository {
  static String keyFor(String userId) => 'priority_filter_$userId';

  final Future<SharedPreferences> Function() _prefs;

  SharedPreferencesPriorityFilterRepository({
    Future<SharedPreferences> Function()? prefs,
  }) : _prefs = prefs ?? SharedPreferences.getInstance;

  @override
  Future<int?> load(String userId) async {
    // `get`, not `getInt`, which throws on a value of another type.
    return parsePriorityFilter((await _prefs()).get(keyFor(userId)));
  }

  @override
  Future<void> save(String userId, int level) async {
    await (await _prefs()).setInt(keyFor(userId), level);
  }
}
