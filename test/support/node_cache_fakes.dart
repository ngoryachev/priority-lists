import 'dart:async';

import 'package:priority_lists/domain/models/color_preset.dart';
import 'package:priority_lists/domain/models/node_mark.dart';
import 'package:priority_lists/domain/models/priority.dart';
import 'package:priority_lists/domain/models/priority_node.dart';
import 'package:priority_lists/domain/repositories/priority_node_repository.dart';
import 'package:http/http.dart' show ClientException;

PriorityNode node(
  String id, {
  String? parentId,
  String? title,
  Priority priority = Priority.medium,
  int position = 0,
}) =>
    PriorityNode(
      id: id,
      parentId: parentId,
      title: title ?? id,
      priority: priority,
      position: position,
      createdAt: DateTime.utc(2026, 1, 1),
      updatedAt: DateTime.utc(2026, 1, 1),
    );

/// A node with every optional field set, to check nothing is lost on the way.
PriorityNode fullNode() => PriorityNode(
      id: 'full',
      parentId: 'parent',
      title: 'Full',
      description: 'Every field',
      priority: Priority.high,
      position: 7,
      colorPreset: ColorPreset.values.last,
      mark: NodeMark.values.first,
      unfocused: true,
      createdAt: DateTime.utc(2026, 3, 4, 5, 6, 7, 8),
      updatedAt: DateTime.utc(2026, 5, 6, 7, 8, 9, 10),
    );

/// A server stand-in: an in-memory tree that can be switched offline, made
/// to reject writes, or held mid-read with a completer.
class FakeRemote implements PriorityNodeRepository {
  final Map<String, PriorityNode> nodes = {};
  bool offline = false;
  bool rejectWrites = false;
  int reads = 0;
  int writes = 0;

  /// When set, the next read waits for it before answering.
  Completer<void>? holdRead;

  FakeRemote([List<PriorityNode> initial = const []]) {
    for (final n in initial) {
      nodes[n.id] = n;
    }
  }

  static final ClientException offlineError =
      ClientException('Failed host lookup');

  @override
  Future<List<PriorityNode>> getAllNodes() async {
    reads++;
    final hold = holdRead;
    holdRead = null;
    if (hold != null) await hold.future;
    if (offline) throw offlineError;
    return nodes.values.toList();
  }

  void _checkWrite() {
    writes++;
    if (offline) throw offlineError;
    if (rejectWrites) throw StateError('rejected');
  }

  @override
  Future<void> saveNode(PriorityNode node) async {
    _checkWrite();
    nodes[node.id] = node;
  }

  @override
  Future<void> saveNodes(List<PriorityNode> list) async {
    _checkWrite();
    for (final n in list) {
      nodes[n.id] = n;
    }
  }

  @override
  Future<void> deleteNode(String id) async {
    _checkWrite();
    final doomed = {id};
    var grew = true;
    while (grew) {
      grew = false;
      for (final n in nodes.values) {
        if (n.parentId != null &&
            doomed.contains(n.parentId) &&
            doomed.add(n.id)) {
          grew = true;
        }
      }
    }
    nodes.removeWhere((key, _) => doomed.contains(key));
  }
}
