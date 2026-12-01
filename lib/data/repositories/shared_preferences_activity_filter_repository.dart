import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../../domain/models/activity_event.dart';
import '../../domain/repositories/activity_filter_repository.dart';

/// Device-local history filter, kept in `shared_preferences` so it survives a
/// restart on every platform the app ships to, the web build included.
///
/// One JSON list of hidden action names under a single key. Names this build
/// does not know are skipped, and anything unreadable reads as "show
/// everything": a filter is a convenience and must never hide the log.
class SharedPreferencesActivityFilterRepository
    implements ActivityFilterRepository {
  static const String key = 'activity_log_hidden_actions';

  final Future<SharedPreferences> Function() _prefs;

  SharedPreferencesActivityFilterRepository({
    Future<SharedPreferences> Function()? prefs,
  }) : _prefs = prefs ?? SharedPreferences.getInstance;

  @override
  Future<Set<ActivityAction>> loadHidden() async {
    try {
      final raw = (await _prefs()).getString(key);
      if (raw == null) return {};
      final decoded = jsonDecode(raw);
      if (decoded is! List) return {};
      final byName = {for (final a in ActivityAction.values) a.name: a};
      return {
        for (final item in decoded)
          if (item is String && byName.containsKey(item)) byName[item]!,
      };
    } catch (_) {
      // Broken JSON, a value of another type under the key, or a storage that
      // cannot be reached: all of them mean nothing is hidden.
      return {};
    }
  }

  @override
  Future<void> saveHidden(Set<ActivityAction> hidden) async {
    final prefs = await _prefs();
    if (hidden.isEmpty) {
      await prefs.remove(key);
      return;
    }
    await prefs.setString(
      key,
      jsonEncode([
        // Enum order keeps the stored value stable whatever order the user
        // toggled in.
        for (final a in ActivityAction.values)
          if (hidden.contains(a)) a.name,
      ]),
    );
  }
}
