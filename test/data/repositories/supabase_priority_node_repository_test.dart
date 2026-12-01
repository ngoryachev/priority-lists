import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/repositories/supabase_priority_node_repository.dart';
import 'package:priority_lists/domain/models/node_mark.dart';
import 'package:priority_lists/domain/models/priority.dart';
import 'package:priority_lists/domain/models/priority_node.dart';

/// The row mapping of the Supabase repository, checked without a client.
void main() {
  final now = DateTime.utc(2026, 1, 1);

  PriorityNode node({bool unfocused = false}) => PriorityNode(
        id: 'role',
        title: 'Work',
        priority: Priority.high,
        position: 2,
        mark: NodeMark.flame,
        unfocused: unfocused,
        createdAt: now,
        updatedAt: now,
      );

  Map<String, dynamic> row({Object? unfocused, bool withKey = true}) => {
        'id': 'role',
        'user_id': 'user-1',
        'parent_id': null,
        'title': 'Work',
        'description': '',
        'priority': 2,
        'position': 2,
        'color_value': null,
        'mark': 'flame',
        if (withKey) 'unfocused': unfocused,
        'created_at': '2026-01-01T00:00:00.000Z',
        'updated_at': '2026-01-01T00:00:00.000Z',
      };

  group('SupabasePriorityNodeRepository rows', () {
    test('the upsert row carries unfocused', () {
      expect(
        SupabasePriorityNodeRepository.rowFor(node(unfocused: true), 'u')
            ['unfocused'],
        isTrue,
      );
      final plain = SupabasePriorityNodeRepository.rowFor(node(), 'u');
      expect(plain.containsKey('unfocused'), isTrue);
      expect(plain['unfocused'], isFalse);
      // The rest of the row is what it always was.
      expect(plain['user_id'], 'u');
      expect(plain['mark'], 'flame');
      expect(plain['position'], 2);
    });

    test('a row without the column reads as in focus', () {
      final read =
          SupabasePriorityNodeRepository.nodeFromRow(row(withKey: false));
      expect(read.unfocused, isFalse);
      expect(read.mark, NodeMark.flame);
      expect(read.priority, Priority.high);
    });

    test('a null column reads as in focus', () {
      expect(
        SupabasePriorityNodeRepository.nodeFromRow(row(unfocused: null))
            .unfocused,
        isFalse,
      );
    });

    test('true round-trips through a row', () {
      final written =
          SupabasePriorityNodeRepository.rowFor(node(unfocused: true), 'u');
      final read = SupabasePriorityNodeRepository.nodeFromRow(written);
      expect(read.unfocused, isTrue);
      expect(read.position, 2);
      expect(read.createdAt, now);
    });
  });
}
