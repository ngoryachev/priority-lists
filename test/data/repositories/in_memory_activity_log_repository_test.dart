import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/repositories/in_memory_activity_log_repository.dart';
import 'package:priority_lists/domain/models/activity_event.dart';
import 'package:priority_lists/domain/repositories/activity_log_repository.dart';

ActivityEvent event(
  String id,
  DateTime at, {
  ActivityAction action = ActivityAction.created,
}) =>
    ActivityEvent(
      id: id,
      at: at,
      action: action,
      nodeId: 'n-$id',
      nodeTitle: 'Node $id',
    );

void main() {
  late InMemoryActivityLogRepository repository;

  setUp(() => repository = InMemoryActivityLogRepository());

  Future<void> seed(List<ActivityEvent> events) async {
    for (final e in events) {
      await repository.append(e);
    }
  }

  test('reads back newest first whatever order it was written in', () async {
    await seed([
      event('b', DateTime(2026, 10, 6, 9)),
      event('c', DateTime(2026, 10, 7, 9)),
      event('a', DateTime(2026, 10, 5, 9)),
    ]);

    expect((await repository.recent()).map((e) => e.id), ['c', 'b', 'a']);
  });

  test('a limit keeps the newest entries, not the first written', () async {
    await seed([
      event('old', DateTime(2026, 10, 1)),
      event('mid', DateTime(2026, 10, 2)),
      event('new', DateTime(2026, 10, 3)),
    ]);

    expect((await repository.recent(limit: 2)).map((e) => e.id),
        ['new', 'mid']);
  });

  test('since is inclusive of an entry landing exactly on the boundary',
      () async {
    final boundary = DateTime(2026, 10, 6);
    await seed([
      event('before', boundary.subtract(const Duration(milliseconds: 1))),
      event('on', boundary),
      event('after', boundary.add(const Duration(hours: 1))),
    ]);

    expect((await repository.recent(since: boundary)).map((e) => e.id),
        ['after', 'on']);
  });

  test('an empty log reads as an empty list', () async {
    expect(await repository.recent(), isEmpty);
  });

  group('action filter', () {
    final start = DateTime(2026, 10, 1);
    final allButPrioritized = ActivityAction.values.toSet()
      ..remove(ActivityAction.prioritized);

    /// 600 prioritised rows over a few days, with five others mixed in —
    /// some newer than every prioritised row, some older than most.
    Future<void> seedFlood() async {
      for (var i = 0; i < 600; i++) {
        await repository.append(event('p$i', start.add(Duration(minutes: i)),
            action: ActivityAction.prioritized));
      }
      await seed([
        event('old-add', start.subtract(const Duration(hours: 1))),
        event('mid-move', start.add(const Duration(minutes: 100)),
            action: ActivityAction.moved),
        event('mid-del', start.add(const Duration(minutes: 300)),
            action: ActivityAction.deleted),
        event('new-mark', start.add(const Duration(days: 2)),
            action: ActivityAction.marked),
        event('new-edit', start.add(const Duration(days: 3)),
            action: ActivityAction.updated),
      ]);
    }

    test('applies before the limit, so a flood cannot push others out',
        () async {
      await seedFlood();

      // Without the filter the page is almost all prioritised rows.
      final unfiltered = await repository.recent(limit: 500);
      expect(unfiltered.map((e) => e.id), isNot(contains('old-add')));
      expect(unfiltered.map((e) => e.id), isNot(contains('mid-move')));

      final filtered =
          await repository.recent(limit: 500, actions: allButPrioritized);
      expect(filtered.map((e) => e.id),
          ['new-edit', 'new-mark', 'mid-del', 'mid-move', 'old-add']);
    });

    test('still honours since and the limit among the matching rows',
        () async {
      await seedFlood();

      final filtered = await repository.recent(
        limit: 2,
        since: start,
        actions: allButPrioritized,
      );
      expect(filtered.map((e) => e.id), ['new-edit', 'new-mark']);
    });

    test('null and the full set both mean no filter', () async {
      await seed([
        event('a', DateTime(2026, 10, 5), action: ActivityAction.prioritized),
        event('b', DateTime(2026, 10, 6), action: ActivityAction.moved),
        event('c', DateTime(2026, 10, 7)),
      ]);

      final plain = (await repository.recent()).map((e) => e.id).toList();
      expect(plain, ['c', 'b', 'a']);
      expect((await repository.recent(actions: null)).map((e) => e.id), plain);
      expect(
        (await repository.recent(actions: ActivityAction.values.toSet()))
            .map((e) => e.id),
        plain,
      );
    });

    test('an empty set matches nothing', () async {
      await seed([event('a', DateTime(2026, 10, 5))]);

      expect(await repository.recent(actions: {}), isEmpty);
    });
  });

  group('isActionFilter', () {
    test('only a strict, non-null subset filters', () {
      expect(isActionFilter(null), isFalse);
      expect(isActionFilter(ActivityAction.values.toSet()), isFalse);
      expect(isActionFilter({ActivityAction.created}), isTrue);
      expect(isActionFilter({}), isTrue);
    });
  });
}
