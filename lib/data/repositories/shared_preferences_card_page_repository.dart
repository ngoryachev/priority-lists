import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../../domain/repositories/card_page_repository.dart';

/// This device's copy of the card pages, kept in `shared_preferences` (local
/// storage on the web) so an offline launch still opens every card on the page
/// it was left on.
///
/// [CardPageRepository] has no user parameter, so the signed-in user is read
/// through [currentUserId] on every call and each user gets a key of their own
/// (`card_pages.<userId>`). Without a signed-in user nothing is read or
/// written.
class SharedPreferencesCardPageRepository implements CardPageRepository {
  static const String keyPrefix = 'card_pages.';

  /// The key [userId]'s pages are stored under.
  static String keyFor(String userId) => '$keyPrefix$userId';

  final String? Function() _currentUserId;
  final Future<SharedPreferences> Function() _prefs;

  SharedPreferencesCardPageRepository({
    required String? Function() currentUserId,
    Future<SharedPreferences> Function()? prefs,
  })  : _currentUserId = currentUserId,
        _prefs = prefs ?? SharedPreferences.getInstance;

  @override
  Future<Map<String, String>?> load() async {
    final userId = _currentUserId();
    if (userId == null || userId.isEmpty) return null;
    final raw = (await _prefs()).getString(keyFor(userId));
    if (raw == null) return null;
    // Anything we cannot read back is treated as nothing stored.
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return null;
    }
    if (decoded is! Map) return null;
    return {
      for (final entry in decoded.entries)
        if (entry.key is String && entry.value is String)
          entry.key as String: entry.value as String,
    };
  }

  @override
  Future<void> save(Map<String, String> pages) async {
    final userId = _currentUserId();
    if (userId == null || userId.isEmpty) return;
    await (await _prefs()).setString(keyFor(userId), jsonEncode(pages));
  }
}
