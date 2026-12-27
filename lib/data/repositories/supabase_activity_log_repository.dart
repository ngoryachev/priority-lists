import 'package:supabase_flutter/supabase_flutter.dart';

import '../../domain/models/activity_event.dart';
import '../../domain/repositories/activity_log_repository.dart';

/// Durable, cross-device log. Requires `004_activity_log.sql`; when that
/// migration has not been applied the table is missing and every call throws —
/// which the logger swallows, so the tree keeps working without a log.
class SupabaseActivityLogRepository implements ActivityLogRepository {
  static const String table = 'activity_log';

  /// SQLSTATE `unique_violation`.
  static const String duplicateKeyCode = '23505';

  final SupabaseClient _client;

  SupabaseActivityLogRepository(this._client);

  String get _userId => _client.auth.currentUser!.id;

  /// Idempotent: the outbox may send the same event again after a lost
  /// answer, and a row that is already there is left as it is
  /// (`INSERT … ON CONFLICT (id) DO NOTHING`, which only needs the table's
  /// INSERT policy). A duplicate-key error is success for the same reason.
  @override
  Future<void> append(ActivityEvent event) async {
    try {
      await _client.from(table).upsert(
        {
          'id': event.id,
          'user_id': _userId,
          'happened_at': event.at.toUtc().toIso8601String(),
          'action': event.action.name,
          'node_id': event.nodeId,
          'node_title': event.nodeTitle,
          'path': event.path,
          'details': event.details,
        },
        onConflict: 'id',
        ignoreDuplicates: true,
      );
    } on PostgrestException catch (e) {
      if (e.code == duplicateKeyCode) return;
      rethrow;
    }
  }

  @override
  Future<List<ActivityEvent>> recent({
    int limit = 500,
    DateTime? since,
    Set<ActivityAction>? actions,
  }) async {
    // Nothing can match, and an empty IN is not worth a round trip.
    if (actions != null && actions.isEmpty) return [];
    var query = _client.from(table).select().eq('user_id', _userId);
    if (since != null) {
      query = query.gte('happened_at', since.toUtc().toIso8601String());
    }
    // Filtered on the stored name before the limit, so hidden kinds never use
    // up the page. Without a filter no IN is sent, which keeps rows whose
    // action this build does not know (read back as "Edited").
    if (isActionFilter(actions)) {
      query = query.inFilter('action', [for (final a in actions!) a.name]);
    }
    final rows = await query.order('happened_at', ascending: false).limit(limit);
    return rows.map(_toEntity).toList();
  }

  ActivityEvent _toEntity(Map<String, dynamic> json) => ActivityEvent(
        id: json['id'] as String,
        at: DateTime.parse(json['happened_at'] as String).toLocal(),
        action: ActivityAction.fromName(json['action'] as String),
        nodeId: json['node_id'] as String?,
        nodeTitle: json['node_title'] as String? ?? '',
        path: [
          for (final part in (json['path'] as List<dynamic>? ?? const []))
            part as String,
        ],
        details: json['details'] as String? ?? '',
      );
}
