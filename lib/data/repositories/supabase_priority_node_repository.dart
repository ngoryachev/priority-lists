import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../domain/models/color_preset.dart';
import '../../domain/models/node_mark.dart';
import '../../domain/models/priority.dart';
import '../../domain/models/priority_node.dart';
import '../../domain/repositories/node_tombstone_source.dart';
import '../../domain/repositories/priority_node_repository.dart';
import '../services/network_errors.dart';

/// `nodes` and `node_tombstones` in Supabase.
///
/// Since migration 011 the server resolves conflicting writes from several
/// devices on its own and answers every one of them with 2xx: a write older
/// than the row (by `updated_at`) is skipped, a write of a deleted node is
/// skipped, a node saved under a deleted parent goes to that parent's nearest
/// live ancestor (or the top level), and a move that would close a cycle is
/// dropped while the rest of the row still applies. The outcome shows up in
/// the next [getAllNodes].
class SupabasePriorityNodeRepository
    implements PriorityNodeRepository, NodeTombstoneSource {
  final SupabaseClient _client;

  SupabasePriorityNodeRepository(this._client);

  String get _userId => _client.auth.currentUser!.id;

  @override
  Future<List<PriorityNode>> getAllNodes() async {
    final response = await _client
        .from('nodes')
        .select()
        .eq('user_id', _userId)
        .order('created_at');

    return response.map(_toEntity).toList();
  }

  @override
  Future<Map<String, String?>> getTombstones() async {
    try {
      final response = await _client
          .from('node_tombstones')
          .select('node_id, parent_id')
          .eq('user_id', _userId);
      return tombstonesFromRows(response);
    } catch (e) {
      // A server without migration 011: nothing was ever recorded. Anything
      // else (offline, refused) is the caller's to handle.
      if (isMissingTableError(e)) return const {};
      rethrow;
    }
  }

  /// See the class comment for what the server does with a stale write, a
  /// deleted node, a deleted parent or a cycle.
  @override
  Future<void> saveNode(PriorityNode node) async {
    await _client.from('nodes').upsert(_toRow(node));
  }

  /// One upsert per depth level, parents first. Each row goes through the
  /// same server rules as [saveNode].
  @override
  Future<void> saveNodes(List<PriorityNode> nodes) async {
    if (nodes.isEmpty) return;
    // Parents first: the FK (and the cycle guard) rejects a child whose parent
    // row does not exist yet, and a single upsert gives no ordering guarantee.
    for (final batch in _byDepth(nodes)) {
      await _client.from('nodes').upsert(batch.map(_toRow).toList());
    }
  }

  @override
  Future<void> deleteNode(String id) async {
    // `parent_id ... ON DELETE CASCADE` takes the subtree with it, and the
    // server records a tombstone for every row it removes, so a write of any
    // of them still queued on another device never brings it back.
    await _client.from('nodes').delete().eq('id', id).eq('user_id', _userId);
  }

  /// Groups nodes into insertion waves: roots (or nodes whose parent is not
  /// part of this batch) first, then their children, and so on.
  List<List<PriorityNode>> _byDepth(List<PriorityNode> nodes) {
    final pending = List.of(nodes);
    final ids = {for (final node in nodes) node.id};
    final settled = <String>{};
    final waves = <List<PriorityNode>>[];

    while (pending.isNotEmpty) {
      final wave = pending
          .where((node) =>
              node.parentId == null ||
              !ids.contains(node.parentId) ||
              settled.contains(node.parentId))
          .toList();
      if (wave.isEmpty) {
        // Cyclic or otherwise unorderable input: write the rest as-is rather
        // than looping forever, and let the database reject what is invalid.
        waves.add(pending);
        break;
      }
      waves.add(wave);
      settled.addAll(wave.map((node) => node.id));
      pending.removeWhere((node) => settled.contains(node.id));
    }

    return waves;
  }

  Map<String, dynamic> _toRow(PriorityNode node) => rowFor(node, _userId);

  PriorityNode _toEntity(Map<String, dynamic> json) => nodeFromRow(json);

  /// The `nodes` row written for [node]. Static so tests can check the mapping
  /// without a [SupabaseClient].
  @visibleForTesting
  static Map<String, dynamic> rowFor(PriorityNode node, String userId) => {
        'id': node.id,
        'user_id': userId,
        'parent_id': node.parentId,
        'title': node.title,
        'description': node.description,
        'priority': node.priority.value,
        'position': node.position,
        'color_value': node.colorPreset?.colorValue,
        'mark': node.mark?.value,
        'unfocused': node.unfocused,
        'created_at': node.createdAt.toUtc().toIso8601String(),
        'updated_at': node.updatedAt.toUtc().toIso8601String(),
      };

  /// The tombstones `node_tombstones` rows read as: deleted node id to its
  /// parent at deletion.
  @visibleForTesting
  static Map<String, String?> tombstonesFromRows(
    List<Map<String, dynamic>> rows,
  ) =>
      {
        for (final row in rows)
          row['node_id'] as String: row['parent_id'] as String?,
      };

  /// The node a `nodes` row reads as. See [rowFor].
  @visibleForTesting
  static PriorityNode nodeFromRow(Map<String, dynamic> json) => PriorityNode(
        id: json['id'] as String,
        parentId: json['parent_id'] as String?,
        title: json['title'] as String,
        description: json['description'] as String? ?? '',
        priority: Priority.fromValue(json['priority'] as int),
        position: (json['position'] as num?)?.toInt() ?? 0,
        colorPreset:
            ColorPreset.tryFromColorValue((json['color_value'] as num?)?.toInt()),
        // A value this build does not know — or a column an older schema has
        // not grown yet — reads as unmarked.
        mark: NodeMark.tryFromValue(json['mark'] as String?),
        // Same tolerance: a schema without migration 009 reads as in focus.
        unfocused: (json['unfocused'] as bool?) ?? false,
        createdAt: DateTime.parse(json['created_at'] as String),
        updatedAt: DateTime.parse(json['updated_at'] as String),
      );
}
