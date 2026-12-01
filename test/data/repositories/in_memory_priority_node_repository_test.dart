import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/repositories/in_memory_priority_node_repository.dart';
import 'package:priority_lists/domain/models/priority.dart';
import 'package:priority_lists/domain/models/priority_node.dart';

void main() {
  final now = DateTime(2026, 1, 1);

  PriorityNode node(String id, {bool unfocused = false}) => PriorityNode(
        id: id,
        title: id,
        priority: Priority.medium,
        unfocused: unfocused,
        createdAt: now,
        updatedAt: now,
      );

  group('InMemoryPriorityNodeRepository', () {
    test('the focus flag round-trips through save and read', () async {
      final repository = InMemoryPriorityNodeRepository();
      await repository.saveNodes([node('away', unfocused: true), node('here')]);

      final byId = {
        for (final n in await repository.getAllNodes()) n.id: n,
      };
      expect(byId['away']!.unfocused, isTrue);
      expect(byId['here']!.unfocused, isFalse);
    });

    test('clearing the flag replaces the stored node', () async {
      final repository = InMemoryPriorityNodeRepository();
      await repository.saveNode(node('away', unfocused: true));
      await repository.saveNode(node('away'));

      expect((await repository.getAllNodes()).single.unfocused, isFalse);
    });
  });
}
